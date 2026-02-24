# scripts/test-msdasql-config.ps1
# Shows current AllowInProcess setting for MSDASQL in SQL Server.
# Run before and after configure-msdasql.ps1 to verify the change.

param(
    [string]$SqlServer = "DESKTOP-NJQ8413\SQL2025"
)

$ErrorActionPreference = 'Stop'

$connStr = "Driver={ODBC Driver 18 for SQL Server};Server=$SqlServer;Database=master;Trusted_Connection=yes;TrustServerCertificate=yes;"
$conn    = New-Object System.Data.Odbc.OdbcConnection($connStr)
$conn.Open()

$cmd = $conn.CreateCommand()
$cmd.CommandText = "EXEC sp_enum_oledb_providers"
$reader = $cmd.ExecuteReader()
$table  = New-Object System.Data.DataTable
$table.Load($reader)
$conn.Close()

$table | Where-Object { $_.'Provider Name' -like '*MSDASQL*' } | Format-Table -AutoSize
