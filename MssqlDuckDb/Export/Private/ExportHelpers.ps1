# Private helpers for the export sub-module. Nothing in this file is exported.

$script:ExportManifestName   = '_manifest.json'
$script:ExportManifestFormat = 'mssql-duckdb-export/1'

function ConvertTo-SqlIdentifier {
    # [name] with closing brackets doubled, for T-SQL.
    param([Parameter(Mandatory)][string]$Name)
    '[' + ($Name -replace '\]', ']]') + ']'
}

function Test-RemotePath {
    # True for s3://, gs://, az://, https:// and so on; false for local and UNC paths.
    param([Parameter(Mandatory)][string]$Path)
    $Path -match '^[A-Za-z][A-Za-z0-9+.-]+://'
}

function Join-ExportPath {
    # Joins path segments with forward slashes, which DuckDB accepts for local, UNC and remote paths.
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string[]]$Child)
    $parts = @($Root.TrimEnd('/', '\')) + @($Child | ForEach-Object { $_.Trim('/', '\') })
    $joined = $parts -join '/'
    if (Test-RemotePath -Path $Root) { return $joined }
    if ($joined -match '^\\\\') { return '//' + ($joined.Substring(2) -replace '\\', '/') }
    $joined -replace '\\', '/'
}

function ConvertTo-ExportFileName {
    # 'Sales', 'SalesOrderHeader' -> 'Sales.SalesOrderHeader.parquet', with unsafe characters replaced.
    param([Parameter(Mandatory)][string]$Schema, [Parameter(Mandatory)][string]$Table)
    $safe = { param($s) $s -replace '[^A-Za-z0-9_\-]', '_' }
    '{0}.{1}.parquet' -f (& $safe $Schema), (& $safe $Table)
}

function Get-ExportColumnExpression {
    # Returns the T-SQL select expression for one column and a note on how it is stored in Parquet.
    # Types the ODBC reader cannot fetch are converted to a readable text form at the source.
    param([Parameter(Mandatory)]$Column)
    $c = ConvertTo-SqlIdentifier -Name $Column.name
    switch ($Column.base_type) {
        'hierarchyid' { return @{ Sql = "CAST($c AS nvarchar(4000)) AS $c"; As = 'text (path such as /1/3/)' } }
        { $_ -in 'geography', 'geometry' } {
            $sql = "CASE WHEN $c IS NULL THEN NULL ELSE N'SRID=' + CAST($c.STSrid AS nvarchar(10)) + N';' + $c.AsTextZM() END AS $c"
            return @{ Sql = $sql; As = 'text (EWKT: SRID=n;WKT)' }
        }
        'xml'         { return @{ Sql = "CAST($c AS nvarchar(max)) AS $c"; As = 'text' } }
        'sql_variant' { return @{ Sql = "CAST($c AS nvarchar(4000)) AS $c"; As = 'text (base type not kept)' } }
        'text'        { return @{ Sql = "CAST($c AS varchar(max)) AS $c"; As = 'native' } }
        'ntext'       { return @{ Sql = "CAST($c AS nvarchar(max)) AS $c"; As = 'native' } }
        'image'       { return @{ Sql = "CAST($c AS varbinary(max)) AS $c"; As = 'native' } }
        'datetimeoffset' { return @{ Sql = $c; As = 'native (instant kept, original offset not kept)' } }
        'time'        {
            $note = if ($Column.scale -gt 6) { 'native (microseconds; 7th fractional digit not kept)' } else { 'native' }
            return @{ Sql = $c; As = $note }
        }
    }
    if ($Column.is_assembly_type) { return @{ Sql = "$c.ToString() AS $c"; As = 'text (ToString())' } }
    @{ Sql = $c; As = 'native' }
}

function Format-SqlTypeName {
    # 'nvarchar', 100, 0, 0 -> 'nvarchar(50)'; 'decimal', _, 19, 4 -> 'decimal(19,4)'
    param([Parameter(Mandatory)]$Column)
    $t = $Column.base_type
    switch -Regex ($t) {
        '^(n?varchar|varbinary)$' {
            if ($Column.max_length -eq -1) { return "$t(max)" }
            $len = if ($t -like 'n*') { $Column.max_length / 2 } else { $Column.max_length }
            return "$t($len)"
        }
        '^(n?char|binary)$' {
            $len = if ($t -like 'n*') { $Column.max_length / 2 } else { $Column.max_length }
            return "$t($len)"
        }
        '^(decimal|numeric)$'                 { return "$t($($Column.precision),$($Column.scale))" }
        '^(datetime2|datetimeoffset|time)$'   { return "$t($($Column.scale))" }
    }
    $t
}

function Get-SqlExportTable {
    # Lists user tables with their approximate row counts.
    param([Parameter(Mandatory)][string]$ConnectionString, [Parameter(Mandatory)][string]$Database)
    $db = ConvertTo-SqlIdentifier -Name $Database
    $table = Invoke-OdbcInternal -ConnectionString $ConnectionString -Mode Table -Query @"
SELECT s.name AS schema_name, t.name AS table_name, t.object_id,
       COALESCE((SELECT SUM(p.row_count) FROM $db.sys.dm_db_partition_stats p
                 WHERE p.object_id = t.object_id AND p.index_id IN (0, 1)), 0) AS source_rows
FROM $db.sys.tables t
JOIN $db.sys.schemas s ON s.schema_id = t.schema_id
WHERE t.is_ms_shipped = 0 AND t.is_external = 0
ORDER BY s.name, t.name
"@
    ConvertFrom-DataTable -Table $table
}

function Get-SqlExportColumn {
    # Column metadata for one table, with alias types resolved to their base type.
    param(
        [Parameter(Mandatory)][string]$ConnectionString,
        [Parameter(Mandatory)][string]$Database,
        [Parameter(Mandatory)][string]$Schema,
        [Parameter(Mandatory)][string]$Table
    )
    $db   = ConvertTo-SqlIdentifier -Name $Database
    $full = "$(ConvertTo-SqlLiteral $Database).$(ConvertTo-SqlLiteral (ConvertTo-SqlIdentifier $Schema)).$(ConvertTo-SqlLiteral (ConvertTo-SqlIdentifier $Table))"
    $rows = Invoke-OdbcInternal -ConnectionString $ConnectionString -Mode Table -Query @"
SELECT c.column_id, c.name, ut.name AS declared_type, COALESCE(bt.name, ut.name) AS base_type,
       c.max_length, c.precision, c.scale, c.is_nullable, c.is_identity, c.is_computed, ut.is_assembly_type,
       CASE WHEN EXISTS (SELECT 1 FROM $db.sys.indexes i
                         JOIN $db.sys.index_columns ic ON ic.object_id = i.object_id AND ic.index_id = i.index_id
                         WHERE i.object_id = c.object_id AND i.is_primary_key = 1 AND ic.column_id = c.column_id)
            THEN 1 ELSE 0 END AS is_primary_key
FROM $db.sys.columns c
JOIN $db.sys.types ut ON ut.user_type_id = c.user_type_id
LEFT JOIN $db.sys.types bt ON bt.user_type_id = ut.system_type_id AND bt.is_user_defined = 0 AND bt.is_assembly_type = 0
WHERE c.object_id = OBJECT_ID(N'$full')
ORDER BY c.column_id
"@
    $columns = @(ConvertFrom-DataTable -Table $rows)
    if ($columns.Count -eq 0) { throw "Table [$Schema].[$Table] was not found in database [$Database]." }
    $columns
}

function New-ExportSourceQuery {
    # Builds the SELECT that the ODBC reader runs, and the per-column manifest entries.
    param(
        [Parameter(Mandatory)][object[]]$Column,
        [Parameter(Mandatory)][string]$Schema,
        [Parameter(Mandatory)][string]$Table
    )
    $select = @(); $meta = @(); $needNs = $false
    foreach ($c in $Column) {
        $e = Get-ExportColumnExpression -Column $c
        $select += $e.Sql
        if ($c.base_type -eq 'datetime2' -and $c.scale -gt 6) { $needNs = $true }
        $meta += [ordered]@{
            name        = [string]$c.name
            sql_type    = Format-SqlTypeName -Column $c
            alias_type  = if ($c.declared_type -ne $c.base_type) { [string]$c.declared_type } else { $null }
            nullable    = [bool]$c.is_nullable
            identity    = [bool]$c.is_identity
            computed    = [bool]$c.is_computed
            primary_key = [bool]$c.is_primary_key
            stored_as   = $e.As
        }
    }
    [pscustomobject]@{
        Sql             = "SELECT $($select -join ', ') FROM $(ConvertTo-SqlIdentifier $Schema).$(ConvertTo-SqlIdentifier $Table)"
        Columns         = $meta
        NanosecondTimes = $needNs
    }
}

function Open-DuckDbSession {
    # Opens one DuckDB connection that stays open across statements (variables and loaded
    # extensions live for the life of the connection).
    param(
        [string]$DriverName = 'DuckDB Driver',
        [hashtable]$Setting
    )
    $conn = New-Object System.Data.Odbc.OdbcConnection((New-DuckDbConnectionString -DriverName $DriverName -Setting $Setting))
    try { $conn.Open() } catch [System.Management.Automation.MethodInvocationException] {
        if ($_.Exception.InnerException) { throw $_.Exception.InnerException }
        throw
    }
    $conn
}

function Invoke-DuckDbSession {
    param(
        [Parameter(Mandatory)][System.Data.Odbc.OdbcConnection]$Connection,
        [Parameter(Mandatory)][string]$Query,
        [ValidateSet('NonQuery', 'Scalar', 'Table')][string]$Mode = 'NonQuery'
    )
    $cmd = $Connection.CreateCommand()
    $cmd.CommandText    = $Query
    $cmd.CommandTimeout = 0
    try {
        switch ($Mode) {
            'NonQuery' { $null = $cmd.ExecuteNonQuery() }
            'Scalar'   { $cmd.ExecuteScalar() }
            'Table'    {
                $reader = $cmd.ExecuteReader()
                $set = New-Object System.Data.DataSet
                $set.EnforceConstraints = $false
                $table = $set.Tables.Add('result')
                try { $table.Load($reader) } finally { $reader.Dispose() }
                , $table
            }
        }
    } catch [System.Management.Automation.MethodInvocationException] {
        if ($_.Exception.InnerException) { throw $_.Exception.InnerException }
        throw
    } finally {
        $cmd.Dispose()
    }
}

function Open-ExportSession {
    # DuckDB session with the SQL Server reader loaded and connected, plus httpfs/azure when the
    # destination is remote.
    param(
        [Parameter(Mandatory)][string]$SqlConnectionString,
        [Parameter(Mandatory)][string]$Destination,
        [string]$DriverName = 'DuckDB Driver',
        [string]$ExtensionDirectory,
        [string]$SecretDirectory,
        [string]$MemoryLimit,
        [int]$Threads
    )
    $setting = @{ extension_directory = $ExtensionDirectory; autoinstall_known_extensions = 'false' }
    $remote  = Test-RemotePath -Path $Destination
    if ($remote -and $SecretDirectory) { $setting.secret_directory = $SecretDirectory }
    if ($MemoryLimit) { $setting.memory_limit = $MemoryLimit }
    if ($Threads)     { $setting.threads = $Threads }

    $session = Open-DuckDbSession -DriverName $DriverName -Setting $setting
    try {
        try {
            Invoke-DuckDbSession -Connection $session -Query 'LOAD odbc_scanner'
        } catch {
            throw "The DuckDB odbc_scanner extension is not installed in $ExtensionDirectory. Run: Install-DuckDbExtension -Name odbc_scanner. ($(Format-ErrorDetail $_.Exception.Message))"
        }
        if ($remote) {
            $ext = if ($Destination -match '^(az|azure|abfss?)://') { 'azure' } else { 'httpfs' }
            try {
                Invoke-DuckDbSession -Connection $session -Query "LOAD $ext"
            } catch {
                throw "Writing to $Destination needs the DuckDB $ext extension. Run: Install-DuckDbExtension -Name $ext. ($(Format-ErrorDetail $_.Exception.Message))"
            }
        }
        Invoke-DuckDbSession -Connection $session -Query "SET VARIABLE mssql_conn = odbc_connect('$(ConvertTo-SqlLiteral $SqlConnectionString)')"
        $session
    } catch {
        $session.Dispose()
        throw
    }
}

function Export-TableToParquet {
    # Streams one source query into one Parquet file and returns what was written.
    param(
        [Parameter(Mandatory)][System.Data.Odbc.OdbcConnection]$Session,
        [Parameter(Mandatory)][string]$SourceSql,
        [Parameter(Mandatory)][string]$File,
        [switch]$NanosecondTimes,
        [int]$CompressionLevel = 1,
        [int]$RowGroupSize
    )
    $scanArgs = "getvariable('mssql_conn'), '$(ConvertTo-SqlLiteral $SourceSql)'"
    if ($NanosecondTimes) { $scanArgs += ', timestamp_columns_as_timestamp_ns = true' }
    $options = @('FORMAT parquet', 'COMPRESSION zstd', "COMPRESSION_LEVEL $CompressionLevel")
    if ($RowGroupSize)     { $options += "ROW_GROUP_SIZE $RowGroupSize" }
    $fileLit = ConvertTo-SqlLiteral $File

    $sw = [Diagnostics.Stopwatch]::StartNew()
    Invoke-DuckDbSession -Connection $Session -Query "COPY (SELECT * FROM odbc_query($scanArgs)) TO '$fileLit' ($($options -join ', '))"
    $sw.Stop()

    $meta = Invoke-DuckDbSession -Connection $Session -Mode Table -Query "SELECT num_rows, file_size_bytes FROM parquet_file_metadata('$fileLit')"
    [pscustomobject]@{
        Rows    = [long]$meta.Rows[0]['num_rows']
        Bytes   = [long]$meta.Rows[0]['file_size_bytes']
        Seconds = [Math]::Round($sw.Elapsed.TotalSeconds, 2)
    }
}

function Write-ExportTextFile {
    # Writes one line of text to a local or remote path through DuckDB, so the same code works
    # for s3:// and friends. The text must not contain newlines.
    param(
        [Parameter(Mandatory)][System.Data.Odbc.OdbcConnection]$Session,
        [Parameter(Mandatory)][string]$File,
        [Parameter(Mandatory)][string]$Text
    )
    if ($Text -match "[\r\n]") { throw 'Write-ExportTextFile needs single-line text.' }
    $sql = "COPY (SELECT '$(ConvertTo-SqlLiteral $Text)' AS j) TO '$(ConvertTo-SqlLiteral $File)' (FORMAT csv, HEADER false, QUOTE '', ESCAPE '', DELIMITER '\x1f')"
    Invoke-DuckDbSession -Connection $Session -Query $sql
}

function New-SqlDatabaseSnapshot {
    # Creates a database snapshot next to the source data files and returns its name.
    param(
        [Parameter(Mandatory)][string]$ConnectionString,
        [Parameter(Mandatory)][string]$Database,
        [Parameter(Mandatory)][string]$SnapshotName
    )
    $db    = ConvertTo-SqlIdentifier -Name $Database
    $files = ConvertFrom-DataTable (Invoke-OdbcInternal -ConnectionString $ConnectionString -Mode Table -Query "SELECT name, physical_name FROM $db.sys.database_files WHERE type = 0")
    $on = @($files | ForEach-Object {
        "(NAME = N'$(ConvertTo-SqlLiteral $_.name)', FILENAME = N'$(ConvertTo-SqlLiteral "$($_.physical_name).$SnapshotName.ss")')"
    }) -join ', '
    Invoke-OdbcInternal -ConnectionString $ConnectionString -Mode NonQuery -Query "CREATE DATABASE $(ConvertTo-SqlIdentifier $SnapshotName) ON $on AS SNAPSHOT OF $db"
}

function Remove-SqlDatabaseSnapshot {
    param([Parameter(Mandatory)][string]$ConnectionString, [Parameter(Mandatory)][string]$SnapshotName)
    $lit = ConvertTo-SqlLiteral $SnapshotName
    Invoke-OdbcInternal -ConnectionString $ConnectionString -Mode NonQuery -Query "IF EXISTS (SELECT 1 FROM sys.databases WHERE name = N'$lit' AND source_database_id IS NOT NULL) DROP DATABASE $(ConvertTo-SqlIdentifier $SnapshotName)"
}

function Read-ExportManifest {
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$DriverName = 'DuckDB Driver',
        [string]$ExtensionDirectory,
        [string]$SecretDirectory
    )
    $file = if ($Path -match '\.json$') { $Path -replace '\\', '/' } else { Join-ExportPath -Root $Path -Child $script:ExportManifestName }
    $setting = @{ extension_directory = $ExtensionDirectory; autoinstall_known_extensions = 'false' }
    if ((Test-RemotePath -Path $file) -and $SecretDirectory) { $setting.secret_directory = $SecretDirectory }
    $session = Open-DuckDbSession -DriverName $DriverName -Setting $setting
    try {
        $text = Invoke-DuckDbSession -Connection $session -Mode Scalar -Query "SELECT content FROM read_text('$(ConvertTo-SqlLiteral $file)')"
    } finally {
        $session.Dispose()
    }
    $manifest = $text | ConvertFrom-Json
    if ($manifest.format -ne $script:ExportManifestFormat) {
        throw "$file is not a manifest this module understands (format '$($manifest.format)')."
    }
    [pscustomobject]@{ Manifest = $manifest; File = $file; Folder = ($file -replace '/[^/]+$', '') }
}

