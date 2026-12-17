function Get-DuckDbInProcessProvider {
    <#
    .SYNOPSIS
    Reports whether the MSDASQL provider is allowed to load in-process on a SQL Server instance.

    .DESCRIPTION
    Reads the provider's AllowInProcess option from the instance's registry through
    xp_instance_regread. Changes nothing.

    .PARAMETER SqlInstance
    SQL Server instance to connect to, written as you would for sqlcmd: 'localhost' (default), 'SQL01', 'SQL01\REPORTING' or 'tcp:sql01.corp,1433'.

    .PARAMETER SqlCredential
    A SQL Server login to connect with (SQL authentication). Omit it to use Windows authentication as the current user.

    .PARAMETER TrustServerCertificate
    Accept the server's TLS certificate without validating it. Needed when SQL Server uses its self-generated certificate, which is the default for a new instance.

    .EXAMPLE
    Get-DuckDbInProcessProvider -TrustServerCertificate

    SqlInstance Provider AllowInProcess
    ----------- -------- --------------
    localhost   MSDASQL            True

    Check the local default instance.

    .EXAMPLE
    (Get-DuckDbInProcessProvider -SqlInstance 'SQL01\REPORTING').AllowInProcess

    False

    Read just the flag for a named instance.

    .EXAMPLE
    'SQL01', 'SQL02' | ForEach-Object { Get-DuckDbInProcessProvider -SqlInstance $_ }

    Compare the setting across the nodes of an availability group.

    .OUTPUTS
    An object with SqlInstance, Provider and AllowInProcess.

    .LINK
    Enable-DuckDbInProcessProvider
    #>
    [CmdletBinding()]
    param(
        [string]$SqlInstance = 'localhost',
        [pscredential]$SqlCredential,
        [switch]$TrustServerCertificate
    )
    $connStr = New-SqlConnectionString -SqlInstance $SqlInstance -SqlCredential $SqlCredential -TrustServerCertificate:$TrustServerCertificate
    $table = Invoke-OdbcInternal -ConnectionString $connStr -Mode Table -Query @"
EXEC master.dbo.xp_instance_regread N'HKEY_LOCAL_MACHINE',
     N'SOFTWARE\Microsoft\MSSQLServer\Providers\MSDASQL', N'AllowInProcess'
"@
    $value = $null
    if ($table.Rows.Count -gt 0 -and $table.Columns.Count -ge 2 -and $table.Rows[0][1] -isnot [DBNull]) {
        $value = [int]$table.Rows[0][1]
    }
    [pscustomobject]@{
        SqlInstance    = $SqlInstance
        Provider       = 'MSDASQL'
        AllowInProcess = ($value -eq 1)
    }
}

