<#
.SYNOPSIS
    One-time setup: turns on WAL archiving to the NAS (<BackupRoot>\<InstanceName>\wal).

.DESCRIPTION
    1. Connects to the share, creates the wal folder, and proves this account can write to it
    2. Reads the current archive_mode / archive_command / wal_level
    3. Applies the settings with ALTER SYSTEM (written to postgresql.auto.conf)
    4. archive_mode (and wal_level, if it was 'minimal') need a server RESTART. With -Restart the
       script restarts the service for you; otherwise it stops and tells you to restart.
    5. Verifies: forces a WAL switch and waits for the segment to appear in the wal folder

    The archive_command is:   copy "%p" "<wal folder>\%f"
    It runs as the PostgreSQL SERVICE account, which must be able to write to the share.
    (This script can only test write access for the account running it.)

    Needs a superuser (config AdminUser) with a pgpass.conf entry. Run elevated if you use -Restart.

.PARAMETER DryRun
    Show the SQL that would be applied; change nothing.

.PARAMETER Restart
    Restart the PostgreSQL service when a restart is required, then verify.

.PARAMETER Force
    Overwrite an existing, different archive_command.

.PARAMETER ConfigPath
    Path to config.psd1. Defaults to $env:PG_TOOLS_CONFIG, then ..\config\config.psd1.

.EXAMPLE
    .\Enable_WAL_Archiving.ps1 -DryRun

.EXAMPLE
    .\Enable_WAL_Archiving.ps1 -Restart
