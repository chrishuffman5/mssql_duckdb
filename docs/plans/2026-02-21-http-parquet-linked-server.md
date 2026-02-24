# HTTP Parquet Linked Server Implementation Plan

> **For Claude:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task.

**Goal:** Run every setup script in order so that SQL Server on `DESKTOP-NJQ8413\SQL2025` can execute a cross-source OPENQUERY join between a local SQL Server table and `http://blobs.duckdb.org/train_services.parquet` via the DuckDB ODBC linked server.

**Architecture:** SQL Server → MSDASQL (AllowInProcess) → DuckDB ODBC Driver (System DSN `DuckDB_S3`) → DuckDB httpfs extension → public HTTPS Parquet file. No AWS credentials are required because the target Parquet file is on public HTTPS, not S3.

**Tech Stack:** PowerShell 7 (`pwsh`), DuckDB ODBC Driver (Windows x64), ODBC Driver 18 for SQL Server, SQL Server 2025 named instance `DESKTOP-NJQ8413\SQL2025`.

---

## Context: What Exists vs. What Needs Changing

The existing scripts were built for an S3 target with SQL auth. Three things need adapting for this session:

| Issue | Existing behaviour | Required behaviour |
|---|---|---|
| Auth to SQL Server | SQL auth (`sa` + secret from vault) | Windows auth (Trusted_Connection) |
| SQL Server instance | `localhost` | `DESKTOP-NJQ8413\SQL2025` |
| DuckDB extensions | `httpfs` + `aws` + AWS secret | `httpfs` only (no credentials needed) |

Scripts `install-duckdb-odbc.ps1` and `register-dsn.ps1` (DSN registration part only) need no functional changes; the service-account ACL logic in `register-dsn.ps1` needs the named-instance service name fixed.

---

## Shared Connection String (reference throughout plan)

All scripts that connect to SQL Server will use this Windows-auth connection string:

```
"Driver={ODBC Driver 18 for SQL Server};Server=DESKTOP-NJQ8413\SQL2025;Database=master;Trusted_Connection=yes;TrustServerCertificate=yes;"
```

---

## Task 1: Verify Prerequisites

**Files:** none (read-only verification)

**Step 1: Confirm ODBC Driver 18 is installed**

```powershell
Get-OdbcDriver -Name "ODBC Driver 18 for SQL Server" -ErrorAction SilentlyContinue
```

Expected: one entry returned. If empty, download and install from Microsoft before proceeding.

**Step 2: Confirm SQL Server instance is reachable**

```powershell
$connStr = "Driver={ODBC Driver 18 for SQL Server};Server=DESKTOP-NJQ8413\SQL2025;Database=master;Trusted_Connection=yes;TrustServerCertificate=yes;"
$conn = New-Object System.Data.Odbc.OdbcConnection($connStr)
$conn.Open()
Write-Host "Connected: $($conn.State)"
$conn.Close()
```

Expected: `Connected: Open`

**Step 3: Confirm PowerShell execution policy allows scripts**

```powershell
Get-ExecutionPolicy -List
```

Expected: at least `RemoteSigned` or `Bypass` at Process or CurrentUser scope. If restricted, run subsequent scripts with `-ExecutionPolicy Bypass`.

---

## Task 2: Install DuckDB ODBC Driver (Admin required)

**Files:**
- Run: `scripts/install-duckdb-odbc.ps1` (no changes needed)

**Step 1: Open an elevated PowerShell session**

Right-click PowerShell → "Run as Administrator", or from an admin terminal:

```powershell
Start-Process pwsh -Verb RunAs
```

**Step 2: Run the installer**

```powershell
powershell.exe -ExecutionPolicy Bypass -File scripts/install-duckdb-odbc.ps1
```

Expected output:
```
Downloading DuckDB ODBC driver...
DuckDB ODBC driver installed to C:\duckdb
Verify with: Get-OdbcDriver -Name 'DuckDB Driver'
```

**Step 3: Verify driver registered**

