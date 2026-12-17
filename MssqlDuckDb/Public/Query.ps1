function Invoke-DuckDbQuery {
    <#
    .SYNOPSIS
    Runs a query directly against DuckDB through the ODBC driver, without SQL Server.

    .DESCRIPTION
    Useful for checking a file or a query before putting it in T-SQL, for telling a DuckDB problem
    apart from a linked-server problem, and for scripts that want DuckDB with no SQL Server
    involved.

    Two ways to connect:

    - -DsnName: connect exactly as SQL Server does, with the same memory limit, extensions and
      secrets. Use this to reproduce what OPENQUERY will see.
    - -Database (default ':memory:'): open an in-memory or file database with the driver's own
      defaults, optionally adjusted with -Setting.

    Each call opens a new connection, runs one statement and closes it. Tables created in
    ':memory:' do not survive to the next call.

    Rows come back as objects with one property per column; NULL becomes $null. Use
    -As DataTable for large results or when you need column types.

    Running a query loads duckdb_odbc.dll into the PowerShell session, which then holds the file
    until the session ends. Upgrade the driver from a new session.

    .PARAMETER Query
    The DuckDB SQL statement to run. Accepts pipeline input.

    .PARAMETER DsnName
    System DSN to connect through, for example 'DuckDB'.

    .PARAMETER Database
    ':memory:' (default) or the path of a DuckDB database file. Not used with -DsnName.

    .PARAMETER DriverName
    Name the driver is registered under in ODBC. Default 'DuckDB Driver'. Change it only to keep two driver versions side by side. Not used with -DsnName.

    .PARAMETER Setting
    DuckDB settings for this connection, as a hashtable, for example @{ threads = 2; memory_limit = '1GB' }.

    .PARAMETER As
    'PSObject' (default) returns one object per row. 'DataTable' returns a single System.Data.DataTable.

    .EXAMPLE
    Invoke-DuckDbQuery 'SELECT version() AS v'

    v
    -
    v2.0.1

    Simplest check that the driver works.

    .EXAMPLE
    Invoke-DuckDbQuery -DsnName DuckDB -Query "SELECT COUNT(*) AS n FROM read_parquet('http://blobs.duckdb.org/train_services.parquet')"

         n
         -
    380959

    Read a remote Parquet file with the DSN's settings and extensions.

    .EXAMPLE
    Invoke-DuckDbQuery "DESCRIBE SELECT * FROM read_parquet('s3://reports-bucket/data/*.parquet')" -DsnName DuckDB | Format-Table column_name, column_type

    List a file's columns and types before writing the OPENQUERY that uses them.

    .EXAMPLE
    Invoke-DuckDbQuery "SELECT type, COUNT(*) AS stops FROM read_parquet('http://blobs.duckdb.org/train_services.parquet') GROUP BY type ORDER BY stops DESC" | Export-Csv stops.csv -NoTypeInformation

    Rows are ordinary objects, so they can be piped to Export-Csv, Where-Object, ConvertTo-Json and so on.

    .EXAMPLE
    Invoke-DuckDbQuery -Database D:\duckdb-data\lake.duckdb -Setting @{ access_mode = 'read_only' } -Query 'SHOW TABLES'

    Open a database file read-only and list its tables.

    .OUTPUTS
    One object per row, or a single System.Data.DataTable with -As DataTable.

    .NOTES
    Elevation is not needed. Errors carry DuckDB's own message.

    .LINK
    Invoke-DuckDbLinkedServerQuery
    #>
    [CmdletBinding(DefaultParameterSetName = 'Driver')]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipeline)][string]$Query,
        [Parameter(ParameterSetName = 'Dsn', Mandatory)]
        [ValidatePattern('^[^\\\[\]{}(),;?*=!@]{1,32}$')][string]$DsnName,
        [Parameter(ParameterSetName = 'Driver')][string]$Database = ':memory:',
        [Parameter(ParameterSetName = 'Driver')]
        [ValidatePattern('^[^{};=]+$')][string]$DriverName = 'DuckDB Driver',
        [hashtable]$Setting,
        [ValidateSet('PSObject', 'DataTable')][string]$As = 'PSObject'
    )
    process {
        $connStr = if ($PSCmdlet.ParameterSetName -eq 'Dsn') {
            New-DuckDbConnectionString -DsnName $DsnName -Setting $Setting
        } else {
            New-DuckDbConnectionString -DriverName $DriverName -Database $Database -Setting $Setting
        }
        $table = Invoke-OdbcInternal -ConnectionString $connStr -Query $Query -Mode Table
        if ($As -eq 'DataTable') { , $table } else { ConvertFrom-DataTable -Table $table }
    }
}

