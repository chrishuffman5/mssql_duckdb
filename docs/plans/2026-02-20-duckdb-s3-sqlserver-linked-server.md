# DuckDB S3 SQL Server Linked Server Implementation Plan

> **For Claude:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task.

**Goal:** Configure DuckDB as a SQL Server linked server via ODBC so a single T-SQL statement can join local SQL Server tables with Parquet files on AWS S3.

**Architecture:** DuckDB ODBC driver installed on the SQL Server machine; SQL Server creates a linked server using MSDASQL (OLE DB for ODBC); `OPENQUERY` passes DuckDB SQL through the linked server, which reads S3 Parquet via the `httpfs`/`aws` extensions. AWS credentials stored in PowerShell SecretStore vault and written into DuckDB as a persistent secret at setup time. Autoloading configured so extensions load automatically per connection.

**Tech Stack:** SQL Server, DuckDB ODBC Driver (Windows x64), MSDASQL, PowerShell SecretStore (`Microsoft.PowerShell.SecretManagement` + `Microsoft.PowerShell.SecretStore`), AWS S3, Apache Parquet

---

## Task 1: Store AWS credentials in SecretStore vault

**Files:**
- Create: `scripts/store-aws-credentials.ps1`

**Step 1: Write the script**

```powershell
# scripts/store-aws-credentials.ps1
# Run once to store AWS credentials in the vault.
# Credentials are never written to disk in plain text.

param(
    [Parameter(Mandatory)][string]$AccessKeyId,
    [Parameter(Mandatory)][SecureString]$SecretAccessKey,
    [string]$Region    = 'us-east-1',
    [string]$VaultName = 'LocalVault'
)

Set-Secret -Name 'AWS_ACCESS_KEY_ID'     -Secret $AccessKeyId     -Vault $VaultName
Set-Secret -Name 'AWS_SECRET_ACCESS_KEY' -Secret $SecretAccessKey -Vault $VaultName
Set-Secret -Name 'AWS_REGION'            -Secret $Region          -Vault $VaultName

Write-Host "AWS credentials stored in vault '$VaultName'."
Get-SecretInfo -Vault $VaultName | Format-Table
```

**Step 2: Run the script**

```powershell
$secret = Read-Host "Enter AWS Secret Access Key" -AsSecureString
pwsh -File scripts/store-aws-credentials.ps1 -AccessKeyId "AKIA..." -SecretAccessKey $secret -Region "us-east-1"
```

Expected: Three new secrets listed in vault output — `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_REGION`.

**Step 3: Verify**

```powershell
pwsh -Command "Get-SecretInfo -Vault LocalVault | Format-Table"
```

Expected: All three AWS secrets present alongside the existing `SQL2025SD01` secrets.

**Step 4: Commit**

```bash
git add scripts/store-aws-credentials.ps1
git commit -m "feat: add script to store AWS credentials in vault"
```

---

## Task 2: Download and install DuckDB ODBC Driver

**Files:**
- Create: `scripts/install-duckdb-odbc.ps1`

> Must be run from an **elevated (Administrator)** PowerShell prompt.

**Step 1: Write the test — verify driver is NOT yet installed**

```powershell
$driver = Get-OdbcDriver -Name "DuckDB Driver" -ErrorAction SilentlyContinue
if ($driver) { Write-Host "ALREADY INSTALLED - skip task" } else { Write-Host "NOT INSTALLED - proceed" }
```

Expected: `NOT INSTALLED - proceed`

**Step 2: Write the install script**

```powershell
# scripts/install-duckdb-odbc.ps1
# Must be run as Administrator.

$installDir = "C:\duckdb"
$zipUrl     = "https://github.com/duckdb/duckdb/releases/latest/download/duckdb_odbc-windows-amd64.zip"
$zipPath    = "$env:TEMP\duckdb_odbc.zip"

Write-Host "Downloading DuckDB ODBC driver..."
Invoke-WebRequest -Uri $zipUrl -OutFile $zipPath -UseBasicParsing

New-Item -ItemType Directory -Path $installDir -Force | Out-Null
Expand-Archive -Path $zipPath -DestinationPath $installDir -Force

$dllPath = "$installDir\duckdb_odbc.dll"
odbcconf.exe /A "{INSTALLDRIVER `"DuckDB Driver|Driver=$dllPath|Setup=$dllPath|FileUsage=1`"}"

