# DuckDB ODBC Linked Server for SQL Server

Configures DuckDB as a SQL Server linked server via ODBC, enabling T-SQL queries that join local SQL Server tables with remote Parquet files over HTTP/HTTPS or AWS S3 in a single statement.

```
SQL Server (OPENQUERY)
    └─► MSDASQL (OLE DB for ODBC, AllowInProcess)
            └─► DuckDB ODBC Driver  (C:\duckdb\duckdb_odbc.dll)
                    └─► httpfs extension
                            └─► Parquet files (HTTPS / S3)
```

## Requirements

- Windows (x64)
- SQL Server 2019+ (tested on SQL Server 2025, named instance)
- [ODBC Driver 18 for SQL Server](https://learn.microsoft.com/en-us/sql/connect/odbc/download-odbc-driver-for-sql-server)
- PowerShell 7 (`pwsh`) or Windows PowerShell 5.1
- Internet access (to download DuckDB ODBC driver and extensions)
- Administrator rights for steps 1, 3, and 4

---

## Setup — order of operations

> **Convention:** `[Admin]` = must be run from an elevated (Run as Administrator) PowerShell session.
> All other steps run from a normal user session.

### Step 1 — Install DuckDB ODBC driver `[Admin]`

Downloads the DuckDB ODBC driver from GitHub, extracts it to `C:\duckdb\`, and registers it in the Windows ODBC registry.

```powershell
powershell.exe -ExecutionPolicy Bypass -File scripts\install-duckdb-odbc.ps1
```

The script pins the driver to `v2.0.1.0` (DuckDB v2.0.1). Pass `-Version <tag>` for another `duckdb/duckdb-odbc` release, or `-Version latest` for the newest.

**Upgrading from DuckDB 1.x:**

- Stop the SQL Server service before re-running this script — it holds `duckdb_odbc.dll` open in-process, so the file cannot be overwritten while it runs.
- Extensions are stored per engine version, so re-run Steps 2 and 4 (`configure-duckdb-http.ps1`, `setup-sqlserver-extensions.ps1`) to install `httpfs` for v2.0.1 — and `configure-duckdb.ps1` if you use S3.
- An existing `C:\duckdb\s3.duckdb` created by 1.x still opens and keeps its old storage version. A database file *created* by 2.x cannot be read by 1.x drivers.
- DuckDB 2.0 errors on integer division/modulo by zero (previously `NULL`) and no longer honours S3 settings passed as URL query parameters — relevant only to your own `OPENQUERY` SQL, not to these scripts.

**Verify:**
```powershell
Get-OdbcDriver -Name "DuckDB Driver"
# Expected: 64-bit entry with Driver = C:\duckdb\duckdb_odbc.dll
```

---

### Step 2 — Install httpfs extension

Installs DuckDB's `httpfs` extension (required for reading HTTP/HTTPS Parquet files) to `C:\duckdb\extensions`. Uses an in-memory DuckDB instance so this can run while SQL Server is active.

```powershell
powershell.exe -ExecutionPolicy Bypass -File scripts\configure-duckdb-http.ps1
```

**Verify:**
```powershell
Test-Path "C:\duckdb\extensions\v*\windows_amd64\httpfs.duckdb_extension"
# Expected: True
```

---

### Step 3 — Register System DSN and grant permissions `[Admin]`

Creates the `DuckDB_S3` System DSN pointing to `C:\duckdb\s3.duckdb`, sets `extension_directory=C:\duckdb\extensions` in the DSN so the SQL Server service account finds extensions without needing internet access, and grants the SQL Server service account read access to `C:\duckdb`.

```powershell
powershell.exe -ExecutionPolicy Bypass -File scripts\register-dsn.ps1
```

**Verify:**
```powershell
Get-OdbcDsn -Name "DuckDB_S3" -DsnType System | Format-List
# Expected: Name=DuckDB_S3, DriverName=DuckDB Driver,
#           Attribute includes Database and extension_directory
```

---

### Step 4 — Copy httpfs extension to SQL Server service account profile `[Admin]`

The SQL Server service account runs DuckDB in-process. DuckDB resolves extensions relative to the service account's Windows profile. This script copies the already-installed `httpfs` extension files from your user profile into the service account's profile at the correct version path.

```powershell
powershell.exe -ExecutionPolicy Bypass -File scripts\setup-sqlserver-extensions.ps1
```

**Verify:**
```powershell
# Should show httpfs files under the service account profile
# (path visible in the script output)
```

---

### Step 5 — Enable MSDASQL AllowInProcess

Enables `AllowInProcess = 1` on the MSDASQL OLE DB provider in SQL Server. This is required so the DuckDB ODBC driver can load inside SQL Server's process.

```powershell
powershell.exe -ExecutionPolicy Bypass -File scripts\configure-msdasql.ps1
```

**Verify:**
```powershell
powershell.exe -ExecutionPolicy Bypass -File scripts\test-msdasql-config.ps1
# Expected: MSDASQL row returned from sp_enum_oledb_providers
```

---

### Step 6 — Create the DUCKDB linked server

Creates a linked server named `DUCKDB` in SQL Server using MSDASQL and the `DuckDB_S3` DSN.

```powershell
powershell.exe -ExecutionPolicy Bypass -File scripts\create-linked-server.ps1
```

> If the linked server already exists from a previous attempt, drop it first in SSMS:
> ```sql
> EXEC sp_dropserver 'DUCKDB', 'droplogins';
> ```

---

### Step 7 — Verify end-to-end

```powershell
# Layer 1: linked server connectivity
powershell.exe -ExecutionPolicy Bypass -File scripts\test-linked-server.ps1
# Expected: PASS: Linked server DUCKDB is reachable.

# Layer 2: OPENQUERY reading a public HTTPS Parquet file
powershell.exe -ExecutionPolicy Bypass -File scripts\test-openquery-http.ps1
# Expected: PASS: OPENQUERY returned 380959 rows from http://blobs.duckdb.org/train_services.parquet

# Layer 3: cross-source join (SQL Server table + Parquet in one T-SQL statement)
powershell.exe -ExecutionPolicy Bypass -File scripts\test-cross-join-http.ps1
# Expected: PASS: Cross-source join succeeded - 4 rows returned.
```

---

## SSMS demo scripts

Open any of these in SSMS connected to your SQL Server instance:

| File | What it shows |
|---|---|
| `ssms\01-linked-server-ping.sql` | Verify the DUCKDB linked server responds |
| `ssms\02-query-parquet-via-openquery.sql` | Row count, schema preview, and aggregation against a remote Parquet file |
| `ssms\03-cross-source-join.sql` | Join `sys.databases` (SQL Server) with Parquet data in one T-SQL statement |

---

## Query pattern

Always push filters and aggregations **inside** the `OPENQUERY` block. DuckDB executes them before returning results to SQL Server, minimising data transferred over the ODBC boundary.

```sql
-- Good: aggregation runs in DuckDB, only the summary crosses the wire
SELECT
    d.name          AS sql_server_db,
    p.train_type,
    p.unique_services
FROM sys.databases d
CROSS JOIN OPENQUERY(DUCKDB, '
    SELECT
        type                        AS train_type,
        COUNT(DISTINCT service_id)  AS unique_services
    FROM read_parquet(''http://blobs.duckdb.org/train_services.parquet'')
    GROUP BY type
    ORDER BY unique_services DESC
') p
WHERE d.name = 'master';
```

---

## Troubleshooting

| Symptom | Check |
|---|---|
| `install-duckdb-odbc.ps1` fails with 404 | The ODBC driver is in the `duckdb/duckdb-odbc` repo, not `duckdb/duckdb` (already fixed in script) |
| `Cannot initialize the datasource` on linked server | AllowInProcess not set — re-run `configure-msdasql.ps1` |
| `Access is denied` on linked server | SQL Server service account missing read on `C:\duckdb` — re-run `register-dsn.ps1` |
| `Extension Autoloading Error` / directory error | Re-run `setup-sqlserver-extensions.ps1` (Admin) and `configure-duckdb-http.ps1` |
| DSN not found | Must be a System DSN — verify with `Get-OdbcDsn -DsnType System` |
| `sp_addlinkedserver` fails — already exists | Drop first: `EXEC sp_dropserver 'DUCKDB', 'droplogins'` |
| Column not found in OPENQUERY | Check column names with `DESCRIBE SELECT * FROM read_parquet('...')` via DuckDB |

---

## Environment (tested)

| Component | Version |
|---|---|
| OS | Windows 11 Pro |
| SQL Server | 2025 (`localhost`) |
| DuckDB ODBC | v2.0.1.0 — DuckDB v2.0.1 (`duckdb/duckdb-odbc`) |
| ODBC Driver for SQL Server | 18 |
