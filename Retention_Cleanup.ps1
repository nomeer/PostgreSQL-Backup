<#
.SYNOPSIS
    Tiered retention (Hot -> warm -> cold -> delete) for PostgreSQL backups on the NAS.

.DESCRIPTION
    Daily  : Hot 0-14d | cold 15-29d | delete 30d+
    Weekly : Live 0-30d | warm 31-70d | cold 71-89d | delete 90d+
    (Day limits come from the 'Retention' section of config.psd1.)

    Compression (7-Zip) is off by default: set Retention.Compress = $true to enable it.

    WAL: files older than the start of the oldest RETAINED weekly base backup are deleted
    (located via the base backup's .backup history file; skipped if it cannot be found).

    Safety: the newest MinKeep backups of each type are never deleted, and if anything
    about the WAL cutoff cannot be determined, no WAL is deleted.

.PARAMETER DryRun
    Log what WOULD happen; change nothing.

.PARAMETER BackupRoot
    Parent of <InstanceName>\daily, \base, \wal. Defaults to config BackupRoot.

.PARAMETER WarmDir
    Warm tier root. Default: <BackupRoot>\<InstanceName>\warm

.PARAMETER ColdDir
    Cold tier root. Default: <BackupRoot>\<InstanceName>\cold

.PARAMETER WalDir
    WAL archive folder. Default: <BackupRoot>\<InstanceName>\wal

.PARAMETER LogRoot
    Log folder. Defaults to config LogDir.

.PARAMETER ConfigPath
    Path to config.psd1. Defaults to $env:PG_TOOLS_CONFIG, then ..\config\config.psd1.

.EXAMPLE
    .\Retention_Cleanup.ps1 -DryRun

.EXAMPLE
    .\Retention_Cleanup.ps1

.EXAMPLE
    .\Retention_Cleanup.ps1 -DryRun -BackupRoot "\\nas01\pg_backups\RetentionTest" -LogRoot "\\nas01\pg_backups\RetentionTest\Logs"
#>
[CmdletBinding()]
param(
    [switch]$DryRun,
    [string]$BackupRoot,
    [string]$WarmDir,
    [string]$ColdDir,
    [string]$WalDir,
    [string]$LogRoot,
    [string]$ConfigPath
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\Common.ps1')

$cfg = Get-PgConfig -ConfigPath $ConfigPath
$ret = $cfg.Retention

$date    = Get-Date -Format 'yyyyMMdd'
$logDir  = if ($LogRoot) { $LogRoot } else { $cfg.LogDir }
$logFile = Join-Path $logDir "Retention_Cleanup_$date.log"

# --------------------------------------------------------------------
# Paths
# --------------------------------------------------------------------
$nasRoot      = if ($BackupRoot) { $BackupRoot } else { $cfg.BackupRoot }   # HOT (daily) / LIVE (weekly base)
$instanceRoot = Join-Path $nasRoot $cfg.InstanceName
$warmRoot     = if ($WarmDir) { $WarmDir } else { Join-Path $instanceRoot 'warm' }
$coldRoot     = if ($ColdDir) { $ColdDir } else { Join-Path $instanceRoot 'cold' }
$walPath      = if ($WalDir)  { $WalDir }  else { Join-Path $instanceRoot 'wal' }
$sevenZip     = $cfg.SevenZipPath    # only used if Retention.Compress is $true

# A backup lives in the first tier whose UntilDays is greater than its age.
# Age >= last tier's UntilDays means DELETE.
# MinKeep = newest N backups are never deleted (protects you if backups silently stop).
$policies = @(
    @{
        Name    = 'Daily'
        Pattern = '^(\d{8})$'
        MinKeep = $ret.DailyMinKeep
        Tiers   = @(
            @{ Name = 'Hot';  Path = (Join-Path $instanceRoot 'daily'); UntilDays = $ret.DailyHotDays;    Compress = $ret.Compress },
            @{ Name = 'cold'; Path = (Join-Path $coldRoot 'daily');     UntilDays = $ret.DailyDeleteDays; Compress = $ret.Compress }
        )
    },
    @{
        Name    = 'Weekly base'
        Pattern = '^base_(\d{8})$'
        MinKeep = $ret.WeeklyMinKeep
        Tiers   = @(
            @{ Name = 'Live'; Path = (Join-Path $instanceRoot 'base'); UntilDays = $ret.WeeklyLiveDays;   Compress = $ret.Compress },
            @{ Name = 'warm'; Path = (Join-Path $warmRoot 'base');     UntilDays = $ret.WeeklyWarmDays;   Compress = $ret.Compress },
            @{ Name = 'cold'; Path = (Join-Path $coldRoot 'base');     UntilDays = $ret.WeeklyDeleteDays; Compress = $ret.Compress }
        )
    }
)

# --------------------------------------------------------------------
# Helpers
# --------------------------------------------------------------------
function Move-ToTier {
    param($Item, $Tier)

    if ($DryRun) {
        Write-Host "[DRYRUN] Would move $($Item.FullName) -> $($Tier.Name) ($($Tier.Path))$(if($Tier.Compress){' [compressed]'})" -ForegroundColor Cyan
        return
    }

    # Creates the destination tier folder if missing
    if (!(Test-Path $Tier.Path)) { New-Item -ItemType Directory -Path $Tier.Path -Force | Out-Null }

    if (-not $Item.PSIsContainer) {
        # Already-compressed archive (e.g. warm -> cold): copy the single file, verify, then remove source
        $destFile = Join-Path $Tier.Path $Item.Name
        Write-Host "Copying archive $($Item.FullName) -> $destFile" -ForegroundColor Yellow

        Copy-Item -Path $Item.FullName -Destination $destFile -Force
        if ((Get-Item $destFile).Length -ne $Item.Length) {
            throw "Size mismatch copying $($Item.Name). Source kept."
        }
        if (Test-Path $sevenZip) {
            & $sevenZip t $destFile | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "7-Zip integrity test failed (exit $LASTEXITCODE) for $destFile. Source kept." }
        }
    }
    elseif ($Tier.Compress -and (Test-Path $sevenZip)) {
        $archive = Join-Path $Tier.Path ($Item.Name + '.7z')
        $partial = "$archive.partial"

        if (Test-Path $partial) { Remove-Item -Path $partial -Force }

        Write-Host "Compressing $($Item.FullName) -> $archive" -ForegroundColor Yellow
        & $sevenZip a -t7z -mx=5 $partial "$($Item.FullName)\*" | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "7-Zip compression failed (exit $LASTEXITCODE) for $($Item.FullName)" }

        & $sevenZip t $partial | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "7-Zip integrity test failed (exit $LASTEXITCODE) for $partial" }

        if (Test-Path $archive) { Remove-Item -Path $archive -Force }
        Rename-Item -Path $partial -NewName (Split-Path $archive -Leaf)
    }
    else {
        if ($Tier.Compress) {
            Write-Host "Warning: 7-Zip not found at '$sevenZip'. Moving to $($Tier.Name) UNCOMPRESSED." -ForegroundColor Yellow
        }
        $dest = Join-Path $Tier.Path $Item.Name
        if (Test-Path $dest) { throw "Destination already exists: $dest. Source kept." }
        Write-Host "Moving $($Item.FullName) -> $dest" -ForegroundColor Yellow

        Move-Item -Path $Item.FullName -Destination $dest -ErrorAction Stop
        Write-Host "Moved to $($Tier.Name): $($Item.Name)" -ForegroundColor Green
        return
    }

    # Delete source copy after destination is verified
    Remove-Item -Path $Item.FullName -Recurse -Force
    Write-Host "Moved to $($Tier.Name): $($Item.Name)" -ForegroundColor Green
}