Write-Host "DuckDB ODBC driver installed to $installDir"
```

**Step 3: Run the script as Administrator**

```powershell
pwsh -File scripts/install-duckdb-odbc.ps1
```

Expected: `DuckDB ODBC driver installed to C:\duckdb`

**Step 4: Verify the driver is registered**

```powershell
Get-OdbcDriver -Name "DuckDB Driver"
```

Expected: Driver entry returned with `Platform: 64-bit`.

**Step 5: Commit**

```bash
git add scripts/install-duckdb-odbc.ps1
git commit -m "feat: add DuckDB ODBC driver install script"
```

---

## Task 3: Configure DuckDB database with extensions and AWS secret

**Files:**
- Create: `scripts/configure-duckdb.ps1`

**Step 1: Write a baseline test — verify DuckDB ODBC responds at all**

```powershell
# Run inline to confirm driver works before configuring extensions
$conn = New-Object System.Data.Odbc.OdbcConnection("Driver={DuckDB Driver};Database=C:\duckdb\s3.duckdb;")
$conn.Open()
$cmd = $conn.CreateCommand()
$cmd.CommandText = "SELECT 42 AS answer"
$result = $cmd.ExecuteScalar()
$conn.Close()
Write-Host "DuckDB responds: $result"
```

Expected: `DuckDB responds: 42`

**Step 2: Write the configuration script**

```powershell
# scripts/configure-duckdb.ps1
# Installs httpfs + aws extensions, enables autoloading, and stores the
# AWS credentials as a persistent DuckDB secret.
# Reads credentials from SecretStore vault — no plain text credentials here.

$keyId     = Get-Secret -Name 'AWS_ACCESS_KEY_ID'     -AsPlainText
$secretKey = Get-Secret -Name 'AWS_SECRET_ACCESS_KEY' -AsPlainText
$region    = Get-Secret -Name 'AWS_REGION'            -AsPlainText

$dbPath = "C:\duckdb\s3.duckdb"
$conn   = New-Object System.Data.Odbc.OdbcConnection("Driver={DuckDB Driver};Database=$dbPath;")
$conn.Open()

$statements = @(
    "INSTALL httpfs",
    "INSTALL aws",
    "SET autoinstall_known_extensions = true",
    "SET autoload_known_extensions    = true",
    "LOAD httpfs",
    "LOAD aws",
    "CREATE OR REPLACE PERSISTENT SECRET aws_s3 (
        TYPE      S3,
        KEY_ID    '$keyId',
        SECRET    '$secretKey',
        REGION    '$region'
    )"
)

foreach ($sql in $statements) {
    $cmd = $conn.CreateCommand()
    $cmd.CommandText = $sql
    $cmd.ExecuteNonQuery() | Out-Null
    Write-Host "OK: $($sql.Split([Environment]::NewLine)[0].Trim())"
}

