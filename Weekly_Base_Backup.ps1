<#
.SYNOPSIS
    Physical base backup (pg_basebackup, plain format) written directly to the NAS share.

.DESCRIPTION
    Writes to <BackupRoot>\<InstanceName>\base\base_<yyyyMMdd>\ .
    Together with the archived WAL in <InstanceName>\wal\ this enables point-in-time recovery.

    Authentication is non-interactive (-w): the account running this script needs a
    pgpass.conf entry for ReplicationUser (a role with the REPLICATION attribute).
    The 'replication' database field in pgpass.conf must match (or use *).

.PARAMETER ConfigPath
    Path to config.psd1. Defaults to $env:PG_TOOLS_CONFIG, then ..\config\config.psd1.

.EXAMPLE
    .\Weekly_Base_Backup.ps1
#>
[CmdletBinding()]
param(
    [string]$ConfigPath
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\Common.ps1')

$cfg = Get-PgConfig -ConfigPath $ConfigPath

$date       = Get-Date -Format 'yyyyMMdd'
$logFile    = Join-Path $cfg.LogDir "Weekly_Base_$date.log"
$baseTarget = Join-Path $cfg.InstanceRoot "base\base_$date"

Initialize-Directory $cfg.LogDir
Start-Transcript -Path $logFile -Append

try {
    Write-Host "=== PostgreSQL Weekly Base Backup Job Started: $(Get-Date) ==="

    # 1. Establish SMB session to the NAS
    Write-Host "Connecting to NAS root ($($cfg.BackupRoot))..."
    Connect-Share $cfg.BackupRoot
    Write-Host "[NAS Connection] COMPLETED successfully." -ForegroundColor Green

    # 2. Prepare target directory on NAS
    Write-Host "Verifying target path: $baseTarget"
    Initialize-Directory $baseTarget

    # 3. Execute pg_basebackup (exit code is the source of truth; progress text on stderr is not an error)
    Write-Host "Starting pg_basebackup to NAS..."
    $r = Invoke-Native "$($cfg.PgBin)\pg_basebackup.exe" @(
        '-h', $cfg.PgHost, '-p', "$($cfg.PgPort)", '-U', $cfg.ReplicationUser, '-w',
        '-D', $baseTarget, '-Fp', '-c', 'fast'
    )

    if ($r.ExitCode -ne 0) {
        throw "pg_basebackup failed with exit code $($r.ExitCode). Output:`n$($r.Output | Out-String)"
    }
    Write-Host "pg_basebackup output:`n$($r.Output | Out-String)"
    Write-Host "SUCCESS: Weekly base backup completed without errors." -ForegroundColor Green
}
catch {
    Write-FailureBanner -Title 'BACKUP FAILURE' -ErrorRecord $_
    exit 1
}
finally {
    Stop-Transcript
}
