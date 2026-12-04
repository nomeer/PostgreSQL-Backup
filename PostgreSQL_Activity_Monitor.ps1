<#
.SYNOPSIS
    Live PostgreSQL monitoring with email alerts: service status, connection count,
    blocking sessions, long-running queries, and data-drive disk space.

.DESCRIPTION
    Intended to run every few minutes from Task Scheduler. Each alert type has its own
    cooldown (config Smtp.CooldownMinutes) so the same problem is not re-sent every run.

    Authentication is non-interactive (-w): the account running this script needs a
    pgpass.conf entry for MonitorUser. See README.md.

.PARAMETER ConfigPath
    Path to config.psd1. Defaults to $env:PG_TOOLS_CONFIG, then ..\config\config.psd1.

.NOTES
    Original author: Nomeer Sheikh
#>
[CmdletBinding()]
param(
    [string]$ConfigPath
)

. (Join-Path $PSScriptRoot 'lib\Common.ps1')

$cfg      = Get-PgConfig -ConfigPath $ConfigPath
$psql     = Join-Path $cfg.PgBin 'psql.exe'
$th       = $cfg.Thresholds
$computer = $env:COMPUTERNAME
$connArgs = @('-h', $cfg.PgHost, '-p', "$($cfg.PgPort)", '-U', $cfg.MonitorUser, '-w', '-d', $cfg.MonitorDatabase)

Initialize-Directory $cfg.StateDir
$alert = New-AlertContext -Config $cfg `
    -CooldownFile (Join-Path $cfg.StateDir 'activity_monitor_cooldown.txt') `
    -ErrorLogPath (Join-Path $cfg.StateDir 'pg_monitor_errors.log')

# Databases whose queries count as "long-running" (SQL-quoted list)
$dbList = ($cfg.Databases | ForEach-Object { "'" + ($_ -replace "'", "''") + "'" }) -join ','
if (-not $dbList) { $dbList = "'" + ($cfg.MonitorDatabase -replace "'", "''") + "'" }

# ============================================================
# CHECK 0: Is the Postgres service actually running?
# ============================================================
$svc = Get-Service -Name $cfg.PgServiceName -ErrorAction SilentlyContinue
if (-not $svc -or $svc.Status -ne 'Running') {
    Send-IfNotCooldown -Context $alert -Key 'service_down' `
        -Subject "[CRITICAL] PostgreSQL service is NOT running on $computer" `
        -Body "Service '$($cfg.PgServiceName)' status: $(if ($svc) { $svc.Status } else { 'NOT FOUND' })`nChecked at: $(Get-Date)"
    Write-Host "Postgres service is down or missing - skipping remaining DB checks."
    exit 1
}
Write-Host "Postgres service is running."

# ============================================================
# CHECK 1: Connection count
# ============================================================
$env:PGOPTIONS = '-c statement_timeout=10s'
$r = Invoke-Native $psql ($connArgs + @('-t', '-A', '-c', 'SELECT count(*) FROM pg_stat_activity;'))

if ($r.ExitCode -eq 0) {
    # keep only the last non-blank numeric line
    $numericLine = $r.Output | Where-Object { "$_".Trim() -match '^\d+$' } | Select-Object -Last 1
    $connCount = [int]"$numericLine".Trim()
    Write-Host "Current connection count: $connCount"

    if ($connCount -ge $th.ConnectionsCritical) {
        Send-IfNotCooldown -Context $alert -Key 'conn_critical' `
            -Subject "[CRITICAL] Postgres connections at $connCount (threshold: $($th.ConnectionsCritical))" `
            -Body "Connection count on $($cfg.PgHost) ($computer) is $connCount, at/above critical threshold $($th.ConnectionsCritical).`nChecked at: $(Get-Date)`n`nSELECT usename, application_name, client_addr, count(*) FROM pg_stat_activity GROUP BY usename, application_name, client_addr;"
    }
    elseif ($connCount -ge $th.ConnectionsWarn) {
        Send-IfNotCooldown -Context $alert -Key 'conn_warn' `
            -Subject "[WARNING] Postgres connections at $connCount (threshold: $($th.ConnectionsWarn))" `
            -Body "Connection count on $($cfg.PgHost) ($computer) is $connCount, at/above warning threshold $($th.ConnectionsWarn).`nChecked at: $(Get-Date)"
    }
}
else {
    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $out = $r.Output | Out-String
    Add-Content $alert.ErrorLogPath "$ts - ERROR checking connection count - $out"
    Send-IfNotCooldown -Context $alert -Key 'conn_query_failed' `
        -Subject "[CRITICAL] Could not query Postgres on $computer" `
        -Body "The connection-count query failed (exit code $($r.ExitCode)). Postgres may be unreachable, or authentication is failing.`nChecked at: $(Get-Date)`nOutput: $out"
}

