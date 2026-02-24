# scripts/test-openquery-http.ps1
# Tests OPENQUERY passthrough from SQL Server through DuckDB to an HTTPS parquet file.
# Run AFTER: test-linked-server.ps1 passes
# Usage: pwsh -File scripts/test-openquery-http.ps1

param(
    [string]$SqlServer = "DESKTOP-NJQ8413\SQL2025"
)

$ErrorActionPreference = 'Stop'

$parquetUrl = "http://blobs.duckdb.org/train_services.parquet"
$connStr    = "Driver={ODBC Driver 18 for SQL Server};Server=$SqlServer;Database=master;Trusted_Connection=yes;TrustServerCertificate=yes;"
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
