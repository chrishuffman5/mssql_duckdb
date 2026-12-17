Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

foreach ($folder in 'Private', 'Public') {
    $path = Join-Path $PSScriptRoot $folder
    foreach ($file in (Get-ChildItem -Path $path -Filter '*.ps1' | Sort-Object Name)) {
        . $file.FullName
    }
}