function Invoke-DuckDbLinkedServerQuery {
    <#
    .SYNOPSIS
    Runs a DuckDB query through SQL Server's linked server, using OPENQUERY.

    .DESCRIPTION
    Sends SELECT * FROM OPENQUERY(<linked server>, '<query>') to SQL Server and returns the rows.
    Write the query as plain DuckDB SQL: single quotes are doubled for you.

    This is the same path T-SQL written by users takes, so it tests the whole chain: SQL Server
    login mapping, MSDASQL, the DSN, the driver running inside sqlservr.exe, and the service
    account's file and network access.

    Limits that come from OPENQUERY:

    - The pass-through query can be at most 8,000 characters.
    - The query must return a result set. For statements that do not, use EXEC ('...') AT the
      linked server from T-SQL, with RPC enabled.
    - BOOLEAN columns fail with "SQLGetData TargetValuePtr size is insufficient". Cast them, for
      example flag::INT or flag::VARCHAR.

    .PARAMETER Query
    The DuckDB SQL to run. Accepts pipeline input.

    .PARAMETER LinkedServer
    Name of the linked server in SQL Server. Default 'DUCKDB'. Must be a plain identifier (letters, digits, _ $ #).

    .PARAMETER SqlInstance
    SQL Server instance to connect to, written as you would for sqlcmd: 'localhost' (default), 'SQL01', 'SQL01\REPORTING' or 'tcp:sql01.corp,1433'.

    .PARAMETER SqlCredential
    A SQL Server login to connect with (SQL authentication). Omit it to use Windows authentication as the current user.

    .PARAMETER TrustServerCertificate
    Accept the server's TLS certificate without validating it. Needed when SQL Server uses its self-generated certificate, which is the default for a new instance.

    .PARAMETER QueryTimeout
    Seconds to wait for the query before giving up. Default 0, which waits indefinitely.

    .PARAMETER As
    'PSObject' (default) returns one object per row. 'DataTable' returns a single System.Data.DataTable.

    .EXAMPLE
    Invoke-DuckDbLinkedServerQuery 'SELECT version() AS v' -TrustServerCertificate

    v
    -
    v2.0.1

    Smallest end-to-end check.

    .EXAMPLE
    Invoke-DuckDbLinkedServerQuery -TrustServerCertificate -Query "SELECT type AS train_type, COUNT(DISTINCT service_id) AS services FROM read_parquet('http://blobs.duckdb.org/train_services.parquet') GROUP BY type ORDER BY services DESC LIMIT 3"

    Aggregate a remote Parquet file inside DuckDB; only the summary rows cross into SQL Server.

    .EXAMPLE
    Invoke-DuckDbLinkedServerQuery -TrustServerCertificate -Query "SELECT current_setting('memory_limit') AS memory_limit, current_setting('threads') AS threads, current_setting('autoinstall_known_extensions')::VARCHAR AS autoinstall"

    memory_limit threads autoinstall
    ------------ ------- -----------
    7.4 GiB            8 false

    See the settings DuckDB is running with inside SQL Server. The BOOLEAN setting is cast so it can cross OPENQUERY.

    .EXAMPLE
    Invoke-DuckDbLinkedServerQuery -SqlInstance 'SQL01\REPORTING' -LinkedServer DUCKDB_LAKE -SqlCredential (Get-Credential) -QueryTimeout 120 -Query 'SELECT COUNT(*) AS n FROM sales'

    Named instance, named linked server, SQL authentication, and a two-minute timeout.

    .OUTPUTS
    One object per row, or a single System.Data.DataTable with -As DataTable.

    .NOTES
    Elevation is not needed. The connecting login must be allowed to use the linked server.

    .LINK
    Invoke-DuckDbQuery

    .LINK
    Test-DuckDbLinkedServer
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipeline)][string]$Query,
        [ValidatePattern('^[A-Za-z_][A-Za-z0-9_$#]{0,127}$')][string]$LinkedServer = 'DUCKDB',
        [string]$SqlInstance = 'localhost',
        [pscredential]$SqlCredential,
        [switch]$TrustServerCertificate,
        [ValidateRange(0, 65535)][int]$QueryTimeout = 0,
        [ValidateSet('PSObject', 'DataTable')][string]$As = 'PSObject'
    )
    process {
        if ($Query.Length -gt 8000) {
            throw "OPENQUERY accepts at most 8,000 characters; this query has $($Query.Length)."
        }
        $connStr = New-SqlConnectionString -SqlInstance $SqlInstance -SqlCredential $SqlCredential -TrustServerCertificate:$TrustServerCertificate
        $sql     = "SELECT * FROM OPENQUERY([$LinkedServer], '$(ConvertTo-SqlLiteral $Query)')"
        $table   = Invoke-OdbcInternal -ConnectionString $connStr -Query $sql -Mode Table -QueryTimeout $QueryTimeout
        if ($As -eq 'DataTable') { , $table } else { ConvertFrom-DataTable -Table $table }
    }
}
