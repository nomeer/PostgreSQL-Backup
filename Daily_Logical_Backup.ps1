<#
.SYNOPSIS
    Automated PostgreSQL logical backup (pg_dumpall --globals-only + pg_dump per database).

.DESCRIPTION
    Writes to <BackupRoot>\<InstanceName>\daily\<yyyyMMdd>\ :
        globals_<yyyyMMdd>.sql         roles and tablespaces
        <database>_<yyyyMMdd>.dump     custom-format dump, one per database in config 'Databases'

    Authentication is non-interactive (-w): the account running this script needs a
    pgpass.conf entry for BackupUser. See README.md.

.PARAMETER ConfigPath
    Path to config.psd1. Defaults to $env:PG_TOOLS_CONFIG, then ..\config\config.psd1.

.EXAMPLE
    .\Daily_Logical_Backup.ps1
#>
[CmdletBinding()]
param(
    [string]$ConfigPath
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\Common.ps1')

$cfg = Get-PgConfig -ConfigPath $ConfigPath

$date        = Get-Date -Format 'yyyyMMdd'
$logFile     = Join-Path $cfg.LogDir "Daily_Backup_$date.log"
$dailyTarget = Join-Path $cfg.InstanceRoot "daily\$date"
$pgBin       = $cfg.PgBin
$connArgs    = @('-h', $cfg.PgHost, '-p', "$($cfg.PgPort)", '-U', $cfg.BackupUser, '-w')

Initialize-Directory $cfg.LogDir
Start-Transcript -Path $logFile -Append

try {
    Write-Host "=== PostgreSQL Daily Backup Job Started: $(Get-Date) ==="

    if ($cfg.Databases.Count -eq 0) { throw "No databases listed in config 'Databases'. Nothing to back up." }

    # 1. Establish SMB session to the NAS
    Write-Host "Connecting to NAS root ($($cfg.BackupRoot))..."
    Connect-Share $cfg.BackupRoot
    Write-Host "[NAS Connection] COMPLETED successfully." -ForegroundColor Green

    # 2. Prepare target directory on NAS
    Write-Host "Verifying target path: $dailyTarget"
    Initialize-Directory $dailyTarget

    # 3. Dump global objects (roles, tablespaces)
    Write-Host "Exporting global roles..."
    $globalsFile = Join-Path $dailyTarget "globals_$date.sql"
    $r = Invoke-Native "$pgBin\pg_dumpall.exe" ($connArgs + @('--globals-only', '-f', $globalsFile))
    Assert-StepSuccess -StepName 'pg_dumpall (Globals)' -ExitCode $r.ExitCode -Output $r.Output

    # 4. Dump each database in custom format
    foreach ($db in $cfg.Databases) {
        Write-Host "Exporting '$db' database..."
        $dumpFile = Join-Path $dailyTarget "${db}_$date.dump"
        $r = Invoke-Native "$pgBin\pg_dump.exe" ($connArgs + @('-Fc', '-f', $dumpFile, $db))
        Assert-StepSuccess -StepName "pg_dump ($db)" -ExitCode $r.ExitCode -Output $r.Output
    }

    Write-Host "SUCCESS: All database dumps completed without errors." -ForegroundColor Green
}
catch {
    Write-FailureBanner -Title 'BACKUP FAILURE' -ErrorRecord $_
    exit 1
}
finally {
    Stop-Transcript
}
