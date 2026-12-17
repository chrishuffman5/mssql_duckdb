function Register-DuckDbDsn {
    <#
    .SYNOPSIS
    Creates or updates the System DSN that SQL Server uses to reach DuckDB.

    .DESCRIPTION
    Writes a 64-bit System DSN. Every value in the DSN other than Driver and Database is handed
    to DuckDB as a configuration setting when a connection opens, so the DSN is where DuckDB is
    configured for SQL Server.

    The defaults are chosen for running inside the SQL Server process:

    - memory_limit                 - a quarter of physical memory (DuckDB's own default is 80%)
    - threads                      - half the logical processors, at most 8
    - autoinstall_known_extensions - false, so the service never downloads code at query time
    - autoload_known_extensions    - true, so installed extensions load when a query needs them
    - extension_directory, secret_directory, temp_directory - under the install path

    The DSN is declarative: values not produced by this call are removed, so the registry always
    matches the parameters you passed. Safe to re-run; Changed reports whether anything was written.

    SQL Server reads the DSN when it first loads DuckDB and keeps that instance. Changes to an
    existing DSN take effect after the SQL Server service is restarted, and the command warns
    when that applies.

    .PARAMETER Name
    Name of the System DSN. Default 'DuckDB'. At most 32 characters.

    .PARAMETER DriverName
    Name the driver is registered under in ODBC. Default 'DuckDB Driver'. Change it only to keep two driver versions side by side.

    .PARAMETER InstallPath
    Folder that holds the driver. Default: the folder of the registered driver DLL. The extension, secret and temp folders default to subfolders of it.

    .PARAMETER Database
    ':memory:' (default) or the path of a DuckDB database file. A file is locked exclusively by the SQL Server process while it is open; add -Setting @{ access_mode = 'read_only' } to share it with other processes.

    .PARAMETER ExtensionDirectory
    Where DuckDB looks for extensions. Default '<InstallPath>\extensions'.

    .PARAMETER SecretDirectory
    Where DuckDB looks for persistent secrets. Default '<InstallPath>\secrets'.

    .PARAMETER TempDirectory
    Where DuckDB spills data that does not fit in memory. Default '<InstallPath>\temp'.

    .PARAMETER MemoryLimit
    DuckDB memory_limit, for example '8GB' or '4096MB'. Default: a quarter of physical memory.

    .PARAMETER Threads
    DuckDB thread count. Default: half the logical processors, at most 8.

    .PARAMETER AllowExtensionAutoInstall
    Let DuckDB download a missing known extension at query time. Off by default.

    .PARAMETER Setting
    Additional DuckDB settings as a hashtable, for example @{ access_mode = 'read_only'; http_timeout = 60 }. They override the defaults above. DuckDB silently ignores a name it does not recognise, so check the spelling.

    .EXAMPLE
    Register-DuckDbDsn

    Name               : DuckDB
    DriverName         : DuckDB Driver
    InstallPath        : C:\duckdb
    Database           : :memory:
    ExtensionDirectory : C:\duckdb\extensions
    SecretDirectory    : C:\duckdb\secrets
    TempDirectory      : C:\duckdb\temp
    Settings           : {Driver, Database, extension_directory, secret_directory...}
    Changed            : True

    Create the default DSN.

    .EXAMPLE
    Register-DuckDbDsn -MemoryLimit 8GB -Threads 4

    Set explicit resource limits. Restart SQL Server afterwards if the DSN already existed.

    .EXAMPLE
    Register-DuckDbDsn -Name DuckDB_Lake -Database D:\duckdb-data\lake.duckdb -Setting @{ access_mode = 'read_only' }

    A second DSN that opens a database file read-only, so other processes can open it at the same time. Pair it with its own linked server: New-DuckDbLinkedServer -Name DUCKDB_LAKE -DsnName DuckDB_Lake.

    .EXAMPLE
    Invoke-DuckDbQuery -DsnName DuckDB -Query "SELECT current_setting('memory_limit') AS memory_limit, current_setting('threads') AS threads"

    memory_limit threads
    ------------ -------
    7.4 GiB            8

    Confirm the settings DuckDB actually applies for this DSN.

    .OUTPUTS
    An object with Name, DriverName, InstallPath, Database, ExtensionDirectory, SecretDirectory, TempDirectory, Settings (the values written) and Changed.

    .NOTES
    Requires elevation.

    .LINK
    Get-DuckDbDsn

    .LINK
    Unregister-DuckDbDsn

    .LINK
    Grant-DuckDbServiceAccess
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [ValidatePattern('^[^\\\[\]{}(),;?*=!@]{1,32}$')][string]$Name = 'DuckDB',
        [ValidatePattern('^[^{};=]+$')][string]$DriverName = 'DuckDB Driver',
        [string]$InstallPath,
        [string]$Database = ':memory:',
        [string]$ExtensionDirectory,
        [string]$SecretDirectory,
        [string]$TempDirectory,
        [string]$MemoryLimit,
        [ValidateRange(1, 1024)][int]$Threads,
        [switch]$AllowExtensionAutoInstall,
        [hashtable]$Setting
    )
    Assert-Administrator -Action 'Registering a System DSN'

    $reg = Get-DriverRegistration -DriverName $DriverName
    if (-not $reg -or -not $reg.Driver) {
        throw "ODBC driver '$DriverName' is not registered. Run Install-DuckDbOdbcDriver first."
    }
    if (-not $InstallPath)        { $InstallPath = Split-Path -Parent $reg.Driver }
    if (-not $ExtensionDirectory) { $ExtensionDirectory = Join-Path $InstallPath 'extensions' }
    if (-not $SecretDirectory)    { $SecretDirectory    = Join-Path $InstallPath 'secrets' }
    if (-not $TempDirectory)      { $TempDirectory      = Join-Path $InstallPath 'temp' }
    if (-not $MemoryLimit)        { $MemoryLimit        = Get-DefaultMemoryLimit }
    if (-not $Threads)            { $Threads            = Get-DefaultThreadCount }

    $desired = [ordered]@{
        Driver                       = $reg.Driver
        Database                     = $Database
        extension_directory          = $ExtensionDirectory
        secret_directory             = $SecretDirectory
        temp_directory               = $TempDirectory
        memory_limit                 = $MemoryLimit
        threads                      = [string]$Threads
        autoinstall_known_extensions = if ($AllowExtensionAutoInstall) { 'true' } else { 'false' }
        autoload_known_extensions    = 'true'
    }
    if ($Setting) {
        foreach ($k in $Setting.Keys) {
            if ($k -in 'Driver') { throw "-Setting cannot override '$k'." }
            $desired[[string]$k] = [string]$Setting[$k]
        }
    }

    foreach ($dir in $ExtensionDirectory, $SecretDirectory, $TempDirectory) {
        if (-not (Test-Path -LiteralPath $dir)) {
            if ($PSCmdlet.ShouldProcess($dir, 'Create directory')) {
                New-Item -ItemType Directory -Path $dir -Force | Out-Null
            }
        }
    }

    $dsnKey     = Join-Path $script:OdbcRegistryRoot "ODBC.INI\$Name"
    $sourcesKey = Join-Path $script:OdbcRegistryRoot 'ODBC.INI\ODBC Data Sources'
    $changed    = $false

    $existing = @{}
    if (Test-Path $dsnKey) {
        $item = Get-Item $dsnKey
        foreach ($n in $item.GetValueNames()) { $existing[$n] = [string]$item.GetValue($n) }
    }
    $stale     = @($existing.Keys | Where-Object { -not $desired.Contains($_) })
    $different = @($desired.Keys | Where-Object { -not $existing.ContainsKey($_) -or $existing[$_] -ne $desired[$_] })
    $source    = if (Test-Path $sourcesKey) { (Get-Item $sourcesKey).GetValue($Name) } else { $null }

    if ($stale.Count -or $different.Count -or $source -ne $DriverName) {
        if ($PSCmdlet.ShouldProcess($Name, 'Write System DSN')) {
            if (-not (Test-Path $dsnKey))     { New-Item -Path $dsnKey     -Force | Out-Null }
            if (-not (Test-Path $sourcesKey)) { New-Item -Path $sourcesKey -Force | Out-Null }
            foreach ($n in $stale)        { Remove-ItemProperty -Path $dsnKey -Name $n }
            foreach ($n in $desired.Keys) { Set-ItemProperty -Path $dsnKey -Name $n -Value $desired[$n] }
            Set-ItemProperty -Path $sourcesKey -Name $Name -Value $DriverName
            $changed = $true
            if ($existing.Count -gt 0) {
                Write-Warning "DSN '$Name' was updated. SQL Server keeps the DuckDB instance it already opened, so the new settings apply only after the SQL Server service is restarted."
            }
        }
    }

    [pscustomobject]@{
        Name               = $Name
        DriverName         = $DriverName
        InstallPath        = $InstallPath
        Database           = $Database
        ExtensionDirectory = $ExtensionDirectory
        SecretDirectory    = $SecretDirectory
        TempDirectory      = $TempDirectory
        Settings           = $desired
        Changed            = $changed
    }
}

