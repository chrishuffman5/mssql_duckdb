# Benchmark: SQL Server backup size vs zstd Parquet export

Measured on 2026-12-17 with `benchmarks\Compare-BackupToParquet.ps1`.

## Question

Is a zstd-compressed Parquet export of every table smaller than a compressed SQL Server backup of the same database?

## Result

Yes, for both databases tested, at zstd level 1.

| Database | Parquet export | Best compressed backup | Parquet is smaller by |
|---|---|---|---|
| AdventureWorksDW2016_EXT (1.5 GB, 24.4M rows) | 627.0 MB | 883.9 MB (MS_XPRESS) | 29% |
| AdventureWorks2022 (272 MB, 761K rows) | 14.2 MB | 46.1 MB (ZSTD) | 69% |

The export is slower to produce: 27 seconds against 1 to 2 seconds for a backup of the larger database.

## Speed, and reading large tables in parallel

Time to export the largest table, `dbo.FactResellerSalesXL_PageCompressed` (11,669,638 rows, 681 MB in SQL Server, clustered primary key):

| Parallel ranges | Seconds | Size (MB) | Rows per second |
|---|---|---|---|
| 1 | 54.9 | 266.2 | 213,000 |
| 2 | 27.9 | 266.1 | 418,000 |
| 4 | 15.2 | 266.1 | 768,000 |
| 8 (default) | 8.0 | 266.0 | 1,459,000 |
| 12 | 6.1 | 266.0 | 1,913,000 |

- **Reading was the bottleneck, not compression.** With one stream, DuckDB took 46.9 seconds just to read the rows from SQL Server and 53.1 to read and write them. Its ODBC reader runs one query on one thread, and combining several queries with `UNION ALL` in one statement did not help (53.5 seconds).
- **Separate sessions scale.** Splitting the table into key ranges, each read by its own DuckDB session on its own SQL Server connection, scaled almost linearly to 8 ranges on this 24-thread machine. The ranges come from the statistics histogram of the clustered index, so finding them costs no scan; computing exact boundaries with `NTILE` took 15 seconds and was rejected.
- **Same data.** The 8-range export has the same 11,669,638 rows as the single-stream one, with no duplicate keys and no row differing.
- **Columnstore gains less.** The columnstore copy of the same table went from 55.6 to 15.7 seconds with 8 ranges, because its key is a nonclustered index and each range still scans the columnstore.
- **Whole database:** 113.7 seconds with one stream, 27.2 with the default of 8.

Against a backup:

| | Seconds | Size (MB) |
|---|---|---|
| Export the largest table only | 8.0 | 266.0 |
| Export the whole database | 27.2 | 627.0 |
| Full backup, uncompressed (Express) | 1.5 | 1,458.7 |
| Full backup, MS_XPRESS (Developer) | 2.1 | 883.9 |

A single-table export is not faster than a full backup here: backing up 1.5 GB of pages to a local SSD takes about 2 seconds, and nothing that reads rows will beat that. What the single-table export saves is storage and scope (266 MB for the table against 884 MB for the smallest backup that contains it), and it needs no restore to be read. The gap in time should narrow on large databases where the wanted tables are a small part of the whole, but that is not measured here.

## Full measurements

### AdventureWorksDW2016_EXT

33 tables, 24,400,096 rows. This is the largest AdventureWorks download Microsoft publishes (926 MB `.bak`).

| What | Edition | Size (MB) | Times the Parquet size | Seconds |
|---|---|---|---|---|
| Table data in SQL Server (heaps and clustered indexes) | Express | 1,297.4 | 2.07 | |
| Nonclustered indexes in SQL Server | Express | 155.7 | 0.25 | |
| **Parquet export, zstd level 1, 8 parallel ranges** | DuckDB 2.0.1 | **627.0** | **1.00** | 27.2 |
| Parquet export, zstd level 1, single stream | DuckDB 2.0.1 | 646.4 | 1.03 | 113.7 |
| Full backup, no compression | Express | 1,458.7 | 2.33 | 1.5 |
| Full backup, no compression | Developer | 1,460.1 | 2.33 | 1.1 |
| Full backup, `COMPRESSION (ALGORITHM = MS_XPRESS)` | Developer | 883.9 | 1.41 | 2.1 |
| Full backup, `COMPRESSION (ALGORITHM = ZSTD)` | Developer | 947.2 | 1.51 | 0.9 |

