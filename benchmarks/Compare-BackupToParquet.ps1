<#
.SYNOPSIS
Compares the size of SQL Server backups with the size of a zstd Parquet export of the same database.

.DESCRIPTION
For each database it:

1. measures data and index space in SQL Server;
2. exports every table to Parquet with Export-DuckDbSqlDatabase (zstd level 1) and verifies it;
3. takes an uncompressed full backup on the source instance;
4. if -CompressedBackupInstance is given, restores that backup there and takes full backups
   with no compression, with the default MS_XPRESS compression and with ZSTD compression.

Step 4 exists because Express Edition cannot take compressed backups. Point it at a Developer,
Standard or Enterprise instance, for example a container:

    docker run -d --name mssql-bench -e ACCEPT_EULA=Y -e MSSQL_SA_PASSWORD=<password> `
        -p 14333:1433 -v C:\mssql_duckdb_bench:/bench mcr.microsoft.com/mssql/server:2025-latest

The source instance must be able to write to the work folder and the second instance must be
able to read it: -WorkPath is how this script and the source instance see it,
-CompressedBackupWorkPath is how the second instance sees it. The second instance writes its
own backups to its default backup folder, or to -CompressedBackupDirectory. A Linux container
cannot write backups to a folder mounted from Windows, so leave that at the default there.
Backup sizes are taken from msdb backup history, so the files do not need to be reachable.

The comparison is not like for like. A backup holds everything: indexes, every other object,
and the active part of the log. The Parquet export holds table data only. The output includes
data and index space so the difference can be judged.

.EXAMPLE
.\benchmarks\Compare-BackupToParquet.ps1 -Database AdventureWorks2022 -WorkPath C:\mssql_duckdb_bench -TrustServerCertificate

.EXAMPLE
.\benchmarks\Compare-BackupToParquet.ps1 -Database AdventureWorksDW2016_EXT, AdventureWorks2022 -WorkPath C:\mssql_duckdb_bench -TrustServerCertificate `
    -CompressedBackupInstance 'localhost,14333' -CompressedBackupCredential (Get-Credential sa) -CompressedBackupWorkPath /bench
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string[]]$Database,
    [Parameter(Mandatory)][string]$WorkPath,
    [string]$SqlInstance = 'localhost',
    [switch]$TrustServerCertificate,
    [string]$CompressedBackupInstance,
    [pscredential]$CompressedBackupCredential,
    [string]$CompressedBackupWorkPath,
    [string]$CompressedBackupDirectory
)
$ErrorActionPreference = 'Stop'
$InformationPreference = 'Continue'
Import-Module (Join-Path $PSScriptRoot '..\MssqlDuckDb\MssqlDuckDb.psd1') -Force

function Invoke-Sql {
    param([string]$Instance, [pscredential]$Credential, [string]$Query, [switch]$Scalar, [switch]$NonQuery)
    $driver = (Get-OdbcDriver -Platform 64-bit | Where-Object Name -match '^ODBC Driver \d+ for SQL Server$' |
        Sort-Object { [int]($_.Name -replace '\D') } -Descending | Select-Object -First 1).Name
    $cs = "Driver={$driver};Server=$Instance;Database=master;"
    $cs += if ($Credential) { "UID=$($Credential.UserName);PWD={$($Credential.GetNetworkCredential().Password)};" } else { 'Trusted_Connection=yes;' }
    if ($TrustServerCertificate -or $Credential) { $cs += 'TrustServerCertificate=yes;' }
    $conn = New-Object System.Data.Odbc.OdbcConnection($cs)
    $conn.Open()
    try {
        $cmd = $conn.CreateCommand(); $cmd.CommandText = $Query; $cmd.CommandTimeout = 0
        if ($NonQuery) { $null = $cmd.ExecuteNonQuery(); return }
        if ($Scalar)   { return $cmd.ExecuteScalar() }
        $set = New-Object System.Data.DataSet; $set.EnforceConstraints = $false
        $table = $set.Tables.Add('r'); $reader = $cmd.ExecuteReader()
        try { $table.Load($reader) } finally { $reader.Dispose() }
        , $table
    } finally { $conn.Dispose() }
}

