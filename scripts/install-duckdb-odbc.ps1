# scripts/install-duckdb-odbc.ps1
# Downloads and registers the DuckDB ODBC driver for Windows.
# Must be run as Administrator.

$ErrorActionPreference = 'Stop'

if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw "This script must be run as Administrator."
}

$installDir = "C:\duckdb"
$zipUrl     = "https://github.com/duckdb/duckdb-odbc/releases/latest/download/duckdb_odbc-windows-amd64.zip"
$zipPath    = "$env:TEMP\duckdb_odbc.zip"

Write-Host "Downloading DuckDB ODBC driver..."
Invoke-WebRequest -Uri $zipUrl -OutFile $zipPath -UseBasicParsing

New-Item -ItemType Directory -Path $installDir -Force | Out-Null
Expand-Archive -Path $zipPath -DestinationPath $installDir -Force

$dllPath = "$installDir\duckdb_odbc.dll"

# Register driver directly in the registry (equivalent to odbcconf INSTALLDRIVER)
$regBase = "HKLM:\SOFTWARE\ODBC\ODBCINST.INI"

$driverKey = "$regBase\DuckDB Driver"
if (-not (Test-Path $driverKey)) { New-Item -Path $driverKey -Force | Out-Null }
Set-ItemProperty -Path $driverKey -Name "Driver"    -Value $dllPath
Set-ItemProperty -Path $driverKey -Name "Setup"     -Value $dllPath
Set-ItemProperty -Path $driverKey -Name "FileUsage" -Value 1 -Type DWord

$driversKey = "$regBase\ODBC Drivers"
if (-not (Test-Path $driversKey)) { New-Item -Path $driversKey -Force | Out-Null }
Set-ItemProperty -Path $driversKey -Name "DuckDB Driver" -Value "Installed"

Remove-Item $zipPath -Force -ErrorAction SilentlyContinue

Write-Host "DuckDB ODBC driver installed to $installDir"
Write-Host "Verify with: Get-OdbcDriver -Name 'DuckDB Driver'"