#>
[CmdletBinding()]
param(
    [switch]$DryRun,
    [switch]$Restart,
    [switch]$Force,
    [string]$ConfigPath
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\Common.ps1')

$cfg     = Get-PgConfig -ConfigPath $ConfigPath
$date    = Get-Date -Format 'yyyyMMdd'
$logFile = Join-Path $cfg.LogDir "Enable_WAL_Archiving_$date.log"
$psql    = Join-Path $cfg.PgBin 'psql.exe'
$walDir  = Join-Path $cfg.InstanceRoot 'wal'

$desiredCommand = 'copy "%p" "' + $walDir + '\%f"'

function Invoke-Psql {
    param([string[]]$PsqlArgs)
    $base = @('-h', $cfg.PgHost, '-p', "$($cfg.PgPort)", '-U', $cfg.AdminUser, '-w',
              '-d', 'postgres', '-v', 'ON_ERROR_STOP=1')
    Invoke-Native $psql ($base + $PsqlArgs)
}

function Get-ArchiveSettings {
    $r = Invoke-Psql @('-t', '-A', '-c',
        "SELECT name || '=' || setting FROM pg_settings WHERE name IN ('archive_mode','archive_command','wal_level');")
    if ($r.ExitCode -ne 0) { throw "Could not read settings. Output:`n$($r.Output | Out-String)" }
    $h = @{}
    foreach ($line in $r.Output) {
        if ("$line" -match '^(\w+)=(.*)$') { $h[$Matches[1]] = $Matches[2] }
    }
    return $h
}

Initialize-Directory $cfg.LogDir
Start-Transcript -Path $logFile -Append
$tmpSql = $null

try {
    Write-Host "=== Enable WAL Archiving Started: $(Get-Date) $(if($DryRun){'[DRY RUN]'}) ==="

    # 1. Share + folder + write test
    Connect-Share $cfg.BackupRoot
    if ($DryRun) {
        Write-Host "[DRYRUN] Would ensure folder exists and is writable: $walDir" -ForegroundColor Cyan
    }
    else {
        Initialize-Directory $walDir
        $probe = Join-Path $walDir ".write_test_$([guid]::NewGuid().ToString('N'))"
        Set-Content -Path $probe -Value 'ok'
        Remove-Item -Path $probe -Force
        Write-Host "[WAL folder] exists and is writable by this account: $walDir" -ForegroundColor Green
    }

    # 2. Current state
    $cur = Get-ArchiveSettings
    Write-Host "Current: archive_mode='$($cur.archive_mode)' wal_level='$($cur.wal_level)' archive_command='$($cur.archive_command)'"

    $needMode  = $cur.archive_mode -notin @('on', 'always')
    $needLevel = $cur.wal_level -eq 'minimal'
    $needCmd   = $cur.archive_command -ne $desiredCommand

    if ($cur.archive_command -and $cur.archive_command -ne '(disabled)' -and $needCmd -and -not $Force) {
        throw "A different archive_command is already set: $($cur.archive_command)`nRe-run with -Force to replace it."
    }

    if (-not ($needMode -or $needLevel -or $needCmd)) {
        Write-Host "WAL archiving is already configured as desired. Skipping to verification." -ForegroundColor Green
    }
    else {
        # 3. Build SQL (standard_conforming_strings: backslashes are literal; only ' needs doubling)
        $sql = @()
        if ($needLevel) { $sql += "ALTER SYSTEM SET wal_level = 'replica';" }
        if ($needMode)  { $sql += "ALTER SYSTEM SET archive_mode = 'on';" }
        if ($needCmd)   { $sql += "ALTER SYSTEM SET archive_command = '" + ($desiredCommand -replace "'", "''") + "';" }
        $sql += 'SELECT pg_reload_conf();'

        Write-Host "SQL to apply:`n$($sql -join "`n")"

        if ($DryRun) {
            if ($needMode -or $needLevel) { Write-Host "[DRYRUN] A server restart would be required." -ForegroundColor Cyan }
            Write-Host "[DRYRUN] Nothing changed." -ForegroundColor Cyan
            return
        }

        # Run from a file so the embedded double quotes survive native argument passing
        $tmpSql = Join-Path ([System.IO.Path]::GetTempPath()) "enable_wal_$([guid]::NewGuid().ToString('N')).sql"
        Set-Content -Path $tmpSql -Value $sql -Encoding Ascii
        $r = Invoke-Psql @('-f', $tmpSql)
        if ($r.ExitCode -ne 0) { throw "Applying settings failed. Output:`n$($r.Output | Out-String)" }
        Write-Host "[ALTER SYSTEM] COMPLETED successfully." -ForegroundColor Green

        # 4. Restart if needed
        if ($needMode -or $needLevel) {
            if (-not $Restart) {
                Write-Host "RESTART REQUIRED: archive_mode/wal_level only take effect after the service restarts." -ForegroundColor Yellow
                Write-Host "Restart '$($cfg.PgServiceName)' in a quiet window, then re-run this script (no switches) to verify." -ForegroundColor Yellow
                return
            }
            Write-Host "Restarting service $($cfg.PgServiceName)..." -ForegroundColor Yellow
            Restart-Service -Name $cfg.PgServiceName -Force

            $ready = $false
            for ($i = 0; $i -lt 30 -and -not $ready; $i++) {
                Start-Sleep -Seconds 2
                $ready = (Invoke-Psql @('-t', '-A', '-c', 'SELECT 1;')).ExitCode -eq 0
            }
            if (-not $ready) { throw "PostgreSQL did not accept connections within 60 seconds after restart." }
            Write-Host "[Restart] COMPLETED; server is accepting connections." -ForegroundColor Green
        }
    }

    # 5. Verify end to end
    $now = Get-ArchiveSettings
    if ($now.archive_mode -notin @('on', 'always')) {
        throw "archive_mode is still '$($now.archive_mode)'. A restart is required."
    }
    Write-Host "Forcing a WAL switch and waiting for the segment to reach $walDir ..."
    $r = Invoke-Psql @('-t', '-A', '-c', 'SELECT pg_walfile_name(pg_switch_wal());')
    if ($r.ExitCode -ne 0) { throw "pg_switch_wal failed. Output:`n$($r.Output | Out-String)" }
    $switched = ($r.Output | Where-Object { "$_".Trim() -match '^[0-9A-F]{24}$' } | Select-Object -First 1)

    $ok = $false
    for ($i = 0; $i -lt 30 -and -not $ok; $i++) {
        Start-Sleep -Seconds 2
        if ($switched -and (Test-Path (Join-Path $walDir "$switched".Trim()))) { $ok = $true }
    }

    if (-not $ok) {
        $st = Invoke-Psql @('-x', '-c', 'SELECT last_archived_wal, last_failed_wal, failed_count FROM pg_stat_archiver;')
        throw "Segment $switched did not appear in $walDir within 60 seconds. Check that the PostgreSQL service account can write to the share.`npg_stat_archiver:`n$($st.Output | Out-String)"
    }
    Write-Host "SUCCESS: WAL archiving works; $switched archived to $walDir" -ForegroundColor Green
}
catch {
    Write-FailureBanner -Title 'ENABLE WAL ARCHIVING FAILURE' -ErrorRecord $_
    exit 1
}
finally {
    if ($tmpSql -and (Test-Path $tmpSql)) { Remove-Item $tmpSql -Force }
    Stop-Transcript
}