### AdventureWorks2022

71 tables, 760,837 rows.

| What | Edition | Size (MB) | Times the Parquet size | Seconds |
|---|---|---|---|---|
| Table data in SQL Server (heaps and clustered indexes) | Express | 99.2 | 7.01 | |
| Nonclustered indexes in SQL Server | Express | 37.9 | 2.68 | |
| **Parquet export, zstd level 1** | DuckDB 2.0.1 | **14.2** | **1.00** | 4.2 |
| Full backup, no compression | Express | 198.4 | 14.01 | 0.2 |
| Full backup, no compression | Developer | 200.1 | 14.12 | 0.1 |
| Full backup, `COMPRESSION (ALGORITHM = MS_XPRESS)` | Developer | 50.1 | 3.53 | 0.2 |
| Full backup, `COMPRESSION (ALGORITHM = ZSTD)` | Developer | 46.1 | 3.26 | 0.1 |

## How to read these numbers

- **Indexes are rebuilt, not stored.** A backup stores every index page (156 MB and 38 MB of nonclustered indexes here). The export stores the data plus `_metadata.parquet`, the T-SQL to recreate tables, keys and indexes, which is 15 KB for AdventureWorks2022. Replaying it into an empty database created every object for both databases: 326 of 326 statements for AdventureWorks2022 and 126 of 126 for AdventureWorksDW2016_EXT.
- **It is still not a full backup.** Views, procedures, functions, permissions and the transaction log are only in the backup, and only a backup can recover to a moment between two copies.
- **The warehouse was already compressed.** In AdventureWorksDW2016_EXT, 1.36 GB of the 1.45 GB is one 11.7M-row fact table stored twice, once page-compressed and once as a clustered columnstore index. Backup compression has little left to squeeze, and the export still came out 29% smaller. The export writes that table twice as well: 266 MB from the page-compressed copy and 351 MB from the columnstore copy (370 MB as a single stream).
- **Row order affects the file size.** Those two files hold the same 11,669,638 rows. Read as single streams, the copy that arrives in clustered-index order compressed 28% better than the copy read from the columnstore, where rows arrive in no particular order.
- **Row-store data compresses far better as Parquet.** AdventureWorks2022 is uncompressed row-store, and the export is 7 times smaller than the table data alone.
- **Backups are far faster.** A backup copies pages; the export reads every row through ODBC, converts it and re-encodes it. See the speed section above.
- **Sample size is two.** Both are sample databases well under 2 GB. Real data with long text, binary columns or already-compressed content will behave differently.

## Setup

| | |
|---|---|
| Source instance | SQL Server 2025 Express (17.0.1165.4), Windows 11, default instance |
| Compressed backups | SQL Server 2025 Enterprise Developer (17.0.4015.4) in a Linux container, restored from the Express backup |
| Export | `Export-DuckDbSqlDatabase`, DuckDB v2.0.1, `odbc_scanner`, zstd level 1, read from a database snapshot, every file verified with `Test-DuckDbExport` |
| Backups | `BACKUP DATABASE ... WITH COPY_ONLY, INIT`, sizes from `msdb.dbo.backupset.compressed_backup_size` |

Express Edition cannot take compressed backups (`BACKUP DATABASE WITH COMPRESSION is not supported on Express Edition`), which is why a second instance is used. SQL Server 2025's ZSTD backup compression was run at its default level.

## Reproduce

```powershell
# 1. Download and restore the databases on the source instance
#    https://github.com/Microsoft/sql-server-samples/releases/tag/adventureworks

# 2. Start a Developer edition instance for the compressed backups
docker run -d --name mssql-bench -e ACCEPT_EULA=Y -e MSSQL_SA_PASSWORD=<password> `
    -p 14333:1433 -v C:\mssql_duckdb_bench:/bench mcr.microsoft.com/mssql/server:2025-latest

# 3. Run
Install-DuckDbExtension -Name odbc_scanner
.\benchmarks\Compare-BackupToParquet.ps1 -Database AdventureWorksDW2016_EXT, AdventureWorks2022 `
    -WorkPath C:\mssql_duckdb_bench -TrustServerCertificate `
    -CompressedBackupInstance 'localhost,14333' -CompressedBackupCredential (Get-Credential sa) `
    -CompressedBackupWorkPath /bench
```
