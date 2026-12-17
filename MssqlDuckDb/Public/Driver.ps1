function Get-DuckDbOdbcDriver {
    <#
    .SYNOPSIS
    Shows the DuckDB ODBC driver registered on this computer and its engine version.

    .DESCRIPTION
    Reads the driver registration from the ODBC registry and asks the driver for its DuckDB
    version. Returns nothing when the driver is not registered, so it can be used as a test.

    The version is read in a short-lived child process, so calling this does not load the driver
    DLL into your session and does not block a later upgrade.

    Elevation is not needed.

    .PARAMETER DriverName
    Name the driver is registered under in ODBC. Default 'DuckDB Driver'. Change it only to keep two driver versions side by side.

    .EXAMPLE
    Get-DuckDbOdbcDriver

    DriverName    : DuckDB Driver
    DriverPath    : C:\duckdb\duckdb_odbc.dll
    InstallPath   : C:\duckdb
    FileExists    : True
    EngineVersion : v2.0.1

    Show the installed driver.

    .EXAMPLE
    if (-not (Get-DuckDbOdbcDriver)) { Install-DuckDbOdbcDriver }

    Install only when no driver is registered.

    .EXAMPLE
    (Get-DuckDbOdbcDriver).EngineVersion -eq 'v2.0.1'

    True

    Check for a specific engine version in a compliance script.

    .OUTPUTS
    An object with DriverName, DriverPath, InstallPath, FileExists and EngineVersion, or nothing if the driver is not registered. EngineVersion is empty when the driver cannot be loaded.

    .LINK
    Install-DuckDbOdbcDriver
    #>
    [CmdletBinding()]
    param(
        [ValidatePattern('^[^{};=]+$')][string]$DriverName = 'DuckDB Driver'
    )
    $reg = Get-DriverRegistration -DriverName $DriverName
    if (-not $reg) { return }
    $exists = [bool]($reg.Driver -and (Test-Path -LiteralPath $reg.Driver))
    $engine = $null
    if ($exists) { $engine = Get-DriverEngineVersion -DriverName $DriverName }
    [pscustomobject]@{
        DriverName    = $DriverName
        DriverPath    = $reg.Driver
        InstallPath   = if ($reg.Driver) { Split-Path -Parent $reg.Driver } else { $null }
        FileExists    = $exists
        EngineVersion = $engine
    }
}

