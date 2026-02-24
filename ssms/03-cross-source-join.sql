-- ============================================================
-- 03 - Cross-source join: SQL Server table + HTTPS Parquet
-- ============================================================
-- Joins sys.databases (a real SQL Server catalog table) with
-- an aggregate from a remote Parquet file in a single T-SQL
-- statement. Demonstrates the unified query surface.

-- Simple cross join: every SQL Server database paired with
-- the parquet row count (proves the integration works)
SELECT
    d.name              AS sql_server_database,
    d.create_date       AS db_created,
    p.total_rows        AS parquet_row_count
FROM sys.databases d
CROSS JOIN OPENQUERY(DUCKDB, '
    SELECT COUNT(*) AS total_rows
    FROM read_parquet(''http://blobs.duckdb.org/train_services.parquet'')
') p;


-- ---- Realistic pattern: filter/aggregate inside OPENQUERY ----
-- Push all heavy lifting into DuckDB; SQL Server only joins the
-- summary result.  This is the pattern to use in production.

SELECT
    d.name              AS sql_server_database,
    p.train_type,
    p.unique_services,
    p.total_stops
FROM sys.databases d
CROSS JOIN OPENQUERY(DUCKDB, '
    SELECT
        type                        AS train_type,
        COUNT(DISTINCT service_id)  AS unique_services,
        COUNT(*)                    AS total_stops
    FROM read_parquet(''http://blobs.duckdb.org/train_services.parquet'')
    GROUP BY type
    ORDER BY unique_services DESC
') p
WHERE d.name = 'master';
