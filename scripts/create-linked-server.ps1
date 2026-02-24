# scripts/create-linked-server.ps1
# Creates the DUCKDB linked server in SQL Server using MSDASQL and the DuckDB_S3 DSN.
# Requires sysadmin on SQL Server.
# Run AFTER: configure-msdasql.ps1

param(
    [string]$SqlServer = "DESKTOP-NJQ8413\SQL2025"
)

$ErrorActionPreference = 'Stop'

$connStr = "Driver={ODBC Driver 18 for SQL Server};Server=$SqlServer;Database=master;Trusted_Connection=yes;TrustServerCertificate=yes;"
$conn    = New-Object System.Data.Odbc.OdbcConnection($connStr)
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
Write-Host "Verify with: pwsh -File scripts/test-linked-server.ps1"