function Invoke-Backup {
    # Takes a COPY_ONLY full backup and returns its size (from msdb backup history) and duration.
    param([string]$Instance, [pscredential]$Credential, [string]$Db, [string]$File, [string]$With)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    Invoke-Sql -Instance $Instance -Credential $Credential -NonQuery -Query "BACKUP DATABASE [$Db] TO DISK = N'$File' WITH $With, INIT, COPY_ONLY"
    $sw.Stop()
    $bytes = Invoke-Sql -Instance $Instance -Credential $Credential -Scalar -Query @"
SELECT TOP 1 CAST(bs.compressed_backup_size AS bigint)
FROM msdb.dbo.backupset bs JOIN msdb.dbo.backupmediafamily mf ON mf.media_set_id = bs.media_set_id
WHERE bs.database_name = N'$Db' AND mf.physical_device_name = N'$File'
ORDER BY bs.backup_set_id DESC
"@
    [pscustomobject]@{ Bytes = [long]$bytes; Seconds = [Math]::Round($sw.Elapsed.TotalSeconds, 1) }
}

$backupDir = Join-Path $WorkPath 'backups'
$exportDir = Join-Path $WorkPath 'exports'
New-Item -ItemType Directory -Path $backupDir, $exportDir -Force | Out-Null
$results = New-Object System.Collections.Generic.List[object]

