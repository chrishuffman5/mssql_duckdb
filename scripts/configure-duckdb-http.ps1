# scripts/configure-duckdb-http.ps1
# Installs the httpfs extension and enables autoloading for HTTP/HTTPS parquet access.
# No AWS credentials required. Run AFTER: install-duckdb-odbc.ps1

$ErrorActionPreference = 'Stop'

# Use an in-memory database so this script can run even while SQL Server holds
# an exclusive lock on s3.duckdb. Extension installation is filesystem-level and
# does not require a persistent database file.
$conn = New-Object System.Data.Odbc.OdbcConnection("Driver={DuckDB Driver};Database=:memory:;")
$conn.Open()

$statements = @(
    # Install extensions to C:\duckdb\extensions so the SQL Server service account
    # can read them (it already has read access to all of C:\duckdb).
    "SET extension_directory = 'C:\duckdb\extensions'",
    "FORCE INSTALL httpfs",
    "LOAD httpfs"
)

foreach ($sql in $statements) {
    $cmd = $conn.CreateCommand()
    $cmd.CommandText = $sql
    $cmd.ExecuteNonQuery() | Out-Null
    Write-Host "OK: $sql"
}

$conn.Close()
Write-Host "`nDuckDB httpfs extension installed to C:\duckdb\extensions"