$script:ExportMetadataName = '_metadata.parquet'

# One row per T-SQL statement needed to rebuild the tables: CREATE TABLE, then keys,
# indexes and foreign keys, in the order they should be run. Defaults, check constraints and
# computed-column expressions are left out: the files record what the data was, not its rules.
# Runs in the source database. Needs STRING_AGG (SQL Server 2017 or later).
$script:ExportMetadataSql = @'
WITH tbl AS (
    SELECT t.object_id, s.name AS schema_name, t.name AS table_name,
           QUOTENAME(s.name) + N'.' + QUOTENAME(t.name) AS full_name
    FROM sys.tables t JOIN sys.schemas s ON s.schema_id = t.schema_id
    WHERE t.is_ms_shipped = 0 AND t.is_external = 0
), col AS (
    SELECT c.object_id, c.column_id,
           CAST(N'    ' + QUOTENAME(c.name) + N' ' +
           -- A computed column is exported as its values, so it is declared as an ordinary column.
           x.type_name +
                     CASE WHEN x.type_name IN (N'nvarchar', N'nchar') THEN N'(' + CASE WHEN c.max_length = -1 THEN N'max' ELSE CAST(c.max_length / 2 AS nvarchar(10)) END + N')'
                          WHEN x.type_name IN (N'varchar', N'char', N'varbinary', N'binary') THEN N'(' + CASE WHEN c.max_length = -1 THEN N'max' ELSE CAST(c.max_length AS nvarchar(10)) END + N')'
                          WHEN x.type_name IN (N'decimal', N'numeric') THEN N'(' + CAST(c.precision AS nvarchar(10)) + N',' + CAST(c.scale AS nvarchar(10)) + N')'
                          WHEN x.type_name IN (N'datetime2', N'time', N'datetimeoffset') THEN N'(' + CAST(c.scale AS nvarchar(10)) + N')'
                          ELSE N'' END +
                     CASE WHEN c.is_identity = 1 THEN N' IDENTITY(' + CAST(ic.seed_value AS nvarchar(40)) + N',' + CAST(ic.increment_value AS nvarchar(40)) + N')' ELSE N'' END +
                     CASE WHEN c.is_nullable = 1 THEN N' NULL' ELSE N' NOT NULL' END
           AS nvarchar(max)) AS line
    FROM sys.columns c
    JOIN sys.types ty ON ty.user_type_id = c.user_type_id
    LEFT JOIN sys.types bt ON bt.user_type_id = ty.system_type_id
    CROSS APPLY (SELECT CASE WHEN ty.is_user_defined = 1 AND ty.is_assembly_type = 0 THEN bt.name ELSE ty.name END AS type_name) x
    LEFT JOIN sys.identity_columns ic ON ic.object_id = c.object_id AND ic.column_id = c.column_id
), ix AS (
    SELECT i.object_id, i.index_id, i.name, i.type, i.is_unique, i.is_primary_key, i.is_unique_constraint, i.filter_definition,
           (SELECT STRING_AGG(CAST(QUOTENAME(c.name) + CASE WHEN k.is_descending_key = 1 THEN N' DESC' ELSE N'' END AS nvarchar(max)), N', ') WITHIN GROUP (ORDER BY k.key_ordinal)
            FROM sys.index_columns k JOIN sys.columns c ON c.object_id = k.object_id AND c.column_id = k.column_id
            WHERE k.object_id = i.object_id AND k.index_id = i.index_id AND k.key_ordinal > 0) AS key_cols,
           (SELECT STRING_AGG(CAST(QUOTENAME(c.name) AS nvarchar(max)), N', ') WITHIN GROUP (ORDER BY k.index_column_id)
            FROM sys.index_columns k JOIN sys.columns c ON c.object_id = k.object_id AND c.column_id = k.column_id
            WHERE k.object_id = i.object_id AND k.index_id = i.index_id AND k.is_included_column = 1) AS include_cols
    FROM sys.indexes i
    WHERE i.type IN (1, 2, 5, 6) AND i.is_hypothetical = 0
)
SELECT schema_name, table_name, object_type, object_name, apply_order, definition FROM (
    SELECT t.schema_name, t.table_name, CAST('table' AS varchar(20)) AS object_type, t.table_name AS object_name, 1 AS apply_order,
           CAST(N'CREATE TABLE ' + t.full_name + N' (' + NCHAR(10) +
               (SELECT STRING_AGG(c.line, N',' + NCHAR(10)) WITHIN GROUP (ORDER BY c.column_id) FROM col c WHERE c.object_id = t.object_id) +
               NCHAR(10) + N');' AS nvarchar(max)) AS definition
    FROM tbl t
    UNION ALL
    SELECT t.schema_name, t.table_name,
           CASE WHEN i.is_primary_key = 1 THEN 'primary_key' WHEN i.is_unique_constraint = 1 THEN 'unique_constraint' ELSE 'index' END,
           i.name, CASE WHEN i.type IN (1, 5) THEN 2 ELSE 3 END,
           CAST(CASE
               WHEN i.is_primary_key = 1 OR i.is_unique_constraint = 1 THEN
                   N'ALTER TABLE ' + t.full_name + N' ADD CONSTRAINT ' + QUOTENAME(i.name) +
                   CASE WHEN i.is_primary_key = 1 THEN N' PRIMARY KEY ' ELSE N' UNIQUE ' END +
                   CASE WHEN i.type = 1 THEN N'CLUSTERED' ELSE N'NONCLUSTERED' END + N' (' + i.key_cols + N');'
               WHEN i.type = 5 THEN N'CREATE CLUSTERED COLUMNSTORE INDEX ' + QUOTENAME(i.name) + N' ON ' + t.full_name + N';'
               WHEN i.type = 6 THEN N'CREATE NONCLUSTERED COLUMNSTORE INDEX ' + QUOTENAME(i.name) + N' ON ' + t.full_name + N' (' + i.include_cols + N')' +
                   ISNULL(N' WHERE ' + i.filter_definition, N'') + N';'
               ELSE N'CREATE ' + CASE WHEN i.is_unique = 1 THEN N'UNIQUE ' ELSE N'' END +
                   CASE WHEN i.type = 1 THEN N'CLUSTERED' ELSE N'NONCLUSTERED' END + N' INDEX ' + QUOTENAME(i.name) + N' ON ' + t.full_name +
                   N' (' + i.key_cols + N')' + ISNULL(N' INCLUDE (' + i.include_cols + N')', N'') +
                   ISNULL(N' WHERE ' + i.filter_definition, N'') + N';'
           END AS nvarchar(max))
    FROM ix i JOIN tbl t ON t.object_id = i.object_id
    UNION ALL
    SELECT t.schema_name, t.table_name, 'foreign_key', f.name, 4,
           CAST(N'ALTER TABLE ' + t.full_name + N' ADD CONSTRAINT ' + QUOTENAME(f.name) + N' FOREIGN KEY (' +
               (SELECT STRING_AGG(CAST(QUOTENAME(pc.name) AS nvarchar(max)), N', ') WITHIN GROUP (ORDER BY fc.constraint_column_id)
                FROM sys.foreign_key_columns fc JOIN sys.columns pc ON pc.object_id = fc.parent_object_id AND pc.column_id = fc.parent_column_id
                WHERE fc.constraint_object_id = f.object_id) +
               N') REFERENCES ' + QUOTENAME(OBJECT_SCHEMA_NAME(f.referenced_object_id)) + N'.' + QUOTENAME(OBJECT_NAME(f.referenced_object_id)) + N' (' +
               (SELECT STRING_AGG(CAST(QUOTENAME(rc.name) AS nvarchar(max)), N', ') WITHIN GROUP (ORDER BY fc.constraint_column_id)
                FROM sys.foreign_key_columns fc JOIN sys.columns rc ON rc.object_id = fc.referenced_object_id AND rc.column_id = fc.referenced_column_id
                WHERE fc.constraint_object_id = f.object_id) + N')' +
               CASE WHEN f.delete_referential_action > 0 THEN N' ON DELETE ' + REPLACE(f.delete_referential_action_desc COLLATE DATABASE_DEFAULT, N'_', N' ') ELSE N'' END +
               CASE WHEN f.update_referential_action > 0 THEN N' ON UPDATE ' + REPLACE(f.update_referential_action_desc COLLATE DATABASE_DEFAULT, N'_', N' ') ELSE N'' END +
               N';' AS nvarchar(max))
    FROM sys.foreign_keys f JOIN tbl t ON t.object_id = f.parent_object_id
) m
'@

