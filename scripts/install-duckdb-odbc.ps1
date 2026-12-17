# scripts/install-duckdb-odbc.ps1
# Downloads and registers the DuckDB ODBC driver for Windows.
# Must be run as Administrator.

param(
    # duckdb/duckdb-odbc release tag. ODBC tags are the DuckDB engine version plus a
    # driver patch number, e.g. "v2.0.1.0" ships DuckDB v2.0.1. Use "latest" for the newest.
    [string]$Version = "v2.0.1.0"
)

$ErrorActionPreference = 'Stop'

if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw "This script must be run as Administrator."
}

$installDir = "C:\duckdb"
$zipName    = "duckdb_odbc-windows-amd64.zip"
$zipUrl     = if ($Version -eq 'latest') {
    "https://github.com/duckdb/duckdb-odbc/releases/latest/download/$zipName"
} else {
    "https://github.com/duckdb/duckdb-odbc/releases/download/$Version/$zipName"
}
$zipPath    = "$env:TEMP\duckdb_odbc.zip"

Write-Host "Downloading DuckDB ODBC driver ($Version)..."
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