foreach ($db in $Database) {
    Write-Information "== $db"
    $edition = Invoke-Sql -Instance $SqlInstance -Scalar -Query "SELECT CAST(SERVERPROPERTY('Edition') AS varchar(60))"

    $space = (Invoke-Sql -Instance $SqlInstance -Query @"
SELECT COUNT(DISTINCT t.object_id) AS tables,
       SUM(CASE WHEN p.index_id IN (0, 1) THEN p.row_count ELSE 0 END) AS total_rows,
       SUM(CASE WHEN p.index_id IN (0, 1) THEN p.reserved_page_count ELSE 0 END) * 8192 AS data_bytes,
       SUM(CASE WHEN p.index_id > 1 THEN p.reserved_page_count ELSE 0 END) * 8192 AS index_bytes
FROM [$db].sys.tables t JOIN [$db].sys.dm_db_partition_stats p ON p.object_id = t.object_id
WHERE t.is_ms_shipped = 0
"@).Rows[0]
    $add = {
        param($Method, $Edition, $Bytes, $Seconds, $Note)
        $results.Add([pscustomobject]@{ Database = $db; Method = $Method; Edition = $Edition; Bytes = [long]$Bytes; Seconds = $Seconds; Note = $Note })
    }
    & $add 'SQL Server table data (heaps and clustered indexes)' $edition $space['data_bytes'] $null "$($space['tables']) tables, $('{0:N0}' -f $space['total_rows']) rows"
    & $add 'SQL Server nonclustered indexes' $edition $space['index_bytes'] $null ''

    Write-Information '   exporting to Parquet'
    $export = Export-DuckDbSqlDatabase -Database $db -Destination $exportDir -SqlInstance $SqlInstance -TrustServerCertificate:$TrustServerCertificate
    $failed = @(Test-DuckDbExport -Path $export.Path | Where-Object Status -eq 'Failed')
    if ($failed.Count) { throw "$($failed.Count) exported file(s) failed verification for $db." }
    & $add 'Parquet export, zstd level 1' 'DuckDB' $export.Bytes $export.Seconds "$($export.Tables) files, $('{0:N0}' -f $export.Rows) rows, verified, $($export.Consistency)"

    Write-Information '   uncompressed backup on the source instance'
    $file = "${db}_source_none.bak"
    $b = Invoke-Backup -Instance $SqlInstance -Db $db -File (Join-Path $backupDir $file) -With 'NO_COMPRESSION'
    & $add 'Full backup, no compression' $edition $b.Bytes $b.Seconds ''

    if ($CompressedBackupInstance) {
        $cred    = $CompressedBackupCredential
        $edition2 = Invoke-Sql -Instance $CompressedBackupInstance -Credential $cred -Scalar -Query "SELECT CAST(SERVERPROPERTY('Edition') AS varchar(60))"
        # Where the second instance reads the source backup from, and where it writes its own.
        $remoteDir = if ($CompressedBackupWorkPath) { $CompressedBackupWorkPath.TrimEnd('/', '\') + '/backups' } else { $backupDir }
        $sep = if ($remoteDir -match '^/') { '/' } else { '\' }
        $outDir = if ($CompressedBackupDirectory) { $CompressedBackupDirectory.TrimEnd('/', '\') } else {
            ([string](Invoke-Sql -Instance $CompressedBackupInstance -Credential $cred -Scalar -Query "SELECT CAST(SERVERPROPERTY('InstanceDefaultBackupPath') AS nvarchar(400))")).TrimEnd('/', '\')
        }
        $outSep = if ($outDir -match '^/') { '/' } else { '\' }

        Write-Information "   restoring onto $CompressedBackupInstance ($edition2)"
        $dataPath = Invoke-Sql -Instance $CompressedBackupInstance -Credential $cred -Scalar -Query "SELECT CAST(SERVERPROPERTY('InstanceDefaultDataPath') AS nvarchar(400))"
        $files = Invoke-Sql -Instance $CompressedBackupInstance -Credential $cred -Query "RESTORE FILELISTONLY FROM DISK = N'$remoteDir$sep$file'"
        $moves = @($files.Rows | ForEach-Object {
            $ext = if ($_['Type'] -eq 'L') { 'ldf' } else { 'mdf' }
            "MOVE N'$($_['LogicalName'])' TO N'$dataPath${db}_$($_['LogicalName']).$ext'"
        }) -join ', '
        Invoke-Sql -Instance $CompressedBackupInstance -Credential $cred -NonQuery -Query "RESTORE DATABASE [$db] FROM DISK = N'$remoteDir$sep$file' WITH $moves, REPLACE"

        foreach ($variant in @(
            @{ Name = 'Full backup, no compression';             Suffix = 'none';    With = 'NO_COMPRESSION' },
            @{ Name = 'Full backup, COMPRESSION (MS_XPRESS)';    Suffix = 'msxpress'; With = 'COMPRESSION (ALGORITHM = MS_XPRESS)' },
            @{ Name = 'Full backup, COMPRESSION (ZSTD)';         Suffix = 'zstd';    With = 'COMPRESSION (ALGORITHM = ZSTD)' }
        )) {
            Write-Information "   $($variant.Name)"
            $f = "${db}_second_$($variant.Suffix).bak"
            $b = Invoke-Backup -Instance $CompressedBackupInstance -Credential $cred -Db $db -File "$outDir$outSep$f" -With $variant.With
            & $add $variant.Name $edition2 $b.Bytes $b.Seconds ''
        }
    }
}

# Ratio of each method to the Parquet export of the same database
foreach ($db in $Database) {
    $parquet = ($results | Where-Object { $_.Database -eq $db -and $_.Method -like 'Parquet*' }).Bytes
    $results | Where-Object Database -eq $db | ForEach-Object {
        $_ | Add-Member -NotePropertyName MB -NotePropertyValue ([Math]::Round($_.Bytes / 1MB, 1))
        $_ | Add-Member -NotePropertyName TimesParquet -NotePropertyValue ([Math]::Round($_.Bytes / $parquet, 2))
    }
}
$results | Select-Object Database, Method, Edition, MB, TimesParquet, Seconds, Note
