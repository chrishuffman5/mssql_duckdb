-- ============================================================
-- 02 - Query a public HTTPS Parquet file through DuckDB
-- ============================================================
-- Reads train service data (380,959 rows) from blobs.duckdb.org.
-- All computation (filter, aggregate) runs inside DuckDB before
-- results are returned to SQL Server — minimises data transfer.

-- Row count
SELECT *
FROM OPENQUERY(DUCKDB, '
    SELECT COUNT(*) AS total_rows
    FROM read_parquet(''http://blobs.duckdb.org/train_services.parquet'')
');

-- Preview first 10 rows — inspect schema
SELECT *
FROM OPENQUERY(DUCKDB, '
    SELECT *
    FROM read_parquet(''http://blobs.duckdb.org/train_services.parquet'')
    LIMIT 10
');

-- Aggregation pushed into DuckDB (only summary rows cross the wire)
-- Schema: service_id, date, type, train_number, station_code,
--         station_name, departure_time, arrival_time
SELECT *
FROM OPENQUERY(DUCKDB, '
    SELECT
        type                            AS train_type,
        COUNT(DISTINCT service_id)      AS unique_services,
        COUNT(*)                        AS total_stops,
        MIN(date)                       AS earliest_date,
        MAX(date)                       AS latest_date
    FROM read_parquet(''http://blobs.duckdb.org/train_services.parquet'')
    GROUP BY type
    ORDER BY unique_services DESC
');
