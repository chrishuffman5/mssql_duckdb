# scripts/register-dsn.ps1
# Registers a System DSN named DuckDB_S3 pointing to C:\duckdb\s3.duckdb.
# Must be run as Administrator (System DSNs require elevated rights).
# Run AFTER: install-duckdb-odbc.ps1

param(
    # Full SQL Server instance name, e.g. "DESKTOP-NJQ8413\SQL2025" (named) or "DESKTOP-NJQ8413" (default)
    [string]$SqlServer = "DESKTOP-NJQ8413\SQL2025"
)

$ErrorActionPreference = 'Stop'

if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw "This script must be run as Administrator."
}

# Register System DSN via registry (Add-OdbcDsn requires installer API which fails
# when the driver was registered directly via registry rather than through odbcconf)
$iniPath    = "HKLM:\SOFTWARE\ODBC\ODBC.INI"
$dsnKey     = "$iniPath\DuckDB_S3"
$sourcesKey = "$iniPath\ODBC Data Sources"

if (-not (Test-Path $dsnKey))     { New-Item -Path $dsnKey     -Force | Out-Null }
if (-not (Test-Path $sourcesKey)) { New-Item -Path $sourcesKey -Force | Out-Null }

Set-ItemProperty -Path $dsnKey     -Name "Driver"              -Value "C:\duckdb\duckdb_odbc.dll"
Set-ItemProperty -Path $dsnKey     -Name "Database"            -Value "C:\duckdb\s3.duckdb"
Set-ItemProperty -Path $dsnKey     -Name "extension_directory" -Value "C:\duckdb\extensions"
Set-ItemProperty -Path $sourcesKey -Name "DuckDB_S3"           -Value "DuckDB Driver"

Write-Host "System DSN 'DuckDB_S3' registered."
Get-OdbcDsn -Name "DuckDB_S3" -DsnType System | Format-List

# Derive Windows service name from the instance portion of $SqlServer
# Named instance (e.g. SERVER\SQL2025) → MSSQL$SQL2025
# Default instance (e.g. SERVER)        → MSSQLSERVER
if ($SqlServer -match '\\(.+)$') {
    $svcName = "MSSQL`$$($Matches[1])"
} else {
    $svcName = "MSSQLSERVER"
}

# Grant SQL Server service account read access to the DuckDB directory
$svc = Get-WmiObject Win32_Service -Filter "Name='$svcName'" -ErrorAction SilentlyContinue
if ($svc) {
    $account = $svc.StartName
    icacls "C:\duckdb" /grant "${account}:(OI)(CI)R" /T | Out-Null
    Write-Host "Read access granted to '$account' on C:\duckdb"
} else {
    Write-Host "Note: '$svcName' service not found — grant C:\duckdb read access to the SQL Server service account manually."
}