```powershell
Get-OdbcDriver -Name "DuckDB Driver"
```

Expected: entry with `Name: DuckDB Driver` and `Platform: 64-bit`.

**Step 4: Verify DLL on disk**

```powershell
Test-Path "C:\duckdb\duckdb_odbc.dll"
```

Expected: `True`

**Step 5: Commit**

```bash
git add scripts/install-duckdb-odbc.ps1
git commit -m "chore: confirmed install-duckdb-odbc.ps1 unchanged and working"
```

(Skip commit if no files changed.)

---

## Task 3: Create `configure-duckdb-http.ps1`

The existing `configure-duckdb.ps1` requires AWS credentials from SecretStore. For HTTPS parquet access only `httpfs` is needed. Create a new script that skips AWS entirely.

**Files:**
- Create: `scripts/configure-duckdb-http.ps1`

**Step 1: Create the script**

```powershell
# scripts/configure-duckdb-http.ps1
# Installs the httpfs extension and enables autoloading for HTTP/HTTPS parquet access.
# No AWS credentials required. Run AFTER: install-duckdb-odbc.ps1

$ErrorActionPreference = 'Stop'

$dbPath = "C:\duckdb\s3.duckdb"
$conn   = New-Object System.Data.Odbc.OdbcConnection("Driver={DuckDB Driver};Database=$dbPath;")
$conn.Open()

$statements = @(
    "INSTALL httpfs",
    "SET autoinstall_known_extensions = true",
    "SET autoload_known_extensions    = true",
    "LOAD httpfs"
)

foreach ($sql in $statements) {
    $cmd = $conn.CreateCommand()
    $cmd.CommandText = $sql
    $cmd.ExecuteNonQuery() | Out-Null
    Write-Host "OK: $sql"
}

$conn.Close()
Write-Host "`nDuckDB configured for HTTP/HTTPS parquet access."
```

**Step 2: Run the script (non-Admin)**

```powershell
powershell.exe -ExecutionPolicy Bypass -File scripts/configure-duckdb-http.ps1
```

Expected output:
```
OK: INSTALL httpfs
OK: SET autoinstall_known_extensions = true
OK: SET autoload_known_extensions    = true
OK: LOAD httpfs

