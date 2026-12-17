function Install-DuckDbExtension {
    <#
    .SYNOPSIS
    Installs DuckDB extensions into a shared folder that the SQL Server service can read.

    .DESCRIPTION
    DuckDB stores extensions per engine version, under
    <ExtensionDirectory>\<version>\windows_amd64. Installing into a shared folder (rather than a
    user profile) lets the SQL Server service account load them, and the DSN created by
    Register-DuckDbDsn points at the same folder.

    Sources:

    - Default: DuckDB's own extension repository.
    - -Repository: another repository URL, such as an internal mirror.
    - -SourcePath: a folder of <name>.duckdb_extension files, either directly in it or under
      <version>\windows_amd64 as produced by Save-DuckDbOfflineBundle. Nothing is downloaded.

    Each extension is loaded once after installing, which proves the file matches this engine
    build. An extension already present for the current engine version is skipped unless -Force
    is given.

    After a driver upgrade the engine version changes, so run this again to install the
    extensions for the new version.

    .PARAMETER Name
    Extension names. Default 'httpfs'. Common additions: 'aws' (S3 credential chain), 'postgres_scanner', 'sqlite_scanner'.

    .PARAMETER ExtensionDirectory
    Shared extension folder. Default 'C:\duckdb\extensions'. Must match the DSN's extension_directory.

    .PARAMETER SourcePath
    Folder holding extension files for an offline install. Cannot be combined with -Repository.

    .PARAMETER Repository
    Extension repository URL to install from instead of DuckDB's default.

    .PARAMETER DriverName
    Name the driver is registered under in ODBC. Default 'DuckDB Driver'. Change it only to keep two driver versions side by side.

    .PARAMETER Force
    Reinstall even when the extension is already present for this engine version.

    .EXAMPLE
    Install-DuckDbExtension -Name httpfs, aws

    Name   EngineVersion Path                                                         Installed Changed
    ----   ------------- ----                                                         --------- -------
    httpfs v2.0.1        C:\duckdb\extensions\v2.0.1\windows_amd64\httpfs.duckdb_exte...      True    True
    aws    v2.0.1        C:\duckdb\extensions\v2.0.1\windows_amd64\aws.duckdb_extension      True    True

    Install two extensions from DuckDB's repository.

    .EXAMPLE
    Install-DuckDbExtension -Name httpfs -SourcePath D:\duckdb-bundle\extensions

    Offline install from a bundle made with Save-DuckDbOfflineBundle.

    .EXAMPLE
    Install-DuckDbExtension -Name httpfs -Repository 'https://artifacts.corp.example/duckdb-extensions'

    Install from an internal mirror of the extension repository.

    .EXAMPLE
    Install-DuckDbExtension -Name httpfs -Force

    Replace an extension file that is already installed, for example after a corrupted download.

    .OUTPUTS
    One object per extension with Name, EngineVersion, Path, Installed and Changed.

    .NOTES
    Needs write access to the extension folder, which after Grant-DuckDbServiceAccess means an elevated session. Loads the driver DLL into the current session.

    .LINK
    Save-DuckDbOfflineBundle

    .LINK
    Register-DuckDbDsn
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [ValidatePattern('^[a-z0-9_]+$')][string[]]$Name = @('httpfs'),
        [string]$ExtensionDirectory = 'C:\duckdb\extensions',
        [string]$SourcePath,
        [string]$Repository,
        [ValidatePattern('^[^{};=]+$')][string]$DriverName = 'DuckDB Driver',
        [switch]$Force
    )

    if ($SourcePath -and $Repository) { throw 'Use either -SourcePath or -Repository, not both.' }
    if (-not (Get-DriverRegistration -DriverName $DriverName)) {
        throw "ODBC driver '$DriverName' is not registered. Run Install-DuckDbOdbcDriver first."
    }
    if (-not (Test-Path -LiteralPath $ExtensionDirectory)) {
        if ($PSCmdlet.ShouldProcess($ExtensionDirectory, 'Create extension directory')) {
            New-Item -ItemType Directory -Path $ExtensionDirectory -Force | Out-Null
        }
    }

    $connStr = New-DuckDbConnectionString -DriverName $DriverName -Setting @{
        extension_directory          = $ExtensionDirectory
        autoinstall_known_extensions = 'false'
    }
    $version   = Invoke-OdbcInternal -ConnectionString $connStr -Query 'SELECT version()' -Mode Scalar
    $targetDir = Join-Path (Join-Path $ExtensionDirectory $version) $script:DuckDbPlatform

    foreach ($ext in $Name) {
        $target  = Join-Path $targetDir "$ext.duckdb_extension"
        $changed = $false

        if ((Test-Path -LiteralPath $target) -and -not $Force) {
            Write-Verbose "Extension '$ext' is already installed for $version."
        } else {
            if ($SourcePath) {
                $candidates = @(
                    (Join-Path (Join-Path (Join-Path $SourcePath $version) $script:DuckDbPlatform) "$ext.duckdb_extension"),
                    (Join-Path $SourcePath "$ext.duckdb_extension")
                )
                $file = $candidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
                if (-not $file) {
                    throw "Extension file for '$ext' ($version) was not found under $SourcePath. Looked for: $($candidates -join '; ')"
                }
                $sql = "FORCE INSTALL '$(ConvertTo-SqlLiteral $file)'"
            } elseif ($Repository) {
                $sql = "FORCE INSTALL $ext FROM '$(ConvertTo-SqlLiteral $Repository)'"
            } else {
                $sql = "FORCE INSTALL $ext"
            }
            if ($PSCmdlet.ShouldProcess("$ext ($version)", 'Install DuckDB extension')) {
                Invoke-OdbcInternal -ConnectionString $connStr -Query $sql -Mode NonQuery
                # Loading proves the binary matches this engine build.
                Invoke-OdbcInternal -ConnectionString $connStr -Query "LOAD $ext" -Mode NonQuery
                $changed = $true
            }
        }

        [pscustomobject]@{
            Name          = $ext
            EngineVersion = $version
            Path          = $target
            Installed     = Test-Path -LiteralPath $target
            Changed       = $changed
        }
    }
}

