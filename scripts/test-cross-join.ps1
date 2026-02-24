# scripts/test-cross-join.ps1
# Proves unified query surface: joins SQL Server sys.databases with S3 parquet in one T-SQL statement.
# Run AFTER: test-openquery-s3.ps1 passes
# Usage: pwsh -File test-cross-join.ps1 -S3Path "s3://my-bucket/data/*.parquet"

param(
    [Parameter(Mandatory)][string]$S3Path,
    [string]$SqlServer = "DESKTOP-NJQ8413\SQL2025"
)

$ErrorActionPreference = 'Stop'

$connStr = "Driver={ODBC Driver 18 for SQL Server};Server=$SqlServer;Database=master;Trusted_Connection=yes;TrustServerCertificate=yes;"
$conn    = New-Object System.Data.Odbc.OdbcConnection($connStr)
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