DuckDB configured for HTTP/HTTPS parquet access.
```

**Step 3: Quick smoke-test — DuckDB can read HTTP parquet**

```powershell
$conn = New-Object System.Data.Odbc.OdbcConnection("Driver={DuckDB Driver};Database=C:\duckdb\s3.duckdb;")
$conn.Open()
$cmd = $conn.CreateCommand()
$cmd.CommandText = "SELECT COUNT(*) AS n FROM read_parquet('http://blobs.duckdb.org/train_services.parquet')"
$reader = $cmd.ExecuteReader()
$reader.Read() | Out-Null
Write-Host "Row count: $($reader['n'])"
$conn.Close()
```

Expected: `Row count: <some number>` (not an error). This proves DuckDB can fetch via HTTPS before SQL Server is involved.

**Step 4: Commit**

```bash
git add scripts/configure-duckdb-http.ps1
git commit -m "feat: add configure-duckdb-http.ps1 for HTTP-only parquet access"
```

---

## Task 4: Register System DSN and Grant File Permissions (Admin required)

`register-dsn.ps1` creates the `DuckDB_S3` System DSN pointing at `C:\duckdb\s3.duckdb`. The named-instance Windows service is `MSSQL$SQL2025`, not `MSSQLSERVER`. The script currently only looks for `MSSQLSERVER`, so the ACL grant silently no-ops. Fix the service name filter.

**Files:**
- Modify: `scripts/register-dsn.ps1`

**Step 1: Edit service name detection**

Change line 22 from:
```powershell
$svc = Get-WmiObject Win32_Service -Filter "Name='MSSQLSERVER'" -ErrorAction SilentlyContinue
```

To:
```powershell
$svc = Get-WmiObject Win32_Service -Filter "Name='MSSQL\$SQL2025'" -ErrorAction SilentlyContinue
```

> Note: the `$` in the filter string must be escaped as `\$` inside a double-quoted PowerShell string.

**Step 2: Run in an elevated session**

```powershell
powershell.exe -ExecutionPolicy Bypass -File scripts/register-dsn.ps1
```

Expected output:
```
System DSN 'DuckDB_S3' registered.
Name     : DuckDB_S3
...
Read access granted to 'NT Service\MSSQL$SQL2025' on C:\duckdb
```

**Step 3: Verify DSN**

```powershell
Get-OdbcDsn -Name "DuckDB_S3" -DsnType System | Format-List
```

Expected: entry with `Name: DuckDB_S3`, `DriverName: DuckDB Driver`.

**Step 4: Verify ACL**

```powershell
icacls "C:\duckdb"
```

Expected: a line containing `MSSQL$SQL2025` with `(R)` or `(OI)(CI)(R)` permissions.

**Step 5: Commit**

```bash
git add scripts/register-dsn.ps1
git commit -m "fix: use named-instance service name MSSQL\$SQL2025 in register-dsn.ps1"
```

---

## Task 5: Enable MSDASQL AllowInProcess

`configure-msdasql.ps1` currently uses SQL auth and connects to `localhost`. Update to Windows auth and the correct named instance.

**Files:**
- Modify: `scripts/configure-msdasql.ps1`

**Step 1: Replace the connection string block**

Change lines 8–11 from:
```powershell
$password = Get-Secret -Name SQL2025SD01 -AsPlainText
$connStr  = "Driver={ODBC Driver 18 for SQL Server};Server=localhost;Database=master;UID=sa;PWD=$password;TrustServerCertificate=yes;"
$conn     = New-Object System.Data.Odbc.OdbcConnection($connStr)
$conn.Open()
```

To:
```powershell
$connStr = "Driver={ODBC Driver 18 for SQL Server};Server=DESKTOP-NJQ8413\SQL2025;Database=master;Trusted_Connection=yes;TrustServerCertificate=yes;"
$conn    = New-Object System.Data.Odbc.OdbcConnection($connStr)
$conn.Open()
```

**Step 2: Run the script**

```powershell
powershell.exe -ExecutionPolicy Bypass -File scripts/configure-msdasql.ps1
```

Expected output:
```
MSDASQL AllowInProcess enabled.
Verify with: pwsh -File scripts/test-msdasql-config.ps1
```

**Step 3: Verify setting**

```powershell
powershell.exe -ExecutionPolicy Bypass -File scripts/test-msdasql-config.ps1
```

Expected output includes `AllowInProcess = 1`.

> If `test-msdasql-config.ps1` also uses SQL auth/localhost, apply the same connection string change to that file too.

**Step 4: Commit**

```bash
git add scripts/configure-msdasql.ps1 scripts/test-msdasql-config.ps1
git commit -m "fix: switch configure-msdasql.ps1 to Windows auth on named instance"
```

---

## Task 6: Create the DUCKDB Linked Server

`create-linked-server.ps1` uses SQL auth and `localhost`. Update to Windows auth and named instance.

**Files:**
- Modify: `scripts/create-linked-server.ps1`

**Step 1: Replace the connection string block**

Change lines 8–11 from:
```powershell
$password = Get-Secret -Name SQL2025SD01 -AsPlainText
$connStr  = "Driver={ODBC Driver 18 for SQL Server};Server=localhost;Database=master;UID=sa;PWD=$password;TrustServerCertificate=yes;"
$conn     = New-Object System.Data.Odbc.OdbcConnection($connStr)
$conn.Open()
```

To:
```powershell
$connStr = "Driver={ODBC Driver 18 for SQL Server};Server=DESKTOP-NJQ8413\SQL2025;Database=master;Trusted_Connection=yes;TrustServerCertificate=yes;"
$conn    = New-Object System.Data.Odbc.OdbcConnection($connStr)
$conn.Open()
```

**Step 2: Run the script**

```powershell
powershell.exe -ExecutionPolicy Bypass -File scripts/create-linked-server.ps1
```

Expected output:
```
OK: EXEC sp_addlinkedserver @server=N'DUCKDB', @srvproduct=N'DuckDB', @provider=N'M...
OK: EXEC sp_serveroption 'DUCKDB', 'data access',          'true'...
OK: EXEC sp_serveroption 'DUCKDB', 'rpc',                  'true'...
OK: EXEC sp_serveroption 'DUCKDB', 'rpc out',              'true'...
OK: EXEC sp_serveroption 'DUCKDB', 'collation compatible', 'false'...
Linked server DUCKDB created.
```

> If the linked server already exists from a previous attempt: drop it first with:
> ```sql
> EXEC sp_dropserver 'DUCKDB', 'droplogins'
> ```
> Run via SSMS or add a try/catch drop to the script before `sp_addlinkedserver`.

**Step 3: Commit**

```bash
git add scripts/create-linked-server.ps1
git commit -m "fix: switch create-linked-server.ps1 to Windows auth on named instance"
```

---

## Task 7: Test Linked Server Connectivity

`test-linked-server.ps1` uses SQL auth and `localhost`. Update it.

**Files:**
- Modify: `scripts/test-linked-server.ps1`

**Step 1: Replace the connection string block (lines 7–10)**

```powershell
$connStr = "Driver={ODBC Driver 18 for SQL Server};Server=DESKTOP-NJQ8413\SQL2025;Database=master;Trusted_Connection=yes;TrustServerCertificate=yes;"
$conn    = New-Object System.Data.Odbc.OdbcConnection($connStr)
$conn.Open()
```

**Step 2: Run the test**

```powershell
powershell.exe -ExecutionPolicy Bypass -File scripts/test-linked-server.ps1
```

Expected: `PASS: Linked server DUCKDB is reachable.`

If it fails, work through the troubleshooting checklist printed by the script before moving on.

**Step 3: Commit**

```bash
git add scripts/test-linked-server.ps1
git commit -m "fix: switch test-linked-server.ps1 to Windows auth on named instance"
```

---

## Task 8: Create `test-openquery-http.ps1`

The existing `test-openquery-s3.ps1` has a mandatory `-S3Path` parameter name that would be confusing for HTTP use. Create a clean HTTP-specific test script.

**Files:**
- Create: `scripts/test-openquery-http.ps1`

**Step 1: Create the script**

```powershell
# scripts/test-openquery-http.ps1
# Tests OPENQUERY passthrough from SQL Server through DuckDB to an HTTPS parquet file.
# Run AFTER: test-linked-server.ps1 passes
# Usage: pwsh -File scripts/test-openquery-http.ps1

