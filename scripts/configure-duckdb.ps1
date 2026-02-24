# scripts/configure-duckdb.ps1
# Installs httpfs + aws extensions, enables autoloading, and stores the
# AWS credentials as a persistent DuckDB secret.
# Reads credentials from SecretStore vault — no plain text credentials here.
# Run AFTER: install-duckdb-odbc.ps1, store-aws-credentials.ps1

$ErrorActionPreference = 'Stop'

$keyId     = Get-Secret -Name 'AWS_ACCESS_KEY_ID'     -AsPlainText
$secretKey = Get-Secret -Name 'AWS_SECRET_ACCESS_KEY' -AsPlainText
$region    = Get-Secret -Name 'AWS_REGION'            -AsPlainText

$dbPath = "C:\duckdb\s3.duckdb"
$conn   = New-Object System.Data.Odbc.OdbcConnection("Driver={DuckDB Driver};Database=$dbPath;")
$conn.Open()

$statements = @(
    "INSTALL httpfs",
    "INSTALL aws",
    "SET autoinstall_known_extensions = true",
    "SET autoload_known_extensions    = true",
    "LOAD httpfs",
    "LOAD aws",
    "CREATE OR REPLACE PERSISTENT SECRET aws_s3 (
        TYPE      S3,
        KEY_ID    '$keyId',
        SECRET    '$secretKey',
        REGION    '$region'
    )"
)

foreach ($sql in $statements) {
    $cmd = $conn.CreateCommand()
    $cmd.CommandText = $sql
    $cmd.ExecuteNonQuery() | Out-Null
    Write-Host "OK: $($sql.Split([Environment]::NewLine)[0].Trim())"
}

$conn.Close()
Write-Host "`nDuckDB configured. Extensions installed, autoloading enabled, AWS secret stored."
