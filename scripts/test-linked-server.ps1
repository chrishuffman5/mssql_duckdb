# scripts/test-linked-server.ps1
# Tests that SQL Server can reach the DUCKDB linked server.
# Run AFTER: create-linked-server.ps1

param(
    [string]$SqlServer = "DESKTOP-NJQ8413\SQL2025"
)

$ErrorActionPreference = 'Stop'

$connStr = "Driver={ODBC Driver 18 for SQL Server};Server=$SqlServer;Database=master;Trusted_Connection=yes;TrustServerCertificate=yes;"
$conn    = New-Object System.Data.Odbc.OdbcConnection($connStr)
$conn.Open()

$cmd = $conn.CreateCommand()
$cmd.CommandText = "SELECT * FROM OPENQUERY(DUCKDB, 'SELECT 1 AS connected')"
try {
    $reader = $cmd.ExecuteReader()
    $reader.Close()
    Write-Host "PASS: Linked server DUCKDB is reachable."
} catch {
    Write-Host "FAIL: $_"
    Write-Host ""
    Write-Host "Troubleshooting:"
    Write-Host "  1. Verify AllowInProcess=1: pwsh -File scripts/test-msdasql-config.ps1"
    Write-Host "  2. Verify DSN exists:       Get-OdbcDsn -Name DuckDB_S3 -DsnType System"
    Write-Host "  3. Verify DLL exists:       Test-Path C:\duckdb\duckdb_odbc.dll"
    Write-Host "  4. Verify file permissions: icacls C:\duckdb"
}

$conn.Close()
