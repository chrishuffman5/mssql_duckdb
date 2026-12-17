function Export-DuckDbSqlTable {
    <#
    .SYNOPSIS
    Exports one SQL Server table, or the result of a query, to a zstd-compressed Parquet file.

    .DESCRIPTION
    DuckDB reads the rows from SQL Server through its odbc_scanner extension and writes them
    straight to a Parquet file, which can be on a local disk, a UNC share, or remote storage
    such as s3://. Rows are streamed, so a table larger than memory can be exported.

    The work happens in this PowerShell process, not inside SQL Server: SQL Server only sees an
    ordinary SELECT. The linked server is not involved and does not need to exist.

    When -Table is used, every column is exported and column types that the reader cannot
    fetch are converted to readable text at the source:

    - hierarchyid          - text path such as /1/3/
    - geography, geometry  - EWKT text such as SRID=4326;POINT (-122.3 47.6)
    - xml, sql_variant     - text
    - other CLR types      - their ToString() text

    Everything else keeps a native Parquet type (uniqueidentifier becomes UUID, money becomes
    DECIMAL(19,4), varbinary and rowversion become BLOB). Two types lose detail: time(7) keeps
    microseconds, and datetimeoffset keeps the instant but not the original offset.

    When -Query is used, the query is sent to SQL Server as written and you are responsible for
    converting those types yourself.

    Needs the odbc_scanner extension: Install-DuckDbExtension -Name odbc_scanner. A remote
    destination also needs httpfs (or azure for az://) and a secret; see New-DuckDbS3Secret.

    .PARAMETER Database
    Database to read from.

    .PARAMETER Table
    Table name, without the schema.

    .PARAMETER Schema
    Schema of the table. Default 'dbo'.

    .PARAMETER Query
    A T-SQL SELECT to export instead of a whole table, for example to filter rows or pick columns.

    .PARAMETER Destination
    The Parquet file to write: a local path, a UNC path, or a URL such as
    's3://bucket/folder/file.parquet'.

    .PARAMETER CompressionLevel
    zstd compression level, 1 to 22. Default 1, which is the fastest and already compresses well.

    .PARAMETER RowGroupSize
    Rows per Parquet row group. Default: DuckDB's own default (122,880).

    .PARAMETER Parallel
    Read the table as this many key ranges at once and write one part file per range. Default 1 (a single file). With a value above 1, -Destination must be a folder; read the result with '<folder>/*.parquet'. The table needs a clustered index, primary key or unique index whose first column is an integer, string, date or uniqueidentifier. Not available with -Query.

    .PARAMETER Force
    Overwrite a local file that already exists. Remote files are always overwritten.

    .PARAMETER SqlInstance
    SQL Server instance to connect to, written as you would for sqlcmd: 'localhost' (default), 'SQL01', 'SQL01\REPORTING' or 'tcp:sql01.corp,1433'.

    .PARAMETER SqlCredential
    A SQL Server login to connect with (SQL authentication). Omit it to use Windows authentication as the current user.

    .PARAMETER TrustServerCertificate
    Accept the server's TLS certificate without validating it. Needed when SQL Server uses its self-generated certificate, which is the default for a new instance.

    .PARAMETER InstallPath
    DuckDB install folder; the extension and secrets folders default to subfolders of it. Default 'C:\duckdb'.

    .PARAMETER ExtensionDirectory
    Where the DuckDB extensions are installed. Default '<InstallPath>\extensions'.

    .PARAMETER SecretDirectory
    Where DuckDB looks for persistent secrets when the destination is remote. Default '<InstallPath>\secrets'.

    .PARAMETER MemoryLimit
    DuckDB memory_limit for this export, for example '4GB'. Default: DuckDB's own default.

    .PARAMETER Threads
    DuckDB thread count for this export. Default: DuckDB's own default.

    .PARAMETER DriverName
    Name the DuckDB driver is registered under in ODBC. Default 'DuckDB Driver'.

    .EXAMPLE
    Export-DuckDbSqlTable -Database AdventureWorks2022 -Schema Sales -Table SalesOrderDetail -Destination D:\export\SalesOrderDetail.parquet -TrustServerCertificate

    Database : AdventureWorks2022
    Schema   : Sales
    Table    : SalesOrderDetail
    Rows     : 121317
    Bytes    : 2934375
    Seconds  : 0.22
    File     : D:/export/SalesOrderDetail.parquet

    Export one table to a local file.

    .EXAMPLE
    Export-DuckDbSqlTable -Database AdventureWorks2022 -Schema Person -Table Address -Destination s3://corp-backups/aw/Person.Address.parquet -TrustServerCertificate

    Export straight to S3, using the secret stored with New-DuckDbS3Secret. The geography column SpatialLocation is written as EWKT text.

    .EXAMPLE
    Export-DuckDbSqlTable -Database AdventureWorks2022 -Query "SELECT SalesOrderID, OrderDate, TotalDue FROM Sales.SalesOrderHeader WHERE YEAR(OrderDate) = 2014" -Destination \\fileserver\exports\orders-2014.parquet -TrustServerCertificate

    Export the result of a query to a file share.

    .EXAMPLE
    Export-DuckDbSqlTable -Database AdventureWorksDW2016_EXT -Table FactResellerSalesXL_PageCompressed -Destination D:\export\FactResellerSales -Parallel 8 -TrustServerCertificate

    Export a large table as eight parallel ranges into a folder of part files. Read it back with read_parquet('D:/export/FactResellerSales/*.parquet').

    .EXAMPLE
    Invoke-DuckDbQuery "SELECT COUNT(*) AS n, MIN(ModifiedDate) AS first, MAX(ModifiedDate) AS last FROM read_parquet('D:/export/SalesOrderDetail.parquet')"

    Read the exported file back with DuckDB to check it.

    .OUTPUTS
    An object with Database, Schema, Table, Rows, Bytes, Seconds, File, Streams and Columns (how each column was stored; empty with -Query).

    .NOTES
    Elevation is not needed. The connecting login needs SELECT on the table and VIEW DEFINITION to read its column list.

    .LINK
    Export-DuckDbSqlDatabase

    .LINK
    Install-DuckDbExtension
    #>
    [CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Table')]
    param(
        [Parameter(Mandatory)][string]$Database,
        [Parameter(ParameterSetName = 'Table', Mandatory)][string]$Table,
        [Parameter(ParameterSetName = 'Table')][string]$Schema = 'dbo',
        [Parameter(ParameterSetName = 'Query', Mandatory)][string]$Query,
        [Parameter(Mandatory)][string]$Destination,
        [ValidateRange(1, 22)][int]$CompressionLevel = 1,
        [ValidateRange(1024, 100000000)][int]$RowGroupSize,
        [ValidateRange(1, 64)][int]$Parallel = 1,
        [switch]$Force,
        [string]$SqlInstance = 'localhost',
        [pscredential]$SqlCredential,
        [switch]$TrustServerCertificate,
        [string]$InstallPath = 'C:\duckdb',
        [string]$ExtensionDirectory,
        [string]$SecretDirectory,
        [string]$MemoryLimit,
        [ValidateRange(1, 1024)][int]$Threads,
        [ValidatePattern('^[^{};=]+$')][string]$DriverName = 'DuckDB Driver'
    )
    if (-not $ExtensionDirectory) { $ExtensionDirectory = Join-Path $InstallPath 'extensions' }
    if (-not $SecretDirectory)    { $SecretDirectory    = Join-Path $InstallPath 'secrets' }

    $remote = Test-RemotePath -Path $Destination
    $file   = if ($remote) { $Destination } else { $Destination -replace '\\', '/' }
    if (-not $remote) {
        if ($Parallel -gt 1) {
            if ((Test-Path -LiteralPath $Destination) -and @(Get-ChildItem -LiteralPath $Destination -Filter '*.parquet').Count -gt 0) {
                if (-not $Force) { throw "$Destination already holds Parquet files. Pass -Force to replace them." }
                Get-ChildItem -LiteralPath $Destination -Filter 'part-*.parquet' | Remove-Item -Force
            }
        } elseif ((Test-Path -LiteralPath $Destination) -and -not $Force) {
            throw "$Destination already exists. Pass -Force to overwrite it."
        }
        $parent = Split-Path -Parent $Destination
        if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    }

    $sqlConn = New-SqlConnectionString -SqlInstance $SqlInstance -Database $Database -SqlCredential $SqlCredential -TrustServerCertificate:$TrustServerCertificate
    $columns = @(); $nanos = $false; $ranges = @()
    if ($Parallel -gt 1) {
        if ($PSCmdlet.ParameterSetName -ne 'Table') { throw '-Parallel can only be used with -Table, not with -Query.' }
        if ($Destination -match '\.parquet$') { throw 'With -Parallel the table is written as several part files, so -Destination must be a folder, not a .parquet file.' }
        $ranges = @(Get-ExportPartition -ConnectionString $sqlConn -Schema $Schema -Table $Table -Streams $Parallel)
        if ($ranges.Count -lt 2) { throw "[$Schema].[$Table] cannot be split into ranges (it needs a clustered index, primary key or unique index whose first column is an integer, string, date or uniqueidentifier, with statistics). Export it to a .parquet file without -Parallel." }
    }
    if ($PSCmdlet.ParameterSetName -eq 'Table') {
        $source  = New-ExportSourceQuery -Schema $Schema -Table $Table -Column (Get-SqlExportColumn -ConnectionString $sqlConn -Database $Database -Schema $Schema -Table $Table)
        $sql     = $source.Sql
        $columns = $source.Columns
        $nanos   = $source.NanosecondTimes
    } else {
        $sql = $Query
    }

    if (-not $PSCmdlet.ShouldProcess($file, 'Export to Parquet')) { return }

    $session = Open-ExportSession -SqlConnectionString $sqlConn -Destination $Destination -DriverName $DriverName `
        -ExtensionDirectory $ExtensionDirectory -SecretDirectory $SecretDirectory -MemoryLimit $MemoryLimit -Threads $Threads
    try {
        $copyArgs = @{ Session = $session; SourceSql = $sql; NanosecondTimes = $nanos; CompressionLevel = $CompressionLevel }
        if ($RowGroupSize) { $copyArgs.RowGroupSize = $RowGroupSize }
        if ($ranges.Count -gt 1) {
            $r = Export-TableToParquetParallel @copyArgs -SqlConnectionString $sqlConn -Destination $Destination -Predicate $ranges -Folder $file `
                -DriverName $DriverName -ExtensionDirectory $ExtensionDirectory -SecretDirectory $SecretDirectory -MemoryLimit $MemoryLimit
            $file = Join-ExportPath -Root $file -Child '*.parquet'
        } else {
            $r = Export-TableToParquet @copyArgs -File $file
        }
    } finally {
        $session.Dispose()
    }

    [pscustomobject]@{
        Database = $Database
        Schema   = if ($PSCmdlet.ParameterSetName -eq 'Table') { $Schema } else { $null }
        Table    = if ($PSCmdlet.ParameterSetName -eq 'Table') { $Table } else { $null }
        Rows     = $r.Rows
        Bytes    = $r.Bytes
        Seconds  = $r.Seconds
        File     = $file
        Streams  = [Math]::Max(1, $ranges.Count)
        Columns  = @($columns | ForEach-Object { [pscustomobject]$_ })
    }
}