function Install-DuckDbOdbcDriver {
    <#
    .SYNOPSIS
    Installs or upgrades the DuckDB ODBC driver and registers it with Windows.

    .DESCRIPTION
    Downloads a duckdb/duckdb-odbc release, or takes a local copy of the zip for hosts without
    internet access, verifies its SHA-256, copies the driver into -InstallPath and writes the
    64-bit ODBC driver registration.

    Safe to re-run. A pinned version that is already installed returns immediately without
    downloading. Otherwise the downloaded DLL is compared with the installed one and files are
    copied only when they differ. The output's Changed property says whether anything was done.

    Verification: for versions this module knows (currently v2.0.1.0) the zip must match the
    recorded SHA-256. For any other version, or 'latest', pass -Sha256 yourself; without it the
    install proceeds with a warning that shows the hash.

    SQL Server loads the driver into its own process, so the DLL cannot be replaced while the
    service is running. Pass -SqlInstance with -RestartSqlService to have the service (and any
    running dependents such as SQL Server Agent) stopped and started around the file copy.
    Without those, the command stops with an error and changes nothing.

    .PARAMETER Version
    duckdb-odbc release tag such as 'v2.0.1.0', or 'latest'. The tag is the DuckDB engine version plus a driver patch number, so v2.0.1.0 ships DuckDB v2.0.1. Default 'v2.0.1.0'.

    .PARAMETER SourcePath
    Path of a local or UNC copy of duckdb_odbc-windows-amd64.zip. Nothing is downloaded.

    .PARAMETER Sha256
    Expected SHA-256 of the zip (64 hex characters). The install stops if it does not match.

    .PARAMETER InstallPath
    Folder that holds the driver. Default 'C:\duckdb'.

    .PARAMETER DriverName
    Name the driver is registered under in ODBC. Default 'DuckDB Driver'. Change it only to keep two driver versions side by side.

    .PARAMETER SqlInstance
    Instance whose service should be restarted when -RestartSqlService is used, for example 'localhost' or 'SQL01\REPORTING'.

    .PARAMETER RestartSqlService
    Stop and start the SQL Server service if the driver file is in use. Requires -SqlInstance.

    .PARAMETER Force
    Copy the files and rewrite the registration even when the installed driver already matches.

    .EXAMPLE
    Install-DuckDbOdbcDriver

    DriverName    : DuckDB Driver
    DriverPath    : C:\duckdb\duckdb_odbc.dll
    InstallPath   : C:\duckdb
    FileExists    : True
    EngineVersion : v2.0.1
    Changed       : True

    Download, verify and install the default version to C:\duckdb.

    .EXAMPLE
    Install-DuckDbOdbcDriver -SourcePath \\fileserver\software\duckdb_odbc-windows-amd64.zip

    Install from a local copy. A zip that is byte-identical to a known release is accepted; anything else needs -Sha256 or produces a warning.

    .EXAMPLE
    Install-DuckDbOdbcDriver -Version v2.0.1.0 -SqlInstance localhost -RestartSqlService

    Upgrade on a running server. SQL Server is restarted only if the file has to be replaced.

    .EXAMPLE
    Install-DuckDbOdbcDriver -Version v2.1.0.0 -Sha256 0f3c...e9a1

    Install a version this module has no recorded hash for, supplying the hash from the release page.

    .EXAMPLE
    (Install-DuckDbOdbcDriver).Changed

    False

    Re-running against an up-to-date host does nothing and reports Changed = False.

    .OUTPUTS
    An object with DriverName, DriverPath, InstallPath, FileExists, EngineVersion and Changed.

    .NOTES
    Requires elevation. A PowerShell session that has run DuckDB queries holds the DLL too; upgrade from a new session.

    .LINK
    Get-DuckDbOdbcDriver

    .LINK
    Uninstall-DuckDbOdbcDriver

    .LINK
    Save-DuckDbOfflineBundle
    #>
    [CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Download')]
    param(
        [Parameter(ParameterSetName = 'Download')][string]$Version = $script:DefaultOdbcVersion,
        [Parameter(ParameterSetName = 'Offline', Mandatory)][string]$SourcePath,
        [ValidatePattern('^[0-9a-fA-F]{64}$')][string]$Sha256,
        [string]$InstallPath = 'C:\duckdb',
        [ValidatePattern('^[^{};=]+$')][string]$DriverName = 'DuckDB Driver',
        [string]$SqlInstance,
        [switch]$RestartSqlService,
        [switch]$Force
    )

    Assert-Administrator -Action 'Installing the DuckDB ODBC driver'
    if ($RestartSqlService -and -not $SqlInstance) {
        throw '-RestartSqlService needs -SqlInstance so the right service can be found.'
    }

    $targetDll = Join-Path $InstallPath 'duckdb_odbc.dll'
    $current   = Get-DuckDbOdbcDriver -DriverName $DriverName

    # Fast path: a pinned version that is already installed needs no download.
    if ($PSCmdlet.ParameterSetName -eq 'Download' -and $Version -ne 'latest' -and -not $Force -and
        $current -and $current.FileExists -and $current.DriverPath -eq $targetDll -and
        $current.EngineVersion -eq (Get-EngineVersionFromTag -Tag $Version)) {
        Write-Verbose "DuckDB ODBC driver $Version is already installed at $InstallPath."
        return $current | Add-Member -NotePropertyName Changed -NotePropertyValue $false -PassThru
    }

    $work = New-TempDirectory
    try {
        # 1. Obtain the zip
        if ($PSCmdlet.ParameterSetName -eq 'Offline') {
            if (-not (Test-Path -LiteralPath $SourcePath -PathType Leaf)) { throw "Driver zip not found: $SourcePath" }
            $zip = $SourcePath
            $expected = $Sha256
        } else {
            $zip = Join-Path $work $script:DriverZipName
            $uri = if ($Version -eq 'latest') {
                "$script:OdbcReleaseBaseUri/latest/download/$script:DriverZipName"
            } else {
                "$script:OdbcReleaseBaseUri/download/$Version/$script:DriverZipName"
            }
            Invoke-Download -Uri $uri -OutFile $zip
            $expected = if ($Sha256) { $Sha256 } else { $script:KnownDriverSha256[$Version] }
        }

        # 2. Verify
        $actual = Get-FileSha256 -Path $zip
        if (-not $expected -and $PSCmdlet.ParameterSetName -eq 'Offline' -and $script:KnownDriverSha256.Values -contains $actual) {
            # A local zip with no -Sha256 is accepted when it is byte-identical to a release this module knows.
            $expected = $actual
        }
        if ($expected) {
            if ($actual -ne $expected.ToLowerInvariant()) {
                throw "SHA-256 mismatch for the driver zip. Expected $expected, got $actual."
            }
            Write-Verbose "SHA-256 verified: $actual"
        } else {
            Write-Warning "Driver zip was not verified (no -Sha256 given and no known hash for this version). SHA-256: $actual"
        }

        # 3. Stage and compare
        $stage = Join-Path $work 'stage'
        Expand-Archive -LiteralPath $zip -DestinationPath $stage -Force
        $stagedDll = Join-Path $stage 'duckdb_odbc.dll'
        if (-not (Test-Path -LiteralPath $stagedDll)) { throw "duckdb_odbc.dll was not found in the driver zip." }

        $sameBinary = (Test-Path -LiteralPath $targetDll) -and
                      ((Get-FileSha256 -Path $targetDll) -eq (Get-FileSha256 -Path $stagedDll))
        $changed = $false

        # 4. Copy files
        if (-not $sameBinary -or $Force) {
            if ($PSCmdlet.ShouldProcess($InstallPath, 'Install DuckDB ODBC driver files')) {
                $svcName = $null; $dependents = @()
                if (Test-FileLocked -Path $targetDll) {
                    if (-not $RestartSqlService) {
                        throw ("$targetDll is in use, so it cannot be replaced. Stop the SQL Server service first " +
                               "(or pass -SqlInstance and -RestartSqlService). If this PowerShell session has run " +
                               "DuckDB queries it also holds the file; use a new session.")
                    }
                    $svcName    = Resolve-SqlServiceName -SqlInstance $SqlInstance
                    $dependents = @((Get-Service -Name $svcName).DependentServices | Where-Object { $_.Status -eq 'Running' })
                    Write-Verbose "Stopping $svcName"
                    Stop-Service -Name $svcName -Force
                }
                try {
                    New-Item -ItemType Directory -Path $InstallPath -Force | Out-Null
                    Copy-Item -Path (Join-Path $stage '*') -Destination $InstallPath -Recurse -Force
                    $changed = $true
                } finally {
                    if ($svcName) {
                        Write-Verbose "Starting $svcName"
                        Start-Service -Name $svcName
                        foreach ($d in $dependents) { Start-Service -Name $d.Name }
                    }
                }
            }
        }

        # 5. Register
        $setupDll = Join-Path $InstallPath 'duckdb_odbc_setup.dll'
        if (-not (Test-Path -LiteralPath $setupDll)) { $setupDll = $targetDll }
        $driverKey  = Join-Path $script:OdbcRegistryRoot "ODBCINST.INI\$DriverName"
        $driversKey = Join-Path $script:OdbcRegistryRoot 'ODBCINST.INI\ODBC Drivers'
        $reg = Get-DriverRegistration -DriverName $DriverName
        $regSetup = if ($reg -and $reg.PSObject.Properties['Setup']) { $reg.Setup } else { $null }
        if (-not $reg -or $reg.Driver -ne $targetDll -or $regSetup -ne $setupDll) {
            if ($PSCmdlet.ShouldProcess($DriverName, 'Register ODBC driver')) {
                if (-not (Test-Path $driverKey))  { New-Item -Path $driverKey  -Force | Out-Null }
                if (-not (Test-Path $driversKey)) { New-Item -Path $driversKey -Force | Out-Null }
                Set-ItemProperty -Path $driverKey  -Name 'Driver'    -Value $targetDll
                Set-ItemProperty -Path $driverKey  -Name 'Setup'     -Value $setupDll
                Set-ItemProperty -Path $driverKey  -Name 'FileUsage' -Value 1 -Type DWord
                Set-ItemProperty -Path $driversKey -Name $DriverName -Value 'Installed'
                $changed = $true
            }
        }
    } finally {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }

    $result = Get-DuckDbOdbcDriver -DriverName $DriverName
    if ($result) { $result | Add-Member -NotePropertyName Changed -NotePropertyValue $changed -PassThru }
}

function Uninstall-DuckDbOdbcDriver {
    <#
    .SYNOPSIS
    Removes the DuckDB ODBC driver registration, and optionally its files.

    .DESCRIPTION
    Always removes the driver's ODBC registry entries. With -RemoveFiles it also deletes the
    driver binaries (duckdb_odbc.dll, duckdb_odbc_setup.dll, odbc_install.exe) and the
    'extensions' and 'temp' folders under the install path, and removes the install folder itself
    if nothing else is left in it.

    Database files and the 'secrets' folder are never deleted.

    Remove linked servers and DSNs that use the driver first; Uninstall-DuckDbLinkedServer does
    all three in the right order.

    .PARAMETER DriverName
    Name the driver is registered under in ODBC. Default 'DuckDB Driver'. Change it only to keep two driver versions side by side.

    .PARAMETER RemoveFiles
    Also delete the driver binaries, extensions and temp files. A file SQL Server still has loaded produces a warning and is left for you to delete after the service restarts.

    .EXAMPLE
    Uninstall-DuckDbOdbcDriver

    Remove the registration after a confirmation prompt. Files stay on disk.

    .EXAMPLE
    Uninstall-DuckDbOdbcDriver -RemoveFiles -Confirm:$false

    Remove the registration and the files without prompting.

    .EXAMPLE
    Uninstall-DuckDbOdbcDriver -DriverName 'DuckDB Driver 1.4' -WhatIf

    Show what would be removed for a side-by-side driver registration.

    .OUTPUTS
    None.

    .NOTES
    Requires elevation.

    .LINK
    Install-DuckDbOdbcDriver

    .LINK
    Uninstall-DuckDbLinkedServer
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
        [ValidatePattern('^[^{};=]+$')][string]$DriverName = 'DuckDB Driver',
        [switch]$RemoveFiles
    )
    Assert-Administrator -Action 'Removing the DuckDB ODBC driver'
    $reg = Get-DriverRegistration -DriverName $DriverName
    if (-not $reg) {
        Write-Verbose "Driver '$DriverName' is not registered."
        return
    }
    $installPath = if ($reg.Driver) { Split-Path -Parent $reg.Driver } else { $null }

    if ($PSCmdlet.ShouldProcess($DriverName, 'Remove ODBC driver registration')) {
        Remove-Item -Path (Join-Path $script:OdbcRegistryRoot "ODBCINST.INI\$DriverName") -Recurse -Force
        $driversKey = Join-Path $script:OdbcRegistryRoot 'ODBCINST.INI\ODBC Drivers'
        Remove-ItemProperty -Path $driversKey -Name $DriverName -ErrorAction SilentlyContinue
    }

    if ($RemoveFiles -and $installPath -and (Test-Path -LiteralPath $installPath)) {
        if ($PSCmdlet.ShouldProcess($installPath, 'Delete driver binaries, extensions and temp files')) {
            foreach ($f in 'duckdb_odbc.dll', 'duckdb_odbc_setup.dll', 'odbc_install.exe') {
                $file = Join-Path $installPath $f
                if (Test-Path -LiteralPath $file) {
                    try {
                        Remove-Item -LiteralPath $file -Force
                    } catch {
                        Write-Warning "$file could not be deleted because it is in use. SQL Server keeps the driver loaded until the service restarts; delete the file after that."
                    }
                }
            }
            foreach ($d in 'extensions', 'temp') {
                Remove-Item -LiteralPath (Join-Path $installPath $d) -Recurse -Force -ErrorAction SilentlyContinue
            }
            if (-not (Get-ChildItem -LiteralPath $installPath -Force)) {
                Remove-Item -LiteralPath $installPath -Force
            }
        }
    }
}
