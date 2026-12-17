function Test-DuckDbLinkedServer {
    <#
    .SYNOPSIS
    Checks every layer of the DuckDB linked server setup and reports which ones pass.

    .DESCRIPTION
    Returns one object per check, in dependency order, so the first failure points at the layer
    that is broken:

    - Driver            - the ODBC driver is registered and its DLL exists
    - Dsn               - the System DSN exists
    - DirectQuery       - DuckDB answers through the DSN, without SQL Server
    - Extension         - the named extensions are installed where the DSN looks for them
    - InProcessProvider - MSDASQL AllowInProcess is 1 on the instance
    - LinkedServer      - the linked server exists and points at this DSN
    - OpenQuery         - a query through OPENQUERY returns the DuckDB version
    - RemoteRead        - only with -ParquetUri: a row count from that location through OPENQUERY

    Status is 'Passed', 'Failed' or 'Skipped'. Passed is false only for 'Failed'. DirectQuery and
    Extension are 'Skipped' when the DSN uses a database file that SQL Server currently holds
    open, because the file cannot be opened a second time.

    Nothing is changed, and elevation is not needed.

    .PARAMETER LinkedServer
    Name of the linked server in SQL Server. Default 'DUCKDB'. Must be a plain identifier (letters, digits, _ $ #).

    .PARAMETER DsnName
    System DSN the linked server should be using. Default 'DuckDB'.

    .PARAMETER DriverName
    Name the driver is registered under in ODBC. Default 'DuckDB Driver'. Change it only to keep two driver versions side by side.

    .PARAMETER Extension
    Extensions that must be installed. Default 'httpfs'.

    .PARAMETER ParquetUri
    An http(s):// or s3:// Parquet location to count rows from through OPENQUERY. Globs such as 's3://bucket/data/*.parquet' work.

    .PARAMETER SqlInstance
    SQL Server instance to connect to, written as you would for sqlcmd: 'localhost' (default), 'SQL01', 'SQL01\REPORTING' or 'tcp:sql01.corp,1433'.

    .PARAMETER SqlCredential
    A SQL Server login to connect with (SQL authentication). Omit it to use Windows authentication as the current user.

    .PARAMETER TrustServerCertificate
    Accept the server's TLS certificate without validating it. Needed when SQL Server uses its self-generated certificate, which is the default for a new instance.

    .EXAMPLE
    Test-DuckDbLinkedServer -TrustServerCertificate

    Check             Status Detail
    -----             ------ ------
    Driver            Passed C:\duckdb\duckdb_odbc.dll
    Dsn               Passed Database=:memory:; memory_limit=8047MB; threads=8
    DirectQuery       Passed DuckDB v2.0.1 via DSN
    Extension         Passed httpfs
    InProcessProvider Passed MSDASQL AllowInProcess = 1
    LinkedServer      Passed DSN=DuckDB; logins=*
    OpenQuery         Passed DuckDB v2.0.1 via OPENQUERY

    Health check of the default setup.

    .EXAMPLE
    Test-DuckDbLinkedServer -TrustServerCertificate -Extension httpfs, aws -ParquetUri 's3://reports-bucket/data/*.parquet'

    Also require the aws extension and prove that SQL Server can read from S3.

    .EXAMPLE
    Test-DuckDbLinkedServer -TrustServerCertificate

    Check             Status Detail
    -----             ------ ------
    Driver            Passed C:\duckdb\duckdb_odbc.dll
    Dsn               Failed System DSN 'DuckDB' does not exist.
    DirectQuery       Failed [Microsoft][ODBC Driver Manager] Data source name not found and no default driver specified
    Extension         Failed [Microsoft][ODBC Driver Manager] Data source name not found and no default driver specified
    InProcessProvider Passed MSDASQL AllowInProcess = 1
    LinkedServer      Failed Linked server points at DSN 'DuckDB_S3', expected 'DuckDB'.
    OpenQuery         Passed DuckDB v2.0.1 via OPENQUERY

    What a mismatch looks like: the linked server works, but it uses a different DSN from the one being checked. Pass -DsnName DuckDB_S3 to check that one.

    .EXAMPLE
    if (Test-DuckDbLinkedServer -TrustServerCertificate | Where-Object Status -eq 'Failed') { throw 'DuckDB linked server is unhealthy' }

    Use in a deployment script or monitoring job: fail when any check fails.

    .OUTPUTS
    One object per check with Check, Status, Passed and Detail.

    .LINK
    Install-DuckDbLinkedServer
    #>
    [CmdletBinding()]
    param(
        [ValidatePattern('^[A-Za-z_][A-Za-z0-9_$#]{0,127}$')][string]$LinkedServer = 'DUCKDB',
        [ValidatePattern('^[^\\\[\]{}(),;?*=!@]{1,32}$')][string]$DsnName = 'DuckDB',
        [ValidatePattern('^[^{};=]+$')][string]$DriverName = 'DuckDB Driver',
        [ValidatePattern('^[a-z0-9_]+$')][string[]]$Extension = @('httpfs'),
        [string]$ParquetUri,
        [string]$SqlInstance = 'localhost',
        [pscredential]$SqlCredential,
        [switch]$TrustServerCertificate
    )
    $common = @{ SqlInstance = $SqlInstance; SqlCredential = $SqlCredential; TrustServerCertificate = $TrustServerCertificate }

    function New-Check([string]$Check, [string]$Status, [string]$Detail) {
        [pscustomobject]@{ Check = $Check; Status = $Status; Passed = ($Status -ne 'Failed'); Detail = $Detail }
    }
    function Invoke-Check([string]$Check, [scriptblock]$Body, [switch]$Direct) {
        try {
            $r = & $Body
            $status = if ($r[0]) { 'Passed' } else { 'Failed' }
            New-Check $Check $status ([string]$r[1])
        } catch {
            $msg = $_.Exception.Message
            if ($Direct -and $msg -match 'already open in|being used by another process') {
                # A file database opened read-write by SQL Server cannot be opened from here as well.
                New-Check $Check 'Skipped' 'The DSN database file is held open by another process (normally SQL Server), so it cannot be checked directly.'
            } else {
                New-Check $Check 'Failed' (Format-ErrorDetail -Message $msg)
            }
        }
    }

    Invoke-Check 'Driver' {
        $reg = Get-DriverRegistration -DriverName $DriverName
        if (-not $reg) { return $false, "ODBC driver '$DriverName' is not registered." }
        if (-not (Test-Path -LiteralPath $reg.Driver)) { return $false, "Driver file is missing: $($reg.Driver)" }
        $true, $reg.Driver
    }

    Invoke-Check 'Dsn' {
        $dsn = Get-DuckDbDsn -Name $DsnName
        if (-not $dsn) { return $false, "System DSN '$DsnName' does not exist." }
        $true, "Database=$($dsn.Settings['Database']); memory_limit=$($dsn.Settings['memory_limit']); threads=$($dsn.Settings['threads'])"
    }

    Invoke-Check 'DirectQuery' -Direct {
        $v = Invoke-OdbcInternal -ConnectionString (New-DuckDbConnectionString -DsnName $DsnName) -Query 'SELECT version()' -Mode Scalar
        $true, "DuckDB $v via DSN"
    }

    Invoke-Check 'Extension' -Direct {
        $list = ($Extension | ForEach-Object { "'$_'" }) -join ', '
        $t = Invoke-OdbcInternal -ConnectionString (New-DuckDbConnectionString -DsnName $DsnName) -Mode Table -Query "SELECT extension_name, installed FROM duckdb_extensions() WHERE extension_name IN ($list)"
        $missing = @($Extension | Where-Object { $n = $_; -not ($t.Rows | Where-Object { $_['extension_name'] -eq $n -and $_['installed'] }) })
        if ($missing.Count) { return $false, "Not installed in the DSN's extension directory: $($missing -join ', ')" }
        $true, ($Extension -join ', ')
    }

    Invoke-Check 'InProcessProvider' {
        $p = Get-DuckDbInProcessProvider @common
        $p.AllowInProcess, "MSDASQL AllowInProcess = $([int]$p.AllowInProcess)"
    }

    Invoke-Check 'LinkedServer' {
        $ls = Get-DuckDbLinkedServer -Name $LinkedServer @common
        if (-not $ls) { return $false, "Linked server '$LinkedServer' does not exist on $SqlInstance." }
        if ($ls.DsnName -ne $DsnName) { return $false, "Linked server points at DSN '$($ls.DsnName)', expected '$DsnName'." }
        $true, "DSN=$($ls.DsnName); logins=$($ls.Logins -join ', ')"
    }

    Invoke-Check 'OpenQuery' {
        $r = Invoke-DuckDbLinkedServerQuery -Query 'SELECT version() AS v' -LinkedServer $LinkedServer @common
        $true, "DuckDB $($r.v) via OPENQUERY"
    }

    if ($ParquetUri) {
        Invoke-Check 'RemoteRead' {
            $q = "SELECT COUNT(*) AS n FROM read_parquet('$(ConvertTo-SqlLiteral $ParquetUri)')"
            $r = Invoke-DuckDbLinkedServerQuery -Query $q -LinkedServer $LinkedServer -QueryTimeout 300 @common
            $true, "$($r.n) rows from $ParquetUri"
        }
    }
}
