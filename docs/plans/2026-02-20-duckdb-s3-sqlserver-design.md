# DuckDB + S3 Parquet via SQL Server Linked Server — Design

**Date:** 2026-02-20
**Status:** Approved

---

## Goal

Enable a unified T-SQL query surface where a single statement can join SQL Server local table data with Parquet files stored on AWS S3, using DuckDB as the bridge via a SQL Server Linked Server.

---

## Architecture

```
┌─────────────────────────────────────────────────────┐
│                  SQL Server                         │
│                                                     │
│  SELECT s.*, p.*                                    │
│  FROM local_table s                                 │
│  JOIN OPENQUERY(DUCKDB, '                           │
│    SELECT * FROM read_parquet(''s3://...'')')  p    │
│    ON s.id = p.id                                   │
│                                                     │
│  ┌─────────────────────────────────────────────┐   │
│  │  Linked Server: DUCKDB                      │   │
│  │  Provider: MSDASQL (OLE DB for ODBC)        │   │
│  │  DSN: DuckDB_S3                             │   │
│  └──────────────────┬──────────────────────────┘   │
└─────────────────────┼───────────────────────────────┘
                      │ ODBC
┌─────────────────────▼───────────────────────────────┐
│  DuckDB ODBC Driver (in-process)                    │
│  Extensions: httpfs, aws                            │
│  Config: s3.duckdb  (persistent AWS secret)         │
└─────────────────────┬───────────────────────────────┘
                      │ HTTPS
              ┌───────▼────────┐
              │   AWS S3       │
              │  *.parquet     │
              └────────────────┘
```

One query, written entirely in T-SQL, spans SQL Server local tables and S3 Parquet files. The DuckDB ODBC driver is loaded in-process by SQL Server's MSDASQL provider. DuckDB's `httpfs` extension handles the S3 connection; the `aws` extension handles credential resolution. No separate service runs.

---

## Components

### DuckDB ODBC Driver
- Installed on the SQL Server machine (Windows x64 `.zip` from DuckDB GitHub releases)
- Registered as a **System DSN** named `DuckDB_S3` via ODBC Data Source Administrator
- DSN points to a persistent DuckDB database file: `C:\duckdb\s3.duckdb`
- The database file persists installed extensions and the AWS secret across connections

### DuckDB AWS Secret (stored in `s3.duckdb`)
Run once at configuration time via the setup script:
```sql
INSTALL httpfs;
LOAD httpfs;
INSTALL aws;
LOAD aws;

CREATE PERSISTENT SECRET aws_s3 (
    TYPE     S3,
    KEY_ID   'AKIA...',
    SECRET   'your-secret-key',
    REGION   'us-east-1'
);
```

When migrating to instance roles, replace with:
```sql
CREATE OR REPLACE PERSISTENT SECRET aws_s3 (
    TYPE     S3,
    PROVIDER CREDENTIAL_CHAIN
);
```
No other configuration changes are required.

### SQL Server Linked Server
- **Provider:** `MSDASQL` (OLE DB Provider for ODBC — ships with SQL Server)
- **Data source:** DSN name `DuckDB_S3`
- **Provider option:** `Allow inprocess` enabled (required for DuckDB ODBC)
- **Server options:** RPC and RPC Out enabled (required for `OPENQUERY`)

### PowerShell SecretStore Vault
- AWS IAM access keys stored as a SecureString secret in the local SecretStore vault
- A PowerShell setup script retrieves credentials from the vault and writes them into DuckDB via the `CREATE PERSISTENT SECRET` statement
- Credentials never exist in plain text on disk outside the vault

---

## Data Flow

```
1. Application / SSMS submits T-SQL to SQL Server
2. SQL Server evaluates the OPENQUERY(...) expression
3. MSDASQL loads DuckDB ODBC driver in-process
4. DuckDB init runs: loads httpfs + aws extensions, resolves AWS secret
5. DuckDB executes the inner SQL against S3 (reads parquet, applies predicates)
6. Result set returned to SQL Server as a rowset
7. SQL Server joins rowset with local table data, applies remaining T-SQL
8. Final result returned to caller
```

---

## Query Pattern

```sql
SELECT
    c.customer_name,
    c.region,
    p.total_revenue,
    p.order_count
FROM dbo.customers c
INNER JOIN OPENQUERY(DUCKDB, '
    SELECT
        customer_id,
        SUM(revenue)  AS total_revenue,
        COUNT(*)      AS order_count
    FROM read_parquet(''s3://my-bucket/orders/year=2025/**/*.parquet'')
    GROUP BY customer_id
') p ON c.customer_id = p.customer_id
WHERE c.region = 'APAC'
```

**Performance rule:** Always push filters and aggregations into the `OPENQUERY` block. Predicates inside are executed by DuckDB before the result is transferred to SQL Server. Predicates outside are applied by SQL Server after the full rowset is returned.

---

## Security

### AWS Credentials
- Stored in PowerShell SecretStore vault (already configured on this machine)
- Retrieved at setup time by a PowerShell script; written into DuckDB as a persistent secret
- The DuckDB database file (`s3.duckdb`) and the SecretStore vault are the only locations credentials exist
- No `.env` files, no hardcoded strings in scripts

### SQL Server Service Account
- Must have read/write access to `C:\duckdb\s3.duckdb`
- `Allow inprocess` means the DuckDB ODBC driver runs under the SQL Server process identity — review in production

### IAM Policy (minimum required)
```json
{
  "Effect": "Allow",
  "Action": [
    "s3:GetObject",
    "s3:ListBucket"
  ],
  "Resource": [
    "arn:aws:s3:::your-bucket",
    "arn:aws:s3:::your-bucket/*"
  ]
}
```

### Future: Instance Role Migration
Replace the static key secret with `PROVIDER CREDENTIAL_CHAIN` in DuckDB — no linked server or DSN changes needed.

---

## Testing & Validation

Tests are implemented as PowerShell scripts using the ODBC pattern established in `test-sql.ps1`.

| Step | Test | Validates |
|------|------|-----------|
| 1 | DuckDB ODBC standalone: load extensions, read one parquet file from S3 | Driver install, extensions, AWS credentials |
| 2 | `EXEC sp_testlinkedserver 'DUCKDB'` | SQL Server → MSDASQL → DuckDB connectivity |
| 3 | `OPENQUERY` returning `COUNT(*)` from S3 parquet | Full SQL Server → DuckDB → S3 path |
| 4 | `OPENQUERY` result joined with a local SQL Server table | Unified query surface end-to-end |

Each test is independently runnable and can be re-executed after any configuration change.

---

## Assumptions & Constraints

- SQL Server and DuckDB ODBC driver run on the same Windows machine
- Ad-hoc analytical queries and reporting — not a high-concurrency production workload
- DuckDB in-process model means no connection pooling or shared state between concurrent queries; acceptable for this use case
- Parquet files on S3 are partitioned in a way that supports predicate pushdown (e.g. Hive-style `year=YYYY/month=MM` partitioning)