function Get-DuckDbDsn {
    <#
    .SYNOPSIS
    Shows the settings stored in a DuckDB System DSN.

    .DESCRIPTION
    Reads the DSN from the 64-bit ODBC registry. Returns nothing when the DSN does not exist, so
    it can be used as a test. Elevation is not needed.

    .PARAMETER Name
    Name of the System DSN. Default 'DuckDB'.

    .EXAMPLE
    (Get-DuckDbDsn).Settings

    Name                         Value
    ----                         -----
    autoinstall_known_extensions false
    autoload_known_extensions    true
    Database                     :memory:
    Driver                       C:\duckdb\duckdb_odbc.dll
    extension_directory          C:\duckdb\extensions
    memory_limit                 8047MB
    secret_directory             C:\duckdb\secrets
    temp_directory               C:\duckdb\temp
    threads                      8

    Show everything stored in the default DSN.

    .EXAMPLE
    (Get-DuckDbDsn -Name DuckDB_Lake).Settings['Database']

    D:\duckdb-data\lake.duckdb

    Read one value from a named DSN.

    .EXAMPLE
    if (-not (Get-DuckDbDsn)) { Register-DuckDbDsn }

    Create the DSN only when it is missing.

    .OUTPUTS
    An object with Name, DriverName and Settings (an ordered dictionary), or nothing if the DSN does not exist.

    .LINK
    Register-DuckDbDsn
    #>
    [CmdletBinding()]
    param(
        [ValidatePattern('^[^\\\[\]{}(),;?*=!@]{1,32}$')][string]$Name = 'DuckDB'
    )
    $dsnKey = Join-Path $script:OdbcRegistryRoot "ODBC.INI\$Name"
    if (-not (Test-Path $dsnKey)) { return }
    $item = Get-Item $dsnKey
    $settings = [ordered]@{}
    foreach ($n in ($item.GetValueNames() | Sort-Object)) { $settings[$n] = [string]$item.GetValue($n) }
    $sourcesKey = Join-Path $script:OdbcRegistryRoot 'ODBC.INI\ODBC Data Sources'
    [pscustomobject]@{
        Name       = $Name
        DriverName = if (Test-Path $sourcesKey) { (Get-Item $sourcesKey).GetValue($Name) } else { $null }
        Settings   = $settings
    }
}

