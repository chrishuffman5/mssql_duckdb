# scripts/setup-sqlserver-extensions.ps1
# Copies DuckDB extensions installed for the current user into the SQL Server service
# account's profile, so that OPENQUERY can load them without needing to download or
# write to a restricted profile directory.
# Must be run as Administrator.
# Run AFTER: configure-duckdb-http.ps1

param(
    # Full SQL Server instance name, e.g. "DESKTOP-NJQ8413\SQL2025" (named) or "DESKTOP-NJQ8413" (default)
    [string]$SqlServer = "DESKTOP-NJQ8413\SQL2025"
)

$ErrorActionPreference = 'Stop'

if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw "This script must be run as Administrator."
}

# Derive Windows service name and service profile path from $SqlServer
# Named instance (e.g. SERVER\SQL2025) → service MSSQL$SQL2025, profile MSSQL$SQL2025
# Default instance (e.g. SERVER)        → service MSSQLSERVER,   profile MSSQLSERVER
if ($SqlServer -match '\\(.+)$') {
    $instanceName = $Matches[1]
    $svcName      = "MSSQL`$$instanceName"
    $svcProfile   = "C:\WINDOWS\ServiceProfiles\MSSQL`$$instanceName"
} else {
    $svcName    = "MSSQLSERVER"
    $svcProfile = "C:\WINDOWS\ServiceProfiles\MSSQLSERVER"
}

# Detect the DuckDB engine version the ODBC driver reports
$dbConn = New-Object System.Data.Odbc.OdbcConnection("Driver={DuckDB Driver};Database=:memory:;")
$dbConn.Open()
$dbCmd = $dbConn.CreateCommand()
$dbCmd.CommandText = "SELECT version()"
$duckdbVersion = $dbCmd.ExecuteScalar()   # e.g. "v2.0.1"
$dbConn.Close()
Write-Host "DuckDB engine version: $duckdbVersion"

# Locate the matching httpfs extension in the current user's profile
$userExtBase = "$env:USERPROFILE\.duckdb\extensions"
$versionPath = "$userExtBase\$duckdbVersion\windows_amd64"
$httpfsFile  = "$versionPath\httpfs.duckdb_extension"

if (-not (Test-Path $httpfsFile)) {
    throw "httpfs.duckdb_extension not found at $httpfsFile. Run configure-duckdb-http.ps1 first."
}

$relPath = "$duckdbVersion\windows_amd64"
Write-Host "Found: $httpfsFile"
Write-Host "Version/platform: $relPath"

# Copy to SQL Server service account profile
$svcExtTarget = "$svcProfile\.duckdb\extensions\$relPath"

New-Item -ItemType Directory -Path $svcExtTarget -Force | Out-Null
# Copy extension binary and its .info metadata file (DuckDB requires both)
Get-ChildItem -Path $versionPath -Filter "httpfs.*" | ForEach-Object {
    Copy-Item $_.FullName -Destination $svcExtTarget -Force
    Write-Host "Copied: $($_.Name)"
}

# Grant the service account full control of its own .duckdb directory so future
# extension operations (e.g. version upgrades) also succeed
icacls "$svcProfile\.duckdb" /grant "NT Service\${svcName}:(OI)(CI)F" /T | Out-Null
Write-Host "Granted NT Service\$svcName full control of $svcProfile\.duckdb"

Write-Host "`nDone. OPENQUERY via DuckDB linked server should now find the httpfs extension."