function Export-SchemaToParquet {
    # Writes _metadata.parquet: the T-SQL that recreates the exported tables, their keys,
    # indexes and foreign keys. -Table limits it to 'schema.table' names that were exported.
    param(
        [Parameter(Mandatory)][System.Data.Odbc.OdbcConnection]$Session,
        [Parameter(Mandatory)][string]$File,
        [Parameter(Mandatory)][string[]]$Table
    )
    $fileLit = ConvertTo-SqlLiteral $File
    $srcLit  = ConvertTo-SqlLiteral $script:ExportMetadataSql
    $names   = ($Table | ForEach-Object { "'" + (ConvertTo-SqlLiteral $_) + "'" }) -join ', '
    $query = "COPY (SELECT * FROM odbc_query(getvariable('mssql_conn'), '$srcLit') " +
             "WHERE schema_name || '.' || table_name IN ($names) " +
             "ORDER BY apply_order, schema_name, table_name, object_name) " +
             "TO '$fileLit' (FORMAT parquet, COMPRESSION zstd, COMPRESSION_LEVEL 1)"
    Invoke-DuckDbSession -Connection $Session -Query $query
    $meta = Invoke-DuckDbSession -Connection $Session -Mode Table -Query "SELECT num_rows, file_size_bytes FROM parquet_file_metadata('$fileLit')"
    [pscustomobject]@{ Statements = [long]$meta.Rows[0]['num_rows']; Bytes = [long]$meta.Rows[0]['file_size_bytes'] }
}