function Enable-DuckDbInProcessProvider {
    <#
    .SYNOPSIS
    Sets AllowInProcess on the MSDASQL provider so SQL Server can load the DuckDB ODBC driver.

    .DESCRIPTION
    SQL Server reaches ODBC drivers through the MSDASQL OLE DB provider. The DuckDB driver has to
    be loaded inside the SQL Server process, which MSDASQL only allows when its AllowInProcess
    option is 1. Without it, queries against the linked server fail with "Cannot initialize the
    data source object".

    The option is set with sp_MSset_oledb_prop and applies to every linked server on the instance
    that uses MSDASQL, not only DuckDB.

    Safe to re-run: the current value is read first and nothing is written if it is already 1.

    .PARAMETER SqlInstance
    SQL Server instance to connect to, written as you would for sqlcmd: 'localhost' (default), 'SQL01', 'SQL01\REPORTING' or 'tcp:sql01.corp,1433'.

    .PARAMETER SqlCredential
    A SQL Server login to connect with (SQL authentication). Omit it to use Windows authentication as the current user.

    .PARAMETER TrustServerCertificate
    Accept the server's TLS certificate without validating it. Needed when SQL Server uses its self-generated certificate, which is the default for a new instance.

    .EXAMPLE
    Enable-DuckDbInProcessProvider -TrustServerCertificate

    SqlInstance Provider AllowInProcess Changed
    ----------- -------- -------------- -------
    localhost   MSDASQL            True    True

    Enable it on the local default instance.

    .EXAMPLE
    Enable-DuckDbInProcessProvider -SqlInstance 'SQL01\REPORTING'

    Named instance with a trusted certificate.

    .EXAMPLE
    Enable-DuckDbInProcessProvider -TrustServerCertificate -WhatIf

    Show whether a change would be made.

    .OUTPUTS
    An object with SqlInstance, Provider, AllowInProcess and Changed.

    .NOTES
    Requires sysadmin on the instance. Elevation is not needed.

    .LINK
    Get-DuckDbInProcessProvider
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string]$SqlInstance = 'localhost',
        [pscredential]$SqlCredential,
        [switch]$TrustServerCertificate
    )
    $common = @{ SqlInstance = $SqlInstance; SqlCredential = $SqlCredential; TrustServerCertificate = $TrustServerCertificate }
    $state   = Get-DuckDbInProcessProvider @common
    $changed = $false
    if (-not $state.AllowInProcess) {
        if ($PSCmdlet.ShouldProcess("$SqlInstance MSDASQL", 'Set AllowInProcess = 1')) {
            $connStr = New-SqlConnectionString @common
            Invoke-OdbcInternal -ConnectionString $connStr -Mode NonQuery -Query "EXEC master.dbo.sp_MSset_oledb_prop N'MSDASQL', N'AllowInProcess', 1"
            $changed = $true
            $state = Get-DuckDbInProcessProvider @common
        }
    }
    $state | Add-Member -NotePropertyName Changed -NotePropertyValue $changed -PassThru
}