$ErrorActionPreference = 'Stop'

$parquetUrl = "http://blobs.duckdb.org/train_services.parquet"
$connStr    = "Driver={ODBC Driver 18 for SQL Server};Server=DESKTOP-NJQ8413\SQL2025;Database=master;Trusted_Connection=yes;TrustServerCertificate=yes;"
$conn       = New-Object System.Data.Odbc.OdbcConnection($connStr)
$conn.Open()

$cmd = $conn.CreateCommand()
$cmd.CommandText = "SELECT * FROM OPENQUERY(DUCKDB, 'SELECT COUNT(*) AS row_count FROM read_parquet(''$parquetUrl'')')"

$reader = $cmd.ExecuteReader()
$table  = New-Object System.Data.DataTable
$table.Load($reader)
$conn.Close()

$table | Format-Table -AutoSize
Write-Host "PASS: OPENQUERY returned $($table.Rows[0]['row_count']) rows from $parquetUrl"
```

**Step 2: Run the test**

```powershell
powershell.exe -ExecutionPolicy Bypass -File scripts/test-openquery-http.ps1
```

Expected output:
```
row_count
---------
<number>

PASS: OPENQUERY returned <number> rows from http://blobs.duckdb.org/train_services.parquet
```

**Step 3: Commit**

```bash
git add scripts/test-openquery-http.ps1
git commit -m "test: add OPENQUERY HTTPS parquet end-to-end test"
```

---

## Task 9: Create `test-cross-join-http.ps1` — Final Validation

Cross-join `sys.databases` (a real SQL Server table) with the HTTP parquet file via OPENQUERY in a single T-SQL statement. This proves the unified query surface.

**Files:**
- Create: `scripts/test-cross-join-http.ps1`

**Step 1: Create the script**

```powershell
# scripts/test-cross-join-http.ps1
# Proves unified query surface: joins SQL Server sys.databases with an HTTPS parquet
# file in a single T-SQL statement.
# Run AFTER: test-openquery-http.ps1 passes

