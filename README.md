# PostgreSQL-Backup

# PostgreSQL Backup & Monitoring Toolkit (Windows / PowerShell)

PowerShell scripts for running PostgreSQL on Windows with backups written to a NAS (SMB share):

| Script | What it does |
|---|---|
| `Daily_Logical_Backup.ps1` | `pg_dumpall --globals-only` plus one `pg_dump -Fc` per database |
| `Weekly_Base_Backup.ps1` | Physical base backup with `pg_basebackup` (for point-in-time recovery with archived WAL) |
| `Retention_Cleanup.ps1` | Tiered retention (hot, warm, cold, delete), `MinKeep` protection, WAL cleanup tied to the oldest retained base backup, `-DryRun` mode |
| `PostgreSQL_Health_Monitor.ps1` | Verifies today's backup files exist and are non-empty, checks `pg_stat_archiver`, checks disk space, emails alerts |
| `PostgreSQL_Activity_Monitor.ps1` | Service status, connection count, blocking sessions, long-running queries, disk space, emails alerts |

All scripts write a transcript log, return exit code `1` on failure, and share one config file.
Alert emails have a per-alert cooldown so a persistent problem does not flood your inbox.

## Layout

```
config/config.example.psd1     copy to config/config.psd1 (git-ignored) and edit
scripts/*.ps1                  the jobs above
scripts/lib/Common.ps1         shared helpers (config loading, SMB, email + cooldown, disk)
```

Backup layout on the share:

```
<BackupRoot>\<InstanceName>\daily\<yyyyMMdd>\globals_<yyyyMMdd>.sql, <db>_<yyyyMMdd>.dump
<BackupRoot>\<InstanceName>\base\base_<yyyyMMdd>\
<BackupRoot>\<InstanceName>\wal\            (written by archive_command)
<BackupRoot>\<InstanceName>\warm\  \cold\   (retention tiers)
```

## Requirements

- Windows PowerShell 5.1 or PowerShell 7+
- PostgreSQL client tools (`pg_dump`, `pg_dumpall`, `pg_basebackup`, `psql`); written against PostgreSQL 18
- An SMB share the scheduled-task account can write to
- Optional: 7-Zip, only if you enable `Retention.Compress`

## Setup

### 1. Configure

```powershell
Copy-Item config\config.example.psd1 config\config.psd1
notepad config\config.psd1
```

You can point scripts at another file with `-ConfigPath` or the `PG_TOOLS_CONFIG` environment variable.

### 2. Passwordless authentication

The scripts call PostgreSQL tools with `-w` (never prompt), so the Windows account that runs the
scheduled tasks needs a password file at `%APPDATA%\postgresql\pgpass.conf`:

```
localhost:5432:*:pg_backup:YOUR_PASSWORD
localhost:5432:*:pg_monitor_user:YOUR_PASSWORD
localhost:5432:replication:pg_replication:YOUR_PASSWORD
```

Roles (adjust names to match `config.psd1`):

- `BackupUser`: able to read every database and all roles (needed for `pg_dumpall --globals-only`)
- `ReplicationUser`: has the `REPLICATION` attribute, and `pg_hba.conf` allows a `replication` connection for it
- `MonitorUser`: member of `pg_monitor` so it can see other sessions' queries

### 3. WAL archiving (needed for point-in-time recovery and the archiver check)

Example `postgresql.conf` (note the doubled backslashes):

```
archive_mode = on
archive_command = 'copy "%p" "\\\\nas01\\pg_backups\\pg_prod\\wal\\%f"'
```

The account the PostgreSQL service runs as must be able to write to that share.

### 4. Email credentials (only if your relay needs authentication)

Use environment variables instead of writing a password into the config:

```powershell
setx PG_TOOLS_SMTP_USER "alerts@example.com" /M
setx PG_TOOLS_SMTP_PASSWORD "..." /M
```

### 5. Test

```powershell
.\scripts\Daily_Logical_Backup.ps1
.\scripts\Weekly_Base_Backup.ps1
.\scripts\Retention_Cleanup.ps1 -DryRun     # logs what would happen, changes nothing
.\scripts\PostgreSQL_Health_Monitor.ps1
.\scripts\PostgreSQL_Activity_Monitor.ps1
```

Set `Smtp.Enabled = $false` while testing to log alerts without sending them.

### 6. Schedule

Example with `schtasks` (run elevated; adjust paths and account):

```bat
schtasks /Create /TN "PG Daily Logical Backup" /SC DAILY  /ST 01:00 /RU DOMAIN\svc_pgbackup /RP * /TR "powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\PostgreSQL\scripts\Daily_Logical_Backup.ps1"
schtasks /Create /TN "PG Weekly Base Backup"  /SC WEEKLY /D SUN /ST 02:00 /RU DOMAIN\svc_pgbackup /RP * /TR "powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\PostgreSQL\scripts\Weekly_Base_Backup.ps1"
schtasks /Create /TN "PG Retention Cleanup"   /SC DAILY  /ST 04:00 /RU DOMAIN\svc_pgbackup /RP * /TR "powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\PostgreSQL\scripts\Retention_Cleanup.ps1"
schtasks /Create /TN "PG Health Monitor"      /SC DAILY  /ST 06:00 /RU DOMAIN\svc_pgbackup /RP * /TR "powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\PostgreSQL\scripts\PostgreSQL_Health_Monitor.ps1"
schtasks /Create /TN "PG Activity Monitor"    /SC MINUTE /MO 5 /RU DOMAIN\svc_pgbackup /RP * /TR "powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\PostgreSQL\scripts\PostgreSQL_Activity_Monitor.ps1"
```

## Retention policy (defaults)

| Type | Hot / live | Warm | Cold | Deleted |
|---|---|---|---|---|
| Daily dumps | 0-14 days | n/a | 15-29 days | 30+ days |
| Weekly base | 0-30 days | 31-70 days | 71-89 days | 90+ days |

Day limits live in the `Retention` section of the config. The newest `MinKeep` backups of each
type are never deleted, so a silent backup failure cannot empty the share. WAL older than the
start of the oldest retained base backup is removed; if the cutoff cannot be determined, no WAL
is deleted.

## Known behavior and caveats

- **Archiver alert is sticky.** `pg_stat_archiver.failed_count` is cumulative. After you fix an archiving problem, the health monitor keeps alerting until you reset it: `SELECT pg_stat_reset_shared('archiver');`
- **Schedule the health monitor after the backup window.** It checks for *today's* files, so running it before the backups finish reports them as missing.
- `Send-MailMessage` is marked obsolete by Microsoft but is still available and fine for a simple internal relay. Swap in `MailKit` or similar if you need modern SMTP auth.
- If you change backup file naming in the backup scripts, update the expected-file check in `PostgreSQL_Health_Monitor.ps1` to match.
- Test restores regularly. A backup you have never restored is a hope, not a backup.

## License

MIT, see [LICENSE](LICENSE).
