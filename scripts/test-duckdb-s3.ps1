# scripts/test-duckdb-s3.ps1
# Validates DuckDB ODBC -> S3 connectivity independently of SQL Server.
# Run AFTER: configure-duckdb.ps1, register-dsn.ps1
# Usage: pwsh -File test-duckdb-s3.ps1 -S3Path "s3://my-bucket/path/*.parquet"

param(
    [Parameter(Mandatory)][string]$S3Path
)

$ErrorActionPreference = 'Stop'

$conn = New-Object System.Data.Odbc.OdbcConnection("DSN=DuckDB_S3")
$conn.Open()

$cmd = $conn.CreateCommand()
$cmd.CommandText = "SELECT COUNT(*) FROM read_parquet('$S3Path')"
$count = $cmd.ExecuteScalar()
$conn.Close()

Write-Host "PASS: Row count from ${S3Path}: $count"
