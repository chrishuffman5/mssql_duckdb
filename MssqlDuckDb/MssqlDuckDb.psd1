@{
    RootModule           = 'MssqlDuckDb.psm1'
    NestedModules        = @('Export\MssqlDuckDb.Export.psm1')
    ModuleVersion        = '0.2.0'
    GUID                 = '6f0f3c52-7f0e-4d0b-9a58-2b1d5c0e7a41'
    Author               = 'chrishuffman5'
    Copyright            = '(c) chrishuffman5. MIT License.'
    Description          = 'Installs and manages DuckDB as a SQL Server linked server through the DuckDB ODBC driver: driver and extension install (online or offline), System DSN, service account permissions, linked server, S3 secrets, health checks, query helpers, and export of SQL Server tables to zstd-compressed Parquet.'
    # PowerShellVersion is the MINIMUM version, not the only one: the module runs on Windows
    # PowerShell 5.1 and on PowerShell 7 and later. CompatiblePSEditions is what declares both
    # editions as supported ('Desktop' = Windows PowerShell 5.1, 'Core' = PowerShell 6/7+).
    # Do not raise this to 7.0: that would block 5.1, which is what ships on Windows Server.
    PowerShellVersion    = '5.1'
    CompatiblePSEditions = @('Desktop', 'Core')

    FunctionsToExport = @(
        'Install-DuckDbLinkedServer'
        'Uninstall-DuckDbLinkedServer'
        'Test-DuckDbLinkedServer'
        'Install-DuckDbOdbcDriver'
        'Uninstall-DuckDbOdbcDriver'
        'Get-DuckDbOdbcDriver'
        'Install-DuckDbExtension'
        'Save-DuckDbOfflineBundle'
        'Register-DuckDbDsn'
        'Unregister-DuckDbDsn'
        'Get-DuckDbDsn'
        'Grant-DuckDbServiceAccess'
        'Enable-DuckDbInProcessProvider'
        'Get-DuckDbInProcessProvider'
        'New-DuckDbLinkedServer'
        'Remove-DuckDbLinkedServer'
        'Get-DuckDbLinkedServer'
        'New-DuckDbS3Secret'
        'Remove-DuckDbSecret'
        'Invoke-DuckDbQuery'
        'Invoke-DuckDbLinkedServerQuery'
        # Export sub-module (Export\MssqlDuckDb.Export.psm1)
        'Export-DuckDbSqlTable'
        'Export-DuckDbSqlDatabase'
        'Get-DuckDbExport'
        'Test-DuckDbExport'
    )
    CmdletsToExport   = @()
    VariablesToExport = @()
    AliasesToExport   = @()

    PrivateData = @{
        PSData = @{
            Tags       = @('DuckDB', 'SqlServer', 'ODBC', 'LinkedServer', 'Parquet', 'S3')
            LicenseUri = 'https://github.com/chrishuffman5/mssql_duckdb/blob/master/LICENSE'
            ProjectUri = 'https://github.com/chrishuffman5/mssql_duckdb'
        }
    }
}
