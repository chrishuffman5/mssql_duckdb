-- ============================================================
-- 01 - Verify the DUCKDB linked server is reachable
-- ============================================================
-- Expected: a single row with connected = 1

SELECT *
FROM OPENQUERY(DUCKDB, 'SELECT 1 AS connected');
