# scripts/test-openquery-s3.ps1
# Tests an OPENQUERY passthrough from SQL Server through DuckDB to S3 parquet.
# Run AFTER: test-linked-server.ps1 passes
# Usage: pwsh -File test-openquery-s3.ps1 -S3Path "s3://my-bucket/data/*.parquet"

param(
    [Parameter(Mandatory)][string]$S3Path,
    [string]$SqlServer = "DESKTOP-NJQ8413\SQL2025"
)

$ErrorActionPreference = 'Stop'

$connStr = "Driver={ODBC Driver 18 for SQL Server};Server=$SqlServer;Database=master;Trusted_Connection=yes;TrustServerCertificate=yes;"
$conn    = New-Object System.Data.Odbc.OdbcConnection($connStr)
$conn.Open()

$cmd = $conn.CreateCommand()
$cmd.CommandText = "SELECT * FROM OPENQUERY(DUCKDB, 'SELECT COUNT(*) AS row_count FROM read_parquet(''$S3Path'')')"

$reader = $cmd.ExecuteReader()
$table  = New-Object System.Data.DataTable
$table.Load($reader)
$conn.Close()

$table | Format-Table -AutoSize
Write-Host "PASS: OPENQUERY returned $($table.Rows[0]['row_count']) rows from $S3Path"