# --------------------------------------------------------------------
# Main
# --------------------------------------------------------------------
Initialize-Directory $logDir
Start-Transcript -Path $logFile -Append

$failures     = 0
$baseRetained = @()   # dates of weekly base backups that survive this run (drives WAL cleanup)

try {
    Write-Host "=== PostgreSQL Tiered Retention Started: $(Get-Date) $(if($DryRun){'[DRY RUN]'}) ==="

    foreach ($root in @($nasRoot, $warmRoot, $coldRoot)) { Connect-Share $root }
    Write-Host "[NAS Connection] COMPLETED." -ForegroundColor Green

    # Ensure tier directories exist so policy matching works as expected
    foreach ($policy in $policies) {
        foreach ($tier in $policy.Tiers) {
            if (!(Test-Path $tier.Path)) {
                if ($DryRun) {
                    Write-Host "[DRYRUN] Would create missing tier directory: $($tier.Path)" -ForegroundColor Cyan
                } else {
                    Write-Host "Creating missing tier directory: $($tier.Path)" -ForegroundColor Yellow
                    New-Item -ItemType Directory -Path $tier.Path -Force | Out-Null
                }
            }
        }
    }

    foreach ($policy in $policies) {
        Write-Host ""
        Write-Host "--- Policy: $($policy.Name) ---"

        # Build inventory across all tiers
        $inventory = @()
        for ($i = 0; $i -lt $policy.Tiers.Count; $i++) {
            $tier = $policy.Tiers[$i]
            if (!(Test-Path $tier.Path)) {
                Write-Host "Tier '$($tier.Name)' path not found, skipping: $($tier.Path)" -ForegroundColor Yellow
                continue
            }
            foreach ($item in Get-ChildItem -Path $tier.Path -Force) {
                $key = $item.Name -replace '\.7z$', ''
                $m = [regex]::Match($key, $policy.Pattern)
                if (-not $m.Success) { continue }   # ignore manual/test folders
                try {
                    $d = [datetime]::ParseExact($m.Groups[1].Value, 'yyyyMMdd', [cultureinfo]::InvariantCulture)
                }
                catch {
                    Write-Host "Warning: '$($item.Name)' is not a valid calendar date. Skipping." -ForegroundColor Yellow
                    continue
                }
                $inventory += [pscustomobject]@{ Item = $item; TierIndex = $i; Date = $d }
            }
        }

        # Protect the newest MinKeep backups from deletion
        $protected = @($inventory | Sort-Object Date -Descending | Select-Object -First $policy.MinKeep |
                       ForEach-Object { $_.Item.FullName })

        foreach ($entry in ($inventory | Sort-Object Date)) {
            $deleted = $false
            try {
                $age = ((Get-Date).Date - $entry.Date.Date).Days

                $target = -1   # -1 = delete
                for ($j = 0; $j -lt $policy.Tiers.Count; $j++) {
                    if ($age -lt $policy.Tiers[$j].UntilDays) { $target = $j; break }
                }

                if ($target -eq -1) {
                    if ($protected -contains $entry.Item.FullName) {
                        Write-Host "KEEP (MinKeep protection): $($entry.Item.FullName) (age $age d)" -ForegroundColor Cyan
                    }
                    elseif ($DryRun) {
                        Write-Host "[DRYRUN] Would DELETE expired: $($entry.Item.FullName) (age $age d)" -ForegroundColor Cyan
                        $deleted = $true
                    }
                    else {
                        Write-Host "Deleting expired backup: $($entry.Item.FullName) (age $age d)" -ForegroundColor Yellow
                        Remove-Item -Path $entry.Item.FullName -Recurse -Force
                        $deleted = $true
                    }
                }
                elseif ($target -gt $entry.TierIndex) {
                    Move-ToTier -Item $entry.Item -Tier $policy.Tiers[$target]
                }
                # target <= current tier: already in the right place (or colder than needed), leave as is
            }
            catch {
                $failures++
                Write-Host "FAILED on '$($entry.Item.FullName)': $($_.Exception.Message)" -ForegroundColor Red
            }

            # Any weekly base backup not deleted (kept, moved, protected, or failed to delete) still needs its WAL
            if (-not $deleted -and $policy.Name -eq 'Weekly base') { $baseRetained += $entry.Date }
        }
    }

    # -----------------------------------------------------------------
    # WAL archive cleanup: keep WAL back to the oldest RETAINED base backup
    # Safe by design: if anything can't be determined, NOTHING is deleted.
    # -----------------------------------------------------------------
    Write-Host ""
    Write-Host "--- WAL archive cleanup ($walPath) ---"
    try {
        if (!(Test-Path $walPath)) {
            Write-Host "WAL path not found, skipping." -ForegroundColor Yellow
        }
        elseif ($baseRetained.Count -eq 0) {
            Write-Host "No retained base backups found. Skipping WAL cleanup (nothing deleted)." -ForegroundColor Yellow
        }
        else {
            $oldestBase = ($baseRetained | Sort-Object | Select-Object -First 1).Date

            # Read every .backup history file: START TIME (date) and the first WAL segment the base backup needs
            $candidates = @()
            foreach ($f in Get-ChildItem -Path $walPath -File -Filter '*.backup') {
                $text = Get-Content -Path $f.FullName -Raw
                $mt = [regex]::Match($text, 'START TIME:\s+(\d{4}-\d{2}-\d{2})')
                $mf = [regex]::Match($text, 'START WAL LOCATION:[^\r\n]*\(file ([0-9A-F]{24})\)')
                if ($mt.Success -and $mf.Success) {
                    $candidates += [pscustomobject]@{
                        Name      = $f.Name
                        StartDate = [datetime]::ParseExact($mt.Groups[1].Value, 'yyyy-MM-dd', [cultureinfo]::InvariantCulture)
                        StartFile = $mf.Groups[1].Value
                    }
                }
            }

            # Must match the oldest retained base backup's date exactly; earliest start that day = most conservative
            $match = $candidates | Where-Object { $_.StartDate.Date -eq $oldestBase.Date } |
                     Sort-Object { $_.StartFile.Substring(8, 16) } | Select-Object -First 1

            if (-not $match) {
                Write-Host "No .backup history file found for oldest retained base ($($oldestBase.ToString('yyyy-MM-dd'))). Skipping WAL cleanup (nothing deleted)." -ForegroundColor Yellow
            }
            else {
                # Compare like pg_archivecleanup does: ignore the 8-char timeline prefix, compare the rest
                $cutoffKey = $match.StartFile.Substring(8, 16)
                Write-Host "Oldest retained base: $($oldestBase.ToString('yyyy-MM-dd')) -> keeping WAL from $($match.StartFile) (history file: $($match.Name))"

                $allFiles = @(Get-ChildItem -Path $walPath -File)
                $walFiles = @($allFiles | Where-Object { $_.Name -match '^[0-9A-F]{24}(\.[0-9A-F]{8}\.backup)?$' })
                $expired  = @($walFiles | Where-Object { [string]::CompareOrdinal($_.Name.Substring(8, 16), $cutoffKey) -lt 0 })
                Write-Host "WAL folder files: $($allFiles.Count) | recognised WAL/history: $($walFiles.Count) | older than cutoff: $($expired.Count)"

                if ($expired.Count -gt 0) {
                    $mb = [math]::Round((($expired | Measure-Object -Property Length -Sum).Sum / 1MB), 1)
                    if ($DryRun) {
                        Write-Host "[DRYRUN] Would DELETE $($expired.Count) WAL file(s), about $mb MB" -ForegroundColor Cyan
                    }
                    else {
                        Write-Host "Deleting $($expired.Count) WAL file(s), about $mb MB..." -ForegroundColor Yellow
                        $walErrors = 0
                        foreach ($wal in $expired) {
                            try {
                                # Strip ReadOnly flag if set by CIFS/SMB
                                if ($wal.Attributes -band [System.IO.FileAttributes]::ReadOnly) {
                                    $wal.Attributes = $wal.Attributes -bxor [System.IO.FileAttributes]::ReadOnly
                                }
                                Remove-Item -Path $wal.FullName -Force -ErrorAction Stop
                            }
                            catch {
                                $walErrors++
                                Write-Host "Failed to delete $($wal.Name): $($_.Exception.Message)" -ForegroundColor Red
                            }
                        }

                        if ($walErrors -gt 0) {
                            throw "$walErrors WAL file(s) failed deletion due to access or lock restrictions."
                        }
                        else {
                            Write-Host "WAL cleanup done." -ForegroundColor Green
                        }
                    }
                }
            }
        }
    }
    catch {
        $failures++
        Write-Host "WAL cleanup FAILED: $($_.Exception.Message)" -ForegroundColor Red
    }

    if ($failures -gt 0) { throw "$failures item(s) failed. Review the log: $logFile" }
    Write-Host "SUCCESS: Tiered retention completed." -ForegroundColor Green
}
catch {
    Write-FailureBanner -Title 'RETENTION FAILURE' -ErrorRecord $_
    exit 1
}
finally {
    Stop-Transcript
}
