# scripts/configure-msdasql.ps1
# Enables AllowInProcess on MSDASQL so DuckDB ODBC driver can load in-process.
# Requires sysadmin on SQL Server.
# Run AFTER: install-duckdb-odbc.ps1, register-dsn.ps1

param(
    [string]$SqlServer = "DESKTOP-NJQ8413\SQL2025"
)

$ErrorActionPreference = 'Stop'

$connStr = "Driver={ODBC Driver 18 for SQL Server};Server=$SqlServer;Database=master;Trusted_Connection=yes;TrustServerCertificate=yes;"
$conn    = New-Object System.Data.Odbc.OdbcConnection($connStr)
$conn.Open()

$cmd = $conn.CreateCommand()
$cmd.CommandText = "EXEC master.dbo.sp_MSset_oledb_prop N'MSDASQL', N'AllowInProcess', 1"
$cmd.ExecuteNonQuery() | Out-Null

$conn.Close()
Write-Host "MSDASQL AllowInProcess enabled."
Write-Host "Verify with: pwsh -File scripts/test-msdasql-config.ps1"
