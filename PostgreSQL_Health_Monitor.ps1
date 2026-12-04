<#
.SYNOPSIS
    Verifies today's backup files exist on the NAS, checks WAL archiver health and disk space,
    and sends email alerts with a per-alert cooldown.

.DESCRIPTION
    Checks:
      1. NAS share reachable
      2. Today's daily backup files exist and are non-empty (globals + one dump per database)
      3. pg_stat_archiver.failed_count = 0
      4. Free space on the data drive (warn / critical thresholds from config)

    Failures are emailed (subject to cooldown), written to the Windows Application event log,
    and the script exits with code 1.

    Run it AFTER the daily backup window has finished, otherwise today's files will be
    reported as missing.

.PARAMETER ConfigPath
    Path to config.psd1. Defaults to $env:PG_TOOLS_CONFIG, then ..\config\config.psd1.
#>
[CmdletBinding()]
param(
    [string]$ConfigPath
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\Common.ps1')

$cfg = Get-PgConfig -ConfigPath $ConfigPath

$date        = Get-Date -Format 'yyyyMMdd'
$logFile     = Join-Path $cfg.LogDir "Health_Monitor_$date.log"
$dailyTarget = Join-Path $cfg.InstanceRoot "daily\$date"
$pgBin       = $cfg.PgBin
$dataDrive   = $cfg.DataDrive
$th          = $cfg.Thresholds
$computer    = $env:COMPUTERNAME

Initialize-Directory $cfg.LogDir
Initialize-Directory $cfg.StateDir

$alert = New-AlertContext -Config $cfg `
    -CooldownFile (Join-Path $cfg.StateDir 'health_monitor_cooldown.txt') `
    -ErrorLogPath (Join-Path $cfg.StateDir 'pg_monitor_errors.log')

Start-Transcript -Path $logFile -Append

try {
    Write-Host "=== PostgreSQL Health & Backup Monitor Started: $(Get-Date) ==="
    $errorsFound = @()

    # 1. Establish SMB session to the NAS
    Write-Host "Connecting to NAS root ($($cfg.BackupRoot))..."
    try {
        Connect-Share $cfg.BackupRoot
        Write-Host "[NAS Connection] COMPLETED successfully." -ForegroundColor Green
    }
    catch {
        $msg = "CRITICAL: NAS connection failed ($($cfg.BackupRoot)). $($_.Exception.Message)"
        $errorsFound += $msg
        Send-IfNotCooldown -Context $alert -Key 'nas_connect_fail' `
            -Subject "[CRITICAL] NAS Connection Failed on $computer" -Body $msg
    }

    # 2. Check that all daily logical backups exist and are non-empty on the NAS
    $expectedFiles = @(Join-Path $dailyTarget "globals_$date.sql")
    foreach ($db in $cfg.Databases) { $expectedFiles += Join-Path $dailyTarget "${db}_$date.dump" }

    foreach ($file in $expectedFiles) {
        if (!(Test-Path $file)) {
            $msg = "CRITICAL: Daily backup file missing from NAS ($file)."
            $errorsFound += $msg
            Send-IfNotCooldown -Context $alert -Key "backup_missing_$file" `
                -Subject "[CRITICAL] Missing Backup File on $computer" -Body "$msg`nChecked at: $(Get-Date)"
        }
        elseif ((Get-Item $file).Length -eq 0) {
            $msg = "CRITICAL: Daily backup file is 0 bytes ($file)."
            $errorsFound += $msg
            Send-IfNotCooldown -Context $alert -Key "backup_zerobyte_$file" `
                -Subject "[CRITICAL] Zero-Byte Backup File on $computer" -Body "$msg`nChecked at: $(Get-Date)"
        }
        else {
            Write-Host "Verified backup file exists: $file" -ForegroundColor Green
        }
    }

    # 3. Check WAL archiver health (failed_count must be 0)
    Write-Host "Checking pg_stat_archiver..."
    $r = Invoke-Native "$pgBin\psql.exe" @(
        '-h', $cfg.PgHost, '-p', "$($cfg.PgPort)", '-U', $cfg.MonitorUser, '-w',
        '-d', $cfg.MonitorDatabase, '-t', '-A',
        '-c', 'SELECT COALESCE(failed_count, 0) FROM pg_stat_archiver;'
    )
    $failedCount = $r.Output | Where-Object { "$_".Trim() -match '^\d+$' } | Select-Object -Last 1

    if ($r.ExitCode -ne 0 -or $null -eq $failedCount) {
        $msg = "CRITICAL: Unable to query pg_stat_archiver via psql. Output: $($r.Output | Out-String)"
        $errorsFound += $msg
        Send-IfNotCooldown -Context $alert -Key 'archiver_query_fail' `
            -Subject "[CRITICAL] Failed to query pg_stat_archiver on $computer" -Body $msg
    }
    elseif ([int]"$failedCount".Trim() -gt 0) {
        $count = "$failedCount".Trim()
        $msg = "CRITICAL: pg_stat_archiver shows $count failed archive writes. Check network access to $($cfg.BackupRoot)."
        $errorsFound += $msg
        Send-IfNotCooldown -Context $alert -Key 'archiver_failures' `
            -Subject "[ALERT] PostgreSQL WAL Archiver Failures ($count) on $computer" -Body "$msg`nChecked at: $(Get-Date)"
    }
    else {
        Write-Host "WAL Archiver is healthy (0 failed writes)." -ForegroundColor Green
    }

    # 4. Check disk space on the data drive
    $disk = Get-DiskInfo -Drive $dataDrive
    if ($disk) {
        Write-Host "Disk ${dataDrive} free: $($disk.FreeGB) GB ($($disk.FreePct)%)" -ForegroundColor Cyan

        if ($disk.FreePct -le $th.DiskFreePctCritical) {
            $msg = "CRITICAL: Disk space on $dataDrive is critically low at $($disk.FreePct)% free ($($disk.FreeGB) GB of $($disk.TotalGB) GB)."
            $errorsFound += $msg
            Send-IfNotCooldown -Context $alert -Key 'disk_critical' `
                -Subject "[CRITICAL] Low Disk Space on $dataDrive ($($disk.FreePct)% free) on $computer" -Body "$msg`nChecked at: $(Get-Date)"
        }
        elseif ($disk.FreePct -le $th.DiskFreePctWarn) {
            $msg = "WARNING: Disk space on $dataDrive is at $($disk.FreePct)% free ($($disk.FreeGB) GB of $($disk.TotalGB) GB)."
            Send-IfNotCooldown -Context $alert -Key 'disk_warn' `
                -Subject "[WARNING] Low Disk Space on $dataDrive ($($disk.FreePct)% free) on $computer" -Body "$msg`nChecked at: $(Get-Date)"
        }
    }

    # Final summary & event log fallback
    if ($errorsFound.Count -gt 0) {
        $errorMessage = $errorsFound -join "`n"
        $source = $cfg.EventLogSource
        if (![System.Diagnostics.EventLog]::SourceExists($source)) {
            New-EventLog -LogName Application -Source $source
        }
        Write-EventLog -LogName Application -Source $source -EntryType Error -EventId 1001 -Message $errorMessage
        Write-Host "Health Check Failed. Errors logged and alerted." -ForegroundColor Red
        exit 1
    }
    else {
        Write-Host "SUCCESS: Health Check Passed. Backups exist and WAL archiver is healthy." -ForegroundColor Green
    }
}
catch {
    $crashMessage = "Health Monitor script crashed at line $($_.InvocationInfo.ScriptLineNumber): $($_.Exception.Message)"
    Write-Host "==================== MONITOR FAILURE ====================" -ForegroundColor Red
    Write-Host $crashMessage -ForegroundColor Red
    Write-Host "=========================================================" -ForegroundColor Red
    Send-IfNotCooldown -Context $alert -Key 'monitor_crash' `
        -Subject "[CRITICAL] PostgreSQL Health Monitor Script Crashed on $computer" -Body $crashMessage
    exit 1
}
finally {
    Stop-Transcript
}
