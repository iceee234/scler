# scler_receipts.ps1 - Finds received blueprints in Star Citizen logs.
# Loaded by scler.ps1

param(
    [switch]$Force,
    [string]$Filter = $null
)

# ---------- Constants ----------
$SCRIPT_DIR        = Split-Path -Parent $MyInvocation.MyCommand.Path
$CONFIG_FILE       = Join-Path $SCRIPT_DIR "SCLER.cfg"
$REGISTRY_FILE     = Join-Path $SCRIPT_DIR "scler_receipts-registry.json"
$RUN_LOG_FILE      = Join-Path $SCRIPT_DIR "scler_receipts-run.log"
$EXECUTABLE_SUFFIX_REGEX = '\\(LIVE|HOTFIX)\\Bin64\\StarCitizen\.exe'
$HEAD_LINES        = 500

# ---------- Run log ----------
$script:RunLog = [System.Collections.Generic.List[string]]::new()

function Write-RunLog {
    param([string]$Message)
    $script:RunLog.Add(("{0} {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Message))
}

function Save-RunLog {
    try {
        $script:RunLog | Set-Content -LiteralPath $RUN_LOG_FILE -Encoding UTF8
    } catch { }
}

# ---------- Console output ----------
function Write-Info  { param([string]$m) Write-Host $m; Write-RunLog "INFO: $m" }
function Write-Warn2 { param([string]$m) Write-Host "Warning: $m" -ForegroundColor Yellow; Write-RunLog "WARNING: $m" }
function Write-Err2  { param([string]$m) Write-Host "Error: $m" -ForegroundColor Red; Write-RunLog "ERROR: $m" }

# ---------- Mojibake repair ----------
function Repair-Mojibake {
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return $Text }
    try {
        $bytes = [System.Text.Encoding]::GetEncoding(1251).GetBytes($Text)
        $fixed = [System.Text.Encoding]::UTF8.GetString($bytes)
        if ($fixed -match '[А-Яа-яЁё]') { return $fixed }
    } catch { }
    return $Text
}

# ---------- Name normalization ----------
function Normalize-Name {
    param([string]$Name)
    if ([string]::IsNullOrEmpty($Name)) { return $Name }
    $s = $Name
    $s = $s -replace '[\u200B-\u200F\u202A-\u202E\u2060\uFEFF\u00AD]', ''
    $s = $s -replace '[\u00A0\u2000-\u200A\u202F\u205F\u3000\t]', ' '
    $s = $s -replace '\s+', ' '
    $s = $s.Trim()
    $s = $s.Normalize([System.Text.NormalizationForm]::FormC)
    return $s
}

# ---------- Config parsing ----------
function Read-LivePath {
    if (-not (Test-Path -LiteralPath $CONFIG_FILE)) {
        Write-Warn2 "SCLER.cfg not found: $CONFIG_FILE"
        return $null
    }
    try {
        $lines = Get-Content -LiteralPath $CONFIG_FILE -Encoding UTF8 -ErrorAction Stop
    } catch {
        Write-Warn2 "Cannot read SCLER.cfg: $_"
        return $null
    }
    foreach ($line in $lines) {
        $trim = $line.Trim()
        if ($trim -eq '' -or $trim.StartsWith('#') -or $trim.StartsWith(';')) { continue }
        $idx = $trim.IndexOf('=')
        if ($idx -lt 0) { continue }
        $key = $trim.Substring(0, $idx).Trim()
        if ($key -ne 'LIVE_PATH') { continue }
        $val = $trim.Substring($idx + 1).Trim()
        if ($val.StartsWith('"') -and $val.EndsWith('"') -and $val.Length -ge 2) {
            $val = $val.Substring(1, $val.Length - 2)
        }
        $val = $val.Trim()
        if ($val -eq '' -or $val.Contains('#')) {
            Write-Warn2 "LIVE_PATH is invalid: $val"
            return $null
        }
        if (-not (Test-Path -LiteralPath $val)) {
            Write-Warn2 "LIVE_PATH does not exist: $val"
            return $null
        }
        return $val
    }
    Write-Warn2 "LIVE_PATH not found in SCLER.cfg"
    return $null
}

# ---------- Registry ----------
function New-EmptyRegistry {
    return [ordered]@{
        version       = 1
        lastRunUtc    = $null
        livePath      = $null
        logsFolder    = $null
        processedLogs = [ordered]@{}
        skippedLogs   = @()
        accounts      = [ordered]@{}
    }
}

function Read-Registry {
    if (-not (Test-Path -LiteralPath $REGISTRY_FILE)) {
        return New-EmptyRegistry
    }
    try {
        $raw = Get-Content -LiteralPath $REGISTRY_FILE -Raw -Encoding UTF8 -ErrorAction Stop
        $obj = $raw | ConvertFrom-Json
        $reg = New-EmptyRegistry
        if ($null -ne $obj.version)     { $reg.version = $obj.version }
        if ($null -ne $obj.lastRunUtc)  { $reg.lastRunUtc = $obj.lastRunUtc }
        if ($null -ne $obj.livePath)    { $reg.livePath = $obj.livePath }
        if ($null -ne $obj.logsFolder)  { $reg.logsFolder = $obj.logsFolder }
        if ($null -ne $obj.skippedLogs) { $reg.skippedLogs = @($obj.skippedLogs) }

        $pl = [ordered]@{}
        if ($null -ne $obj.processedLogs) {
            foreach ($p in $obj.processedLogs.PSObject.Properties) { $pl[$p.Name] = $p.Value }
        }
        $reg.processedLogs = $pl

        $accs = [ordered]@{}
        if ($null -ne $obj.accounts) {
            foreach ($a in $obj.accounts.PSObject.Properties) {
                $accId = $a.Name
                $accVal = $a.Value
                $items = @()
                if ($null -ne $accVal.items) { $items = @($accVal.items) }
                $accs[$accId] = [ordered]@{
                    name  = $accVal.name
                    items = $items
                }
            }
        }
        $reg.accounts = $accs

        return $reg
    } catch {
        Write-Warn2 "Registry is corrupted, recreating: $_"
        return New-EmptyRegistry
    }
}

function Save-Registry {
    param($Registry)
    $tmp = "$REGISTRY_FILE.tmp"
    try {
        $json = $Registry | ConvertTo-Json -Depth 10
        $json | Set-Content -LiteralPath $tmp -Encoding UTF8
        Move-Item -LiteralPath $tmp -Destination $REGISTRY_FILE -Force
    } catch {
        Write-Err2 "Cannot save registry: $_"
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

function Add-AccountItem {
    param($Registry, [string]$AccountId, [string]$Name)
    if (-not $Registry.accounts.Contains($AccountId)) {
        $Registry.accounts[$AccountId] = [ordered]@{ name = $null; items = @() }
    }
    $acc = $Registry.accounts[$AccountId]
    $norm = Normalize-Name $Name
    if ($norm -eq '') { return $false }
    $key = $norm.ToLowerInvariant()
    $items = @()
    if ($null -ne $acc.items) { $items = @($acc.items) }
    foreach ($it in $items) {
        if ((Normalize-Name $it).ToLowerInvariant() -eq $key) { return $false }
    }
    $acc.items = $items + $norm
    return $true
}

# ---------- Log header check ----------
function Test-StarCitizenLog {
    param([string]$FilePath)
    $result = @{ valid = $false; accountId = $null; accountName = $null }
    $lineNo = 0
    $hasBackup = $false
    $hasExe = $false
    $hasAccount = $false
    try {
        foreach ($line in [System.IO.File]::ReadLines($FilePath, [System.Text.Encoding]::UTF8)) {
            $lineNo++
            if ($lineNo -gt $HEAD_LINES) { break }
            if (-not $hasBackup -and $line -match 'BackupNameAttachment=') { $hasBackup = $true }
            if (-not $hasExe -and $line -match $EXECUTABLE_SUFFIX_REGEX) { $hasExe = $true }
            if (-not $hasAccount -and $line -match 'AccountLoginCharacterStatus_Character' -and
                $line -match 'accountId\s+(?<id>\d+)') {
                $result.accountId = $Matches['id']
                if ($line -match 'name\s+(?<nm>[^\s\-]+)') { $result.accountName = $Matches['nm'] }
                $hasAccount = $true
            }
            if (-not $hasAccount -and $line -match 'Team_GameServices') {
                if ($line -match 'name\[(?<nm>[^\]]+)\]') { $result.accountName = $Matches['nm'] }
                elseif ($line -match 'handle\[(?<nm>[^\]]+)\]') { $result.accountName = $Matches['nm'] }
                elseif ($line -match 'nickname="(?<nm>[^"]+)"') { $result.accountName = $Matches['nm'] }
                elseif ($line -match '\bname\s+(?<nm>[^\s\-]+)') { $result.accountName = $Matches['nm'] }
            }
            if ($hasBackup -and $hasExe -and $hasAccount) { break }
        }
    } catch {
        return $result
    }
    $result.valid = ($hasBackup -and $hasExe -and $hasAccount)
    return $result
}

# ---------- Blueprint regex ----------
$rxBlueprintRu = [regex]::new('ПОЛУЧЕН\s+ЧЕРТ[ЕЁ]Ж:\s*(?<name>.+?):\s*"', 'IgnoreCase')
$rxBlueprintEn = [regex]::new('RECEIVED\s+BLUEPRINT:\s*(?<name>.+?):\s*"', 'IgnoreCase')

function Get-BlueprintNames {
    param([string]$FilePath)
    $names = [System.Collections.Generic.List[string]]::new()
    try {
        foreach ($line in [System.IO.File]::ReadLines($FilePath, [System.Text.Encoding]::UTF8)) {
            $candidates = @($line, (Repair-Mojibake $line))
            foreach ($t in $candidates) {
                $m = $rxBlueprintRu.Match($t)
                if (-not $m.Success) { $m = $rxBlueprintEn.Match($t) }
                if ($m.Success) {
                    $nm = Normalize-Name $m.Groups['name'].Value
                    if ($nm -ne '') { $names.Add($nm) }
                    break
                }
            }
        }
    } catch {
        Write-Warn2 "Cannot read '$FilePath': $_"
    }
    return $names
}

# ---------- Main ----------
function Main {
    Write-RunLog "Script started"
    Write-Info "============================================================"
    Write-Info " Star Citizen receipts finder"
    Write-Info "============================================================"

    $livePath = Read-LivePath
    $logsFolder = $null
    $gameLog = $null

    if ($livePath) {
        $logsFolder = Join-Path $livePath "logbackups"
        $gameLog    = Join-Path $livePath "Game.log"
        Write-Info "SCLER.cfg:   $CONFIG_FILE"
        Write-Info "LIVE_PATH:   $livePath"
        if (-not (Test-Path -LiteralPath $logsFolder)) {
            Write-Warn2 "Logs folder not found: $logsFolder"
            $logsFolder = $SCRIPT_DIR
            $gameLog = Join-Path (Split-Path -Parent $SCRIPT_DIR) "Game.log"
        }
    } else {
        Write-Info "SCLER.cfg:   $CONFIG_FILE (not used)"
        $logsFolder = $SCRIPT_DIR
        $gameLog = Join-Path (Split-Path -Parent $SCRIPT_DIR) "Game.log"
    }

    if ($Filter) { Write-Info "Filter:      $Filter" }
    Write-Info "Logs folder: $logsFolder"
    Write-Info "Game.log:    $gameLog"
    Write-RunLog "Logs folder: $logsFolder"
    Write-RunLog "Game.log: $gameLog"

    $reg = Read-Registry

    # Clean skippedLogs / processedLogs from missing files
    $existing = @{}
    if (Test-Path -LiteralPath $logsFolder) {
        Get-ChildItem -LiteralPath $logsFolder -Filter "*.log" -File -ErrorAction SilentlyContinue |
            ForEach-Object { $existing[$_.Name] = $true }
    }
    $cleanSkipped = @()
    foreach ($s in @($reg.skippedLogs)) { if ($existing.ContainsKey($s)) { $cleanSkipped += $s } }
    $reg.skippedLogs = $cleanSkipped
    $cleanProcessed = [ordered]@{}
    foreach ($k in @($reg.processedLogs.Keys)) { if ($existing.ContainsKey($k)) { $cleanProcessed[$k] = $reg.processedLogs[$k] } }
    $reg.processedLogs = $cleanProcessed

    # Collect candidate files
    $files = @()
    if (Test-Path -LiteralPath $logsFolder) {
        $files = Get-ChildItem -LiteralPath $logsFolder -Filter "*.log" -File -ErrorAction SilentlyContinue
    }
    $total = $files.Count
    $newFiles = @()
    $skippedPso = @()
    $rxFilter = if ($Filter) { [regex]::new($Filter, 'IgnoreCase') } else { $null }
    foreach ($f in $files) {
        if ($f.Name -match '^PSOCacheGen\s') { $skippedPso += $f.Name; continue }
        if ($rxFilter -and -not $rxFilter.IsMatch($f.Name)) { continue }
        if (-not $Force) {
            if ($reg.processedLogs.Contains($f.Name)) { continue }
            if ($reg.skippedLogs -contains $f.Name) { continue }
        }
        $newFiles += $f
    }

    Write-Info "Found logs: $total"
    if ($skippedPso.Count -gt 0) {
        Write-Info ("Skipped (PSOCacheGen): {0}  [{1}]" -f $skippedPso.Count, ($skippedPso -join ", "))
    }
    Write-Info "New logs: $($newFiles.Count)"

    $hits = 0
    $idx = 0
    $skippedOther = @()
    foreach ($f in $newFiles) {
        $idx++
        $check = Test-StarCitizenLog -FilePath $f.FullName
        if (-not $check.valid) {
            $skippedOther += $f.Name
            if (-not ($reg.skippedLogs -contains $f.Name)) { $reg.skippedLogs += $f.Name }
            continue
        }
        if ($reg.skippedLogs -contains $f.Name) {
            $reg.skippedLogs = @($reg.skippedLogs | Where-Object { $_ -ne $f.Name })
        }
        Write-Info ("[{0}/{1}] {2}" -f $idx, $newFiles.Count, $f.Name)
        $names = Get-BlueprintNames -FilePath $f.FullName
        $accId = $check.accountId
        if ($accId) {
            if ($check.accountName) {
                if (-not $reg.accounts.Contains($accId)) {
                    $reg.accounts[$accId] = [ordered]@{ name = $check.accountName; items = @() }
                } else {
                    $reg.accounts[$accId].name = $check.accountName
                }
            }
            foreach ($nm in $names) {
                if (Add-AccountItem -Registry $reg -AccountId $accId -Name $nm) {
                    $hits++
                    Write-Info ("  + {0}" -f $nm)
                }
            }
            $unique = [ordered]@{}
            foreach ($nm in $names) {
                $k = (Normalize-Name $nm).ToLowerInvariant()
                if (-not $unique.Contains($k)) { $unique[$k] = $nm }
            }
            $reg.processedLogs[$f.Name] = [ordered]@{
                accountId = $accId
                name      = $check.accountName
                items     = @($unique.Values)
            }
        }
    }

    if ($skippedOther.Count -gt 0) {
        Write-Info ("Skipped (no account data): {0}  [{1}]" -f $skippedOther.Count, ($skippedOther -join ", "))
    }

    # Game.log
    if (Test-Path -LiteralPath $gameLog) {
        $check = Test-StarCitizenLog -FilePath $gameLog
        if ($check.valid -and $check.accountId) {
            $names = Get-BlueprintNames -FilePath $gameLog
            if ($names.Count -gt 0) {
                Write-Info ("Game.log: {0}" -f $gameLog)
                foreach ($nm in $names) {
                    if (Add-AccountItem -Registry $reg -AccountId $check.accountId -Name $nm) {
                        $hits++
                        Write-Info ("  + {0}" -f $nm)
                    }
                }
            }
        } else {
            Write-Warn2 "Game.log is not valid or has no account"
        }
    } else {
        Write-Info "Game.log not found: $gameLog"
    }

    # Sort and save accounts
    $totalItems = 0
    foreach ($accId in @($reg.accounts.Keys)) {
        $acc = $reg.accounts[$accId]
        $acc.items = @($acc.items | Sort-Object)
        $totalItems += $acc.items.Count
        $outFile = Join-Path $SCRIPT_DIR ("scler_receipts-items-{0}.txt" -f $accId)
        $header = if ($acc.name) { "# Account {0} ({1})" -f $accId, $acc.name } else { "# Account {0}" -f $accId }
        $note = "# Note: blueprint items from event missions or incomplete logs may be missing."
        $content = @($header) + $acc.items
        $content | Set-Content -LiteralPath $outFile -Encoding UTF8
    }

    $reg.lastRunUtc = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
    $reg.livePath = $livePath
    $reg.logsFolder = $logsFolder
    Save-Registry -Registry $reg
    # ---------- Write RECEIPTS_ACCOUNT_ID to SCLER.cfg if empty ----------
    $cfgFile = Join-Path $SCRIPT_DIR 'SCLER.cfg'
    if (Test-Path -LiteralPath $cfgFile) {
        $cfgLines = @()
        try {
            $cfgLines = [System.IO.File]::ReadAllLines($cfgFile, [System.Text.Encoding]::UTF8)
        } catch {
            Write-Warn2 "Warning: Cannot read SCLER.cfg: $_"
        }
        $currentId = ''
        $foundKey = $false
        foreach ($cl in $cfgLines) {
            $t = $cl.Trim()
            if ($t -eq '' -or $t.StartsWith('#') -or $t.StartsWith(';')) { continue }
            $idx = $t.IndexOf('=')
            if ($idx -lt 0) { continue }
            if ($t.Substring(0, $idx).Trim() -ieq 'RECEIPTS_ACCOUNT_ID') {
                $foundKey = $true
                $currentId = $t.Substring($idx + 1).Trim()
                break
            }
        }
        if (-not $foundKey -or $currentId -eq '') {
            # Pick primary account
            $primaryId = $null
            $accIds = @($reg.accounts.Keys)
            if ($accIds.Count -eq 1) {
                $primaryId = $accIds[0]
            } elseif ($accIds.Count -gt 1) {
                $latestTime = [datetime]::MinValue
                $latestId = $null
                if (Test-Path -LiteralPath $logsFolder) {
                    foreach ($lf in (Get-ChildItem -LiteralPath $logsFolder -Filter '*.log' -File -ErrorAction SilentlyContinue)) {
                        if ($lf.LastWriteTime -le $latestTime) { continue }
                        if ($reg.processedLogs.Contains($lf.Name)) {
                            $logAccId = $reg.processedLogs[$lf.Name].accountId
                            if ($logAccId -and ($lf.LastWriteTime -gt $latestTime)) {
                                $latestTime = $lf.LastWriteTime
                                $latestId = $logAccId
                            }
                        }
                    }
                }
                if ($latestId) { $primaryId = $latestId }
                else { $primaryId = $accIds[0] }
            }
            if ($primaryId) {
                $written = $false
                for ($attempt = 1; $attempt -le 3; $attempt++) {
                    try {
                        $cfg = [System.IO.File]::ReadAllText($cfgFile, [System.Text.Encoding]::UTF8)
                        if ($cfg -match '(?m)^RECEIPTS_ACCOUNT_ID=.*$') {
                            $cfg = $cfg -replace '(?m)^RECEIPTS_ACCOUNT_ID=.*$', ('RECEIPTS_ACCOUNT_ID=' + $primaryId)
                        } else {
                            $cfg = $cfg.TrimEnd() + "`r`nRECEIPTS_ACCOUNT_ID=" + $primaryId + "`r`n"
                        }
                        $enc = New-Object System.Text.UTF8Encoding($false)
                        [System.IO.File]::WriteAllText($cfgFile, $cfg, $enc)
                        $written = $true
                        break
                    } catch {
                        Start-Sleep -Seconds 1
                    }
                }
                if ($written) {
                    $pName = $reg.accounts[$primaryId].name
                    if ($pName) {
                        Write-Info "Аccount set: $primaryId ($pName)"
                    } else {
                        Write-Info "Аccount set: $primaryId"
                    }
                } else {
                    Write-Warn2 "Failed to write account ID to SCLER.cfg"
                }
            }
        } else {
            $curName = $null
            if ($reg.accounts.Contains($currentId)) { $curName = $reg.accounts[$currentId].name }
            if ($curName) {
                Write-Info "Active account: $currentId ($curName). Already set, not overwritten."
            } else {
                Write-Warn2 "Active account: $currentId. Already set, not overwritten. Account not found in registry."
            }
        }
    }

    Write-Info "------------------------------------------------------------"
    Write-Info "Done."
    Write-Info "Processed new logs: $($newFiles.Count)"
    Write-Info "Total hits:         $hits"
    Write-Info "Accounts:           $($reg.accounts.Count)"
    Write-Info "Unique items:       $totalItems"
    Write-RunLog "Done. logs=$($newFiles.Count) hits=$hits accounts=$($reg.accounts.Count) items=$totalItems"
    Save-RunLog
}

Main