function Get-ExportPartition {
    # Splits a table into key ranges that can be read in parallel. Returns one WHERE predicate
    # per range, or nothing when the table should be read as a single stream (too small, no
    # usable index, unsupported key type, or no statistics).
    #
    # The ranges come from the statistics histogram of the leading key column of the clustered
    # index (or failing that the primary key or a unique index), so finding them costs no scan.
    # Stale statistics only make the ranges uneven: the predicates always cover every row once.
    param(
        [Parameter(Mandatory)][string]$ConnectionString,   # connected to the source database
        [Parameter(Mandatory)][string]$Schema,
        [Parameter(Mandatory)][string]$Table,
        [Parameter(Mandatory)][int]$Streams,
        [long]$MinimumRows = 0
    )
    if ($Streams -lt 2) { return }
    $obj = ConvertTo-SqlLiteral "$(ConvertTo-SqlIdentifier $Schema).$(ConvertTo-SqlIdentifier $Table)"
    try {
        $key = @(ConvertFrom-DataTable -Table (Invoke-OdbcInternal -ConnectionString $ConnectionString -Mode Table -Query @"
SELECT TOP 1 i.index_id, c.name AS column_name, COALESCE(bt.name, ty.name) AS base_type, c.is_nullable
FROM sys.indexes i
JOIN sys.index_columns ic ON ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.key_ordinal = 1
JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
JOIN sys.types ty ON ty.user_type_id = c.user_type_id
LEFT JOIN sys.types bt ON bt.user_type_id = ty.system_type_id AND ty.is_user_defined = 1 AND ty.is_assembly_type = 0
WHERE i.object_id = OBJECT_ID(N'$obj') AND i.type IN (1, 2) AND i.is_hypothetical = 0 AND i.has_filter = 0
  AND (i.type = 1 OR i.is_primary_key = 1 OR i.is_unique = 1)
ORDER BY CASE WHEN i.type = 1 THEN 0 WHEN i.is_primary_key = 1 THEN 1 ELSE 2 END, i.index_id
"@))
        if ($key.Count -eq 0) { return }
        $type = [string]$key[0].base_type
        $kind = switch -Regex ($type) {
            '^(tinyint|smallint|int|bigint)$'                 { 'number'; break }
            '^(nchar|nvarchar)$'                              { 'nstring'; break }
            '^(char|varchar|uniqueidentifier)$'               { 'string'; break }
            '^(date|datetime|datetime2|smalldatetime)$'       { 'date'; break }
            default                                           { $null }
        }
        if (-not $kind) { return }
        $style = if ($kind -eq 'date') { 126 } else { 0 }
        $steps = @(ConvertFrom-DataTable -Table (Invoke-OdbcInternal -ConnectionString $ConnectionString -Mode Table -Query @"
SELECT CONVERT(nvarchar(4000), h.range_high_key, $style) AS k, CAST(h.range_rows + h.equal_rows AS float) AS n
FROM sys.dm_db_stats_histogram(OBJECT_ID(N'$obj'), $([int]$key[0].index_id)) h
WHERE h.range_high_key IS NOT NULL
ORDER BY h.step_number
"@))
    } catch {
        Write-Verbose "No parallel ranges for [$Schema].[$Table]: $(Format-ErrorDetail -Message $_.Exception.Message)"
        return
    }
    if ($steps.Count -lt 2) { return }
    $total = ($steps | Measure-Object n -Sum).Sum
    if ($total -lt $MinimumRows -or $total -le 0) { return }

    # Pick the step boundaries closest to equal shares of the rows.
    $literals = New-Object System.Collections.Generic.List[string]
    $acc = 0.0
    for ($i = 0; $i -lt $steps.Count - 1 -and $literals.Count -lt $Streams - 1; $i++) {
        $acc += $steps[$i].n
        if ($acc -lt ($total / $Streams) * ($literals.Count + 1)) { continue }
        $text = [string]$steps[$i].k
        $lit = switch ($kind) {
            'number'  { if ($text -notmatch '^-?\d+$') { return }; $text }
            'nstring' { "N'" + (ConvertTo-SqlLiteral $text) + "'" }
            default   { "'" + (ConvertTo-SqlLiteral $text) + "'" }
        }
        if (-not $literals.Contains($lit)) { $literals.Add($lit) }
    }
    if ($literals.Count -eq 0) { return }

    $col = ConvertTo-SqlIdentifier ([string]$key[0].column_name)
    for ($i = 0; $i -le $literals.Count; $i++) {
        if ($i -eq 0) {
            if ([bool]$key[0].is_nullable) { "($col <= $($literals[0]) OR $col IS NULL)" } else { "$col <= $($literals[0])" }
        } elseif ($i -eq $literals.Count) {
            "$col > $($literals[$i - 1])"
        } else {
            "$col > $($literals[$i - 1]) AND $col <= $($literals[$i])"
        }
    }
}

function Export-TableToParquetParallel {
    # Reads one table as several key ranges at once, each on its own SQL Server connection and
    # its own DuckDB session, and writes one Parquet file per range into -Folder. DuckDB's ODBC
    # reader is single-threaded per query, so this is what lets a large table use more cores.
    param(
        [Parameter(Mandatory)][System.Data.Odbc.OdbcConnection]$Session,   # used to read back what was written
        [Parameter(Mandatory)][string]$SqlConnectionString,
        [Parameter(Mandatory)][string]$Destination,
        [Parameter(Mandatory)][string]$SourceSql,
        [Parameter(Mandatory)][string[]]$Predicate,
        [Parameter(Mandatory)][string]$Folder,
        [switch]$NanosecondTimes,
        [int]$CompressionLevel = 1,
        [int]$RowGroupSize,
        [string]$DriverName = 'DuckDB Driver',
        [string]$ExtensionDirectory,
        [string]$SecretDirectory,
        [string]$MemoryLimit
    )
    $remote  = Test-RemotePath -Path $Destination
    $setting = @{
        extension_directory          = $ExtensionDirectory
        autoinstall_known_extensions = 'false'
        threads                      = [Math]::Max(2, [int][Math]::Floor([Environment]::ProcessorCount / $Predicate.Count))
    }
    if ($remote -and $SecretDirectory) { $setting.secret_directory = $SecretDirectory }
    if ($MemoryLimit) { $setting.memory_limit = $MemoryLimit }
    $duckString = New-DuckDbConnectionString -DriverName $DriverName -Setting $setting

    $init = @('LOAD odbc_scanner')
    if ($remote) { $init += if ($Destination -match '^(az|azure|abfss?)://') { 'LOAD azure' } else { 'LOAD httpfs' } }
    $init += "SET VARIABLE mssql_conn = odbc_connect('$(ConvertTo-SqlLiteral $SqlConnectionString)')"

    $options = @('FORMAT parquet', 'COMPRESSION zstd', "COMPRESSION_LEVEL $CompressionLevel")
    if ($RowGroupSize) { $options += "ROW_GROUP_SIZE $RowGroupSize" }
    if (-not $remote -and -not (Test-Path -LiteralPath $Folder)) { New-Item -ItemType Directory -Path $Folder -Force | Out-Null }

    $worker = {
        param([string]$DuckString, [string[]]$Statement)
        $conn = New-Object System.Data.Odbc.OdbcConnection($DuckString)
        $conn.Open()
        try {
            foreach ($s in $Statement) {
                $cmd = $conn.CreateCommand(); $cmd.CommandText = $s; $cmd.CommandTimeout = 0
                $null = $cmd.ExecuteNonQuery()
            }
        } finally { $conn.Dispose() }
    }

    $sw   = [Diagnostics.Stopwatch]::StartNew()
    $pool = [runspacefactory]::CreateRunspacePool(1, $Predicate.Count)
    $pool.Open()
    $jobs = @(); $failure = $null
    try {
        for ($i = 0; $i -lt $Predicate.Count; $i++) {
            $scanArgs = "getvariable('mssql_conn'), '$(ConvertTo-SqlLiteral "$SourceSql WHERE $($Predicate[$i])")'"
            if ($NanosecondTimes) { $scanArgs += ', timestamp_columns_as_timestamp_ns = true' }
            $file = Join-ExportPath -Root $Folder -Child ('part-{0:d3}.parquet' -f $i)
            $copy = "COPY (SELECT * FROM odbc_query($scanArgs)) TO '$(ConvertTo-SqlLiteral $file)' ($($options -join ', '))"
            $ps = [powershell]::Create()
            $ps.RunspacePool = $pool
            $null = $ps.AddScript($worker).AddArgument($duckString).AddArgument([string[]]($init + $copy))
            $jobs += [pscustomobject]@{ Shell = $ps; Handle = $ps.BeginInvoke() }
        }
        foreach ($j in $jobs) {
            try { $null = $j.Shell.EndInvoke($j.Handle) } catch { if (-not $failure) { $failure = $_ } }
            if (-not $failure -and $j.Shell.Streams.Error.Count -gt 0) { $failure = $j.Shell.Streams.Error[0] }
        }
    } finally {
        foreach ($j in $jobs) { $j.Shell.Dispose() }
        $pool.Dispose()
    }
    $sw.Stop()
    if ($failure) {
        $e = $failure.Exception
        while ($e.InnerException) { $e = $e.InnerException }
        throw $e.Message
    }

    $glob = Join-ExportPath -Root $Folder -Child '*.parquet'
    $meta = Invoke-DuckDbSession -Connection $Session -Mode Table -Query "SELECT SUM(num_rows) AS num_rows, SUM(file_size_bytes) AS file_size_bytes, COUNT(*) AS files FROM parquet_file_metadata('$(ConvertTo-SqlLiteral $glob)')"
    [pscustomobject]@{
        Rows    = [long]$meta.Rows[0]['num_rows']
        Bytes   = [long]$meta.Rows[0]['file_size_bytes']
        Seconds = [Math]::Round($sw.Elapsed.TotalSeconds, 2)
        Files   = [int]$meta.Rows[0]['files']
    }
}