function Export-DuckDbSqlDatabase {
    <#
    .SYNOPSIS
    Exports every table in a SQL Server database to zstd-compressed Parquet files, as a readable point-in-time copy of the data.

    .DESCRIPTION
    Writes one Parquet file per table, plus a manifest, to

        <Destination>/<Database>/<Label>/<schema>.<table>.parquet
        <Destination>/<Database>/<Label>/_manifest.json
        <Destination>/<Database>/<Label>/_metadata.parquet

    The destination can be a local folder, a UNC share, or remote storage such as s3://.

    Point in time: by default a SQL Server database snapshot is created first, every table is
    read from the snapshot, and the snapshot is dropped at the end. All tables therefore show
    the database as it was at one instant, without blocking writers. Pass -NoSnapshot to read
    the live database instead, in which case tables are exported one after another and may not
    be consistent with each other. A database with a memory-optimized filegroup cannot have a
    snapshot and needs -NoSnapshot.

    What this is: a supplemental, dated copy of the data, for keeping how a database looked at
    month end, before a migration or at any other moment without keeping a duplicate database.
    The files are in an open columnar format that DuckDB, Spark, pandas, Power BI and SQL
    Server itself (through OPENQUERY) can query in place, usually without needing an index.
    It does not replace SQL Server backups: it holds no views, procedures, permissions or
    transaction log, and cannot recover to a moment between two exports.

    Large tables are read in parallel. DuckDB reads one SQL Server query on one thread, so a
    table with at least -ParallelMinimumRows rows is split into up to -Parallel key ranges,
    using the statistics of its clustered index or primary key, and each range is read on its
    own connection. Such a table is written as a folder of part files,
    <schema>.<table>/part-000.parquet and so on, which read_parquet reads together with
    <schema>.<table>/*.parquet; the manifest records that path. A table with no usable index,
    or whose leading key column is not an integer, string, date or uniqueidentifier, is read
    as one stream. Each range is one more query running on SQL Server, so lower -Parallel on a
    busy server.

    Indexes are deliberately not copied, because they can be rebuilt from the data. Instead
    _metadata.parquet holds the T-SQL to recreate each table and its primary key, unique
    constraints, indexes and foreign keys: one row per statement with schema_name, table_name,
    object_type, object_name, apply_order and definition. Run the statements in apply_order
    (tables, clustered indexes, other indexes, foreign keys) to rebuild the structure in SQL
    Server. The files record what the data was, not the rules that produced it, so defaults,
    check constraints, triggers and computed-column expressions are left out; a computed
    column is declared as an ordinary column of its result type. Alias types are written as
    their base type, and collations, XML and spatial indexes and partitioning are not
    included. It needs SQL Server 2017 or later; on older versions the export still succeeds
    with a warning.

    Column types are handled as described for Export-DuckDbSqlTable. The work happens in this
    PowerShell process; SQL Server only sees ordinary SELECT statements.

    Needs the odbc_scanner extension: Install-DuckDbExtension -Name odbc_scanner. A remote
    destination also needs httpfs (or azure for az://) and a secret; see New-DuckDbS3Secret.

    .PARAMETER Database
    Database to export.

    .PARAMETER Destination
    Root folder or URL to export under, for example 'D:\exports', '\\fileserver\exports' or 's3://corp-backups/sql'.

    .PARAMETER Label
    Name of the folder for this export, under <Destination>/<Database>. Default: the UTC start time, such as '20261217T044223Z'.

    .PARAMETER Include
    Only export tables whose 'schema.table' name matches one of these wildcard patterns, for example 'Sales.*'.

    .PARAMETER Exclude
    Skip tables whose 'schema.table' name matches one of these wildcard patterns, for example '*.AuditLog', 'staging.*'.

    .PARAMETER NoSnapshot
    Read the live database instead of a database snapshot. Tables may then be inconsistent with each other.

    .PARAMETER ContinueOnError
    Keep going when a table fails, and list the failures in the result and the manifest. Without it the export stops at the first failure.

    .PARAMETER Parallel
    How many key ranges of a large table to read at once. Default 0, which means 8 or the number of logical processors if that is fewer. Use 1 to read every table as a single stream.

    .PARAMETER ParallelMinimumRows
    Tables with fewer rows than this are always read as a single stream. Default 1,000,000.

    .PARAMETER NoMetadata
    Do not write _metadata.parquet, the file of T-SQL statements that recreate the tables, keys and indexes.

    .PARAMETER CompressionLevel
    zstd compression level, 1 to 22. Default 1, which is the fastest and already compresses well.

    .PARAMETER RowGroupSize
    Rows per Parquet row group. Default: DuckDB's own default (122,880).

    .PARAMETER SqlInstance
    SQL Server instance to connect to, written as you would for sqlcmd: 'localhost' (default), 'SQL01', 'SQL01\REPORTING' or 'tcp:sql01.corp,1433'.

    .PARAMETER SqlCredential
    A SQL Server login to connect with (SQL authentication). Omit it to use Windows authentication as the current user.

    .PARAMETER TrustServerCertificate
    Accept the server's TLS certificate without validating it. Needed when SQL Server uses its self-generated certificate, which is the default for a new instance.

    .PARAMETER InstallPath
    DuckDB install folder; the extension and secrets folders default to subfolders of it. Default 'C:\duckdb'.

    .PARAMETER ExtensionDirectory
    Where the DuckDB extensions are installed. Default '<InstallPath>\extensions'.

    .PARAMETER SecretDirectory
    Where DuckDB looks for persistent secrets when the destination is remote. Default '<InstallPath>\secrets'.

    .PARAMETER MemoryLimit
    DuckDB memory_limit for this export, for example '4GB'. Default: DuckDB's own default.

    .PARAMETER Threads
    DuckDB thread count for this export. Default: DuckDB's own default.

    .PARAMETER DriverName
    Name the DuckDB driver is registered under in ODBC. Default 'DuckDB Driver'.

    .EXAMPLE
    Export-DuckDbSqlDatabase -Database AdventureWorks2022 -Destination D:\exports -TrustServerCertificate

    Database    : AdventureWorks2022
    Path        : D:/exports/AdventureWorks2022/20261217T044223Z
    Label       : 20261217T044223Z
    Consistency : database_snapshot
    Tables      : 71
    Rows        : 760837
    Bytes       : 14853770
    Seconds     : 4.9
    Failed      : 0

    Export every table to a local folder, from a database snapshot.

    .EXAMPLE
    Export-DuckDbSqlDatabase -Database Sales -Destination s3://corp-backups/sql -Label nightly-2026-12-17 -TrustServerCertificate

    Export to S3 under s3://corp-backups/sql/Sales/nightly-2026-12-17/, using the secret stored with New-DuckDbS3Secret.

    .EXAMPLE
    Export-DuckDbSqlDatabase -Database Sales -Destination \\fileserver\exports -Include 'dbo.Fact*', 'dbo.Dim*' -Exclude '*_Staging' -NoSnapshot -ContinueOnError

    Export only the fact and dimension tables from the live database to a file share, and carry on past any table that fails.

    .EXAMPLE
    Invoke-DuckDbQuery "SELECT definition FROM read_parquet('D:/exports/AdventureWorks2022/20261217T044223Z/_metadata.parquet') WHERE schema_name = 'Sales' AND table_name = 'SalesOrderDetail' ORDER BY apply_order" | ForEach-Object definition

    Print the T-SQL that recreates one table with its keys and indexes, in the order to run it.

    .EXAMPLE
    Export-DuckDbSqlDatabase -Database Sales -Destination D:\exports -Parallel 4 -ParallelMinimumRows 5000000 -TrustServerCertificate

    Read tables of five million rows or more as four parallel ranges, to limit the load on a busy server.

    .EXAMPLE
    (Export-DuckDbSqlDatabase -Database AdventureWorks2022 -Destination D:\exports -TrustServerCertificate).Details | Sort-Object Bytes -Descending | Select-Object -First 5 Schema, Table, Rows, Bytes, Seconds

    Show the five largest files of an export. Details has one entry per table.

    .OUTPUTS
    An object with Database, Path, Label, Consistency, Tables, Rows, Bytes, Seconds, Failed, Details (one object per table) and Errors.

    .NOTES
    Elevation is not needed. Creating the snapshot needs permission to create a database (sysadmin or dbcreator, and the service account must be able to write next to the data files); reading needs SELECT on every table. Tables are exported one at a time.

    .LINK
    Export-DuckDbSqlTable

    .LINK
    Get-DuckDbExport

    .LINK
    Test-DuckDbExport
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$Database,
        [Parameter(Mandatory)][string]$Destination,
        [ValidatePattern('^[A-Za-z0-9_.\-]+$')][string]$Label,
        [string[]]$Include,
        [string[]]$Exclude,
        [switch]$NoSnapshot,
        [switch]$ContinueOnError,
        [switch]$NoMetadata,
        [ValidateRange(0, 64)][int]$Parallel = 0,
        [ValidateRange(0, [long]::MaxValue)][long]$ParallelMinimumRows = 1000000,
        [ValidateRange(1, 22)][int]$CompressionLevel = 1,
        [ValidateRange(1024, 100000000)][int]$RowGroupSize,
        [string]$SqlInstance = 'localhost',
        [pscredential]$SqlCredential,
        [switch]$TrustServerCertificate,
        [string]$InstallPath = 'C:\duckdb',
        [string]$ExtensionDirectory,
        [string]$SecretDirectory,
        [string]$MemoryLimit,
        [ValidateRange(1, 1024)][int]$Threads,
        [ValidatePattern('^[^{};=]+$')][string]$DriverName = 'DuckDB Driver'
    )
    if (-not $ExtensionDirectory) { $ExtensionDirectory = Join-Path $InstallPath 'extensions' }
    if (-not $SecretDirectory)    { $SecretDirectory    = Join-Path $InstallPath 'secrets' }

    $started = [DateTime]::UtcNow
    if (-not $Label) { $Label = $started.ToString('yyyyMMddTHHmmssZ') }
    $folder = Join-ExportPath -Root $Destination -Child (($Database -replace '[^A-Za-z0-9_\-]', '_'), $Label)
    $remote = Test-RemotePath -Path $Destination

    $sql       = @{ SqlInstance = $SqlInstance; SqlCredential = $SqlCredential; TrustServerCertificate = $TrustServerCertificate }
    $masterStr = New-SqlConnectionString @sql
    $sourceDb  = $Database
    $snapshot  = $null

    if (-not $PSCmdlet.ShouldProcess($folder, "Export database $Database to Parquet")) { return }

    if (-not $remote) {
        if (Test-Path -LiteralPath (Join-Path $folder $script:ExportManifestName)) {
            throw "An export already exists at $folder. Choose another -Label."
        }
        New-Item -ItemType Directory -Path $folder -Force | Out-Null
    }

    $session = $null
    $details = New-Object System.Collections.Generic.List[object]
    $errors  = New-Object System.Collections.Generic.List[object]
    $sw      = [Diagnostics.Stopwatch]::StartNew()
    try {
        if (-not $NoSnapshot) {
            $snapshot = '{0}_export_{1}' -f $Database, ($Label -replace '[^A-Za-z0-9_]', '_')
            Write-Verbose "Creating database snapshot $snapshot"
            try {
                New-SqlDatabaseSnapshot -ConnectionString $masterStr -Database $Database -SnapshotName $snapshot
            } catch {
                $snapshot = $null
                throw "Could not create a database snapshot of [$Database]: $(Format-ErrorDetail $_.Exception.Message) Pass -NoSnapshot to export the live database instead."
            }
            $sourceDb = $snapshot
        }
        $snapshotUtc = [DateTime]::UtcNow

        $tables = @(Get-SqlExportTable -ConnectionString $masterStr -Database $sourceDb | Where-Object {
            $full = "$($_.schema_name).$($_.table_name)"
            $in  = (-not $Include) -or ($Include | Where-Object { $full -like $_ })
            $out = $Exclude | Where-Object { $full -like $_ }
            $in -and -not $out
        })
        if ($tables.Count -eq 0) { throw "No tables in [$Database] match the -Include / -Exclude patterns." }

        $sourceStr = New-SqlConnectionString @sql -Database $sourceDb
        $session = Open-ExportSession -SqlConnectionString $sourceStr -Destination $Destination -DriverName $DriverName `
            -ExtensionDirectory $ExtensionDirectory -SecretDirectory $SecretDirectory -MemoryLimit $MemoryLimit -Threads $Threads
        $duckVersion = Invoke-DuckDbSession -Connection $session -Mode Scalar -Query 'SELECT version()'

        $streams = if ($Parallel -eq 0) { [Math]::Min(8, [Environment]::ProcessorCount) } else { $Parallel }
        $i = 0
        foreach ($t in $tables) {
            $i++
            $name = "$($t.schema_name).$($t.table_name)"
            Write-Progress -Activity "Exporting $Database" -Status "$name ($i of $($tables.Count))" -PercentComplete (100 * ($i - 1) / $tables.Count)
            $fileName = ConvertTo-ExportFileName -Schema $t.schema_name -Table $t.table_name
            try {
                $source = New-ExportSourceQuery -Schema $t.schema_name -Table $t.table_name -Column (
                    Get-SqlExportColumn -ConnectionString $masterStr -Database $sourceDb -Schema $t.schema_name -Table $t.table_name)
                $ranges = @()
                if ($streams -gt 1 -and [long]$t.source_rows -ge $ParallelMinimumRows) {
                    $ranges = @(Get-ExportPartition -ConnectionString $sourceStr -Schema $t.schema_name -Table $t.table_name -Streams $streams)
                }
                $copyArgs = @{
                    Session = $session; SourceSql = $source.Sql
                    NanosecondTimes = $source.NanosecondTimes; CompressionLevel = $CompressionLevel
                }
                if ($RowGroupSize) { $copyArgs.RowGroupSize = $RowGroupSize }
                if ($ranges.Count -gt 1) {
                    # A large table becomes a folder of part files, read back with a wildcard.
                    $partFolder = $fileName -replace '\.parquet$', ''
                    $r = Export-TableToParquetParallel @copyArgs -SqlConnectionString $sourceStr -Destination $Destination -Predicate $ranges `
                        -Folder (Join-ExportPath -Root $folder -Child $partFolder) -DriverName $DriverName `
                        -ExtensionDirectory $ExtensionDirectory -SecretDirectory $SecretDirectory -MemoryLimit $MemoryLimit
                    $fileName = "$partFolder/*.parquet"
                } else {
                    $r = Export-TableToParquet @copyArgs -File (Join-ExportPath -Root $folder -Child $fileName)
                }
                Write-Verbose ('{0}: {1:N0} rows, {2:N0} bytes, {3}s' -f $name, $r.Rows, $r.Bytes, $r.Seconds)
                $details.Add([pscustomobject]@{
                    Schema = [string]$t.schema_name; Table = [string]$t.table_name; File = $fileName
                    Rows = $r.Rows; Bytes = $r.Bytes; Seconds = $r.Seconds; Streams = [Math]::Max(1, $ranges.Count); Columns = $source.Columns
                })
            } catch {
                $message = Format-ErrorDetail -Message $_.Exception.Message
                if (-not $ContinueOnError) { throw "Export of $name failed: $message" }
                Write-Warning "Export of $name failed: $message"
                $errors.Add([pscustomobject]@{ Schema = [string]$t.schema_name; Table = [string]$t.table_name; Error = $message })
            }
        }
        Write-Progress -Activity "Exporting $Database" -Completed
        $sw.Stop()

        # T-SQL to recreate the tables, keys, indexes and constraints. The data is what matters,
        # so a failure here is a warning, not a failed export.
        $metadata = $null
        if (-not $NoMetadata -and $details.Count -gt 0) {
            try {
                $metadata = Export-SchemaToParquet -Session $session -File (Join-ExportPath -Root $folder -Child $script:ExportMetadataName) `
                    -Table @($details | ForEach-Object { "$($_.Schema).$($_.Table)" })
            } catch {
                Write-Warning "The table definitions could not be written to $($script:ExportMetadataName): $(Format-ErrorDetail -Message $_.Exception.Message)"
            }
        }

        $manifest = [ordered]@{
            format            = $script:ExportManifestFormat
            server            = $SqlInstance
            database          = $Database
            label             = $Label
            started_utc       = $started.ToString('o')
            point_in_time_utc = if ($snapshot) { $snapshotUtc.ToString('o') } else { $null }
            finished_utc      = [DateTime]::UtcNow.ToString('o')
            consistency       = if ($snapshot) { 'database_snapshot' } else { 'none' }
            duckdb_version    = [string]$duckVersion
            compression       = 'zstd'
            compression_level = $CompressionLevel
            total_rows        = [long](($details | Measure-Object Rows -Sum).Sum)
            total_bytes       = [long](($details | Measure-Object Bytes -Sum).Sum)
            tables            = @($details | ForEach-Object {
                [ordered]@{ schema = $_.Schema; name = $_.Table; file = $_.File; rows = $_.Rows; bytes = $_.Bytes; seconds = $_.Seconds; streams = $_.Streams; columns = @($_.Columns) }
            })
            metadata_file     = if ($metadata) { $script:ExportMetadataName } else { $null }
            metadata_bytes    = if ($metadata) { $metadata.Bytes } else { 0 }
            failed            = @($errors | ForEach-Object { [ordered]@{ schema = $_.Schema; name = $_.Table; error = $_.Error } })
        }
        Write-ExportTextFile -Session $session -File (Join-ExportPath -Root $folder -Child $script:ExportManifestName) `
            -Text ($manifest | ConvertTo-Json -Depth 8 -Compress)
    } finally {
        if ($session) { $session.Dispose() }
        if ($snapshot) {
            Write-Verbose "Dropping database snapshot $snapshot"
            try {
                Remove-SqlDatabaseSnapshot -ConnectionString $masterStr -SnapshotName $snapshot
            } catch {
                Write-Warning "Database snapshot [$snapshot] could not be dropped and must be removed by hand: $(Format-ErrorDetail $_.Exception.Message)"
            }
        }
    }

    [pscustomobject]@{
        Database    = $Database
        Path        = $folder
        Label       = $Label
        Consistency = if ($NoSnapshot) { 'none' } else { 'database_snapshot' }
        Tables      = $details.Count
        Rows        = [long](($details | Measure-Object Rows -Sum).Sum)
        Bytes       = [long](($details | Measure-Object Bytes -Sum).Sum)
        Seconds     = [Math]::Round($sw.Elapsed.TotalSeconds, 1)
        Failed      = $errors.Count
        Details     = $details.ToArray()
        Errors      = $errors.ToArray()
    }
}

function Get-DuckDbExport {
    <#
    .SYNOPSIS
    Reads the manifest of an export made by Export-DuckDbSqlDatabase.

    .DESCRIPTION
    Returns what the export contains: when it was taken, whether it is a consistent point in
    time, and for each table its file, row count, size and columns with their original SQL
    Server types. Works for local, UNC and remote exports. Changes nothing.

    .PARAMETER Path
    The export folder (the one that holds _manifest.json), or the manifest file itself. This is the Path value returned by Export-DuckDbSqlDatabase.

    .PARAMETER InstallPath
    DuckDB install folder; the extension and secrets folders default to subfolders of it. Default 'C:\duckdb'.

    .PARAMETER ExtensionDirectory
    Where the DuckDB extensions are installed. Default '<InstallPath>\extensions'.

    .PARAMETER SecretDirectory
    Where DuckDB looks for persistent secrets when the path is remote. Default '<InstallPath>\secrets'.

    .PARAMETER DriverName
    Name the DuckDB driver is registered under in ODBC. Default 'DuckDB Driver'.

    .EXAMPLE
    Get-DuckDbExport -Path D:\exports\AdventureWorks2022\20261217T044223Z

    Database       : AdventureWorks2022
    Server         : localhost
    Label          : 20261217T044223Z
    PointInTimeUtc : 12/17/2026 4:42:23 AM
    Consistency    : database_snapshot
    Tables         : 71
    Rows           : 760837
    Bytes          : 14853770
    Path           : D:/exports/AdventureWorks2022/20261217T044223Z

    Summarise an export.

    .EXAMPLE
    (Get-DuckDbExport -Path s3://corp-backups/sql/Sales/nightly-2026-12-17).Details | Sort-Object Bytes -Descending | Format-Table Schema, Table, Rows, Bytes

    List the tables of an export held in S3, largest first.

    .EXAMPLE
    ((Get-DuckDbExport -Path D:\exports\AdventureWorks2022\20261217T044223Z).Details | Where-Object Table -eq 'Address').Columns | Format-Table name, sql_type, stored_as

    Show each column of one table with its original SQL Server type and how it was stored.

    .OUTPUTS
    An object with Database, Server, Label, PointInTimeUtc, Consistency, Tables, Rows, Bytes, Path, MetadataFile (the T-SQL definitions, when present), Details (one object per table, including Columns) and Failed.

    .LINK
    Export-DuckDbSqlDatabase

    .LINK
    Test-DuckDbExport
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Path,
        [string]$InstallPath = 'C:\duckdb',
        [string]$ExtensionDirectory,
        [string]$SecretDirectory,
        [ValidatePattern('^[^{};=]+$')][string]$DriverName = 'DuckDB Driver'
    )
    if (-not $ExtensionDirectory) { $ExtensionDirectory = Join-Path $InstallPath 'extensions' }
    if (-not $SecretDirectory)    { $SecretDirectory    = Join-Path $InstallPath 'secrets' }
    $read = Read-ExportManifest -Path $Path -DriverName $DriverName -ExtensionDirectory $ExtensionDirectory -SecretDirectory $SecretDirectory
    $m = $read.Manifest
    [pscustomobject]@{
        Database       = $m.database
        Server         = $m.server
        Label          = $m.label
        PointInTimeUtc = $m.point_in_time_utc
        Consistency    = $m.consistency
        Tables         = @($m.tables).Count
        Rows           = [long]$m.total_rows
        Bytes          = [long]$m.total_bytes
        Path           = $read.Folder
        MetadataFile   = if ($m.PSObject.Properties['metadata_file'] -and $m.metadata_file) { Join-ExportPath -Root $read.Folder -Child $m.metadata_file } else { $null }
        Details        = @($m.tables | ForEach-Object {
            [pscustomobject]@{
                Schema = $_.schema; Table = $_.name; File = $_.file; Rows = [long]$_.rows; Bytes = [long]$_.bytes
                Seconds = $_.seconds; Streams = if ($_.PSObject.Properties['streams']) { [int]$_.streams } else { 1 }; Columns = @($_.columns)
            }
        })
        Failed         = @($m.failed)
    }
}

function Test-DuckDbExport {
    <#
    .SYNOPSIS
    Verifies that every Parquet file of an export is readable and holds the rows the manifest says.

    .DESCRIPTION
    For each table in the manifest, opens the Parquet file's metadata and compares its row
    count and column names with the manifest. Use it after an export, after copying an export
    somewhere else, or on a schedule to confirm that old exports can still be read.

    Only the Parquet footers are read, so this is fast even for large or remote exports. It
    does not compare against the live database, which will have changed since the export.

    Status is 'Passed' or 'Failed'. Changes nothing.

    .PARAMETER Path
    The export folder (the one that holds _manifest.json), or the manifest file itself.

    .PARAMETER InstallPath
    DuckDB install folder; the extension and secrets folders default to subfolders of it. Default 'C:\duckdb'.

    .PARAMETER ExtensionDirectory
    Where the DuckDB extensions are installed. Default '<InstallPath>\extensions'.

    .PARAMETER SecretDirectory
    Where DuckDB looks for persistent secrets when the path is remote. Default '<InstallPath>\secrets'.

    .PARAMETER DriverName
    Name the DuckDB driver is registered under in ODBC. Default 'DuckDB Driver'.

    .EXAMPLE
    Test-DuckDbExport -Path D:\exports\AdventureWorks2022\20261217T044223Z | Group-Object Status -NoElement

    Count Name
    ----- ----
       71 Passed

    Verify an export and summarise the result.

    .EXAMPLE
    Test-DuckDbExport -Path s3://corp-backups/sql/Sales/nightly-2026-12-17 | Where-Object Status -eq 'Failed'

    List only the tables that fail verification in a remote export. No output means every file passed.

    .EXAMPLE
    if (Test-DuckDbExport -Path $export.Path | Where-Object Status -eq 'Failed') { throw 'Export verification failed' }

    Fail a scheduled job when the export it just made (in $export) does not verify.

    .OUTPUTS
    One object per table with Schema, Table, File, ExpectedRows, ActualRows, Status and Detail.

    .LINK
    Export-DuckDbSqlDatabase

    .LINK
    Get-DuckDbExport
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Path,
        [string]$InstallPath = 'C:\duckdb',
        [string]$ExtensionDirectory,
        [string]$SecretDirectory,
        [ValidatePattern('^[^{};=]+$')][string]$DriverName = 'DuckDB Driver'
    )
    if (-not $ExtensionDirectory) { $ExtensionDirectory = Join-Path $InstallPath 'extensions' }
    if (-not $SecretDirectory)    { $SecretDirectory    = Join-Path $InstallPath 'secrets' }
    $read = Read-ExportManifest -Path $Path -DriverName $DriverName -ExtensionDirectory $ExtensionDirectory -SecretDirectory $SecretDirectory

    $setting = @{ extension_directory = $ExtensionDirectory; autoinstall_known_extensions = 'false' }
    $remote  = Test-RemotePath -Path $read.Folder
    if ($remote -and $SecretDirectory) { $setting.secret_directory = $SecretDirectory }
    $session = Open-DuckDbSession -DriverName $DriverName -Setting $setting
    try {
        if ($remote) {
            $ext = if ($read.Folder -match '^(az|azure|abfss?)://') { 'azure' } else { 'httpfs' }
            Invoke-DuckDbSession -Connection $session -Query "LOAD $ext"
        }
        foreach ($t in $read.Manifest.tables) {
            $file = Join-ExportPath -Root $read.Folder -Child $t.file
            $lit  = ConvertTo-SqlLiteral $file
            $actual = $null; $status = 'Passed'; $detail = ''
            try {
                $actual = [long](Invoke-DuckDbSession -Connection $session -Mode Scalar -Query "SELECT SUM(num_rows) FROM parquet_file_metadata('$lit')")
                $cols = Invoke-DuckDbSession -Connection $session -Mode Table -Query "SELECT column_name FROM (DESCRIBE SELECT * FROM read_parquet('$lit'))"
                $have = @($cols.Rows | ForEach-Object { [string]$_['column_name'] })
                $want = @($t.columns | ForEach-Object { [string]$_.name })
                if ($actual -ne [long]$t.rows) {
                    $status = 'Failed'; $detail = "Row count differs from the manifest."
                } elseif (($have -join '|') -cne ($want -join '|')) {
                    $status = 'Failed'; $detail = "Columns differ from the manifest."
                }
            } catch {
                $status = 'Failed'; $detail = Format-ErrorDetail -Message $_.Exception.Message
            }
            [pscustomobject]@{
                Schema = $t.schema; Table = $t.name; File = $t.file
                ExpectedRows = [long]$t.rows; ActualRows = $actual; Status = $status; Detail = $detail
            }
        }
    } finally {
        $session.Dispose()
    }
}