function Unregister-DuckDbDsn {
    <#
    .SYNOPSIS
    Removes a DuckDB System DSN.

    .DESCRIPTION
    Deletes the DSN from the 64-bit ODBC registry. Does nothing if the DSN does not exist.

    A linked server that points at the DSN stops working, so drop or re-point the linked server
    first. Files on disk are not touched.

    .PARAMETER Name
    Name of the System DSN. Default 'DuckDB'.

    .EXAMPLE
    Unregister-DuckDbDsn

    Remove the default DSN.

    .EXAMPLE
    Unregister-DuckDbDsn -Name DuckDB_S3

    Remove the DSN created by the older scripts in this repository, after moving the linked server to the new one.

    .EXAMPLE
    Unregister-DuckDbDsn -Name DuckDB_Lake -WhatIf

    Show what would be removed.

    .OUTPUTS
    None.

    .NOTES
    Requires elevation.

    .LINK
    Register-DuckDbDsn

    .LINK
    Remove-DuckDbLinkedServer
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [ValidatePattern('^[^\\\[\]{}(),;?*=!@]{1,32}$')][string]$Name = 'DuckDB'
    )
    Assert-Administrator -Action 'Removing a System DSN'
    $dsnKey = Join-Path $script:OdbcRegistryRoot "ODBC.INI\$Name"
    if (-not (Test-Path $dsnKey)) {
        Write-Verbose "System DSN '$Name' does not exist."
        return
    }
    if ($PSCmdlet.ShouldProcess($Name, 'Remove System DSN')) {
        Remove-Item -Path $dsnKey -Recurse -Force
        Remove-ItemProperty -Path (Join-Path $script:OdbcRegistryRoot 'ODBC.INI\ODBC Data Sources') -Name $Name -ErrorAction SilentlyContinue
    }
}

