# MssqlDuckDb: DuckDB alongside SQL Server

**Query Parquet files in S3 straight from T-SQL, and keep point-in-time copies of your SQL Server data as small, readable Parquet files instead of duplicate databases and ad hoc full backups.**

SQL Server is where the business data lives, but it is an expensive place to keep history and a poor tool for reading files in a data lake. `MssqlDuckDb` is a PowerShell module that puts DuckDB next to SQL Server to close both gaps. It installs on the same host as an enterprise SQL Server deployment (a VM, EC2, an image build), every function is safe to re-run, and it works with no internet access.

**What it gives you**

- **Parquet and S3 from T-SQL.** DuckDB becomes a linked server, so one `OPENQUERY` statement can join local tables with Parquet files over HTTPS or in S3. No ETL, no staging tables, no copying the data in first.
- **SQL Server as the secure front door to S3.** Applications already know how to connect to SQL Server with Windows or SQL authentication over encrypted TLS. Point them at an instance with this module and they reach Parquet in S3 through the same connection, with no AWS keys handed out. The free SQL Server 2025 Express edition is enough, because the data stays in S3. On EC2, an IAM instance profile decides which buckets the instance can read, and whether it can write exports.
- **Data snapshots instead of duplicate databases.** Export one table or a whole database, as it was at one instant, to zstd-compressed Parquet on disk, a file share or S3. SQL Server cannot back up a single table; this can.
- **Snapshots you can read where they sit.** No restore. Query last quarter's copy in S3 from DuckDB, Spark, pandas, Power BI, or from SQL Server itself.
- **Smaller than a compressed backup.** 29% to 69% smaller than the best compressed SQL Server backup in [our benchmark](docs/benchmark-backup-vs-parquet.md), because indexes are rebuilt from a few lines of saved T-SQL instead of being stored page for page.
- **Built for large tables.** Big tables are read as parallel key ranges: 11.7 million rows in 8 seconds.
- **Alongside your backups, not instead of them.** Keep your standard backup strategy for disaster recovery. Use snapshots for the other job: remembering what the data looked like at month end, before a migration, or for an audit, without going through a tightly controlled backup platform.
- **Enterprise-ready install.** A pinned and hash-verified driver, an offline bundle, least-privilege folder permissions for the SQL Server service account, a restricted linked server, and a health check, driven by hand or from SSM, Ansible, DSC or CI.

```powershell
Import-Module .\MssqlDuckDb\MssqlDuckDb.psd1

# 1. Make DuckDB a linked server (run elevated)
Install-DuckDbLinkedServer -TrustServerCertificate

# 2. Take a point-in-time snapshot of a database to S3
Install-DuckDbExtension -Name odbc_scanner
Export-DuckDbSqlDatabase -Database Sales -Destination s3://corp-snapshots/sql -TrustServerCertificate
```

```sql
-- 3. Read Parquet from T-SQL: a data lake file, or a snapshot you took earlier
SELECT * FROM OPENQUERY(DUCKDB, 'SELECT * FROM read_parquet(''s3://corp-snapshots/sql/Sales/20261217T044223Z/dbo.Orders.parquet'')');
```