$ErrorActionPreference = 'Stop'

$parquetUrl = "http://blobs.duckdb.org/train_services.parquet"
$connStr    = "Driver={ODBC Driver 18 for SQL Server};Server=DESKTOP-NJQ8413\SQL2025;Database=master;Trusted_Connection=yes;TrustServerCertificate=yes;"
$conn       = New-Object System.Data.Odbc.OdbcConnection($connStr)
$conn.Open()

$cmd = $conn.CreateCommand()
$cmd.CommandText = @"
SELECT
    d.name      AS sql_server_db,
    p.row_count AS parquet_row_count
FROM sys.databases d
CROSS JOIN OPENQUERY(DUCKDB, 'SELECT COUNT(*) AS row_count FROM read_parquet(''$parquetUrl'')') p
"@

$reader = $cmd.ExecuteReader()
$table  = New-Object System.Data.DataTable
$table.Load($reader)
$conn.Close()

$table | Format-Table -AutoSize
Write-Host "PASS: Cross-source join succeeded — $($table.Rows.Count) rows returned."
Write-Host "Each SQL Server database row is paired with the parquet row count: $($table.Rows[0]['parquet_row_count'])"
```

**Step 2: Run the test**

```powershell
powershell.exe -ExecutionPolicy Bypass -File scripts/test-cross-join-http.ps1
```

Expected output:
```
sql_server_db  parquet_row_count
-------------  -----------------
master         <number>
tempdb         <number>
model          <number>
msdb           <number>
...

PASS: Cross-source join succeeded — <N> rows returned.
Each SQL Server database row is paired with the parquet row count: <number>
```

**Step 3: Commit**

```bash
git add scripts/test-cross-join-http.ps1
git commit -m "test: add cross-source SQL Server + HTTPS parquet join validation"
```

---

## Execution Order Summary

```
[Admin session]
1. scripts/install-duckdb-odbc.ps1
4. scripts/register-dsn.ps1          (after Task 4 edit)

[Normal session]
3. scripts/configure-duckdb-http.ps1  (new — Task 3)
5. scripts/configure-msdasql.ps1      (after Task 5 edit)
6. scripts/create-linked-server.ps1   (after Task 6 edit)

[Validation — normal session]
7. scripts/test-linked-server.ps1     (after Task 7 edit)
8. scripts/test-openquery-http.ps1    (new — Task 8)
9. scripts/test-cross-join-http.ps1   (new — Task 9)
```

---

## Troubleshooting Quick Reference

| Symptom | Check |
|---|---|
| Linked server test fails with "Cannot initialize the datasource" | AllowInProcess not set — re-run `configure-msdasql.ps1` |
| Linked server test fails with "Access is denied" | SQL Server service account missing read on `C:\duckdb` — re-run `register-dsn.ps1` |
| OPENQUERY fails with "httpfs not loaded" | Re-run `configure-duckdb-http.ps1` — database file may have been reset |
| DSN not found | DSN must be System (not User) — verify with `Get-OdbcDsn -DsnType System` |
| `sp_addlinkedserver` fails with "already exists" | Drop first: `EXEC sp_dropserver 'DUCKDB', 'droplogins'` |