$conn.Close()
Write-Host "`nDuckDB configured. Extensions installed, autoloading enabled, AWS secret stored."
```

**Step 3: Run the configuration script**

```powershell
pwsh -File scripts/configure-duckdb.ps1
```

Expected output:
```
OK: INSTALL httpfs
OK: INSTALL aws
OK: SET autoinstall_known_extensions = true
OK: SET autoload_known_extensions    = true
OK: LOAD httpfs
OK: LOAD aws
OK: CREATE OR REPLACE PERSISTENT SECRET aws_s3 (

DuckDB configured. Extensions installed, autoloading enabled, AWS secret stored.
```

**Step 4: Verify the secret persisted**

```powershell
$conn = New-Object System.Data.Odbc.OdbcConnection("Driver={DuckDB Driver};Database=C:\duckdb\s3.duckdb;")
$conn.Open()
$cmd = $conn.CreateCommand()
$cmd.CommandText = "SELECT name, type FROM duckdb_secrets()"
$reader = $cmd.ExecuteReader()
$table  = New-Object System.Data.DataTable; $table.Load($reader)
$conn.Close()
$table | Format-Table
```

Expected: Row with `name=aws_s3`, `type=s3`.

**Step 5: Commit**

```bash
git add scripts/configure-duckdb.ps1
git commit -m "feat: add DuckDB extension and AWS secret configuration script"
```

---

## Task 4: Register System DSN

**Files:**
- Create: `scripts/register-dsn.ps1`

> Must be run from an **elevated (Administrator)** PowerShell prompt. System DSNs are machine-wide and readable by the SQL Server service account.

**Step 1: Write the test — verify DSN does not exist yet**

```powershell
$dsn = Get-OdbcDsn -Name "DuckDB_S3" -DsnType System -ErrorAction SilentlyContinue
if ($dsn) { Write-Host "DSN EXISTS - skip" } else { Write-Host "DSN NOT FOUND - proceed" }
```

Expected: `DSN NOT FOUND - proceed`

**Step 2: Write the DSN registration script**

```powershell
# scripts/register-dsn.ps1
# Must be run as Administrator.

Add-OdbcDsn `
    -Name             "DuckDB_S3" `
    -DriverName       "DuckDB Driver" `
    -DsnType          System `
    -SetPropertyValue @("Database=C:\duckdb\s3.duckdb")

Write-Host "System DSN 'DuckDB_S3' registered."
Get-OdbcDsn -Name "DuckDB_S3" -DsnType System | Format-List
```

**Step 3: Run the script as Administrator**

```powershell
pwsh -File scripts/register-dsn.ps1
```

Expected: DSN details printed — `Name=DuckDB_S3`, `DriverName=DuckDB Driver`.

**Step 4: Grant SQL Server service account read access to the DuckDB directory**

The SQL Server service account (find it in `services.msc`) must be able to read `C:\duckdb\`. Run as Administrator:

```powershell
$sqlServiceAccount = (Get-WmiObject Win32_Service -Filter "Name='MSSQLSERVER'").StartName
icacls "C:\duckdb" /grant "${sqlServiceAccount}:(OI)(CI)R" /T
Write-Host "Read access granted to $sqlServiceAccount on C:\duckdb"
```

**Step 5: Commit**

```bash
git add scripts/register-dsn.ps1
git commit -m "feat: add System DSN registration script for DuckDB"
```

---

## Task 5: Validate DuckDB + S3 connectivity (standalone, before touching SQL Server)

**Files:**
- Create: `scripts/test-duckdb-s3.ps1`

**Step 1: Write the standalone S3 test script**

```powershell
# scripts/test-duckdb-s3.ps1
# Validates DuckDB ODBC → S3 path independently of SQL Server.
# Replace $S3Path with a real parquet file path in your bucket.

param(
    [Parameter(Mandatory)][string]$S3Path   # e.g. s3://my-bucket/data/sample.parquet
)

$conn = New-Object System.Data.Odbc.OdbcConnection("DSN=DuckDB_S3")
$conn.Open()

$cmd = $conn.CreateCommand()
$cmd.CommandText = "SELECT COUNT(*) FROM read_parquet('$S3Path')"
$count = $cmd.ExecuteScalar()
$conn.Close()

Write-Host "PASS: Row count from ${S3Path}: $count"
```

**Step 2: Run it**

```powershell
pwsh -File scripts/test-duckdb-s3.ps1 -S3Path "s3://your-bucket/path/sample.parquet"
```

Expected: `PASS: Row count from s3://...: <number>`

If this fails, diagnose in this order:
1. Verify AWS credentials: `pwsh -Command "Get-Secret -Name AWS_ACCESS_KEY_ID -AsPlainText"`
2. Verify the IAM key has `s3:GetObject` + `s3:ListBucket` on the target bucket
3. Verify outbound HTTPS (port 443) from this machine to `s3.amazonaws.com` is not blocked
4. Check DuckDB secret: run `SELECT name, type FROM duckdb_secrets()` via the DSN

**Step 3: Commit**

```bash
git add scripts/test-duckdb-s3.ps1
git commit -m "test: add DuckDB standalone S3 connectivity test"
```

---

## Task 6: Enable AllowInProcess on SQL Server's MSDASQL provider

**Files:**
- Create: `scripts/configure-msdasql.ps1`
- Create: `scripts/test-msdasql-config.ps1`

> `AllowInProcess` is required so the DuckDB ODBC driver can be loaded inside the SQL Server process. Without it, SQL Server rejects the linked server connection.

**Step 1: Write the check script**

```powershell
# scripts/test-msdasql-config.ps1

$password = Get-Secret -Name SQL2025SD01 -AsPlainText
$connStr  = "Driver={ODBC Driver 18 for SQL Server};Server=localhost;Database=master;UID=sa;PWD=$password;TrustServerCertificate=yes;"
$conn     = New-Object System.Data.Odbc.OdbcConnection($connStr)
$conn.Open()

$cmd = $conn.CreateCommand()
$cmd.CommandText = "SELECT name, allow_inprocess FROM sys.ole_db_providers WHERE name = 'MSDASQL'"
$reader = $cmd.ExecuteReader()
$table  = New-Object System.Data.DataTable; $table.Load($reader)
$conn.Close()

$table | Format-Table
```

Run: `pwsh -File scripts/test-msdasql-config.ps1`

Expected: `allow_inprocess = 0` (we change this next).

**Step 2: Write the configuration script**

```powershell
# scripts/configure-msdasql.ps1
# Enables AllowInProcess on MSDASQL. Requires sysadmin on SQL Server.

$password = Get-Secret -Name SQL2025SD01 -AsPlainText
$connStr  = "Driver={ODBC Driver 18 for SQL Server};Server=localhost;Database=master;UID=sa;PWD=$password;TrustServerCertificate=yes;"
$conn     = New-Object System.Data.Odbc.OdbcConnection($connStr)
$conn.Open()

$cmd = $conn.CreateCommand()
$cmd.CommandText = "EXEC master.dbo.sp_MSset_oledb_prop N'MSDASQL', N'AllowInProcess', 1"
$cmd.ExecuteNonQuery() | Out-Null

$conn.Close()
Write-Host "MSDASQL AllowInProcess enabled."
```

**Step 3: Run the configuration script**

```powershell
pwsh -File scripts/configure-msdasql.ps1
```

Expected: `MSDASQL AllowInProcess enabled.`

**Step 4: Verify**

Run `pwsh -File scripts/test-msdasql-config.ps1` again.

Expected: `allow_inprocess = 1`

**Step 5: Commit**

```bash
git add scripts/configure-msdasql.ps1 scripts/test-msdasql-config.ps1
git commit -m "feat: enable MSDASQL AllowInProcess for DuckDB linked server"
```

---

## Task 7: Create the SQL Server Linked Server

**Files:**
- Create: `scripts/create-linked-server.ps1`

**Step 1: Write the pre-check — verify linked server does not exist yet**

```powershell
$password = Get-Secret -Name SQL2025SD01 -AsPlainText
$connStr  = "Driver={ODBC Driver 18 for SQL Server};Server=localhost;Database=master;UID=sa;PWD=$password;TrustServerCertificate=yes;"
$conn     = New-Object System.Data.Odbc.OdbcConnection($connStr)
$conn.Open()

$cmd = $conn.CreateCommand()
$cmd.CommandText = "SELECT name FROM sys.servers WHERE name = 'DUCKDB'"
$result = $cmd.ExecuteScalar()
$conn.Close()

if ($result) { Write-Host "LINKED SERVER EXISTS - skip" } else { Write-Host "NOT FOUND - proceed" }
```

Expected: `NOT FOUND - proceed`

**Step 2: Write the linked server creation script**

```powershell
# scripts/create-linked-server.ps1

$password = Get-Secret -Name SQL2025SD01 -AsPlainText
$connStr  = "Driver={ODBC Driver 18 for SQL Server};Server=localhost;Database=master;UID=sa;PWD=$password;TrustServerCertificate=yes;"
$conn     = New-Object System.Data.Odbc.OdbcConnection($connStr)
$conn.Open()

$statements = @(
    "EXEC sp_addlinkedserver @server=N'DUCKDB', @srvproduct=N'DuckDB', @provider=N'MSDASQL', @datasrc=N'DuckDB_S3'",
    "EXEC sp_serveroption 'DUCKDB', 'data access',          'true'",
    "EXEC sp_serveroption 'DUCKDB', 'rpc',                  'true'",
    "EXEC sp_serveroption 'DUCKDB', 'rpc out',              'true'",
    "EXEC sp_serveroption 'DUCKDB', 'collation compatible', 'false'"
)

foreach ($sql in $statements) {
    $cmd = $conn.CreateCommand()
    $cmd.CommandText = $sql
    $cmd.ExecuteNonQuery() | Out-Null
    Write-Host "OK: $($sql.Substring(0, [Math]::Min(70, $sql.Length)))..."
}

$conn.Close()
Write-Host "Linked server DUCKDB created."
```

**Step 3: Run the script**

```powershell
pwsh -File scripts/create-linked-server.ps1
```

Expected: Five `OK:` lines followed by `Linked server DUCKDB created.`

**Step 4: Commit**

```bash
git add scripts/create-linked-server.ps1
git commit -m "feat: add SQL Server linked server creation script for DuckDB"
```

---

## Task 8: Validate linked server connectivity

**Files:**
- Create: `scripts/test-linked-server.ps1`

**Step 1: Write the connectivity test**

```powershell
# scripts/test-linked-server.ps1

$password = Get-Secret -Name SQL2025SD01 -AsPlainText
$connStr  = "Driver={ODBC Driver 18 for SQL Server};Server=localhost;Database=master;UID=sa;PWD=$password;TrustServerCertificate=yes;"
$conn     = New-Object System.Data.Odbc.OdbcConnection($connStr)
$conn.Open()

$cmd = $conn.CreateCommand()
$cmd.CommandText = "EXEC sp_testlinkedserver 'DUCKDB'"
try {
    $cmd.ExecuteNonQuery() | Out-Null
    Write-Host "PASS: Linked server DUCKDB is reachable."
} catch {
    Write-Host "FAIL: $_"
}

$conn.Close()
```

**Step 2: Run it**

```powershell
pwsh -File scripts/test-linked-server.ps1
```

Expected: `PASS: Linked server DUCKDB is reachable.`

If it fails, check in this order:
1. `AllowInProcess` is `1` on MSDASQL — re-run `test-msdasql-config.ps1`
2. System DSN `DuckDB_S3` exists — run `Get-OdbcDsn -Name "DuckDB_S3" -DsnType System`
3. `C:\duckdb\duckdb_odbc.dll` exists and is the 64-bit build
4. SQL Server service account has read access to `C:\duckdb\` — re-run the `icacls` step from Task 4

**Step 3: Commit**

```bash
git add scripts/test-linked-server.ps1
git commit -m "test: add linked server connectivity test"
```

---

## Task 9: Validate OPENQUERY against S3 Parquet

**Files:**
- Create: `scripts/test-openquery-s3.ps1`

**Step 1: Write the OPENQUERY test**

```powershell
# scripts/test-openquery-s3.ps1

param(
    [Parameter(Mandatory)][string]$S3Path   # e.g. s3://my-bucket/data/*.parquet
)

$password = Get-Secret -Name SQL2025SD01 -AsPlainText
$connStr  = "Driver={ODBC Driver 18 for SQL Server};Server=localhost;Database=master;UID=sa;PWD=$password;TrustServerCertificate=yes;"
$conn     = New-Object System.Data.Odbc.OdbcConnection($connStr)
$conn.Open()

$cmd = $conn.CreateCommand()
$cmd.CommandText = "SELECT * FROM OPENQUERY(DUCKDB, 'SELECT COUNT(*) AS row_count FROM read_parquet(''$S3Path'')')"

$reader = $cmd.ExecuteReader()
$table  = New-Object System.Data.DataTable
$table.Load($reader)
$conn.Close()

$table | Format-Table -AutoSize
Write-Host "PASS: OPENQUERY returned $($table.Rows[0]['row_count']) rows from $S3Path"
```

**Step 2: Run it**

```powershell
pwsh -File scripts/test-openquery-s3.ps1 -S3Path "s3://your-bucket/data/*.parquet"
```

Expected:
```
row_count
---------
     1234

PASS: OPENQUERY returned 1234 rows from s3://your-bucket/data/*.parquet
```

**Step 3: Commit**

```bash
git add scripts/test-openquery-s3.ps1
git commit -m "test: add OPENQUERY S3 parquet end-to-end test"
```

---

## Task 10: Validate cross-source join

**Files:**
- Create: `scripts/test-cross-join.ps1`

**Step 1: Write the cross-source join test**

This test uses `sys.databases` as the local SQL Server table — no test data setup required. It proves a single T-SQL statement spans both data sources.

```powershell
# scripts/test-cross-join.ps1

param(
    [Parameter(Mandatory)][string]$S3Path
)

$password = Get-Secret -Name SQL2025SD01 -AsPlainText
$connStr  = "Driver={ODBC Driver 18 for SQL Server};Server=localhost;Database=master;UID=sa;PWD=$password;TrustServerCertificate=yes;"
$conn     = New-Object System.Data.Odbc.OdbcConnection($connStr)
$conn.Open()

$cmd = $conn.CreateCommand()
$cmd.CommandText = @"
SELECT
    d.name       AS sql_server_db,
    p.row_count  AS parquet_row_count
FROM sys.databases d
CROSS JOIN OPENQUERY(DUCKDB, 'SELECT COUNT(*) AS row_count FROM read_parquet(''$S3Path'')') p
"@

$reader = $cmd.ExecuteReader()
$table  = New-Object System.Data.DataTable
$table.Load($reader)
$conn.Close()

$table | Format-Table -AutoSize
Write-Host "PASS: Cross-source join succeeded — $($table.Rows.Count) rows returned."
```

**Step 2: Run it**

```powershell
pwsh -File scripts/test-cross-join.ps1 -S3Path "s3://your-bucket/data/*.parquet"
```

Expected: Each SQL Server database listed alongside the parquet row count — proving both sources are joined in one query.

```
sql_server_db  parquet_row_count
-------------  -----------------
master                      1234
tempdb                      1234
model                       1234
msdb                        1234

PASS: Cross-source join succeeded — 4 rows returned.
```

**Step 3: Commit**

```bash
git add scripts/test-cross-join.ps1
git commit -m "test: add cross-source SQL Server + S3 parquet join validation"
```

---

## Notes

### Extension autoloading
`autoinstall_known_extensions` and `autoload_known_extensions` are set to `true` in the DuckDB setup (Task 3). This means DuckDB will automatically load `httpfs` and `aws` when it sees an `s3://` path in `read_parquet()`. Explicit `LOAD` statements inside `OPENQUERY` are not required.

### Future: migrating to instance roles
When ready, replace the static key secret in DuckDB with:
```sql
CREATE OR REPLACE PERSISTENT SECRET aws_s3 (
    TYPE     S3,
    PROVIDER CREDENTIAL_CHAIN
);
```
No linked server, DSN, or query changes are needed.

### Query performance rule
Always push filters and aggregations **inside** the `OPENQUERY` block. DuckDB applies them before transferring data to SQL Server. Filters placed outside `OPENQUERY` (in the T-SQL wrapper) are applied by SQL Server after receiving the full rowset from DuckDB.
