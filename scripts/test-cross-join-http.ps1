# scripts/test-cross-join-http.ps1
# Proves unified query surface: joins SQL Server sys.databases with an HTTPS parquet
# file in a single T-SQL statement.
# Run AFTER: test-openquery-http.ps1 passes

param(
    [string]$SqlServer = "DESKTOP-NJQ8413\SQL2025"
)

$ErrorActionPreference = 'Stop'

$parquetUrl = "http://blobs.duckdb.org/train_services.parquet"
$connStr    = "Driver={ODBC Driver 18 for SQL Server};Server=$SqlServer;Database=master;Trusted_Connection=yes;TrustServerCertificate=yes;"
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
Write-Host "PASS: Cross-source join succeeded - $($table.Rows.Count) rows returned."
Write-Host "Each SQL Server database row is paired with parquet row count: $($table.Rows[0]['parquet_row_count'])"