**Where to go next:** [Quick start](#quick-start) to install · [Querying](#querying) for the linked server · [Data snapshots](#data-snapshots-exporting-tables-to-parquet) for exports and the reasoning behind them · [Function reference](#function-reference) for every command.

## How the linked server works

```
SQL Server (OPENQUERY)
    └─► MSDASQL (OLE DB for ODBC, AllowInProcess)
            └─► DuckDB ODBC Driver  (C:\duckdb\duckdb_odbc.dll)
                    └─► httpfs extension
                            └─► Parquet files (HTTPS / S3)
```

DuckDB runs inside the SQL Server process through the ODBC driver, and reads remote files with its `httpfs` extension. Exports work the other way round and do not use the linked server: DuckDB runs in the PowerShell session and reads SQL Server with an ordinary `SELECT`.

## Requirements

- Windows x64, on the SQL Server host itself
- SQL Server 2019 or later (tested on SQL Server 2025)
- An ODBC driver for SQL Server; the newest installed "ODBC Driver NN for SQL Server" is used
- Windows PowerShell 5.1 or PowerShell 7
- An elevated session and a `sysadmin` login for installing; querying and health checks need neither
- Internet access, or an offline bundle (see [Hosts without internet access](#hosts-without-internet-access))

## Quick start

From an elevated PowerShell session on the SQL Server host:

```powershell
Import-Module .\MssqlDuckDb\MssqlDuckDb.psd1

Install-DuckDbLinkedServer -TrustServerCertificate `
    -ParquetUri 'http://blobs.duckdb.org/train_services.parquet'
```

This installs the driver, installs `httpfs`, registers the `DuckDB` System DSN, sets file permissions for the SQL Server service account, enables in-process loading for MSDASQL, creates the `DUCKDB` linked server and then returns the health check:

```
Check             Status Detail
-----             ------ ------
Driver            Passed C:\duckdb\duckdb_odbc.dll
Dsn               Passed Database=:memory:; memory_limit=8047MB; threads=8
DirectQuery       Passed DuckDB v2.0.1 via DSN
Extension         Passed httpfs
InProcessProvider Passed MSDASQL AllowInProcess = 1
LinkedServer      Passed DSN=DuckDB; logins=*
OpenQuery         Passed DuckDB v2.0.1 via OPENQUERY
RemoteRead        Passed 380959 rows from http://blobs.duckdb.org/train_services.parquet
```

`-TrustServerCertificate` is needed when SQL Server uses its self-generated certificate, which is the default. Leave it off when the instance has a certificate the host trusts.

Common variations:

```powershell
# Named instance, only two logins may use the linked server, S3 support
Install-DuckDbLinkedServer -SqlInstance 'SQL01\REPORTING' -Extension httpfs, aws `
    -AllowedLogin 'CONTOSO\bi-readers', 'etl_svc'

# Upgrade the driver, restarting SQL Server around the file swap
Install-DuckDbLinkedServer -Version v2.0.1.0 -RestartSqlService -TrustServerCertificate

# Remove everything (database files and stored secrets are kept)
Uninstall-DuckDbLinkedServer -TrustServerCertificate -RemoveFiles
```

On a failover cluster or availability group, run the install on every node.

## Functions

| Function | Purpose |
|---|---|
| **One-call setup** | |
| [`Install-DuckDbLinkedServer`](#install-duckdblinkedserver) | Sets up DuckDB as a SQL Server linked server in one call, and returns a health check. |
| [`Uninstall-DuckDbLinkedServer`](#uninstall-duckdblinkedserver) | Removes the linked server, the System DSN and the driver registration. |
| [`Test-DuckDbLinkedServer`](#test-duckdblinkedserver) | Checks every layer of the DuckDB linked server setup and reports which ones pass. |
| **Queries** | |
| [`Invoke-DuckDbQuery`](#invoke-duckdbquery) | Runs a query directly against DuckDB through the ODBC driver, without SQL Server. |
| [`Invoke-DuckDbLinkedServerQuery`](#invoke-duckdblinkedserverquery) | Runs a DuckDB query through SQL Server's linked server, using OPENQUERY. |
| **Driver** | |
| [`Install-DuckDbOdbcDriver`](#install-duckdbodbcdriver) | Installs or upgrades the DuckDB ODBC driver and registers it with Windows. |
| [`Uninstall-DuckDbOdbcDriver`](#uninstall-duckdbodbcdriver) | Removes the DuckDB ODBC driver registration, and optionally its files. |
| [`Get-DuckDbOdbcDriver`](#get-duckdbodbcdriver) | Shows the DuckDB ODBC driver registered on this computer and its engine version. |
| **Extensions and offline bundles** | |
| [`Install-DuckDbExtension`](#install-duckdbextension) | Installs DuckDB extensions into a shared folder that the SQL Server service can read. |
| [`Save-DuckDbOfflineBundle`](#save-duckdbofflinebundle) | Downloads the driver and extensions into a folder for installing on hosts without internet access. |
| **DSN and file permissions** | |
| [`Register-DuckDbDsn`](#register-duckdbdsn) | Creates or updates the System DSN that SQL Server uses to reach DuckDB. |
| [`Get-DuckDbDsn`](#get-duckdbdsn) | Shows the settings stored in a DuckDB System DSN. |
| [`Unregister-DuckDbDsn`](#unregister-duckdbdsn) | Removes a DuckDB System DSN. |
| [`Grant-DuckDbServiceAccess`](#grant-duckdbserviceaccess) | Sets file permissions so the SQL Server service account can use DuckDB, and nobody unprivileged can change it. |
| **SQL Server** | |
| [`Enable-DuckDbInProcessProvider`](#enable-duckdbinprocessprovider) | Sets AllowInProcess on the MSDASQL provider so SQL Server can load the DuckDB ODBC driver. |
| [`Get-DuckDbInProcessProvider`](#get-duckdbinprocessprovider) | Reports whether the MSDASQL provider is allowed to load in-process on a SQL Server instance. |
| [`New-DuckDbLinkedServer`](#new-duckdblinkedserver) | Creates the SQL Server linked server that points at a DuckDB System DSN. |
| [`Get-DuckDbLinkedServer`](#get-duckdblinkedserver) | Shows a linked server's definition and which logins may use it. |
| [`Remove-DuckDbLinkedServer`](#remove-duckdblinkedserver) | Drops the DuckDB linked server and its login mappings. |
| **S3 secrets** | |
| [`New-DuckDbS3Secret`](#new-duckdbs3secret) | Creates or replaces a persistent DuckDB S3 secret that the SQL Server service can use. |
| [`Remove-DuckDbSecret`](#remove-duckdbsecret) | Deletes a persistent DuckDB secret from the secrets folder. |
| **Data snapshots (export to Parquet)** | |
| [`Export-DuckDbSqlDatabase`](#export-duckdbsqldatabase) | Exports every table in a SQL Server database to zstd-compressed Parquet files, as a readable point-in-time copy of the data. |
| [`Export-DuckDbSqlTable`](#export-duckdbsqltable) | Exports one SQL Server table, or the result of a query, to a zstd-compressed Parquet file. |
| [`Get-DuckDbExport`](#get-duckdbexport) | Reads the manifest of an export made by Export-DuckDbSqlDatabase. |
| [`Test-DuckDbExport`](#test-duckdbexport) | Verifies that every Parquet file of an export is readable and holds the rows the manifest says. |

Each name links to its section in the [Function reference](#function-reference).

## Defaults and why

| Setting | Default | Reason |
|---|---|---|
| Install path | `C:\duckdb` | Holds the driver plus `extensions`, `secrets` and `temp` |
| Database | `:memory:` | A file database is locked by the SQL Server process while it is open |
| `memory_limit` | A quarter of physical memory | DuckDB runs inside `sqlservr.exe`; its own default is 80% |
| `threads` | Half the logical processors, at most 8 | Leaves CPU for SQL Server |
| `autoinstall_known_extensions` | `false` | The service never downloads code at query time |
| Linked server RPC | Off | `OPENQUERY` does not need it; `-EnableRpcOut` turns it on for `EXEC (...) AT` |
| Install path permissions | Administrators and SYSTEM full; Users and the service account read | See [Security](#security) |

Override any of them with parameters, for example `-MemoryLimit 8GB -Threads 4`, or pass other DuckDB settings with `-Setting @{ access_mode = 'read_only' }`.

Changes to an existing DSN take effect after the SQL Server service is restarted. SQL Server keeps the DuckDB instance it first opened; in testing a changed setting was still not visible three minutes later.

## Querying

Through SQL Server, as users will:

```powershell
Invoke-DuckDbLinkedServerQuery -TrustServerCertificate -Query @"
SELECT type AS train_type, COUNT(DISTINCT service_id) AS unique_services
FROM read_parquet('http://blobs.duckdb.org/train_services.parquet')
GROUP BY type ORDER BY unique_services DESC
"@
```

Directly against DuckDB, with no SQL Server involved. `-DsnName` uses exactly the settings, extensions and secrets SQL Server gets:

```powershell
Invoke-DuckDbQuery -DsnName DuckDB -Query "SELECT COUNT(*) AS n FROM read_parquet('http://blobs.duckdb.org/train_services.parquet')"
Invoke-DuckDbQuery 'SELECT version() AS v'
```

Running a direct query loads the driver DLL into that PowerShell session, which then holds the file until the session ends. Upgrade the driver from a new session.

### T-SQL pattern

Push filters and aggregations **inside** the `OPENQUERY` block. DuckDB runs them before returning rows, so only the summary crosses the ODBC boundary.

```sql
SELECT d.name AS sql_server_db, p.train_type, p.unique_services
FROM sys.databases d
CROSS JOIN OPENQUERY(DUCKDB, '
    SELECT type AS train_type, COUNT(DISTINCT service_id) AS unique_services
    FROM read_parquet(''http://blobs.duckdb.org/train_services.parquet'')
    GROUP BY type
') p
WHERE d.name = 'master';
```

The `ssms\` folder has three demo scripts: a linked server ping, Parquet queries, and a cross-source join.

## AWS S3

Install the `aws` extension alongside `httpfs`, then create a secret. Secrets are written to `C:\duckdb\secrets`, the folder the DSN points at, so queries run by SQL Server find them.

```powershell
Install-DuckDbExtension -Name httpfs, aws

# On EC2: use the instance role. No keys are stored by you.
New-DuckDbS3Secret -Region us-east-1

# Or static keys: user name = access key ID, password = secret access key
New-DuckDbS3Secret -Name reports -Credential (Get-Credential) -Region eu-west-1 -Scope 's3://reports-bucket/'

Test-DuckDbLinkedServer -TrustServerCertificate -ParquetUri 's3://reports-bucket/data/*.parquet'
```

DuckDB validates the credential chain when the secret is created, so the instance-role form fails on a host that has no AWS credentials available.

### SQL Server as the access layer for S3

Data in S3 is normally reached with AWS credentials, which most business applications, reporting tools and users do not have and should not be given. Almost all of them can already connect to SQL Server. With DuckDB as a linked server, a SQL Server instance becomes the way in:

```
Application or user ── TLS, Windows or SQL authentication ──► SQL Server ──► DuckDB ── IAM instance profile ──► S3
```

- **Authentication and encryption are SQL Server's.** Clients sign in with Windows authentication or a SQL login over an encrypted TDS connection, exactly as they do for any database. Nothing on the client knows about AWS.
- **The free edition is enough.** SQL Server 2025 Express can do this job. Its 50 GB database limit does not apply to data that stays in S3 and is only read through the linked server. Its other limits (CPU and memory caps for the engine) still apply to SQL Server's own work.
- **IAM decides what the instance can touch.** On EC2, attach an instance profile and create the secret with `New-DuckDbS3Secret -Region <region>`; no keys are stored. Grant `s3:GetObject` and `s3:ListBucket` on the buckets or prefixes you want readable. Add `s3:PutObject` only where you want exports written. The instance can never reach more than that policy allows.
- **SQL Server decides who can use it.** `New-DuckDbLinkedServer -AllowedLogin` limits the linked server to named logins.

Read this before relying on it:

- **A login allowed to use the linked server can read everything the instance profile allows**, and can run any DuckDB SQL as the service account (see [Security](#security)). Access is all or nothing per login. To give different people different slices of S3, the usual SQL Server approach is to deny them the linked server and expose views or stored procedures that run as a login that has it. That pattern is not provided or tested by this module.
- **Amazon RDS for SQL Server is not supported.** The module installs an ODBC driver and changes registry and provider settings on the host, which standard RDS does not allow. Use EC2 or another VM.
- **The instance-profile path has not been tested by this project.** The development machine has no AWS credentials. Static-key secrets were tested through the linked server; reading and writing real S3 buckets was not.

## Data snapshots: exporting tables to Parquet

### The problem this solves

Businesses constantly need to keep how their data looked at a moment in time: month end, year end, before a migration, before a risky release, for an audit. SQL Server offers two ways to do that, and both are heavier than the need:

- **Keep a duplicate database.** A full copy, with every index, sitting on expensive database storage, to answer an occasional question about the past. Many estates carry dozens of these.
- **Take an ad hoc full backup.** It always contains the whole database, even when one table matters. It cannot be read without restoring it somewhere. And in most enterprises it has to go through a tightly controlled backup platform that was built for disaster recovery, not for a team that wants a copy of last quarter's numbers.

The export functions are a third option: a **data snapshot**. Each run writes tables as they were at one instant into zstd-compressed Parquet files on disk, a file share or S3.

- **One table or the whole database.** SQL Server cannot back up a single table. This can.
- **Readable where it sits.** No restore. Query a snapshot in S3 directly from DuckDB, Spark, pandas, Power BI, or from SQL Server through the linked server.
- **Small.** Smaller than a compressed SQL Server backup of the same data in the benchmark below, and a small fraction of a duplicate database.
- **Consistent.** A database export reads every table from one SQL Server database snapshot, so all tables agree with each other.
- **Outside the backup platform.** It is an ordinary `SELECT` by a login with read access, writing files where you choose.

### What it is not

**Keep your standard backup strategy.** A data snapshot does not replace it and is not meant to. It holds the data, and the T-SQL to recreate tables, keys and indexes. It does not hold views, procedures, functions, permissions or the transaction log, and it cannot recover a database to a moment between two snapshots. Disaster recovery stays with `BACKUP DATABASE` and your backup platform; this takes over the job of remembering what the data was.

**Indexes are not copied, on purpose.** What matters in a snapshot is that the data is exact for its moment. Indexes are derived from the data and can be rebuilt with a few statements, so storing them page for page, as a backup does, is wasted space. Each database export includes `_metadata.parquet` with the T-SQL to recreate every table and its primary key, indexes and foreign keys, in the order to run it. Rules are left out as well (defaults, check constraints, computed-column expressions): a computed column is stored as its values. People reporting on a snapshot rarely need an index at all, because Parquet is columnar and a query reads only the columns it uses.

### Using it

```powershell
Install-DuckDbExtension -Name odbc_scanner          # once

# Every table, as of one instant
$export = Export-DuckDbSqlDatabase -Database AdventureWorks2022 -Destination s3://corp-snapshots/sql -TrustServerCertificate
Test-DuckDbExport -Path $export.Path | Group-Object Status -NoElement

# One table
Export-DuckDbSqlTable -Database AdventureWorks2022 -Schema Sales -Table SalesOrderDetail `
    -Destination D:\snapshots\SalesOrderDetail-2026-12.parquet -TrustServerCertificate

# One large table, read as eight parallel ranges
Export-DuckDbSqlTable -Database AdventureWorksDW2016_EXT -Table FactResellerSalesXL_PageCompressed `
    -Destination D:\snapshots\FactResellerSales-2026-12 -Parallel 8 -TrustServerCertificate
```

A database export is one folder per run:

```
<Destination>/<Database>/<Label>/
    _manifest.json                  when it was taken, and rows, size and column types of every table
    _metadata.parquet               T-SQL to recreate tables, keys and indexes
    Sales.SalesOrderHeader.parquet  one file per table
    dbo.FactSales/part-000.parquet  a large table read in parallel is a folder of part files
```

`<Label>` defaults to the UTC start time, so repeated runs build up a history of dated snapshots side by side.

Read a snapshot from anything that reads Parquet, including SQL Server itself:

```sql
SELECT * FROM OPENQUERY(DUCKDB, '
    SELECT * FROM read_parquet(''D:/exports/AdventureWorks2022/20261217T044223Z/Person.Person.parquet'')
');
```

The work runs in the PowerShell process, not inside SQL Server and not through the linked server. SQL Server only sees `SELECT` statements.

### Size and speed

Measured on SQL Server 2025 with the two largest AdventureWorks samples; details and method are in [`docs/benchmark-backup-vs-parquet.md`](docs/benchmark-backup-vs-parquet.md).

| | Snapshot (zstd 1) | Best compressed backup | Uncompressed backup |
|---|---|---|---|
| AdventureWorksDW2016_EXT, whole database, 24.4M rows | 627 MB in 27 s | 884 MB in 2 s | 1,459 MB in 2 s |
| Its largest table alone, 11.7M rows | 266 MB in 8 s | not possible | not possible |
| AdventureWorks2022, whole database, 761K rows | 14 MB in 4 s | 46 MB in 0.1 s | 198 MB in 0.2 s |

- **Smaller.** 29% smaller than the best compressed backup for the warehouse, whose data was already page-compressed or columnstore, and 69% smaller for the row-store database.
- **One table costs one table.** Keeping the largest table takes 266 MB. Keeping it with a backup takes the whole 884 MB.
- **Slower than a backup.** A backup copies pages; a snapshot reads and re-encodes every row. On this machine a full backup of a 1.5 GB database takes about 2 seconds and a snapshot takes 27. Do not choose this for speed.
- **Parallel reads matter.** DuckDB reads one SQL Server query on one thread, which made reading the bottleneck. Tables of a million rows or more are therefore split into key ranges and read on up to 8 connections at once: the largest table went from 55 seconds to 8, and the whole warehouse from 114 to 27. Use `-Parallel` to raise or lower that; each range is one more query running on SQL Server.

**Column types.** Most types keep a native Parquet type. `hierarchyid`, `geography`, `geometry`, `xml`, `sql_variant` and CLR types are written as readable text; `time(7)` keeps microseconds and `datetimeoffset` keeps the instant but not the original offset. See [`Export-DuckDbSqlTable`](#export-duckdbsqltable).

## Hosts without internet access

On a machine that can reach GitHub and `extensions.duckdb.org`:

```powershell
Save-DuckDbOfflineBundle -Path D:\duckdb-bundle -Extension httpfs, aws
```

Copy the folder to the SQL Server host, a share or an S3 bucket it can read, then:

```powershell
Install-DuckDbLinkedServer -BundlePath \\share\duckdb-bundle -Extension httpfs, aws -TrustServerCertificate
```

The bundle's `manifest.json` records the SHA-256 of every file, and the driver zip is checked against it before anything is installed.

## Security

DuckDB runs inside the SQL Server process and executes whatever SQL it is given, so treat the linked server as a privileged feature.

- **Who can use it.** Anyone allowed to use the linked server can run arbitrary DuckDB SQL as the SQL Server service account, which includes reading local files and making outbound HTTP requests. By default every login on the instance can. Pass `-AllowedLogin` to remove the default mapping and allow only named logins; other logins then get "Access to the remote server is denied because no login-mapping exists."
- **Who can replace the driver.** Folders created directly under `C:\` let every authenticated user modify their contents. `Grant-DuckDbServiceAccess` replaces those inherited permissions so only Administrators and SYSTEM can write to the install path. Use `-PreserveInheritance` to keep the existing permissions.
- **Stored secrets.** DuckDB stores persistent secrets unencrypted. The `secrets` folder is readable only by Administrators, SYSTEM and the service account. Prefer the instance role on EC2 so there are no long-lived keys to store.
- **Resource use.** A DuckDB crash or runaway query affects the whole instance. Keep `memory_limit` and `threads` set.
- **Downloads.** The driver zip is verified against a SHA-256 recorded in the module for known versions, or against `-Sha256`. With `-Version latest` or an unknown version a warning is shown instead.
- **`AllowInProcess`** applies to every MSDASQL linked server on the instance, not only DuckDB. Uninstalling does not revert it.

## Upgrading from DuckDB 1.x

- The driver cannot be replaced while SQL Server is running. Pass `-RestartSqlService`, or stop the service first.
- Extensions are stored per engine version. `Install-DuckDbLinkedServer` installs them again for the new version.
- A database file created by 1.x still opens under 2.x and keeps its old storage version. A file created by 2.x cannot be read by a 1.x driver.
- DuckDB 2.0 raises an error on integer division or modulo by zero (previously `NULL`) and no longer honours S3 settings passed as URL query parameters. This only matters for your own `OPENQUERY` SQL.

### Moving from the scripts in `scripts\`

The numbered scripts are kept for reference and are superseded by the module. The module's default DSN is `DuckDB` with an in-memory database, where the scripts used `DuckDB_S3` with `C:\duckdb\s3.duckdb`. To move an existing setup over:

```powershell
Install-DuckDbLinkedServer -TrustServerCertificate -Force   # re-points DUCKDB at the new DSN
Unregister-DuckDbDsn -Name DuckDB_S3
```

Then restart the SQL Server service so it picks up the new DSN settings. S3 secrets created by the old scripts live in the creating user's profile and need to be recreated with `New-DuckDbS3Secret`.

## Troubleshooting

Start with `Test-DuckDbLinkedServer`; the first `Failed` row is the layer to fix.

| Symptom | Check |
|---|---|
| `SSL Provider: The certificate chain was issued by an authority that is not trusted` | Add `-TrustServerCertificate`, or give SQL Server a trusted certificate |
| `duckdb_odbc.dll is in use, so it cannot be replaced` | Stop SQL Server or pass `-RestartSqlService`; open a new PowerShell session if this one ran DuckDB queries |
| `Cannot initialize the datasource` on the linked server | `Enable-DuckDbInProcessProvider` |
| `Access is denied` on the linked server | `Grant-DuckDbServiceAccess` |
| `Extension Autoloading Error` | `Install-DuckDbExtension -Name <name>` for the current engine version |
| `Access to the remote server is denied because no login-mapping exists` | The login is not in `-AllowedLogin`; recreate with `New-DuckDbLinkedServer -AllowedLogin ... -Force` |
| `Cannot fetch a row ... SQLGetData TargetValuePtr size is insufficient` | A `BOOLEAN` column cannot cross `OPENQUERY`; cast it, for example `flag::INT` or `flag::VARCHAR` |
| A changed DSN setting has no effect | Restart the SQL Server service |
| `DirectQuery` shows `Skipped` | The DSN uses a database file that SQL Server holds open; this is expected |
| Column not found in `OPENQUERY` | `Invoke-DuckDbQuery "DESCRIBE SELECT * FROM read_parquet('...')"` |
| SQL Server 2025 setup fails on a Visual C++ prerequisite | See `docs\sql-server-2025-vcpp-prereq-fix.md` |

## Function reference

Every function is described here with its parameters and worked examples. The same text is available at the prompt, which is also the quickest way for a script or an agent to learn a function before calling it:

```powershell
Get-Help Install-DuckDbLinkedServer -Full       # everything
Get-Help New-DuckDbLinkedServer -Examples       # just the examples
Get-Help Register-DuckDbDsn -Parameter Setting  # one parameter
Get-Command -Module MssqlDuckDb                 # list all functions
```

Three parameters appear on every function that talks to SQL Server: `-SqlInstance` (default `localhost`), `-SqlCredential` (omit for Windows authentication) and `-TrustServerCertificate` (needed with SQL Server's self-generated certificate). Functions that change something support `-WhatIf` and `-Confirm`.

Output shown under an example illustrates what the function returns. Names such as `CONTOSO\bi-readers`, `SQL01` and `reports-bucket` stand in for your own.

### `Install-DuckDbLinkedServer`

Sets up DuckDB as a SQL Server linked server in one call, and returns a health check.

Runs every setup step in order and then tests the result:

1. Install-DuckDbOdbcDriver      - driver files and ODBC registration
2. Install-DuckDbExtension       - httpfs (and any others you name)
3. Register-DuckDbDsn            - System DSN with resource limits
4. Grant-DuckDbServiceAccess     - file permissions for the SQL Server service account
5. Enable-DuckDbInProcessProvider - MSDASQL AllowInProcess
6. New-DuckDbLinkedServer        - the linked server itself
7. Test-DuckDbLinkedServer       - returned as the output

Every step is safe to re-run and changes nothing when the host already matches, so the same
command serves for a first install, an upgrade (newer -Version with -RestartSqlService) and
for repairing drift.

Run it in an elevated session on the SQL Server host, connected as a login that is sysadmin
on the instance. On a failover cluster or availability group, run it on every node.

If a linked server with the same name already exists with different settings, the command
stops and asks for -Force rather than replacing it.

| Parameter | Description |
|---|---|
| `-SqlInstance` | SQL Server instance to connect to, written as you would for sqlcmd: 'localhost' (default), 'SQL01', 'SQL01\REPORTING' or 'tcp:sql01.corp,1433'. |
| `-SqlCredential` | A SQL Server login to connect with (SQL authentication). Omit it to use Windows authentication as the current user. |
| `-TrustServerCertificate` | Accept the server's TLS certificate without validating it. Needed when SQL Server uses its self-generated certificate, which is the default for a new instance. |
| `-Version` | duckdb-odbc release tag to install, such as 'v2.0.1.0' (DuckDB v2.0.1), or 'latest'. Ignored when -BundlePath is given. Default 'v2.0.1.0'. |
| `-BundlePath` | Folder produced by Save-DuckDbOfflineBundle. When given, the driver and extensions are taken from it and nothing is downloaded. |
| `-InstallPath` | Folder for the driver and its 'extensions', 'secrets' and 'temp' subfolders. Default 'C:\duckdb'. |
| `-DriverName` | Name the driver is registered under in ODBC. Default 'DuckDB Driver'. Change it only to keep two driver versions side by side. |
| `-DsnName` | Name of the System DSN to create. Default 'DuckDB'. |
| `-LinkedServer` | Name of the linked server in SQL Server. Default 'DUCKDB'. Must be a plain identifier (letters, digits, _ $ #). |
| `-Extension` | DuckDB extensions to install. Default 'httpfs'. Add 'aws' for S3 access through an instance role. |
| `-Database` | ':memory:' (default) or the path of a DuckDB database file. See Register-DuckDbDsn. |
| `-MemoryLimit` | DuckDB memory_limit, for example '8GB'. Default: a quarter of physical memory. |
| `-Threads` | DuckDB thread count. Default: half the logical processors, at most 8. |
| `-Setting` | Extra DuckDB settings to store in the DSN, as a hashtable. See Register-DuckDbDsn. |
| `-AllowedLogin` | SQL Server logins allowed to use the linked server. Without it every login on the instance can. See New-DuckDbLinkedServer. |
| `-EnableRpcOut` | Allow EXEC ('...') AT the linked server. OPENQUERY does not need it. |
| `-RestartSqlService` | Stop and start the SQL Server service if the driver file is in use and has to be replaced. Without it an upgrade fails while SQL Server is running. |
| `-PreserveInheritance` | Keep the install folder's inherited permissions instead of replacing them. See Grant-DuckDbServiceAccess. |
| `-Force` | Drop and recreate the linked server when it exists with different settings. |
| `-ParquetUri` | An http(s):// or s3:// Parquet location to count rows from as a final end-to-end check. |

**Returns:** One object per health check with Check, Status ('Passed', 'Failed' or 'Skipped'), Passed and Detail. See Test-DuckDbLinkedServer.

**Notes:** Requires elevation and sysadmin. Changing an existing DSN only takes effect after the SQL Server service restarts.

Default install on the local default instance, finishing with a row count from a public Parquet file.

```powershell
Install-DuckDbLinkedServer -TrustServerCertificate -ParquetUri 'http://blobs.duckdb.org/train_services.parquet'
```

```
Check             Status Detail
-----             ------ ------
Driver            Passed C:\duckdb\duckdb_odbc.dll
Dsn               Passed Database=:memory:; memory_limit=8047MB; threads=8
DirectQuery       Passed DuckDB v2.0.1 via DSN
Extension         Passed httpfs
InProcessProvider Passed MSDASQL AllowInProcess = 1
LinkedServer      Passed DSN=DuckDB; logins=*
OpenQuery         Passed DuckDB v2.0.1 via OPENQUERY
RemoteRead        Passed 380959 rows from http://blobs.duckdb.org/train_services.parquet
```

Named instance with S3 support, explicit resource limits, and the linked server limited to two logins.

```powershell
Install-DuckDbLinkedServer -SqlInstance 'SQL01\REPORTING' -Extension httpfs, aws -AllowedLogin 'CONTOSO\bi-readers', 'etl_svc' -MemoryLimit 8GB -Threads 4
```

Offline install from a bundle made with Save-DuckDbOfflineBundle. Nothing is downloaded.

```powershell
Install-DuckDbLinkedServer -BundlePath \\fileserver\software\duckdb-bundle -Extension httpfs, aws -TrustServerCertificate
```

Upgrade an existing install. SQL Server is stopped only if the driver file actually has to be replaced, and is started again afterwards.

```powershell
Install-DuckDbLinkedServer -Version v2.0.1.0 -RestartSqlService -TrustServerCertificate
```

Show each step as it runs and return only the checks that failed. No output means everything passed.

```powershell
Install-DuckDbLinkedServer -TrustServerCertificate -Verbose | Where-Object Status -eq 'Failed'
```

---

### `Uninstall-DuckDbLinkedServer`

Removes the linked server, the System DSN and the driver registration.

The reverse of Install-DuckDbLinkedServer. It runs Remove-DuckDbLinkedServer,
Unregister-DuckDbDsn and Uninstall-DuckDbOdbcDriver.

With -RemoveFiles the driver binaries and the 'extensions' and 'temp' folders are deleted too.
Database files and the 'secrets' folder are always left in place.

MSDASQL AllowInProcess is not reverted, because other linked servers on the instance may
depend on it.

The command asks for confirmation. Pass -Confirm:$false to run it unattended, or -WhatIf to
see what it would do.

| Parameter | Description |
|---|---|
| `-SqlInstance` | SQL Server instance to connect to, written as you would for sqlcmd: 'localhost' (default), 'SQL01', 'SQL01\REPORTING' or 'tcp:sql01.corp,1433'. |
| `-SqlCredential` | A SQL Server login to connect with (SQL authentication). Omit it to use Windows authentication as the current user. |
| `-TrustServerCertificate` | Accept the server's TLS certificate without validating it. Needed when SQL Server uses its self-generated certificate, which is the default for a new instance. |
| `-DriverName` | Name the driver is registered under in ODBC. Default 'DuckDB Driver'. Change it only to keep two driver versions side by side. |
| `-DsnName` | Name of the System DSN. Default 'DuckDB'. |
| `-LinkedServer` | Name of the linked server in SQL Server. Default 'DUCKDB'. Must be a plain identifier (letters, digits, _ $ #). |
| `-RemoveFiles` | Also delete the driver binaries, extensions and temp files. A driver file that SQL Server still has loaded cannot be deleted until the service restarts; a warning says so. |

**Returns:** None.

**Notes:** Requires elevation and sysadmin.

Remove the linked server, DSN and driver registration after a confirmation prompt. Files stay on disk.

```powershell
Uninstall-DuckDbLinkedServer -TrustServerCertificate
```

Unattended removal including the driver files.

```powershell
Uninstall-DuckDbLinkedServer -TrustServerCertificate -RemoveFiles -Confirm:$false
```

Show what would be removed for a non-default linked server and DSN, without removing anything.

```powershell
Uninstall-DuckDbLinkedServer -SqlInstance 'SQL01\REPORTING' -LinkedServer DUCKDB_RPT -DsnName DuckDB_Reports -WhatIf
```

---

### `Test-DuckDbLinkedServer`

Checks every layer of the DuckDB linked server setup and reports which ones pass.

Returns one object per check, in dependency order, so the first failure points at the layer
that is broken:

- Driver            - the ODBC driver is registered and its DLL exists
- Dsn               - the System DSN exists
- DirectQuery       - DuckDB answers through the DSN, without SQL Server
- Extension         - the named extensions are installed where the DSN looks for them
- InProcessProvider - MSDASQL AllowInProcess is 1 on the instance
- LinkedServer      - the linked server exists and points at this DSN
- OpenQuery         - a query through OPENQUERY returns the DuckDB version
- RemoteRead        - only with -ParquetUri: a row count from that location through OPENQUERY

Status is 'Passed', 'Failed' or 'Skipped'. Passed is false only for 'Failed'. DirectQuery and
Extension are 'Skipped' when the DSN uses a database file that SQL Server currently holds
open, because the file cannot be opened a second time.

Nothing is changed, and elevation is not needed.

| Parameter | Description |
|---|---|
| `-LinkedServer` | Name of the linked server in SQL Server. Default 'DUCKDB'. Must be a plain identifier (letters, digits, _ $ #). |
| `-DsnName` | System DSN the linked server should be using. Default 'DuckDB'. |
| `-DriverName` | Name the driver is registered under in ODBC. Default 'DuckDB Driver'. Change it only to keep two driver versions side by side. |
| `-Extension` | Extensions that must be installed. Default 'httpfs'. |
| `-ParquetUri` | An http(s):// or s3:// Parquet location to count rows from through OPENQUERY. Globs such as 's3://bucket/data/*.parquet' work. |
| `-SqlInstance` | SQL Server instance to connect to, written as you would for sqlcmd: 'localhost' (default), 'SQL01', 'SQL01\REPORTING' or 'tcp:sql01.corp,1433'. |
| `-SqlCredential` | A SQL Server login to connect with (SQL authentication). Omit it to use Windows authentication as the current user. |
| `-TrustServerCertificate` | Accept the server's TLS certificate without validating it. Needed when SQL Server uses its self-generated certificate, which is the default for a new instance. |

**Returns:** One object per check with Check, Status, Passed and Detail.

Health check of the default setup.

```powershell
Test-DuckDbLinkedServer -TrustServerCertificate
```

```
Check             Status Detail
-----             ------ ------
Driver            Passed C:\duckdb\duckdb_odbc.dll
Dsn               Passed Database=:memory:; memory_limit=8047MB; threads=8
DirectQuery       Passed DuckDB v2.0.1 via DSN
Extension         Passed httpfs
InProcessProvider Passed MSDASQL AllowInProcess = 1
LinkedServer      Passed DSN=DuckDB; logins=*
OpenQuery         Passed DuckDB v2.0.1 via OPENQUERY
```

Also require the aws extension and prove that SQL Server can read from S3.

```powershell
Test-DuckDbLinkedServer -TrustServerCertificate -Extension httpfs, aws -ParquetUri 's3://reports-bucket/data/*.parquet'
```

What a mismatch looks like: the linked server works, but it uses a different DSN from the one being checked. Pass -DsnName DuckDB_S3 to check that one.

```powershell
Test-DuckDbLinkedServer -TrustServerCertificate
```

```
Check             Status Detail
-----             ------ ------
Driver            Passed C:\duckdb\duckdb_odbc.dll
Dsn               Failed System DSN 'DuckDB' does not exist.
DirectQuery       Failed [Microsoft][ODBC Driver Manager] Data source name not found and no default driver specified
Extension         Failed [Microsoft][ODBC Driver Manager] Data source name not found and no default driver specified
InProcessProvider Passed MSDASQL AllowInProcess = 1
LinkedServer      Failed Linked server points at DSN 'DuckDB_S3', expected 'DuckDB'.
OpenQuery         Passed DuckDB v2.0.1 via OPENQUERY
```

Use in a deployment script or monitoring job: fail when any check fails.

```powershell
if (Test-DuckDbLinkedServer -TrustServerCertificate | Where-Object Status -eq 'Failed') { throw 'DuckDB linked server is unhealthy' }
```

---

### `Invoke-DuckDbQuery`

Runs a query directly against DuckDB through the ODBC driver, without SQL Server.

Useful for checking a file or a query before putting it in T-SQL, for telling a DuckDB problem
apart from a linked-server problem, and for scripts that want DuckDB with no SQL Server
involved.

Two ways to connect:

- -DsnName: connect exactly as SQL Server does, with the same memory limit, extensions and
  secrets. Use this to reproduce what OPENQUERY will see.
- -Database (default ':memory:'): open an in-memory or file database with the driver's own
  defaults, optionally adjusted with -Setting.

Each call opens a new connection, runs one statement and closes it. Tables created in
':memory:' do not survive to the next call.

Rows come back as objects with one property per column; NULL becomes $null. Use
-As DataTable for large results or when you need column types.

Running a query loads duckdb_odbc.dll into the PowerShell session, which then holds the file
until the session ends. Upgrade the driver from a new session.

| Parameter | Description |
|---|---|
| `-Query` | The DuckDB SQL statement to run. Accepts pipeline input. |
| `-DsnName` | System DSN to connect through, for example 'DuckDB'. |
| `-Database` | ':memory:' (default) or the path of a DuckDB database file. Not used with -DsnName. |
| `-DriverName` | Name the driver is registered under in ODBC. Default 'DuckDB Driver'. Change it only to keep two driver versions side by side. Not used with -DsnName. |
| `-Setting` | DuckDB settings for this connection, as a hashtable, for example @{ threads = 2; memory_limit = '1GB' }. |
| `-As` | 'PSObject' (default) returns one object per row. 'DataTable' returns a single System.Data.DataTable. |

**Returns:** One object per row, or a single System.Data.DataTable with -As DataTable.

**Notes:** Elevation is not needed. Errors carry DuckDB's own message.

Simplest check that the driver works.

```powershell
Invoke-DuckDbQuery 'SELECT version() AS v'
```

```
v
-
v2.0.1
```

Read a remote Parquet file with the DSN's settings and extensions.

```powershell
Invoke-DuckDbQuery -DsnName DuckDB -Query "SELECT COUNT(*) AS n FROM read_parquet('http://blobs.duckdb.org/train_services.parquet')"
```

```
     n
     -
380959
```

List a file's columns and types before writing the OPENQUERY that uses them.

```powershell
Invoke-DuckDbQuery "DESCRIBE SELECT * FROM read_parquet('s3://reports-bucket/data/*.parquet')" -DsnName DuckDB | Format-Table column_name, column_type
```

Rows are ordinary objects, so they can be piped to Export-Csv, Where-Object, ConvertTo-Json and so on.

```powershell
Invoke-DuckDbQuery "SELECT type, COUNT(*) AS stops FROM read_parquet('http://blobs.duckdb.org/train_services.parquet') GROUP BY type ORDER BY stops DESC" | Export-Csv stops.csv -NoTypeInformation
```

Open a database file read-only and list its tables.

```powershell
Invoke-DuckDbQuery -Database D:\duckdb-data\lake.duckdb -Setting @{ access_mode = 'read_only' } -Query 'SHOW TABLES'
```

---

### `Invoke-DuckDbLinkedServerQuery`

Runs a DuckDB query through SQL Server's linked server, using OPENQUERY.

Sends SELECT * FROM OPENQUERY(&lt;linked server&gt;, '&lt;query&gt;') to SQL Server and returns the rows.
Write the query as plain DuckDB SQL: single quotes are doubled for you.

This is the same path T-SQL written by users takes, so it tests the whole chain: SQL Server
login mapping, MSDASQL, the DSN, the driver running inside sqlservr.exe, and the service
account's file and network access.

Limits that come from OPENQUERY:

- The pass-through query can be at most 8,000 characters.
- The query must return a result set. For statements that do not, use EXEC ('...') AT the
  linked server from T-SQL, with RPC enabled.
- BOOLEAN columns fail with "SQLGetData TargetValuePtr size is insufficient". Cast them, for
  example flag::INT or flag::VARCHAR.

| Parameter | Description |
|---|---|
| `-Query` | The DuckDB SQL to run. Accepts pipeline input. |
| `-LinkedServer` | Name of the linked server in SQL Server. Default 'DUCKDB'. Must be a plain identifier (letters, digits, _ $ #). |
| `-SqlInstance` | SQL Server instance to connect to, written as you would for sqlcmd: 'localhost' (default), 'SQL01', 'SQL01\REPORTING' or 'tcp:sql01.corp,1433'. |
| `-SqlCredential` | A SQL Server login to connect with (SQL authentication). Omit it to use Windows authentication as the current user. |
| `-TrustServerCertificate` | Accept the server's TLS certificate without validating it. Needed when SQL Server uses its self-generated certificate, which is the default for a new instance. |
| `-QueryTimeout` | Seconds to wait for the query before giving up. Default 0, which waits indefinitely. |
| `-As` | 'PSObject' (default) returns one object per row. 'DataTable' returns a single System.Data.DataTable. |

**Returns:** One object per row, or a single System.Data.DataTable with -As DataTable.

**Notes:** Elevation is not needed. The connecting login must be allowed to use the linked server.

Smallest end-to-end check.

```powershell
Invoke-DuckDbLinkedServerQuery 'SELECT version() AS v' -TrustServerCertificate
```

```
v
-
v2.0.1
```

Aggregate a remote Parquet file inside DuckDB; only the summary rows cross into SQL Server.

```powershell
Invoke-DuckDbLinkedServerQuery -TrustServerCertificate -Query "SELECT type AS train_type, COUNT(DISTINCT service_id) AS services FROM read_parquet('http://blobs.duckdb.org/train_services.parquet') GROUP BY type ORDER BY services DESC LIMIT 3"
```

See the settings DuckDB is running with inside SQL Server. The BOOLEAN setting is cast so it can cross OPENQUERY.

```powershell
Invoke-DuckDbLinkedServerQuery -TrustServerCertificate -Query "SELECT current_setting('memory_limit') AS memory_limit, current_setting('threads') AS threads, current_setting('autoinstall_known_extensions')::VARCHAR AS autoinstall"
```

```
memory_limit threads autoinstall
------------ ------- -----------
7.4 GiB            8 false
```

Named instance, named linked server, SQL authentication, and a two-minute timeout.

```powershell
Invoke-DuckDbLinkedServerQuery -SqlInstance 'SQL01\REPORTING' -LinkedServer DUCKDB_LAKE -SqlCredential (Get-Credential) -QueryTimeout 120 -Query 'SELECT COUNT(*) AS n FROM sales'
```

---

### `Install-DuckDbOdbcDriver`

Installs or upgrades the DuckDB ODBC driver and registers it with Windows.

Downloads a duckdb/duckdb-odbc release, or takes a local copy of the zip for hosts without
internet access, verifies its SHA-256, copies the driver into -InstallPath and writes the
64-bit ODBC driver registration.

Safe to re-run. A pinned version that is already installed returns immediately without
downloading. Otherwise the downloaded DLL is compared with the installed one and files are
copied only when they differ. The output's Changed property says whether anything was done.

Verification: for versions this module knows (currently v2.0.1.0) the zip must match the
recorded SHA-256. For any other version, or 'latest', pass -Sha256 yourself; without it the
install proceeds with a warning that shows the hash.

SQL Server loads the driver into its own process, so the DLL cannot be replaced while the
service is running. Pass -SqlInstance with -RestartSqlService to have the service (and any
running dependents such as SQL Server Agent) stopped and started around the file copy.
Without those, the command stops with an error and changes nothing.

| Parameter | Description |
|---|---|
| `-Version` | duckdb-odbc release tag such as 'v2.0.1.0', or 'latest'. The tag is the DuckDB engine version plus a driver patch number, so v2.0.1.0 ships DuckDB v2.0.1. Default 'v2.0.1.0'. |
| `-SourcePath` | Path of a local or UNC copy of duckdb_odbc-windows-amd64.zip. Nothing is downloaded. |
| `-Sha256` | Expected SHA-256 of the zip (64 hex characters). The install stops if it does not match. |
| `-InstallPath` | Folder that holds the driver. Default 'C:\duckdb'. |
| `-DriverName` | Name the driver is registered under in ODBC. Default 'DuckDB Driver'. Change it only to keep two driver versions side by side. |
| `-SqlInstance` | Instance whose service should be restarted when -RestartSqlService is used, for example 'localhost' or 'SQL01\REPORTING'. |
| `-RestartSqlService` | Stop and start the SQL Server service if the driver file is in use. Requires -SqlInstance. |
| `-Force` | Copy the files and rewrite the registration even when the installed driver already matches. |

**Returns:** An object with DriverName, DriverPath, InstallPath, FileExists, EngineVersion and Changed.

**Notes:** Requires elevation. A PowerShell session that has run DuckDB queries holds the DLL too; upgrade from a new session.

Download, verify and install the default version to C:\duckdb.

```powershell
Install-DuckDbOdbcDriver
```

```
DriverName    : DuckDB Driver
DriverPath    : C:\duckdb\duckdb_odbc.dll
InstallPath   : C:\duckdb
FileExists    : True
EngineVersion : v2.0.1
Changed       : True
```

Install from a local copy. A zip that is byte-identical to a known release is accepted; anything else needs -Sha256 or produces a warning.

```powershell
Install-DuckDbOdbcDriver -SourcePath \\fileserver\software\duckdb_odbc-windows-amd64.zip
```

Upgrade on a running server. SQL Server is restarted only if the file has to be replaced.

```powershell
Install-DuckDbOdbcDriver -Version v2.0.1.0 -SqlInstance localhost -RestartSqlService
```

Install a version this module has no recorded hash for, supplying the hash from the release page.

```powershell
Install-DuckDbOdbcDriver -Version v2.1.0.0 -Sha256 0f3c...e9a1
```

Re-running against an up-to-date host does nothing and reports Changed = False.

```powershell
(Install-DuckDbOdbcDriver).Changed
```

```
False
```

---

### `Uninstall-DuckDbOdbcDriver`

Removes the DuckDB ODBC driver registration, and optionally its files.

Always removes the driver's ODBC registry entries. With -RemoveFiles it also deletes the
driver binaries (duckdb_odbc.dll, duckdb_odbc_setup.dll, odbc_install.exe) and the
'extensions' and 'temp' folders under the install path, and removes the install folder itself
if nothing else is left in it.

Database files and the 'secrets' folder are never deleted.

Remove linked servers and DSNs that use the driver first; Uninstall-DuckDbLinkedServer does
all three in the right order.

| Parameter | Description |
|---|---|
| `-DriverName` | Name the driver is registered under in ODBC. Default 'DuckDB Driver'. Change it only to keep two driver versions side by side. |
| `-RemoveFiles` | Also delete the driver binaries, extensions and temp files. A file SQL Server still has loaded produces a warning and is left for you to delete after the service restarts. |

**Returns:** None.

**Notes:** Requires elevation.

Remove the registration after a confirmation prompt. Files stay on disk.

```powershell
Uninstall-DuckDbOdbcDriver
```

Remove the registration and the files without prompting.

```powershell
Uninstall-DuckDbOdbcDriver -RemoveFiles -Confirm:$false
```

Show what would be removed for a side-by-side driver registration.

```powershell
Uninstall-DuckDbOdbcDriver -DriverName 'DuckDB Driver 1.4' -WhatIf
```

---

### `Get-DuckDbOdbcDriver`

Shows the DuckDB ODBC driver registered on this computer and its engine version.

Reads the driver registration from the ODBC registry and asks the driver for its DuckDB
version. Returns nothing when the driver is not registered, so it can be used as a test.

The version is read in a short-lived child process, so calling this does not load the driver
DLL into your session and does not block a later upgrade.

Elevation is not needed.

| Parameter | Description |
|---|---|
| `-DriverName` | Name the driver is registered under in ODBC. Default 'DuckDB Driver'. Change it only to keep two driver versions side by side. |

**Returns:** An object with DriverName, DriverPath, InstallPath, FileExists and EngineVersion, or nothing if the driver is not registered. EngineVersion is empty when the driver cannot be loaded.

Show the installed driver.

```powershell
Get-DuckDbOdbcDriver
```

```
DriverName    : DuckDB Driver
DriverPath    : C:\duckdb\duckdb_odbc.dll
InstallPath   : C:\duckdb
FileExists    : True
EngineVersion : v2.0.1
```

Install only when no driver is registered.

```powershell
if (-not (Get-DuckDbOdbcDriver)) { Install-DuckDbOdbcDriver }
```

Check for a specific engine version in a compliance script.

```powershell
(Get-DuckDbOdbcDriver).EngineVersion -eq 'v2.0.1'
```

```
True
```

---

### `Install-DuckDbExtension`

Installs DuckDB extensions into a shared folder that the SQL Server service can read.

DuckDB stores extensions per engine version, under
&lt;ExtensionDirectory&gt;\&lt;version&gt;\windows_amd64. Installing into a shared folder (rather than a
user profile) lets the SQL Server service account load them, and the DSN created by
Register-DuckDbDsn points at the same folder.

Sources:

- Default: DuckDB's own extension repository.
- -Repository: another repository URL, such as an internal mirror.
- -SourcePath: a folder of &lt;name&gt;.duckdb_extension files, either directly in it or under
  &lt;version&gt;\windows_amd64 as produced by Save-DuckDbOfflineBundle. Nothing is downloaded.

Each extension is loaded once after installing, which proves the file matches this engine
build. An extension already present for the current engine version is skipped unless -Force
is given.

After a driver upgrade the engine version changes, so run this again to install the
extensions for the new version.

| Parameter | Description |
|---|---|
| `-Name` | Extension names. Default 'httpfs'. Common additions: 'aws' (S3 credential chain), 'postgres_scanner', 'sqlite_scanner'. |
| `-ExtensionDirectory` | Shared extension folder. Default 'C:\duckdb\extensions'. Must match the DSN's extension_directory. |
| `-SourcePath` | Folder holding extension files for an offline install. Cannot be combined with -Repository. |
| `-Repository` | Extension repository URL to install from instead of DuckDB's default. |
| `-DriverName` | Name the driver is registered under in ODBC. Default 'DuckDB Driver'. Change it only to keep two driver versions side by side. |
| `-Force` | Reinstall even when the extension is already present for this engine version. |

**Returns:** One object per extension with Name, EngineVersion, Path, Installed and Changed.

**Notes:** Needs write access to the extension folder, which after Grant-DuckDbServiceAccess means an elevated session. Loads the driver DLL into the current session.

Install two extensions from DuckDB's repository.

```powershell
Install-DuckDbExtension -Name httpfs, aws
```

```
Name   EngineVersion Path                                                         Installed Changed
----   ------------- ----                                                         --------- -------
httpfs v2.0.1        C:\duckdb\extensions\v2.0.1\windows_amd64\httpfs.duckdb_exte...      True    True
aws    v2.0.1        C:\duckdb\extensions\v2.0.1\windows_amd64\aws.duckdb_extension      True    True
```

Offline install from a bundle made with Save-DuckDbOfflineBundle.

```powershell
Install-DuckDbExtension -Name httpfs -SourcePath D:\duckdb-bundle\extensions
```

Install from an internal mirror of the extension repository.

```powershell
Install-DuckDbExtension -Name httpfs -Repository 'https://artifacts.corp.example/duckdb-extensions'
```

Replace an extension file that is already installed, for example after a corrupted download.

```powershell
Install-DuckDbExtension -Name httpfs -Force
```

---

### `Save-DuckDbOfflineBundle`

Downloads the driver and extensions into a folder for installing on hosts without internet access.

Run this on a machine that can reach github.com and extensions.duckdb.org. Copy the resulting
folder to the SQL Server host, or to a share or S3 bucket it can read, and install from it
with Install-DuckDbLinkedServer -BundlePath (or the -SourcePath parameters of
Install-DuckDbOdbcDriver and Install-DuckDbExtension).

The bundle contains:

- duckdb_odbc-windows-amd64.zip
- extensions\&lt;engine version&gt;\windows_amd64\&lt;name&gt;.duckdb_extension, uncompressed
- manifest.json with the driver version, engine version and the SHA-256 of every file

The driver zip is verified against the hash recorded in this module, or -Sha256, before the
bundle is written. Neither the DuckDB driver nor elevation is needed on the machine that
builds the bundle.

| Parameter | Description |
|---|---|
| `-Path` | Folder to write the bundle to. Created if it does not exist; existing files are overwritten. |
| `-Version` | duckdb-odbc release tag, such as 'v2.0.1.0'. 'latest' is not accepted, because the extensions must match an exact engine version. Default 'v2.0.1.0'. |
| `-Extension` | Extensions to include. Default 'httpfs'. Only DuckDB core extensions are available from this source. |
| `-Sha256` | Expected SHA-256 of the driver zip, for versions this module has no recorded hash for. |

**Returns:** An object with Path, OdbcVersion, EngineVersion, DriverZip, DriverSha256 and Extensions.

Build a bundle with the driver and two extensions.

```powershell
Save-DuckDbOfflineBundle -Path D:\duckdb-bundle -Extension httpfs, aws
```

```
Path          : D:\duckdb-bundle
OdbcVersion   : v2.0.1.0
EngineVersion : v2.0.1
DriverZip     : D:\duckdb-bundle\duckdb_odbc-windows-amd64.zip
DriverSha256  : 75a216dd175cbad31f308448974149d29cba204ae6f54121ee357958c76b3ddf
Extensions    : {httpfs, aws}
```

Build a bundle and publish it to a bucket that EC2 instances can read during provisioning.

```powershell
Save-DuckDbOfflineBundle -Path .\bundle; aws s3 sync .\bundle s3://corp-software/duckdb/v2.0.1.0/
```

List the bundled files and their SHA-256 hashes.

```powershell
Get-Content D:\duckdb-bundle\manifest.json | ConvertFrom-Json | Select-Object -ExpandProperty files
```

---

### `Register-DuckDbDsn`

Creates or updates the System DSN that SQL Server uses to reach DuckDB.

Writes a 64-bit System DSN. Every value in the DSN other than Driver and Database is handed
to DuckDB as a configuration setting when a connection opens, so the DSN is where DuckDB is
configured for SQL Server.

The defaults are chosen for running inside the SQL Server process:

- memory_limit                 - a quarter of physical memory (DuckDB's own default is 80%)
- threads                      - half the logical processors, at most 8
- autoinstall_known_extensions - false, so the service never downloads code at query time
- autoload_known_extensions    - true, so installed extensions load when a query needs them
- extension_directory, secret_directory, temp_directory - under the install path

The DSN is declarative: values not produced by this call are removed, so the registry always
matches the parameters you passed. Safe to re-run; Changed reports whether anything was written.

SQL Server reads the DSN when it first loads DuckDB and keeps that instance. Changes to an
existing DSN take effect after the SQL Server service is restarted, and the command warns
when that applies.

| Parameter | Description |
|---|---|
| `-Name` | Name of the System DSN. Default 'DuckDB'. At most 32 characters. |
| `-DriverName` | Name the driver is registered under in ODBC. Default 'DuckDB Driver'. Change it only to keep two driver versions side by side. |
| `-InstallPath` | Folder that holds the driver. Default: the folder of the registered driver DLL. The extension, secret and temp folders default to subfolders of it. |
| `-Database` | ':memory:' (default) or the path of a DuckDB database file. A file is locked exclusively by the SQL Server process while it is open; add -Setting @{ access_mode = 'read_only' } to share it with other processes. |
| `-ExtensionDirectory` | Where DuckDB looks for extensions. Default '&lt;InstallPath&gt;\extensions'. |
| `-SecretDirectory` | Where DuckDB looks for persistent secrets. Default '&lt;InstallPath&gt;\secrets'. |
| `-TempDirectory` | Where DuckDB spills data that does not fit in memory. Default '&lt;InstallPath&gt;\temp'. |
| `-MemoryLimit` | DuckDB memory_limit, for example '8GB' or '4096MB'. Default: a quarter of physical memory. |
| `-Threads` | DuckDB thread count. Default: half the logical processors, at most 8. |
| `-AllowExtensionAutoInstall` | Let DuckDB download a missing known extension at query time. Off by default. |
| `-Setting` | Additional DuckDB settings as a hashtable, for example @{ access_mode = 'read_only'; http_timeout = 60 }. They override the defaults above. DuckDB silently ignores a name it does not recognise, so check the spelling. |

**Returns:** An object with Name, DriverName, InstallPath, Database, ExtensionDirectory, SecretDirectory, TempDirectory, Settings (the values written) and Changed.

**Notes:** Requires elevation.

Create the default DSN.

```powershell
Register-DuckDbDsn
```

```
Name               : DuckDB
DriverName         : DuckDB Driver
InstallPath        : C:\duckdb
Database           : :memory:
ExtensionDirectory : C:\duckdb\extensions
SecretDirectory    : C:\duckdb\secrets
TempDirectory      : C:\duckdb\temp
Settings           : {Driver, Database, extension_directory, secret_directory...}
Changed            : True
```

Set explicit resource limits. Restart SQL Server afterwards if the DSN already existed.

```powershell
Register-DuckDbDsn -MemoryLimit 8GB -Threads 4
```

A second DSN that opens a database file read-only, so other processes can open it at the same time. Pair it with its own linked server: New-DuckDbLinkedServer -Name DUCKDB_LAKE -DsnName DuckDB_Lake.

```powershell
Register-DuckDbDsn -Name DuckDB_Lake -Database D:\duckdb-data\lake.duckdb -Setting @{ access_mode = 'read_only' }
```

Confirm the settings DuckDB actually applies for this DSN.

```powershell
Invoke-DuckDbQuery -DsnName DuckDB -Query "SELECT current_setting('memory_limit') AS memory_limit, current_setting('threads') AS threads"
```

```
memory_limit threads
------------ -------
7.4 GiB            8
```

---

### `Get-DuckDbDsn`

Shows the settings stored in a DuckDB System DSN.

Reads the DSN from the 64-bit ODBC registry. Returns nothing when the DSN does not exist, so
it can be used as a test. Elevation is not needed.

| Parameter | Description |
|---|---|
| `-Name` | Name of the System DSN. Default 'DuckDB'. |

**Returns:** An object with Name, DriverName and Settings (an ordered dictionary), or nothing if the DSN does not exist.

Show everything stored in the default DSN.

```powershell
(Get-DuckDbDsn).Settings
```

```
Name                         Value
----                         -----
autoinstall_known_extensions false
autoload_known_extensions    true
Database                     :memory:
Driver                       C:\duckdb\duckdb_odbc.dll
extension_directory          C:\duckdb\extensions
memory_limit                 8047MB
secret_directory             C:\duckdb\secrets
temp_directory               C:\duckdb\temp
threads                      8
```

Read one value from a named DSN.

```powershell
(Get-DuckDbDsn -Name DuckDB_Lake).Settings['Database']
```

```
D:\duckdb-data\lake.duckdb
```

Create the DSN only when it is missing.

```powershell
if (-not (Get-DuckDbDsn)) { Register-DuckDbDsn }
```

---

### `Unregister-DuckDbDsn`

Removes a DuckDB System DSN.

Deletes the DSN from the 64-bit ODBC registry. Does nothing if the DSN does not exist.

A linked server that points at the DSN stops working, so drop or re-point the linked server
first. Files on disk are not touched.

| Parameter | Description |
|---|---|
| `-Name` | Name of the System DSN. Default 'DuckDB'. |

**Returns:** None.

**Notes:** Requires elevation.

Remove the default DSN.

```powershell
Unregister-DuckDbDsn
```

Remove the DSN created by the older scripts in this repository, after moving the linked server to the new one.

```powershell
Unregister-DuckDbDsn -Name DuckDB_S3
```

Show what would be removed.

```powershell
Unregister-DuckDbDsn -Name DuckDB_Lake -WhatIf
```

---

### `Grant-DuckDbServiceAccess`

Sets file permissions so the SQL Server service account can use DuckDB, and nobody unprivileged can change it.

The driver DLL runs inside sqlservr.exe, so anyone who can overwrite it can run code as the
SQL Server service. Folders created directly under C:\ let every authenticated user modify
their contents by default, so this function replaces the inherited permissions on the install
path with:

- Administrators and SYSTEM: full control
- Users and the SQL Server service account: read and execute

and then, below it:

- temp directory: modify for the service account, for spill files
- secrets directory: Administrators and SYSTEM, plus read for the service account only,
  because DuckDB stores persistent secrets unencrypted
- any -WritablePath: modify for the service account

Pass -PreserveInheritance to add the service account's permissions without removing the
inherited ones.

The account is read from the local SQL Server service for -SqlInstance, which covers virtual
accounts (NT Service\MSSQLSERVER), domain accounts and gMSAs. Pass -Account to name one
explicitly, for example when the service does not exist yet.

After this runs, installing extensions or creating secrets needs an elevated session.

| Parameter | Description |
|---|---|
| `-SqlInstance` | Local instance whose service account should get access: 'localhost' (default) for the default instance, or 'SERVER\INSTANCE' for a named one. |
| `-Account` | Account to grant access to, instead of looking up the service. Use the form 'DOMAIN\name', and end a gMSA name with $. |
| `-InstallPath` | Folder that holds the driver. Default 'C:\duckdb'. |
| `-TempDirectory` | DuckDB temp folder. Default '&lt;InstallPath&gt;\temp'. Created if missing. |
| `-SecretDirectory` | DuckDB secrets folder. Default '&lt;InstallPath&gt;\secrets'. Created if missing. |
| `-WritablePath` | Additional folders the service account may modify, for example one that holds a database file opened read-write. |
| `-PreserveInheritance` | Keep the install path's inherited permissions and only add read and execute for the service account. |

**Returns:** An object with Account and Granted (a list of what was applied).

**Notes:** Requires elevation. Permissions are re-applied on every run.

Lock down C:\duckdb for the default instance's service account.

```powershell
Grant-DuckDbServiceAccess
```

```
Account : NT Service\MSSQLSERVER
Granted : {RX  C:\duckdb (inheritance removed), M   C:\duckdb\temp, R   C:\duckdb\secrets (inheritance removed)}
```

Named instance, plus modify rights on a data folder for a read-write database file.

```powershell
Grant-DuckDbServiceAccess -SqlInstance 'SQL01\REPORTING' -WritablePath D:\duckdb-data
```

Grant access to a gMSA by name and leave the folder's existing permissions in place.

```powershell
Grant-DuckDbServiceAccess -Account 'CONTOSO\svc-sql$' -PreserveInheritance
```

Inspect the result.

```powershell
icacls C:\duckdb
```

```
C:\duckdb NT SERVICE\MSSQLSERVER:(OI)(CI)(RX)
          BUILTIN\Users:(OI)(CI)(RX)
          NT AUTHORITY\SYSTEM:(OI)(CI)(F)
          BUILTIN\Administrators:(OI)(CI)(F)
```

---

### `Enable-DuckDbInProcessProvider`

Sets AllowInProcess on the MSDASQL provider so SQL Server can load the DuckDB ODBC driver.

SQL Server reaches ODBC drivers through the MSDASQL OLE DB provider. The DuckDB driver has to
be loaded inside the SQL Server process, which MSDASQL only allows when its AllowInProcess
option is 1. Without it, queries against the linked server fail with "Cannot initialize the
data source object".

The option is set with sp_MSset_oledb_prop and applies to every linked server on the instance
that uses MSDASQL, not only DuckDB.

Safe to re-run: the current value is read first and nothing is written if it is already 1.

| Parameter | Description |
|---|---|
| `-SqlInstance` | SQL Server instance to connect to, written as you would for sqlcmd: 'localhost' (default), 'SQL01', 'SQL01\REPORTING' or 'tcp:sql01.corp,1433'. |
| `-SqlCredential` | A SQL Server login to connect with (SQL authentication). Omit it to use Windows authentication as the current user. |
| `-TrustServerCertificate` | Accept the server's TLS certificate without validating it. Needed when SQL Server uses its self-generated certificate, which is the default for a new instance. |

**Returns:** An object with SqlInstance, Provider, AllowInProcess and Changed.

**Notes:** Requires sysadmin on the instance. Elevation is not needed.

Enable it on the local default instance.

```powershell
Enable-DuckDbInProcessProvider -TrustServerCertificate
```

```
SqlInstance Provider AllowInProcess Changed
----------- -------- -------------- -------
localhost   MSDASQL            True    True
```

Named instance with a trusted certificate.

```powershell
Enable-DuckDbInProcessProvider -SqlInstance 'SQL01\REPORTING'
```

Show whether a change would be made.

```powershell
Enable-DuckDbInProcessProvider -TrustServerCertificate -WhatIf
```

---

### `Get-DuckDbInProcessProvider`

Reports whether the MSDASQL provider is allowed to load in-process on a SQL Server instance.

Reads the provider's AllowInProcess option from the instance's registry through
xp_instance_regread. Changes nothing.

| Parameter | Description |
|---|---|
| `-SqlInstance` | SQL Server instance to connect to, written as you would for sqlcmd: 'localhost' (default), 'SQL01', 'SQL01\REPORTING' or 'tcp:sql01.corp,1433'. |
| `-SqlCredential` | A SQL Server login to connect with (SQL authentication). Omit it to use Windows authentication as the current user. |
| `-TrustServerCertificate` | Accept the server's TLS certificate without validating it. Needed when SQL Server uses its self-generated certificate, which is the default for a new instance. |

**Returns:** An object with SqlInstance, Provider and AllowInProcess.

Check the local default instance.

```powershell
Get-DuckDbInProcessProvider -TrustServerCertificate
```

```
SqlInstance Provider AllowInProcess
----------- -------- --------------
localhost   MSDASQL            True
```

Read just the flag for a named instance.

```powershell
(Get-DuckDbInProcessProvider -SqlInstance 'SQL01\REPORTING').AllowInProcess
```

```
False
```

Compare the setting across the nodes of an availability group.

```powershell
'SQL01', 'SQL02' | ForEach-Object { Get-DuckDbInProcessProvider -SqlInstance $_ }
```

---

### `New-DuckDbLinkedServer`

Creates the SQL Server linked server that points at a DuckDB System DSN.

Creates a linked server that uses the MSDASQL provider with the DSN as its data source,
enables data access, and sets the login mappings.

Who can use it: anyone allowed to use the linked server can run arbitrary DuckDB SQL as the
SQL Server service account, which includes reading local files and making outbound HTTP
requests. By default SQL Server maps every login on the instance. Pass -AllowedLogin to remove
that default mapping and allow only the logins you name; everyone else gets "Access to the
remote server is denied because no login-mapping exists".

Safe to re-run: when the linked server already exists with the same DSN, RPC setting and
logins, nothing is changed. When it exists with different settings the command stops; pass
-Force to drop and recreate it.

| Parameter | Description |
|---|---|
| `-Name` | Name of the linked server in SQL Server. Default 'DUCKDB'. Must be a plain identifier (letters, digits, _ $ #). |
| `-DsnName` | System DSN the linked server connects through. Default 'DuckDB'. |
| `-AllowedLogin` | Logins permitted to use the linked server. Windows logins and groups ('CONTOSO\bi-readers') and SQL logins ('etl_svc') both work. Each must already exist on the instance, or be a Windows account that can connect through a group. |
| `-EnableRpcOut` | Turn on the 'rpc' and 'rpc out' options, which allows EXEC ('...') AT the linked server. That is needed for DuckDB statements that return no rows, such as CREATE VIEW, COPY or ATTACH. OPENQUERY does not need it. |
| `-Force` | Drop and recreate the linked server when it exists with different settings. |
| `-SqlInstance` | SQL Server instance to connect to, written as you would for sqlcmd: 'localhost' (default), 'SQL01', 'SQL01\REPORTING' or 'tcp:sql01.corp,1433'. |
| `-SqlCredential` | A SQL Server login to connect with (SQL authentication). Omit it to use Windows authentication as the current user. |
| `-TrustServerCertificate` | Accept the server's TLS certificate without validating it. Needed when SQL Server uses its self-generated certificate, which is the default for a new instance. |

**Returns:** An object with SqlInstance, Name, Provider, DsnName, DataAccess, RpcOut, Logins and Changed.

**Notes:** Requires sysadmin on the instance. Elevation is not needed.

Create the default linked server. Logins '*' means every login may use it.

```powershell
New-DuckDbLinkedServer -TrustServerCertificate
```

```
SqlInstance : localhost
Name        : DUCKDB
Provider    : MSDASQL
DsnName     : DuckDB
DataAccess  : True
RpcOut      : False
Logins      : {*}
Changed     : True
```

Recreate the linked server so that only one Windows group and one SQL login can use it.

```powershell
New-DuckDbLinkedServer -AllowedLogin 'CONTOSO\bi-readers', 'etl_svc' -Force -TrustServerCertificate
```

A second linked server on its own DSN, with RPC enabled so T-SQL can run: EXEC ('CREATE VIEW v AS SELECT ...') AT DUCKDB_LAKE.

```powershell
New-DuckDbLinkedServer -Name DUCKDB_LAKE -DsnName DuckDB_Lake -EnableRpcOut -TrustServerCertificate
```

An existing linked server with different settings is never replaced silently.

```powershell
New-DuckDbLinkedServer -TrustServerCertificate
```

```
New-DuckDbLinkedServer: Linked server 'DUCKDB' already exists on localhost with different settings (DSN 'DuckDB_S3', RPC out True, logins: *). Pass -Force to drop and recreate it.
```

---

### `Get-DuckDbLinkedServer`

Shows a linked server's definition and which logins may use it.

Reads sys.servers and sys.linked_logins. Returns nothing when the linked server does not
exist, so it can be used as a test. Changes nothing.

In the Logins list, '*' is SQL Server's default mapping, meaning every login on the instance
may use the linked server.

| Parameter | Description |
|---|---|
| `-Name` | Name of the linked server in SQL Server. Default 'DUCKDB'. Must be a plain identifier (letters, digits, _ $ #). |
| `-SqlInstance` | SQL Server instance to connect to, written as you would for sqlcmd: 'localhost' (default), 'SQL01', 'SQL01\REPORTING' or 'tcp:sql01.corp,1433'. |
| `-SqlCredential` | A SQL Server login to connect with (SQL authentication). Omit it to use Windows authentication as the current user. |
| `-TrustServerCertificate` | Accept the server's TLS certificate without validating it. Needed when SQL Server uses its self-generated certificate, which is the default for a new instance. |

**Returns:** An object with SqlInstance, Name, Provider, DsnName, DataAccess, RpcOut and Logins, or nothing if it does not exist.

Show the default linked server; here it is limited to two logins.

```powershell
Get-DuckDbLinkedServer -TrustServerCertificate
```

```
SqlInstance : localhost
Name        : DUCKDB
Provider    : MSDASQL
DsnName     : DuckDB
DataAccess  : True
RpcOut      : False
Logins      : {CONTOSO\bi-readers, etl_svc}
```

Audit check for an unrestricted linked server.

```powershell
if ((Get-DuckDbLinkedServer -TrustServerCertificate).Logins -contains '*') { Write-Warning 'DUCKDB is open to every login' }
```

A named linked server on a named instance.

```powershell
Get-DuckDbLinkedServer -Name DUCKDB_LAKE -SqlInstance 'SQL01\REPORTING'
```

---

### `Remove-DuckDbLinkedServer`

Drops the DuckDB linked server and its login mappings.

Runs sp_dropserver with 'droplogins'. Does nothing if the linked server does not exist.

T-SQL that references the linked server (views, procedures, jobs) will fail afterwards. The
DSN, the driver and files on disk are not touched.

The command asks for confirmation. Pass -Confirm:$false to run it unattended.

| Parameter | Description |
|---|---|
| `-Name` | Name of the linked server in SQL Server. Default 'DUCKDB'. Must be a plain identifier (letters, digits, _ $ #). |
| `-SqlInstance` | SQL Server instance to connect to, written as you would for sqlcmd: 'localhost' (default), 'SQL01', 'SQL01\REPORTING' or 'tcp:sql01.corp,1433'. |
| `-SqlCredential` | A SQL Server login to connect with (SQL authentication). Omit it to use Windows authentication as the current user. |
| `-TrustServerCertificate` | Accept the server's TLS certificate without validating it. Needed when SQL Server uses its self-generated certificate, which is the default for a new instance. |

**Returns:** None.

**Notes:** Requires sysadmin on the instance.

Drop the default linked server after a confirmation prompt.

```powershell
Remove-DuckDbLinkedServer -TrustServerCertificate
```

Drop a named linked server without prompting.

```powershell
Remove-DuckDbLinkedServer -Name DUCKDB_LAKE -TrustServerCertificate -Confirm:$false
```

Show what would be dropped.

```powershell
Remove-DuckDbLinkedServer -TrustServerCertificate -WhatIf
```

---

### `New-DuckDbS3Secret`

Creates or replaces a persistent DuckDB S3 secret that the SQL Server service can use.

Writes the secret into the secrets folder the DSN points at, so queries run by SQL Server
find it. DuckDB picks the secret for an s3:// URL automatically; with several secrets, the one
whose -Scope matches the URL most closely wins.

Two modes:

- Credential chain (default). DuckDB's aws extension finds credentials the way the AWS SDK
  does. On EC2 this picks up the instance role, so there are no keys for you to store or
  rotate. DuckDB validates the chain when the secret is created, so this fails on a host
  where no AWS credentials are available.
- Static keys. Pass -Credential with the access key ID as the user name and the secret
  access key as the password.

DuckDB stores persistent secrets unencrypted on disk. Run Grant-DuckDbServiceAccess so the
secrets folder is readable only by Administrators, SYSTEM and the service account.

Needs the httpfs extension, and aws for the credential chain, installed in the extension
folder. An existing secret with the same name is replaced.

| Parameter | Description |
|---|---|
| `-Name` | Name of the secret. Default 'aws_s3'. Letters, digits and underscores. |
| `-Credential` | Static keys: user name = access key ID, password = secret access key. Selects static-key mode. |
| `-Chain` | Restrict the credential chain to specific providers, separated by semicolons, for example 'instance' or 'env;config'. Default: DuckDB's standard chain. |
| `-RefreshAuto` | Add REFRESH auto to the secret, which asks DuckDB to fetch new credentials when temporary ones expire. |
| `-Region` | AWS region of the bucket, for example 'us-east-1'. |
| `-Scope` | Limit the secret to a bucket or prefix, for example 's3://reports-bucket/'. Include the trailing slash: DuckDB 2.0.1 and later match scopes on whole path segments. |
| `-Endpoint` | Custom S3 endpoint host for S3-compatible storage or a VPC endpoint. |
| `-InstallPath` | Install folder; the secrets and extension folders default to subfolders of it. Default 'C:\duckdb'. |
| `-SecretDirectory` | Where to write the secret. Default '&lt;InstallPath&gt;\secrets'. Must match the DSN's secret_directory. |
| `-ExtensionDirectory` | Where the httpfs and aws extensions are installed. Default '&lt;InstallPath&gt;\extensions'. |
| `-DriverName` | Name the driver is registered under in ODBC. Default 'DuckDB Driver'. Change it only to keep two driver versions side by side. |

**Returns:** An object with Name, Type, Provider, Scope and SecretDirectory. The key values are not returned.

**Notes:** Needs write access to the secrets folder, which after Grant-DuckDbServiceAccess means an elevated session. The credential-chain mode could not be exercised on EC2 during development; the static-key mode was tested end to end.

On EC2: use the instance role for every bucket.

```powershell
New-DuckDbS3Secret -Region us-east-1
```

```
Name            : aws_s3
Type            : s3
Provider        : credential_chain
Scope           :
SecretDirectory : C:\duckdb\secrets
```

Static keys that apply to one bucket only. Enter the access key ID as the user name and the secret access key as the password.

```powershell
New-DuckDbS3Secret -Name reports -Credential (Get-Credential) -Region eu-west-1 -Scope 's3://reports-bucket/'
```

```
Name            : reports
Type            : s3
Provider        : config
Scope           : s3://reports-bucket/
SecretDirectory : C:\duckdb\secrets
```

Use only the EC2 instance metadata provider, and refresh the temporary credentials automatically.

```powershell
New-DuckDbS3Secret -Name instance_role -Chain instance -RefreshAuto -Region us-east-1
```

Confirm that SQL Server can see the secret. Key values are never returned.

```powershell
Invoke-DuckDbLinkedServerQuery -TrustServerCertificate -Query "SELECT name, provider, scope::VARCHAR AS scope FROM duckdb_secrets() WHERE persistent"
```

```
name    provider scope
----    -------- -----
reports config   ['s3://reports-bucket/']
```

---

### `Remove-DuckDbSecret`

Deletes a persistent DuckDB secret from the secrets folder.

Runs DROP PERSISTENT SECRET IF EXISTS. Does nothing if no secret has that name.

SQL Server keeps the DuckDB instance it has already opened, so a secret that instance has
loaded may stay usable until the SQL Server service restarts.

| Parameter | Description |
|---|---|
| `-Name` | Name of the secret to delete. |
| `-InstallPath` | Install folder; the secrets folder defaults to a subfolder of it. Default 'C:\duckdb'. |
| `-SecretDirectory` | Folder the secret is stored in. Default '&lt;InstallPath&gt;\secrets'. |
| `-DriverName` | Name the driver is registered under in ODBC. Default 'DuckDB Driver'. Change it only to keep two driver versions side by side. |

**Returns:** None.

**Notes:** Needs write access to the secrets folder.

Delete one secret.

```powershell
Remove-DuckDbSecret -Name reports
```

Show what would be deleted.

```powershell
Remove-DuckDbSecret -Name aws_s3 -WhatIf
```

Delete every persistent secret the DSN can see.

```powershell
Invoke-DuckDbQuery -DsnName DuckDB -Query 'SELECT name FROM duckdb_secrets() WHERE persistent' | ForEach-Object { Remove-DuckDbSecret -Name $_.name }
```

---

### `Export-DuckDbSqlDatabase`

Exports every table in a SQL Server database to zstd-compressed Parquet files, as a readable point-in-time copy of the data.

Writes one Parquet file per table, plus a manifest, to

    &lt;Destination&gt;/&lt;Database&gt;/&lt;Label&gt;/&lt;schema&gt;.&lt;table&gt;.parquet
    &lt;Destination&gt;/&lt;Database&gt;/&lt;Label&gt;/_manifest.json
    &lt;Destination&gt;/&lt;Database&gt;/&lt;Label&gt;/_metadata.parquet

The destination can be a local folder, a UNC share, or remote storage such as s3://.

Point in time: by default a SQL Server database snapshot is created first, every table is
read from the snapshot, and the snapshot is dropped at the end. All tables therefore show
the database as it was at one instant, without blocking writers. Pass -NoSnapshot to read
the live database instead, in which case tables are exported one after another and may not
be consistent with each other. A database with a memory-optimized filegroup cannot have a
snapshot and needs -NoSnapshot.

What this is: a supplemental, dated copy of the data, for keeping how a database looked at
month end, before a migration or at any other moment without keeping a duplicate database.
The files are in an open columnar format that DuckDB, Spark, pandas, Power BI and SQL
Server itself (through OPENQUERY) can query in place, usually without needing an index.
It does not replace SQL Server backups: it holds no views, procedures, permissions or
transaction log, and cannot recover to a moment between two exports.

Large tables are read in parallel. DuckDB reads one SQL Server query on one thread, so a
table with at least -ParallelMinimumRows rows is split into up to -Parallel key ranges,
using the statistics of its clustered index or primary key, and each range is read on its
own connection. Such a table is written as a folder of part files,
&lt;schema&gt;.&lt;table&gt;/part-000.parquet and so on, which read_parquet reads together with
&lt;schema&gt;.&lt;table&gt;/*.parquet; the manifest records that path. A table with no usable index,
or whose leading key column is not an integer, string, date or uniqueidentifier, is read
as one stream. Each range is one more query running on SQL Server, so lower -Parallel on a
busy server.

Indexes are deliberately not copied, because they can be rebuilt from the data. Instead
_metadata.parquet holds the T-SQL to recreate each table and its primary key, unique
constraints, indexes and foreign keys: one row per statement with schema_name, table_name,
object_type, object_name, apply_order and definition. Run the statements in apply_order
(tables, clustered indexes, other indexes, foreign keys) to rebuild the structure in SQL
Server. The files record what the data was, not the rules that produced it, so defaults,
check constraints, triggers and computed-column expressions are left out; a computed
column is declared as an ordinary column of its result type. Alias types are written as
their base type, and collations, XML and spatial indexes and partitioning are not
included. It needs SQL Server 2017 or later; on older versions the export still succeeds
with a warning.

Column types are handled as described for Export-DuckDbSqlTable. The work happens in this
PowerShell process; SQL Server only sees ordinary SELECT statements.

Needs the odbc_scanner extension: Install-DuckDbExtension -Name odbc_scanner. A remote
destination also needs httpfs (or azure for az://) and a secret; see New-DuckDbS3Secret.

| Parameter | Description |
|---|---|
| `-Database` | Database to export. |
| `-Destination` | Root folder or URL to export under, for example 'D:\exports', '\\fileserver\exports' or 's3://corp-backups/sql'. |
| `-Label` | Name of the folder for this export, under &lt;Destination&gt;/&lt;Database&gt;. Default: the UTC start time, such as '20261217T044223Z'. |
| `-Include` | Only export tables whose 'schema.table' name matches one of these wildcard patterns, for example 'Sales.*'. |
| `-Exclude` | Skip tables whose 'schema.table' name matches one of these wildcard patterns, for example '*.AuditLog', 'staging.*'. |
| `-NoSnapshot` | Read the live database instead of a database snapshot. Tables may then be inconsistent with each other. |
| `-ContinueOnError` | Keep going when a table fails, and list the failures in the result and the manifest. Without it the export stops at the first failure. |
| `-Parallel` | How many key ranges of a large table to read at once. Default 0, which means 8 or the number of logical processors if that is fewer. Use 1 to read every table as a single stream. |
| `-ParallelMinimumRows` | Tables with fewer rows than this are always read as a single stream. Default 1,000,000. |
| `-NoMetadata` | Do not write _metadata.parquet, the file of T-SQL statements that recreate the tables, keys and indexes. |
| `-CompressionLevel` | zstd compression level, 1 to 22. Default 1, which is the fastest and already compresses well. |
| `-RowGroupSize` | Rows per Parquet row group. Default: DuckDB's own default (122,880). |
| `-SqlInstance` | SQL Server instance to connect to, written as you would for sqlcmd: 'localhost' (default), 'SQL01', 'SQL01\REPORTING' or 'tcp:sql01.corp,1433'. |
| `-SqlCredential` | A SQL Server login to connect with (SQL authentication). Omit it to use Windows authentication as the current user. |
| `-TrustServerCertificate` | Accept the server's TLS certificate without validating it. Needed when SQL Server uses its self-generated certificate, which is the default for a new instance. |
| `-InstallPath` | DuckDB install folder; the extension and secrets folders default to subfolders of it. Default 'C:\duckdb'. |
| `-ExtensionDirectory` | Where the DuckDB extensions are installed. Default '&lt;InstallPath&gt;\extensions'. |
| `-SecretDirectory` | Where DuckDB looks for persistent secrets when the destination is remote. Default '&lt;InstallPath&gt;\secrets'. |
| `-MemoryLimit` | DuckDB memory_limit for this export, for example '4GB'. Default: DuckDB's own default. |
| `-Threads` | DuckDB thread count for this export. Default: DuckDB's own default. |
| `-DriverName` | Name the DuckDB driver is registered under in ODBC. Default 'DuckDB Driver'. |

**Returns:** An object with Database, Path, Label, Consistency, Tables, Rows, Bytes, Seconds, Failed, Details (one object per table) and Errors.

**Notes:** Elevation is not needed. Creating the snapshot needs permission to create a database (sysadmin or dbcreator, and the service account must be able to write next to the data files); reading needs SELECT on every table. Tables are exported one at a time.

Export every table to a local folder, from a database snapshot.

```powershell
Export-DuckDbSqlDatabase -Database AdventureWorks2022 -Destination D:\exports -TrustServerCertificate
```

```
Database    : AdventureWorks2022
Path        : D:/exports/AdventureWorks2022/20261217T044223Z
Label       : 20261217T044223Z
Consistency : database_snapshot
Tables      : 71
Rows        : 760837
Bytes       : 14853770
Seconds     : 4.9
Failed      : 0
```

Export to S3 under s3://corp-backups/sql/Sales/nightly-2026-12-17/, using the secret stored with New-DuckDbS3Secret.

```powershell
Export-DuckDbSqlDatabase -Database Sales -Destination s3://corp-backups/sql -Label nightly-2026-12-17 -TrustServerCertificate
```

Export only the fact and dimension tables from the live database to a file share, and carry on past any table that fails.

```powershell
Export-DuckDbSqlDatabase -Database Sales -Destination \\fileserver\exports -Include 'dbo.Fact*', 'dbo.Dim*' -Exclude '*_Staging' -NoSnapshot -ContinueOnError
```

Print the T-SQL that recreates one table with its keys and indexes, in the order to run it.

```powershell
Invoke-DuckDbQuery "SELECT definition FROM read_parquet('D:/exports/AdventureWorks2022/20261217T044223Z/_metadata.parquet') WHERE schema_name = 'Sales' AND table_name = 'SalesOrderDetail' ORDER BY apply_order" | ForEach-Object definition
```

Read tables of five million rows or more as four parallel ranges, to limit the load on a busy server.

```powershell
Export-DuckDbSqlDatabase -Database Sales -Destination D:\exports -Parallel 4 -ParallelMinimumRows 5000000 -TrustServerCertificate
```

Show the five largest files of an export. Details has one entry per table.

```powershell
(Export-DuckDbSqlDatabase -Database AdventureWorks2022 -Destination D:\exports -TrustServerCertificate).Details | Sort-Object Bytes -Descending | Select-Object -First 5 Schema, Table, Rows, Bytes, Seconds
```

---

### `Export-DuckDbSqlTable`

Exports one SQL Server table, or the result of a query, to a zstd-compressed Parquet file.

DuckDB reads the rows from SQL Server through its odbc_scanner extension and writes them
straight to a Parquet file, which can be on a local disk, a UNC share, or remote storage
such as s3://. Rows are streamed, so a table larger than memory can be exported.

The work happens in this PowerShell process, not inside SQL Server: SQL Server only sees an
ordinary SELECT. The linked server is not involved and does not need to exist.

When -Table is used, every column is exported and column types that the reader cannot
fetch are converted to readable text at the source:

- hierarchyid          - text path such as /1/3/
- geography, geometry  - EWKT text such as SRID=4326;POINT (-122.3 47.6)
- xml, sql_variant     - text
- other CLR types      - their ToString() text

Everything else keeps a native Parquet type (uniqueidentifier becomes UUID, money becomes
DECIMAL(19,4), varbinary and rowversion become BLOB). Two types lose detail: time(7) keeps
microseconds, and datetimeoffset keeps the instant but not the original offset.

When -Query is used, the query is sent to SQL Server as written and you are responsible for
converting those types yourself.

Needs the odbc_scanner extension: Install-DuckDbExtension -Name odbc_scanner. A remote
destination also needs httpfs (or azure for az://) and a secret; see New-DuckDbS3Secret.

| Parameter | Description |
|---|---|
| `-Database` | Database to read from. |
| `-Table` | Table name, without the schema. |
| `-Schema` | Schema of the table. Default 'dbo'. |
| `-Query` | A T-SQL SELECT to export instead of a whole table, for example to filter rows or pick columns. |
| `-Destination` | The Parquet file to write: a local path, a UNC path, or a URL such as 's3://bucket/folder/file.parquet'. |
| `-CompressionLevel` | zstd compression level, 1 to 22. Default 1, which is the fastest and already compresses well. |
| `-RowGroupSize` | Rows per Parquet row group. Default: DuckDB's own default (122,880). |
| `-Parallel` | Read the table as this many key ranges at once and write one part file per range. Default 1 (a single file). With a value above 1, -Destination must be a folder; read the result with '&lt;folder&gt;/*.parquet'. The table needs a clustered index, primary key or unique index whose first column is an integer, string, date or uniqueidentifier. Not available with -Query. |
| `-Force` | Overwrite a local file that already exists. Remote files are always overwritten. |
| `-SqlInstance` | SQL Server instance to connect to, written as you would for sqlcmd: 'localhost' (default), 'SQL01', 'SQL01\REPORTING' or 'tcp:sql01.corp,1433'. |
| `-SqlCredential` | A SQL Server login to connect with (SQL authentication). Omit it to use Windows authentication as the current user. |
| `-TrustServerCertificate` | Accept the server's TLS certificate without validating it. Needed when SQL Server uses its self-generated certificate, which is the default for a new instance. |
| `-InstallPath` | DuckDB install folder; the extension and secrets folders default to subfolders of it. Default 'C:\duckdb'. |
| `-ExtensionDirectory` | Where the DuckDB extensions are installed. Default '&lt;InstallPath&gt;\extensions'. |
| `-SecretDirectory` | Where DuckDB looks for persistent secrets when the destination is remote. Default '&lt;InstallPath&gt;\secrets'. |
| `-MemoryLimit` | DuckDB memory_limit for this export, for example '4GB'. Default: DuckDB's own default. |
| `-Threads` | DuckDB thread count for this export. Default: DuckDB's own default. |
| `-DriverName` | Name the DuckDB driver is registered under in ODBC. Default 'DuckDB Driver'. |

**Returns:** An object with Database, Schema, Table, Rows, Bytes, Seconds, File, Streams and Columns (how each column was stored; empty with -Query).

**Notes:** Elevation is not needed. The connecting login needs SELECT on the table and VIEW DEFINITION to read its column list.

Export one table to a local file.

```powershell
Export-DuckDbSqlTable -Database AdventureWorks2022 -Schema Sales -Table SalesOrderDetail -Destination D:\export\SalesOrderDetail.parquet -TrustServerCertificate
```

```
Database : AdventureWorks2022
Schema   : Sales
Table    : SalesOrderDetail
Rows     : 121317
Bytes    : 2934375
Seconds  : 0.22
File     : D:/export/SalesOrderDetail.parquet
```

Export straight to S3, using the secret stored with New-DuckDbS3Secret. The geography column SpatialLocation is written as EWKT text.

```powershell
Export-DuckDbSqlTable -Database AdventureWorks2022 -Schema Person -Table Address -Destination s3://corp-backups/aw/Person.Address.parquet -TrustServerCertificate
```

Export the result of a query to a file share.

```powershell
Export-DuckDbSqlTable -Database AdventureWorks2022 -Query "SELECT SalesOrderID, OrderDate, TotalDue FROM Sales.SalesOrderHeader WHERE YEAR(OrderDate) = 2014" -Destination \\fileserver\exports\orders-2014.parquet -TrustServerCertificate
```

Export a large table as eight parallel ranges into a folder of part files. Read it back with read_parquet('D:/export/FactResellerSales/*.parquet').

```powershell
Export-DuckDbSqlTable -Database AdventureWorksDW2016_EXT -Table FactResellerSalesXL_PageCompressed -Destination D:\export\FactResellerSales -Parallel 8 -TrustServerCertificate
```

Read the exported file back with DuckDB to check it.

```powershell
Invoke-DuckDbQuery "SELECT COUNT(*) AS n, MIN(ModifiedDate) AS first, MAX(ModifiedDate) AS last FROM read_parquet('D:/export/SalesOrderDetail.parquet')"
```

---

### `Get-DuckDbExport`

Reads the manifest of an export made by Export-DuckDbSqlDatabase.

Returns what the export contains: when it was taken, whether it is a consistent point in
time, and for each table its file, row count, size and columns with their original SQL
Server types. Works for local, UNC and remote exports. Changes nothing.

| Parameter | Description |
|---|---|
| `-Path` | The export folder (the one that holds _manifest.json), or the manifest file itself. This is the Path value returned by Export-DuckDbSqlDatabase. |
| `-InstallPath` | DuckDB install folder; the extension and secrets folders default to subfolders of it. Default 'C:\duckdb'. |
| `-ExtensionDirectory` | Where the DuckDB extensions are installed. Default '&lt;InstallPath&gt;\extensions'. |
| `-SecretDirectory` | Where DuckDB looks for persistent secrets when the path is remote. Default '&lt;InstallPath&gt;\secrets'. |
| `-DriverName` | Name the DuckDB driver is registered under in ODBC. Default 'DuckDB Driver'. |

**Returns:** An object with Database, Server, Label, PointInTimeUtc, Consistency, Tables, Rows, Bytes, Path, MetadataFile (the T-SQL definitions, when present), Details (one object per table, including Columns) and Failed.

Summarise an export.

```powershell
Get-DuckDbExport -Path D:\exports\AdventureWorks2022\20261217T044223Z
```

```
Database       : AdventureWorks2022
Server         : localhost
Label          : 20261217T044223Z
PointInTimeUtc : 12/17/2026 4:42:23 AM
Consistency    : database_snapshot
Tables         : 71
Rows           : 760837
Bytes          : 14853770
Path           : D:/exports/AdventureWorks2022/20261217T044223Z
```

List the tables of an export held in S3, largest first.

```powershell
(Get-DuckDbExport -Path s3://corp-backups/sql/Sales/nightly-2026-12-17).Details | Sort-Object Bytes -Descending | Format-Table Schema, Table, Rows, Bytes
```

Show each column of one table with its original SQL Server type and how it was stored.

```powershell
((Get-DuckDbExport -Path D:\exports\AdventureWorks2022\20261217T044223Z).Details | Where-Object Table -eq 'Address').Columns | Format-Table name, sql_type, stored_as
```

---

### `Test-DuckDbExport`

Verifies that every Parquet file of an export is readable and holds the rows the manifest says.

For each table in the manifest, opens the Parquet file's metadata and compares its row
count and column names with the manifest. Use it after an export, after copying an export
somewhere else, or on a schedule to confirm that old exports can still be read.

Only the Parquet footers are read, so this is fast even for large or remote exports. It
does not compare against the live database, which will have changed since the export.

Status is 'Passed' or 'Failed'. Changes nothing.

| Parameter | Description |
|---|---|
| `-Path` | The export folder (the one that holds _manifest.json), or the manifest file itself. |
| `-InstallPath` | DuckDB install folder; the extension and secrets folders default to subfolders of it. Default 'C:\duckdb'. |
| `-ExtensionDirectory` | Where the DuckDB extensions are installed. Default '&lt;InstallPath&gt;\extensions'. |
| `-SecretDirectory` | Where DuckDB looks for persistent secrets when the path is remote. Default '&lt;InstallPath&gt;\secrets'. |
| `-DriverName` | Name the DuckDB driver is registered under in ODBC. Default 'DuckDB Driver'. |

**Returns:** One object per table with Schema, Table, File, ExpectedRows, ActualRows, Status and Detail.

Verify an export and summarise the result.

```powershell
Test-DuckDbExport -Path D:\exports\AdventureWorks2022\20261217T044223Z | Group-Object Status -NoElement
```

```
Count Name
----- ----
   71 Passed
```

List only the tables that fail verification in a remote export. No output means every file passed.

```powershell
Test-DuckDbExport -Path s3://corp-backups/sql/Sales/nightly-2026-12-17 | Where-Object Status -eq 'Failed'
```

Fail a scheduled job when the export it just made (in $export) does not verify.

```powershell
if (Test-DuckDbExport -Path $export.Path | Where-Object Status -eq 'Failed') { throw 'Export verification failed' }
```

## Development

```powershell
Invoke-Pester -Path tests                                                    # unit tests, Pester 5.5+
Invoke-ScriptAnalyzer -Path MssqlDuckDb -Recurse -Settings PSScriptAnalyzerSettings.psd1
```

The unit tests need no elevation and no SQL Server. The tests that query DuckDB are skipped when the driver is not installed.

## Environment (tested)

| Component | Version |
|---|---|
| OS | Windows 11 |
| SQL Server | 2025, default instance |
| DuckDB ODBC | v2.0.1.0 — DuckDB v2.0.1 (`duckdb/duckdb-odbc`) |
| ODBC Driver for SQL Server | 18 |
| PowerShell | 7.6 and Windows PowerShell 5.1 |
