function Install-DuckDbLinkedServer {
    <#
    .SYNOPSIS
    Sets up DuckDB as a SQL Server linked server in one call, and returns a health check.

    .DESCRIPTION
    Runs every setup step in order and then tests the result:

    1. Install-DuckDbOdbcDriver      - driver files and ODBC registration
    2. Install-DuckDbExtension       - httpfs (and any others you name)
    3. Register-DuckDbDsn            - System DSN with resource limits
    4. Grant-DuckDbServiceAccess     - file permissions for the SQL Server service account
    5. Enable-DuckDbInProcessProvider - MSDASQL AllowInProcess
    6. New-DuckDbLinkedServer        - the linked server itself
    7. Test-DuckDbLinkedServer       - returned as the output

    Every step is safe to re-run and changes nothing when the host already matches, so the same
    command serves for a first install, an upgrade (newer -Version with -RestartSqlService) and
    for repairing drift.

    Run it in an elevated session on the SQL Server host, connected as a login that is sysadmin
    on the instance. On a failover cluster or availability group, run it on every node.

    If a linked server with the same name already exists with different settings, the command
    stops and asks for -Force rather than replacing it.

    .PARAMETER SqlInstance
    SQL Server instance to connect to, written as you would for sqlcmd: 'localhost' (default), 'SQL01', 'SQL01\REPORTING' or 'tcp:sql01.corp,1433'.

    .PARAMETER SqlCredential
    A SQL Server login to connect with (SQL authentication). Omit it to use Windows authentication as the current user.

    .PARAMETER TrustServerCertificate
    Accept the server's TLS certificate without validating it. Needed when SQL Server uses its self-generated certificate, which is the default for a new instance.

    .PARAMETER Version
    duckdb-odbc release tag to install, such as 'v2.0.1.0' (DuckDB v2.0.1), or 'latest'. Ignored when -BundlePath is given. Default 'v2.0.1.0'.

    .PARAMETER BundlePath
    Folder produced by Save-DuckDbOfflineBundle. When given, the driver and extensions are taken from it and nothing is downloaded.

    .PARAMETER InstallPath
    Folder for the driver and its 'extensions', 'secrets' and 'temp' subfolders. Default 'C:\duckdb'.

    .PARAMETER DriverName
    Name the driver is registered under in ODBC. Default 'DuckDB Driver'. Change it only to keep two driver versions side by side.

    .PARAMETER DsnName
    Name of the System DSN to create. Default 'DuckDB'.

    .PARAMETER LinkedServer
    Name of the linked server in SQL Server. Default 'DUCKDB'. Must be a plain identifier (letters, digits, _ $ #).

    .PARAMETER Extension
    DuckDB extensions to install. Default 'httpfs'. Add 'aws' for S3 access through an instance role.

    .PARAMETER Database
    ':memory:' (default) or the path of a DuckDB database file. See Register-DuckDbDsn.

    .PARAMETER MemoryLimit
    DuckDB memory_limit, for example '8GB'. Default: a quarter of physical memory.

    .PARAMETER Threads
    DuckDB thread count. Default: half the logical processors, at most 8.

    .PARAMETER Setting
    Extra DuckDB settings to store in the DSN, as a hashtable. See Register-DuckDbDsn.

    .PARAMETER AllowedLogin
    SQL Server logins allowed to use the linked server. Without it every login on the instance can. See New-DuckDbLinkedServer.

    .PARAMETER EnableRpcOut
    Allow EXEC ('...') AT the linked server. OPENQUERY does not need it.

    .PARAMETER RestartSqlService
    Stop and start the SQL Server service if the driver file is in use and has to be replaced. Without it an upgrade fails while SQL Server is running.

    .PARAMETER PreserveInheritance
    Keep the install folder's inherited permissions instead of replacing them. See Grant-DuckDbServiceAccess.

    .PARAMETER Force
    Drop and recreate the linked server when it exists with different settings.

    .PARAMETER ParquetUri
    An http(s):// or s3:// Parquet location to count rows from as a final end-to-end check.

    .EXAMPLE
    Install-DuckDbLinkedServer -TrustServerCertificate -ParquetUri 'http://blobs.duckdb.org/train_services.parquet'

    Check             Status Detail
    -----             ------ ------
    Driver            Passed C:\duckdb\duckdb_odbc.dll
    Dsn               Passed Database=:memory:; memory_limit=8047MB; threads=8
    DirectQuery       Passed DuckDB v2.0.1 via DSN
    Extension         Passed httpfs
    InProcessProvider Passed MSDASQL AllowInProcess = 1
    LinkedServer      Passed DSN=DuckDB; logins=*
    OpenQuery         Passed DuckDB v2.0.1 via OPENQUERY
    RemoteRead        Passed 380959 rows from http://blobs.duckdb.org/train_services.parquet

    Default install on the local default instance, finishing with a row count from a public Parquet file.

    .EXAMPLE
    Install-DuckDbLinkedServer -SqlInstance 'SQL01\REPORTING' -Extension httpfs, aws -AllowedLogin 'CONTOSO\bi-readers', 'etl_svc' -MemoryLimit 8GB -Threads 4

    Named instance with S3 support, explicit resource limits, and the linked server limited to two logins.

    .EXAMPLE
    Install-DuckDbLinkedServer -BundlePath \\fileserver\software\duckdb-bundle -Extension httpfs, aws -TrustServerCertificate

    Offline install from a bundle made with Save-DuckDbOfflineBundle. Nothing is downloaded.

    .EXAMPLE
    Install-DuckDbLinkedServer -Version v2.0.1.0 -RestartSqlService -TrustServerCertificate

    Upgrade an existing install. SQL Server is stopped only if the driver file actually has to be replaced, and is started again afterwards.

    .EXAMPLE
    Install-DuckDbLinkedServer -TrustServerCertificate -Verbose | Where-Object Status -eq 'Failed'

    Show each step as it runs and return only the checks that failed. No output means everything passed.

    .OUTPUTS
    One object per health check with Check, Status ('Passed', 'Failed' or 'Skipped'), Passed and Detail. See Test-DuckDbLinkedServer.

    .NOTES
    Requires elevation and sysadmin. Changing an existing DSN only takes effect after the SQL Server service restarts.

    .LINK
    Test-DuckDbLinkedServer

    .LINK
    Uninstall-DuckDbLinkedServer

    .LINK
    Save-DuckDbOfflineBundle
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string]$SqlInstance = 'localhost',
        [pscredential]$SqlCredential,
        [switch]$TrustServerCertificate,
        [string]$Version = $script:DefaultOdbcVersion,
        [string]$BundlePath,
        [string]$InstallPath = 'C:\duckdb',
        [ValidatePattern('^[^{};=]+$')][string]$DriverName = 'DuckDB Driver',
        [ValidatePattern('^[^\\\[\]{}(),;?*=!@]{1,32}$')][string]$DsnName = 'DuckDB',
        [ValidatePattern('^[A-Za-z_][A-Za-z0-9_$#]{0,127}$')][string]$LinkedServer = 'DUCKDB',
        [ValidatePattern('^[a-z0-9_]+$')][string[]]$Extension = @('httpfs'),
        [string]$Database = ':memory:',
        [string]$MemoryLimit,
        [ValidateRange(1, 1024)][int]$Threads,
        [hashtable]$Setting,
        [string[]]$AllowedLogin,
        [switch]$EnableRpcOut,
        [switch]$RestartSqlService,
        [switch]$PreserveInheritance,
        [switch]$Force,
        [string]$ParquetUri
    )
    Assert-Administrator -Action 'Install-DuckDbLinkedServer'
    $sql = @{ SqlInstance = $SqlInstance; SqlCredential = $SqlCredential; TrustServerCertificate = $TrustServerCertificate }
    $extensionDirectory = Join-Path $InstallPath 'extensions'

    Write-Verbose 'Step 1/6: ODBC driver'
    $driverArgs = @{ InstallPath = $InstallPath; DriverName = $DriverName }
    if ($BundlePath) {
        $manifestPath = Join-Path $BundlePath 'manifest.json'
        $driverArgs.SourcePath = Join-Path $BundlePath $script:DriverZipName
        if (Test-Path -LiteralPath $manifestPath) {
            $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
            $entry = $manifest.files | Where-Object { $_.path -eq $script:DriverZipName }
            if ($entry) { $driverArgs.Sha256 = $entry.sha256 }
        }
    } else {
        $driverArgs.Version = $Version
    }
    if ($RestartSqlService) { $driverArgs.SqlInstance = $SqlInstance; $driverArgs.RestartSqlService = $true }
    $driver = Install-DuckDbOdbcDriver @driverArgs
    if (-not $driver -and -not $WhatIfPreference) { throw 'The DuckDB ODBC driver could not be installed.' }

    Write-Verbose 'Step 2/6: extensions'
    $extArgs = @{ Name = $Extension; ExtensionDirectory = $extensionDirectory; DriverName = $DriverName }
    if ($BundlePath) { $extArgs.SourcePath = Join-Path $BundlePath 'extensions' }
    $null = Install-DuckDbExtension @extArgs

    Write-Verbose 'Step 3/6: System DSN'
    $dsnArgs = @{ Name = $DsnName; DriverName = $DriverName; InstallPath = $InstallPath; Database = $Database }
    if ($MemoryLimit) { $dsnArgs.MemoryLimit = $MemoryLimit }
    if ($Threads)     { $dsnArgs.Threads = $Threads }
    if ($Setting)     { $dsnArgs.Setting = $Setting }
    $null = Register-DuckDbDsn @dsnArgs

    Write-Verbose 'Step 4/6: service account permissions'
    $null = Grant-DuckDbServiceAccess -SqlInstance $SqlInstance -InstallPath $InstallPath -PreserveInheritance:$PreserveInheritance

    Write-Verbose 'Step 5/6: MSDASQL AllowInProcess'
    $null = Enable-DuckDbInProcessProvider @sql

    Write-Verbose 'Step 6/6: linked server'
    $lsArgs = @{ Name = $LinkedServer; DsnName = $DsnName; EnableRpcOut = $EnableRpcOut; Force = $Force }
    if ($AllowedLogin) { $lsArgs.AllowedLogin = $AllowedLogin }
    $null = New-DuckDbLinkedServer @lsArgs @sql

    if ($WhatIfPreference) { return }
    $testArgs = @{ LinkedServer = $LinkedServer; DsnName = $DsnName; DriverName = $DriverName; Extension = $Extension }
    if ($ParquetUri) { $testArgs.ParquetUri = $ParquetUri }
    Test-DuckDbLinkedServer @testArgs @sql
}