function Get-DuckDbLinkedServer {
    <#
    .SYNOPSIS
    Shows a linked server's definition and which logins may use it.

    .DESCRIPTION
    Reads sys.servers and sys.linked_logins. Returns nothing when the linked server does not
    exist, so it can be used as a test. Changes nothing.

    In the Logins list, '*' is SQL Server's default mapping, meaning every login on the instance
    may use the linked server.

    .PARAMETER Name
    Name of the linked server in SQL Server. Default 'DUCKDB'. Must be a plain identifier (letters, digits, _ $ #).

    .PARAMETER SqlInstance
    SQL Server instance to connect to, written as you would for sqlcmd: 'localhost' (default), 'SQL01', 'SQL01\REPORTING' or 'tcp:sql01.corp,1433'.

    .PARAMETER SqlCredential
    A SQL Server login to connect with (SQL authentication). Omit it to use Windows authentication as the current user.

    .PARAMETER TrustServerCertificate
    Accept the server's TLS certificate without validating it. Needed when SQL Server uses its self-generated certificate, which is the default for a new instance.

    .EXAMPLE
    Get-DuckDbLinkedServer -TrustServerCertificate

    SqlInstance : localhost
    Name        : DUCKDB
    Provider    : MSDASQL
    DsnName     : DuckDB
    DataAccess  : True
    RpcOut      : False
    Logins      : {CONTOSO\bi-readers, etl_svc}

    Show the default linked server; here it is limited to two logins.

    .EXAMPLE
    if ((Get-DuckDbLinkedServer -TrustServerCertificate).Logins -contains '*') { Write-Warning 'DUCKDB is open to every login' }

    Audit check for an unrestricted linked server.

    .EXAMPLE
    Get-DuckDbLinkedServer -Name DUCKDB_LAKE -SqlInstance 'SQL01\REPORTING'

    A named linked server on a named instance.

    .OUTPUTS
    An object with SqlInstance, Name, Provider, DsnName, DataAccess, RpcOut and Logins, or nothing if it does not exist.

    .LINK
    New-DuckDbLinkedServer
    #>
    [CmdletBinding()]
    param(
        [ValidatePattern('^[A-Za-z_][A-Za-z0-9_$#]{0,127}$')][string]$Name = 'DUCKDB',
        [string]$SqlInstance = 'localhost',
        [pscredential]$SqlCredential,
        [switch]$TrustServerCertificate
    )
    $connStr = New-SqlConnectionString -SqlInstance $SqlInstance -SqlCredential $SqlCredential -TrustServerCertificate:$TrustServerCertificate
    $server = Invoke-OdbcInternal -ConnectionString $connStr -Mode Table -Query @"
SELECT name, provider, data_source, is_data_access_enabled, is_rpc_out_enabled
FROM sys.servers WHERE is_linked = 1 AND name = N'$Name'
"@
    if ($server.Rows.Count -eq 0) { return }
    $logins = Invoke-OdbcInternal -ConnectionString $connStr -Mode Table -Query @"
SELECT COALESCE(p.name, N'*') AS local_login
FROM sys.linked_logins l
JOIN sys.servers s ON s.server_id = l.server_id
LEFT JOIN sys.server_principals p ON p.principal_id = l.local_principal_id
WHERE s.name = N'$Name'
ORDER BY 1
"@
    $row = $server.Rows[0]
    [pscustomobject]@{
        SqlInstance = $SqlInstance
        Name        = [string]$row['name']
        Provider    = [string]$row['provider']
        DsnName     = [string]$row['data_source']
        DataAccess  = [bool]$row['is_data_access_enabled']
        RpcOut      = [bool]$row['is_rpc_out_enabled']
        # '*' is the default mapping: every login may use the linked server.
        Logins      = @($logins.Rows | ForEach-Object { [string]$_['local_login'] })
    }
}

function New-DuckDbLinkedServer {
    <#
    .SYNOPSIS
    Creates the SQL Server linked server that points at a DuckDB System DSN.

    .DESCRIPTION
    Creates a linked server that uses the MSDASQL provider with the DSN as its data source,
    enables data access, and sets the login mappings.

    Who can use it: anyone allowed to use the linked server can run arbitrary DuckDB SQL as the
    SQL Server service account, which includes reading local files and making outbound HTTP
    requests. By default SQL Server maps every login on the instance. Pass -AllowedLogin to remove
    that default mapping and allow only the logins you name; everyone else gets "Access to the
    remote server is denied because no login-mapping exists".

    Safe to re-run: when the linked server already exists with the same DSN, RPC setting and
    logins, nothing is changed. When it exists with different settings the command stops; pass
    -Force to drop and recreate it.

    .PARAMETER Name
    Name of the linked server in SQL Server. Default 'DUCKDB'. Must be a plain identifier (letters, digits, _ $ #).

    .PARAMETER DsnName
    System DSN the linked server connects through. Default 'DuckDB'.

    .PARAMETER AllowedLogin
    Logins permitted to use the linked server. Windows logins and groups ('CONTOSO\bi-readers') and SQL logins ('etl_svc') both work. Each must already exist on the instance, or be a Windows account that can connect through a group.

    .PARAMETER EnableRpcOut
    Turn on the 'rpc' and 'rpc out' options, which allows EXEC ('...') AT the linked server. That is needed for DuckDB statements that return no rows, such as CREATE VIEW, COPY or ATTACH. OPENQUERY does not need it.

    .PARAMETER Force
    Drop and recreate the linked server when it exists with different settings.

    .PARAMETER SqlInstance
    SQL Server instance to connect to, written as you would for sqlcmd: 'localhost' (default), 'SQL01', 'SQL01\REPORTING' or 'tcp:sql01.corp,1433'.

    .PARAMETER SqlCredential
    A SQL Server login to connect with (SQL authentication). Omit it to use Windows authentication as the current user.

    .PARAMETER TrustServerCertificate
    Accept the server's TLS certificate without validating it. Needed when SQL Server uses its self-generated certificate, which is the default for a new instance.

    .EXAMPLE
    New-DuckDbLinkedServer -TrustServerCertificate

    SqlInstance : localhost
    Name        : DUCKDB
    Provider    : MSDASQL
    DsnName     : DuckDB
    DataAccess  : True
    RpcOut      : False
    Logins      : {*}
    Changed     : True

    Create the default linked server. Logins '*' means every login may use it.

    .EXAMPLE
    New-DuckDbLinkedServer -AllowedLogin 'CONTOSO\bi-readers', 'etl_svc' -Force -TrustServerCertificate

    Recreate the linked server so that only one Windows group and one SQL login can use it.

    .EXAMPLE
    New-DuckDbLinkedServer -Name DUCKDB_LAKE -DsnName DuckDB_Lake -EnableRpcOut -TrustServerCertificate

    A second linked server on its own DSN, with RPC enabled so T-SQL can run: EXEC ('CREATE VIEW v AS SELECT ...') AT DUCKDB_LAKE.

    .EXAMPLE
    New-DuckDbLinkedServer -TrustServerCertificate

    New-DuckDbLinkedServer: Linked server 'DUCKDB' already exists on localhost with different settings (DSN 'DuckDB_S3', RPC out True, logins: *). Pass -Force to drop and recreate it.

    An existing linked server with different settings is never replaced silently.

    .OUTPUTS
    An object with SqlInstance, Name, Provider, DsnName, DataAccess, RpcOut, Logins and Changed.

    .NOTES
    Requires sysadmin on the instance. Elevation is not needed.

    .LINK
    Get-DuckDbLinkedServer

    .LINK
    Remove-DuckDbLinkedServer

    .LINK
    Register-DuckDbDsn
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [ValidatePattern('^[A-Za-z_][A-Za-z0-9_$#]{0,127}$')][string]$Name = 'DUCKDB',
        [ValidatePattern('^[^\\\[\]{}(),;?*=!@]{1,32}$')][string]$DsnName = 'DuckDB',
        [string[]]$AllowedLogin,
        [switch]$EnableRpcOut,
        [switch]$Force,
        [string]$SqlInstance = 'localhost',
        [pscredential]$SqlCredential,
        [switch]$TrustServerCertificate
    )
    $common  = @{ SqlInstance = $SqlInstance; SqlCredential = $SqlCredential; TrustServerCertificate = $TrustServerCertificate }
    $connStr = New-SqlConnectionString @common
    $wantLogins = if ($AllowedLogin) { @($AllowedLogin | Sort-Object -Unique) } else { @('*') }

    $existing = Get-DuckDbLinkedServer -Name $Name @common
    if ($existing) {
        $same = $existing.Provider -eq 'MSDASQL' -and $existing.DsnName -eq $DsnName -and
                $existing.DataAccess -and $existing.RpcOut -eq [bool]$EnableRpcOut -and
                ((@($existing.Logins | Sort-Object) -join '|') -eq ($wantLogins -join '|'))
        if ($same) {
            Write-Verbose "Linked server '$Name' already exists with the requested settings."
            return $existing | Add-Member -NotePropertyName Changed -NotePropertyValue $false -PassThru
        }
        if (-not $Force) {
            throw "Linked server '$Name' already exists on $SqlInstance with different settings (DSN '$($existing.DsnName)', RPC out $($existing.RpcOut), logins: $($existing.Logins -join ', ')). Pass -Force to drop and recreate it."
        }
    }

    if (-not $PSCmdlet.ShouldProcess("$SqlInstance linked server $Name", 'Create')) { return }

    $rpc = if ($EnableRpcOut) { 'true' } else { 'false' }
    $statements = @()
    if ($existing) { $statements += "EXEC master.dbo.sp_dropserver @server = N'$Name', @droplogins = 'droplogins'" }
    $statements += "EXEC master.dbo.sp_addlinkedserver @server = N'$Name', @srvproduct = N'DuckDB', @provider = N'MSDASQL', @datasrc = N'$(ConvertTo-SqlLiteral $DsnName)'"
    $statements += "EXEC master.dbo.sp_serveroption N'$Name', 'data access', 'true'"
    $statements += "EXEC master.dbo.sp_serveroption N'$Name', 'rpc', '$rpc'"
    $statements += "EXEC master.dbo.sp_serveroption N'$Name', 'rpc out', '$rpc'"
    $statements += "EXEC master.dbo.sp_serveroption N'$Name', 'collation compatible', 'false'"
    if ($AllowedLogin) {
        # Remove the default mapping, then map each allowed login to "no security context"
        # (DuckDB has no logins of its own).
        $statements += "EXEC master.dbo.sp_droplinkedsrvlogin @rmtsrvname = N'$Name', @locallogin = NULL"
        foreach ($login in $wantLogins) {
            $statements += "EXEC master.dbo.sp_addlinkedsrvlogin @rmtsrvname = N'$Name', @useself = N'FALSE', @locallogin = N'$(ConvertTo-SqlLiteral $login)', @rmtuser = NULL, @rmtpassword = NULL"
        }
    }
    foreach ($sql in $statements) {
        Write-Verbose $sql
        Invoke-OdbcInternal -ConnectionString $connStr -Query $sql -Mode NonQuery
    }

    Get-DuckDbLinkedServer -Name $Name @common | Add-Member -NotePropertyName Changed -NotePropertyValue $true -PassThru
}

function Remove-DuckDbLinkedServer {
    <#
    .SYNOPSIS
    Drops the DuckDB linked server and its login mappings.

    .DESCRIPTION
    Runs sp_dropserver with 'droplogins'. Does nothing if the linked server does not exist.

    T-SQL that references the linked server (views, procedures, jobs) will fail afterwards. The
    DSN, the driver and files on disk are not touched.

    The command asks for confirmation. Pass -Confirm:$false to run it unattended.

    .PARAMETER Name
    Name of the linked server in SQL Server. Default 'DUCKDB'. Must be a plain identifier (letters, digits, _ $ #).

    .PARAMETER SqlInstance
    SQL Server instance to connect to, written as you would for sqlcmd: 'localhost' (default), 'SQL01', 'SQL01\REPORTING' or 'tcp:sql01.corp,1433'.

    .PARAMETER SqlCredential
    A SQL Server login to connect with (SQL authentication). Omit it to use Windows authentication as the current user.

    .PARAMETER TrustServerCertificate
    Accept the server's TLS certificate without validating it. Needed when SQL Server uses its self-generated certificate, which is the default for a new instance.

    .EXAMPLE
    Remove-DuckDbLinkedServer -TrustServerCertificate

    Drop the default linked server after a confirmation prompt.

    .EXAMPLE
    Remove-DuckDbLinkedServer -Name DUCKDB_LAKE -TrustServerCertificate -Confirm:$false

    Drop a named linked server without prompting.

    .EXAMPLE
    Remove-DuckDbLinkedServer -TrustServerCertificate -WhatIf

    Show what would be dropped.

    .OUTPUTS
    None.

    .NOTES
    Requires sysadmin on the instance.

    .LINK
    New-DuckDbLinkedServer

    .LINK
    Uninstall-DuckDbLinkedServer
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
        [ValidatePattern('^[A-Za-z_][A-Za-z0-9_$#]{0,127}$')][string]$Name = 'DUCKDB',
        [string]$SqlInstance = 'localhost',
        [pscredential]$SqlCredential,
        [switch]$TrustServerCertificate
    )
    $common = @{ SqlInstance = $SqlInstance; SqlCredential = $SqlCredential; TrustServerCertificate = $TrustServerCertificate }
    if (-not (Get-DuckDbLinkedServer -Name $Name @common)) {
        Write-Verbose "Linked server '$Name' does not exist on $SqlInstance."
        return
    }
    if ($PSCmdlet.ShouldProcess("$SqlInstance linked server $Name", 'Drop')) {
        $connStr = New-SqlConnectionString @common
        Invoke-OdbcInternal -ConnectionString $connStr -Mode NonQuery -Query "EXEC master.dbo.sp_dropserver @server = N'$Name', @droplogins = 'droplogins'"
    }
}