function Grant-DuckDbServiceAccess {
    <#
    .SYNOPSIS
    Sets file permissions so the SQL Server service account can use DuckDB, and nobody unprivileged can change it.

    .DESCRIPTION
    The driver DLL runs inside sqlservr.exe, so anyone who can overwrite it can run code as the
    SQL Server service. Folders created directly under C:\ let every authenticated user modify
    their contents by default, so this function replaces the inherited permissions on the install
    path with:

    - Administrators and SYSTEM: full control
    - Users and the SQL Server service account: read and execute

    and then, below it:

    - temp directory: modify for the service account, for spill files
    - secrets directory: Administrators and SYSTEM, plus read for the service account only,
      because DuckDB stores persistent secrets unencrypted
    - any -WritablePath: modify for the service account

    Pass -PreserveInheritance to add the service account's permissions without removing the
    inherited ones.

    The account is read from the local SQL Server service for -SqlInstance, which covers virtual
    accounts (NT Service\MSSQLSERVER), domain accounts and gMSAs. Pass -Account to name one
    explicitly, for example when the service does not exist yet.

    After this runs, installing extensions or creating secrets needs an elevated session.

    .PARAMETER SqlInstance
    Local instance whose service account should get access: 'localhost' (default) for the default instance, or 'SERVER\INSTANCE' for a named one.

    .PARAMETER Account
    Account to grant access to, instead of looking up the service. Use the form 'DOMAIN\name', and end a gMSA name with $.

    .PARAMETER InstallPath
    Folder that holds the driver. Default 'C:\duckdb'.

    .PARAMETER TempDirectory
    DuckDB temp folder. Default '<InstallPath>\temp'. Created if missing.

    .PARAMETER SecretDirectory
    DuckDB secrets folder. Default '<InstallPath>\secrets'. Created if missing.

    .PARAMETER WritablePath
    Additional folders the service account may modify, for example one that holds a database file opened read-write.

    .PARAMETER PreserveInheritance
    Keep the install path's inherited permissions and only add read and execute for the service account.

    .EXAMPLE
    Grant-DuckDbServiceAccess

    Account : NT Service\MSSQLSERVER
    Granted : {RX  C:\duckdb (inheritance removed), M   C:\duckdb\temp, R   C:\duckdb\secrets (inheritance removed)}

    Lock down C:\duckdb for the default instance's service account.

    .EXAMPLE
    Grant-DuckDbServiceAccess -SqlInstance 'SQL01\REPORTING' -WritablePath D:\duckdb-data

    Named instance, plus modify rights on a data folder for a read-write database file.

    .EXAMPLE
    Grant-DuckDbServiceAccess -Account 'CONTOSO\svc-sql$' -PreserveInheritance

    Grant access to a gMSA by name and leave the folder's existing permissions in place.

    .EXAMPLE
    icacls C:\duckdb

    C:\duckdb NT SERVICE\MSSQLSERVER:(OI)(CI)(RX)
              BUILTIN\Users:(OI)(CI)(RX)
              NT AUTHORITY\SYSTEM:(OI)(CI)(F)
              BUILTIN\Administrators:(OI)(CI)(F)

    Inspect the result.

    .OUTPUTS
    An object with Account and Granted (a list of what was applied).

    .NOTES
    Requires elevation. Permissions are re-applied on every run.

    .LINK
    Register-DuckDbDsn

    .LINK
    New-DuckDbS3Secret
    #>
    [CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Instance')]
    param(
        [Parameter(ParameterSetName = 'Instance')][string]$SqlInstance = 'localhost',
        [Parameter(ParameterSetName = 'Account', Mandatory)][string]$Account,
        [string]$InstallPath = 'C:\duckdb',
        [string]$TempDirectory,
        [string]$SecretDirectory,
        [string[]]$WritablePath,
        [switch]$PreserveInheritance
    )
    Assert-Administrator -Action 'Changing file permissions'
    if (-not $Account)         { $Account = Get-SqlServiceAccount -SqlInstance $SqlInstance }
    if (-not $TempDirectory)   { $TempDirectory   = Join-Path $InstallPath 'temp' }
    if (-not $SecretDirectory) { $SecretDirectory = Join-Path $InstallPath 'secrets' }
    if (-not (Test-Path -LiteralPath $InstallPath)) { throw "Install path not found: $InstallPath" }

    $granted = @()
    if ($PreserveInheritance) {
        if ($PSCmdlet.ShouldProcess($InstallPath, "Grant read/execute to $Account")) {
            Invoke-Icacls -ArgumentList @($InstallPath, '/grant', "${Account}:(OI)(CI)RX", '/Q')
            $granted += "RX  $InstallPath"
        }
    } elseif ($PSCmdlet.ShouldProcess($InstallPath, "Replace inherited permissions; grant read/execute to Users and $Account")) {
        # S-1-5-32-544 = Administrators, S-1-5-18 = SYSTEM, S-1-5-32-545 = Users (SIDs work on any OS language)
        Invoke-Icacls -ArgumentList @($InstallPath, '/inheritance:r', '/grant:r',
            '*S-1-5-32-544:(OI)(CI)F', '*S-1-5-18:(OI)(CI)F', '*S-1-5-32-545:(OI)(CI)RX', "${Account}:(OI)(CI)RX", '/Q')
        $granted += "RX  $InstallPath (inheritance removed)"
    }
    $modify = @($TempDirectory) + @($WritablePath | Where-Object { $_ })
    foreach ($p in $modify) {
        if (-not (Test-Path -LiteralPath $p)) { New-Item -ItemType Directory -Path $p -Force | Out-Null }
        if ($PSCmdlet.ShouldProcess($p, "Grant modify to $Account")) {
            Invoke-Icacls -ArgumentList @($p, '/grant', "${Account}:(OI)(CI)M", '/Q')
            $granted += "M   $p"
        }
    }
    if (-not (Test-Path -LiteralPath $SecretDirectory)) { New-Item -ItemType Directory -Path $SecretDirectory -Force | Out-Null }
    if ($PSCmdlet.ShouldProcess($SecretDirectory, "Restrict to Administrators, SYSTEM and $Account")) {
        Invoke-Icacls -ArgumentList @($SecretDirectory, '/inheritance:r', '/grant:r',
            '*S-1-5-32-544:(OI)(CI)F', '*S-1-5-18:(OI)(CI)F', "${Account}:(OI)(CI)R", '/Q')
        $granted += "R   $SecretDirectory (inheritance removed)"
    }

    [pscustomobject]@{
        Account = $Account
        Granted = $granted
    }
}