function Uninstall-DuckDbLinkedServer {
    <#
    .SYNOPSIS
    Removes the linked server, the System DSN and the driver registration.

    .DESCRIPTION
    The reverse of Install-DuckDbLinkedServer. It runs Remove-DuckDbLinkedServer,
    Unregister-DuckDbDsn and Uninstall-DuckDbOdbcDriver.

    With -RemoveFiles the driver binaries and the 'extensions' and 'temp' folders are deleted too.
    Database files and the 'secrets' folder are always left in place.

    MSDASQL AllowInProcess is not reverted, because other linked servers on the instance may
    depend on it.

    The command asks for confirmation. Pass -Confirm:$false to run it unattended, or -WhatIf to
    see what it would do.

    .PARAMETER SqlInstance
    SQL Server instance to connect to, written as you would for sqlcmd: 'localhost' (default), 'SQL01', 'SQL01\REPORTING' or 'tcp:sql01.corp,1433'.

    .PARAMETER SqlCredential
    A SQL Server login to connect with (SQL authentication). Omit it to use Windows authentication as the current user.

    .PARAMETER TrustServerCertificate
    Accept the server's TLS certificate without validating it. Needed when SQL Server uses its self-generated certificate, which is the default for a new instance.

    .PARAMETER DriverName
    Name the driver is registered under in ODBC. Default 'DuckDB Driver'. Change it only to keep two driver versions side by side.

    .PARAMETER DsnName
    Name of the System DSN. Default 'DuckDB'.

    .PARAMETER LinkedServer
    Name of the linked server in SQL Server. Default 'DUCKDB'. Must be a plain identifier (letters, digits, _ $ #).

    .PARAMETER RemoveFiles
    Also delete the driver binaries, extensions and temp files. A driver file that SQL Server still has loaded cannot be deleted until the service restarts; a warning says so.

    .EXAMPLE
    Uninstall-DuckDbLinkedServer -TrustServerCertificate

    Remove the linked server, DSN and driver registration after a confirmation prompt. Files stay on disk.

    .EXAMPLE
    Uninstall-DuckDbLinkedServer -TrustServerCertificate -RemoveFiles -Confirm:$false

    Unattended removal including the driver files.

    .EXAMPLE
    Uninstall-DuckDbLinkedServer -SqlInstance 'SQL01\REPORTING' -LinkedServer DUCKDB_RPT -DsnName DuckDB_Reports -WhatIf

    Show what would be removed for a non-default linked server and DSN, without removing anything.

    .OUTPUTS
    None.

    .NOTES
    Requires elevation and sysadmin.

    .LINK
    Install-DuckDbLinkedServer
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
        [string]$SqlInstance = 'localhost',
        [pscredential]$SqlCredential,
        [switch]$TrustServerCertificate,
        [ValidatePattern('^[^{};=]+$')][string]$DriverName = 'DuckDB Driver',
        [ValidatePattern('^[^\\\[\]{}(),;?*=!@]{1,32}$')][string]$DsnName = 'DuckDB',
        [ValidatePattern('^[A-Za-z_][A-Za-z0-9_$#]{0,127}$')][string]$LinkedServer = 'DUCKDB',
        [switch]$RemoveFiles
    )
    Assert-Administrator -Action 'Uninstall-DuckDbLinkedServer'
    if (-not $PSCmdlet.ShouldProcess("${SqlInstance}: linked server $LinkedServer, DSN $DsnName, driver $DriverName", 'Uninstall')) { return }
    $sql = @{ SqlInstance = $SqlInstance; SqlCredential = $SqlCredential; TrustServerCertificate = $TrustServerCertificate }
    Remove-DuckDbLinkedServer -Name $LinkedServer @sql -Confirm:$false
    Unregister-DuckDbDsn -Name $DsnName -Confirm:$false
    Uninstall-DuckDbOdbcDriver -DriverName $DriverName -RemoveFiles:$RemoveFiles -Confirm:$false
}