# ============================================================
# CHECK 2: Blocking sessions
# ============================================================
$blockingQuery = @"
SELECT blocked_activity.pid AS blocked_pid, blocked_activity.usename AS blocked_user,
       LEFT(blocked_activity.query,150) AS blocked_query, blocking_activity.pid AS blocking_pid,
       blocking_activity.usename AS blocking_user, LEFT(blocking_activity.query,150) AS blocking_query,
       EXTRACT(EPOCH FROM (NOW() - blocked_activity.query_start))::int AS blocked_seconds
FROM pg_locks blocked_locks
JOIN pg_stat_activity blocked_activity ON blocked_activity.pid = blocked_locks.pid
JOIN pg_locks blocking_locks ON blocking_locks.locktype = blocked_locks.locktype
    AND blocking_locks.pid != blocked_locks.pid AND blocking_locks.granted
JOIN pg_stat_activity blocking_activity ON blocking_activity.pid = blocking_locks.pid
WHERE NOT blocked_locks.granted;
"@

$r = Invoke-Native $psql ($connArgs + @('-x', '-c', $blockingQuery))
$blockingText = ($r.Output | Out-String).Trim()

if ($r.ExitCode -ne 0) {
    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    Add-Content $alert.ErrorLogPath "$ts - ERROR checking blocking sessions - $blockingText"
    Write-Host "Blocking-session query failed; see error log."
}
elseif ($blockingText -and $blockingText -notmatch '\(0 rows\)' -and $blockingText -notmatch 'No rows') {
    $count = ([regex]::Matches($blockingText, 'RECORD \d+')).Count
    Send-IfNotCooldown -Context $alert -Key 'blocking' `
        -Subject "[ALERT] Postgres blocking sessions detected ($count)" `
        -Body "Blocking sessions on $($cfg.PgHost) at $(Get-Date):`n`n$blockingText"
}
else {
    Write-Host "No blocking sessions."
}

# ============================================================
# CHECK 3: Long-running queries
# ============================================================
$longRunningSeconds = [int]$th.LongRunningSeconds
$longRunningQuery = @"
SELECT pid, usename, application_name, state,
       EXTRACT(EPOCH FROM (NOW() - query_start))::int AS running_seconds,
       LEFT(query,150) AS query
FROM pg_stat_activity
WHERE state = 'active' AND datname IN ($dbList) AND pid <> pg_backend_pid()
  AND EXTRACT(EPOCH FROM (NOW() - query_start)) > $longRunningSeconds;
"@

$r = Invoke-Native $psql ($connArgs + @('-x', '-c', $longRunningQuery))
$longRunningText = ($r.Output | Out-String).Trim()

if ($r.ExitCode -ne 0) {
    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    Add-Content $alert.ErrorLogPath "$ts - ERROR checking long-running queries - $longRunningText"
    Write-Host "Long-running-query check failed; see error log."
}
elseif ($longRunningText -and $longRunningText -notmatch '\(0 rows\)' -and $longRunningText -notmatch 'No rows') {
    $count = ([regex]::Matches($longRunningText, 'RECORD \d+')).Count
    Send-IfNotCooldown -Context $alert -Key 'long_running' `
        -Subject "[ALERT] Postgres long-running queries detected ($count)" `
        -Body "Long-running queries (>${longRunningSeconds}s) on $($cfg.PgHost) at $(Get-Date):`n`n$longRunningText"
}
else {
    Write-Host "No long-running queries."
}

# ============================================================
# CHECK 4: Disk space on the data drive
# ============================================================
$dataDrive = $cfg.DataDrive
$disk = Get-DiskInfo -Drive $dataDrive
if ($disk) {
    Write-Host "Disk ${dataDrive} free: $($disk.FreeGB) GB ($($disk.FreePct)%)"

    if ($disk.FreePct -le $th.DiskFreePctCritical) {
        Send-IfNotCooldown -Context $alert -Key 'disk_critical' `
            -Subject "[CRITICAL] Disk space on $dataDrive at $($disk.FreePct)% free ($($disk.FreeGB) GB of $($disk.TotalGB) GB)" `
            -Body "Free space on $dataDrive has dropped to $($disk.FreePct)% ($($disk.FreeGB) GB free of $($disk.TotalGB) GB total) on $computer.`nChecked at: $(Get-Date)"
    }
    elseif ($disk.FreePct -le $th.DiskFreePctWarn) {
        Send-IfNotCooldown -Context $alert -Key 'disk_warn' `
            -Subject "[WARNING] Disk space on $dataDrive at $($disk.FreePct)% free ($($disk.FreeGB) GB of $($disk.TotalGB) GB)" `
            -Body "Free space on $dataDrive is at $($disk.FreePct)% ($($disk.FreeGB) GB free of $($disk.TotalGB) GB total) on $computer.`nChecked at: $(Get-Date)"
    }
}

Write-Host "Monitoring check completed at $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