function Save-DuckDbOfflineBundle {
    <#
    .SYNOPSIS
    Downloads the driver and extensions into a folder for installing on hosts without internet access.

    .DESCRIPTION
    Run this on a machine that can reach github.com and extensions.duckdb.org. Copy the resulting
    folder to the SQL Server host, or to a share or S3 bucket it can read, and install from it
    with Install-DuckDbLinkedServer -BundlePath (or the -SourcePath parameters of
    Install-DuckDbOdbcDriver and Install-DuckDbExtension).

    The bundle contains:

    - duckdb_odbc-windows-amd64.zip
    - extensions\<engine version>\windows_amd64\<name>.duckdb_extension, uncompressed
    - manifest.json with the driver version, engine version and the SHA-256 of every file

    The driver zip is verified against the hash recorded in this module, or -Sha256, before the
    bundle is written. Neither the DuckDB driver nor elevation is needed on the machine that
    builds the bundle.

    .PARAMETER Path
    Folder to write the bundle to. Created if it does not exist; existing files are overwritten.

    .PARAMETER Version
    duckdb-odbc release tag, such as 'v2.0.1.0'. 'latest' is not accepted, because the extensions must match an exact engine version. Default 'v2.0.1.0'.

    .PARAMETER Extension
    Extensions to include. Default 'httpfs'. Only DuckDB core extensions are available from this source.

    .PARAMETER Sha256
    Expected SHA-256 of the driver zip, for versions this module has no recorded hash for.

    .EXAMPLE
    Save-DuckDbOfflineBundle -Path D:\duckdb-bundle -Extension httpfs, aws

    Path          : D:\duckdb-bundle
    OdbcVersion   : v2.0.1.0
    EngineVersion : v2.0.1
    DriverZip     : D:\duckdb-bundle\duckdb_odbc-windows-amd64.zip
    DriverSha256  : 75a216dd175cbad31f308448974149d29cba204ae6f54121ee357958c76b3ddf
    Extensions    : {httpfs, aws}

    Build a bundle with the driver and two extensions.

    .EXAMPLE
    Save-DuckDbOfflineBundle -Path .\bundle; aws s3 sync .\bundle s3://corp-software/duckdb/v2.0.1.0/

    Build a bundle and publish it to a bucket that EC2 instances can read during provisioning.

    .EXAMPLE
    Get-Content D:\duckdb-bundle\manifest.json | ConvertFrom-Json | Select-Object -ExpandProperty files

    List the bundled files and their SHA-256 hashes.

    .OUTPUTS
    An object with Path, OdbcVersion, EngineVersion, DriverZip, DriverSha256 and Extensions.

    .LINK
    Install-DuckDbLinkedServer

    .LINK
    Install-DuckDbExtension
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$Version = $script:DefaultOdbcVersion,
        [ValidatePattern('^[a-z0-9_]+$')][string[]]$Extension = @('httpfs'),
        [ValidatePattern('^[0-9a-fA-F]{64}$')][string]$Sha256
    )
    $engine = Get-EngineVersionFromTag -Tag $Version
    New-Item -ItemType Directory -Path $Path -Force | Out-Null
    $Path = (Resolve-Path -LiteralPath $Path).ProviderPath

    $zip = Join-Path $Path $script:DriverZipName
    Invoke-Download -Uri "$script:OdbcReleaseBaseUri/download/$Version/$script:DriverZipName" -OutFile $zip
    $zipHash  = Get-FileSha256 -Path $zip
    $expected = if ($Sha256) { $Sha256 } else { $script:KnownDriverSha256[$Version] }
    if ($expected) {
        if ($zipHash -ne $expected.ToLowerInvariant()) {
            throw "SHA-256 mismatch for the driver zip. Expected $expected, got $zipHash."
        }
    } else {
        Write-Warning "Driver zip was not verified (no known hash for $Version). SHA-256: $zipHash"
    }

    $extDir = Join-Path (Join-Path (Join-Path $Path 'extensions') $engine) $script:DuckDbPlatform
    New-Item -ItemType Directory -Path $extDir -Force | Out-Null
    $files = @([ordered]@{ path = $script:DriverZipName; sha256 = $zipHash })

    foreach ($ext in $Extension) {
        $gz   = Join-Path $extDir "$ext.duckdb_extension.gz"
        $file = Join-Path $extDir "$ext.duckdb_extension"
        Invoke-Download -Uri "$script:ExtensionBaseUri/$engine/$script:DuckDbPlatform/$ext.duckdb_extension.gz" -OutFile $gz
        Expand-GzipFile -Path $gz -Destination $file
        Remove-Item -LiteralPath $gz -Force
        $files += [ordered]@{
            path   = "extensions/$engine/$script:DuckDbPlatform/$ext.duckdb_extension"
            sha256 = Get-FileSha256 -Path $file
        }
    }

    $manifest = [ordered]@{
        odbcVersion   = $Version
        engineVersion = $engine
        platform      = $script:DuckDbPlatform
        files         = $files
    }
    $manifest | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $Path 'manifest.json') -Encoding UTF8

    [pscustomobject]@{
        Path          = $Path
        OdbcVersion   = $Version
        EngineVersion = $engine
        DriverZip     = $zip
        DriverSha256  = $zipHash
        Extensions    = $Extension
    }
}
