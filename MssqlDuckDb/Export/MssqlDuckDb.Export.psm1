# Export sub-module: SQL Server tables -> zstd-compressed Parquet files, through DuckDB.
# Loaded as a nested module of MssqlDuckDb. It shares the parent's private helpers by loading
# the same file, because a nested module cannot see its parent's private functions.
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot '..\Private\Helpers.ps1')
foreach ($folder in 'Private', 'Public') {
    foreach ($file in (Get-ChildItem -Path (Join-Path $PSScriptRoot $folder) -Filter '*.ps1' | Sort-Object Name)) {
        . $file.FullName
    }
}

Export-ModuleMember -Function 'Export-DuckDbSqlTable', 'Export-DuckDbSqlDatabase', 'Get-DuckDbExport', 'Test-DuckDbExport'
