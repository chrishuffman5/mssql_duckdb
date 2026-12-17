# Unit tests. These touch no registry keys, services or SQL Server, and need no elevation.
# Run with:  Invoke-Pester -Path tests

BeforeDiscovery {
    # -Skip and -ForEach expressions below run during discovery, before BeforeAll.
    Import-Module (Join-Path $PSScriptRoot '..\MssqlDuckDb\MssqlDuckDb.psd1') -Force
}

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..\MssqlDuckDb\MssqlDuckDb.psd1') -Force
}

Describe 'Module manifest' {
    It 'exports exactly the functions defined in Public' {
        $defined = Get-ChildItem (Join-Path $PSScriptRoot '..\MssqlDuckDb\Public\*.ps1'), (Join-Path $PSScriptRoot '..\MssqlDuckDb\Export\Public\*.ps1') |
            Select-String -Pattern '^function ([A-Za-z]+-[A-Za-z0-9]+)' |
            ForEach-Object { $_.Matches[0].Groups[1].Value } | Sort-Object
        $exported = (Get-Command -Module MssqlDuckDb).Name | Sort-Object
        $exported | Should -Be $defined
    }

    It 'has help with a synopsis and an example for every exported function' {
        foreach ($cmd in Get-Command -Module MssqlDuckDb) {
            $help = Get-Help $cmd.Name -Full
            $help.Synopsis | Should -Not -BeNullOrEmpty -Because "$($cmd.Name) needs a synopsis"
            $help.examples | Should -Not -BeNullOrEmpty -Because "$($cmd.Name) needs an example"
        }
    }
}

Describe 'Get-Help for <_>' -ForEach (
    Get-ChildItem (Join-Path $PSScriptRoot '..\MssqlDuckDb\Public\*.ps1'), (Join-Path $PSScriptRoot '..\MssqlDuckDb\Export\Public\*.ps1') |
        Select-String -Pattern '^function ([A-Za-z]+-[A-Za-z0-9]+)' |
        ForEach-Object { $_.Matches[0].Groups[1].Value }
) {
    BeforeAll {
        $name    = $_
        $command = Get-Command $name
        $help    = Get-Help $name -Full
        $common  = [System.Management.Automation.PSCmdlet]::CommonParameters +
                   [System.Management.Automation.PSCmdlet]::OptionalCommonParameters
    }

    It 'has a description, outputs and at least three examples' {
        ($help.description | Out-String).Trim() | Should -Not -BeNullOrEmpty
        ($help.returnValues | Out-String).Trim() | Should -Not -BeNullOrEmpty
        @($help.examples.example).Count | Should -BeGreaterOrEqual 3
    }

    It 'describes every parameter' {
        foreach ($p in $command.Parameters.Keys | Where-Object { $_ -notin $common }) {
            $text = (Get-Help $name -Parameter $p).description | Out-String
            $text.Trim() | Should -Not -BeNullOrEmpty -Because "-$p needs a description"
        }
    }

    It 'explains every example' {
        foreach ($ex in $help.examples.example) {
            ($ex.remarks | Out-String).Trim() | Should -Not -BeNullOrEmpty -Because "example '$($ex.code)' needs an explanation"
        }
    }

    It 'has examples that parse and use only parameters that exist' {
        $module = (Get-Command -Module MssqlDuckDb).Name
        foreach ($ex in $help.examples.example) {
            $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseInput($ex.code, [ref]$null, [ref]$errors)
            $errors | Should -BeNullOrEmpty -Because "example must be valid PowerShell: $($ex.code)"
            $calls = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)
            foreach ($call in $calls) {
                $called = $call.GetCommandName()
                if ($called -notin $module) { continue }
                $valid = (Get-Command $called).Parameters.Keys
                foreach ($param in $call.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] }) {
                    $param.ParameterName | Should -BeIn $valid -Because "$called has no -$($param.ParameterName) (in: $($ex.code))"
                }
            }
        }
    }
}

Describe 'Resolve-SqlServiceName' {
    It 'maps <Instance> to <Service>' -ForEach @(
        @{ Instance = 'localhost';            Service = 'MSSQLSERVER' }
        @{ Instance = 'SQL01';                Service = 'MSSQLSERVER' }
        @{ Instance = 'SQL01\MSSQLSERVER';    Service = 'MSSQLSERVER' }
        @{ Instance = 'SQL01\REPORTING';      Service = 'MSSQL$REPORTING' }
        @{ Instance = 'tcp:SQL01\INST,1444';  Service = 'MSSQL$INST' }
        @{ Instance = 'tcp:sql01.corp,1433';  Service = 'MSSQLSERVER' }
    ) {
        InModuleScope MssqlDuckDb -Parameters $_ {
            Resolve-SqlServiceName -SqlInstance $Instance | Should -Be $Service
        }
    }
}

Describe 'Get-EngineVersionFromTag' {
    It 'drops the driver patch number' {
        InModuleScope MssqlDuckDb {
            Get-EngineVersionFromTag -Tag 'v2.0.1.0' | Should -Be 'v2.0.1'
            Get-EngineVersionFromTag -Tag 'v1.5.4.1' | Should -Be 'v1.5.4'
            Get-EngineVersionFromTag -Tag '2.0.1'    | Should -Be 'v2.0.1'
        }
    }
    It 'rejects things that are not release tags' {
        InModuleScope MssqlDuckDb {
            { Get-EngineVersionFromTag -Tag 'latest' } | Should -Throw
        }
    }
}

Describe 'Connection strings' {
    It 'braces values that contain separators' {
        InModuleScope MssqlDuckDb {
            Format-OdbcValue 'plain'   | Should -Be 'plain'
            Format-OdbcValue 'a;b'     | Should -Be '{a;b}'
            Format-OdbcValue 'p}w;d'   | Should -Be '{p}}w;d}'
        }
    }

    It 'builds a trusted SQL Server connection string' {
        InModuleScope MssqlDuckDb {
            $cs = New-SqlConnectionString -SqlInstance 'SQL01\INST' -OdbcDriver 'ODBC Driver 18 for SQL Server'
            $cs | Should -Be 'Driver={ODBC Driver 18 for SQL Server};Server=SQL01\INST;Database=master;Trusted_Connection=yes;'
        }
    }

    It 'adds TrustServerCertificate only when asked' {
        InModuleScope MssqlDuckDb {
            New-SqlConnectionString -SqlInstance x -OdbcDriver 'ODBC Driver 18 for SQL Server' -TrustServerCertificate |
                Should -Match 'TrustServerCertificate=yes'
            New-SqlConnectionString -SqlInstance x -OdbcDriver 'ODBC Driver 18 for SQL Server' |
                Should -Not -Match 'TrustServerCertificate'
        }
    }

    It 'uses SQL authentication when a credential is given, escaping the password' {
        InModuleScope MssqlDuckDb {
            $cred = New-Object pscredential('app', (ConvertTo-SecureString 'p;w' -AsPlainText -Force))
            $cs = New-SqlConnectionString -SqlInstance x -SqlCredential $cred -OdbcDriver 'ODBC Driver 18 for SQL Server'
            $cs | Should -Match 'UID=app;PWD=\{p;w\};'
            $cs | Should -Not -Match 'Trusted_Connection'
        }
    }

    It 'builds DuckDB connection strings for a DSN or a driver' {
        InModuleScope MssqlDuckDb {
            New-DuckDbConnectionString -DsnName 'DuckDB' | Should -Be 'DSN=DuckDB;'
            New-DuckDbConnectionString -Setting @{ threads = 2; memory_limit = '1GB' } |
                Should -Be 'Driver={DuckDB Driver};Database=:memory:;memory_limit=1GB;threads=2;'
        }
    }
}

Describe 'ConvertTo-SqlLiteral' {
    It 'doubles single quotes' {
        InModuleScope MssqlDuckDb {
            ConvertTo-SqlLiteral "read_parquet('x')" | Should -Be "read_parquet(''x'')"
        }
    }
}

Describe 'Format-ErrorDetail' {
    It 'removes repeated ODBC lines' {
        InModuleScope MssqlDuckDb {
            $msg = "ERROR [08003] ODBC_DuckDB->dbc`nNo database connection found`nIO Error: boom`nERROR [08003] ODBC_DuckDB->dbc`nIO Error: boom"
            Format-ErrorDetail -Message $msg | Should -Be 'IO Error: boom'
        }
    }
}

Describe 'Parameter validation' {
    It 'rejects a linked server name that is not a plain identifier' {
        { Get-DuckDbLinkedServer -Name "X'; DROP DATABASE y;--" } | Should -Throw
        { Invoke-DuckDbLinkedServerQuery -Query 'SELECT 1' -LinkedServer 'A]B' } | Should -Throw
    }
    It 'rejects an extension name that is not a plain identifier' {
        { Install-DuckDbExtension -Name "httpfs; DROP" } | Should -Throw
    }
    It 'rejects an OPENQUERY text over 8,000 characters' {
        { Invoke-DuckDbLinkedServerQuery -Query ('x' * 8001) } | Should -Throw '*8,000*'
    }
    It 'refuses to install without elevation' -Skip:(InModuleScope MssqlDuckDb { Test-IsAdministrator }) {
        { Install-DuckDbOdbcDriver } | Should -Throw '*elevated*'
        { Register-DuckDbDsn }       | Should -Throw '*elevated*'
    }
}

Describe 'Export helpers' {
    It 'recognises remote paths' {
        InModuleScope MssqlDuckDb.Export {
            Test-RemotePath 's3://bucket/x'        | Should -BeTrue
            Test-RemotePath 'https://host/x'       | Should -BeTrue
            Test-RemotePath 'C:\exports'           | Should -BeFalse
            Test-RemotePath '\\server\share\x'    | Should -BeFalse
        }
    }

    It 'joins paths with forward slashes for local, UNC and remote roots' {
        InModuleScope MssqlDuckDb.Export {
            Join-ExportPath -Root 'D:\exports\' -Child 'Db', 'L1'       | Should -Be 'D:/exports/Db/L1'
            Join-ExportPath -Root '\\fs\share' -Child 'Db', 'a.parquet' | Should -Be '//fs/share/Db/a.parquet'
            Join-ExportPath -Root 's3://b/p/' -Child 'Db', 'L1'         | Should -Be 's3://b/p/Db/L1'
        }
    }

    It 'builds safe file names' {
        InModuleScope MssqlDuckDb.Export {
            ConvertTo-ExportFileName -Schema 'Sales' -Table 'SalesOrderHeader' | Should -Be 'Sales.SalesOrderHeader.parquet'
            ConvertTo-ExportFileName -Schema 'my schema' -Table 'a/b:c'        | Should -Be 'my_schema.a_b_c.parquet'
        }
    }

    It 'quotes T-SQL identifiers' {
        InModuleScope MssqlDuckDb.Export {
            ConvertTo-SqlIdentifier 'Order Details' | Should -Be '[Order Details]'
            ConvertTo-SqlIdentifier 'a]b'           | Should -Be '[a]]b]'
        }
    }

    It 'formats SQL type names' {
        InModuleScope MssqlDuckDb.Export {
            Format-SqlTypeName ([pscustomobject]@{ base_type = 'nvarchar'; max_length = 100; precision = 0; scale = 0 })  | Should -Be 'nvarchar(50)'
            Format-SqlTypeName ([pscustomobject]@{ base_type = 'varchar'; max_length = -1; precision = 0; scale = 0 })    | Should -Be 'varchar(max)'
            Format-SqlTypeName ([pscustomobject]@{ base_type = 'decimal'; max_length = 9; precision = 19; scale = 4 })    | Should -Be 'decimal(19,4)'
            Format-SqlTypeName ([pscustomobject]@{ base_type = 'datetime2'; max_length = 8; precision = 27; scale = 7 })  | Should -Be 'datetime2(7)'
            Format-SqlTypeName ([pscustomobject]@{ base_type = 'int'; max_length = 4; precision = 10; scale = 0 })        | Should -Be 'int'
        }
    }

    It 'converts types the reader cannot fetch, and passes the rest through' {
        InModuleScope MssqlDuckDb.Export {
            $col = { param($name, $type, $clr = $false, $scale = 0) [pscustomobject]@{ name = $name; base_type = $type; is_assembly_type = $clr; scale = $scale } }
            (Get-ExportColumnExpression (& $col 'Id' 'int')).Sql                    | Should -Be '[Id]'
            (Get-ExportColumnExpression (& $col 'Node' 'hierarchyid' $true)).Sql    | Should -Be 'CAST([Node] AS nvarchar(4000)) AS [Node]'
            (Get-ExportColumnExpression (& $col 'Doc' 'xml')).Sql                   | Should -Be 'CAST([Doc] AS nvarchar(max)) AS [Doc]'
            (Get-ExportColumnExpression (& $col 'Loc' 'geography' $true)).Sql       | Should -Match 'STSrid.*AsTextZM\(\)'
            (Get-ExportColumnExpression (& $col 'Custom' 'MyClrType' $true)).Sql    | Should -Be '[Custom].ToString() AS [Custom]'
            (Get-ExportColumnExpression (& $col 'T' 'time' $false 7)).As            | Should -Match 'microseconds'
        }
    }

    It 'builds the source query and column manifest' {
        InModuleScope MssqlDuckDb.Export {
            $cols = @(
                [pscustomobject]@{ name = 'Id'; declared_type = 'int'; base_type = 'int'; max_length = 4; precision = 10; scale = 0; is_nullable = $false; is_identity = $true; is_computed = $false; is_assembly_type = $false; is_primary_key = 1 }
                [pscustomobject]@{ name = 'Name'; declared_type = 'Name'; base_type = 'nvarchar'; max_length = 100; precision = 0; scale = 0; is_nullable = $true; is_identity = $false; is_computed = $false; is_assembly_type = $false; is_primary_key = 0 }
                [pscustomobject]@{ name = 'At'; declared_type = 'datetime2'; base_type = 'datetime2'; max_length = 8; precision = 27; scale = 7; is_nullable = $true; is_identity = $false; is_computed = $false; is_assembly_type = $false; is_primary_key = 0 }
            )
            $q = New-ExportSourceQuery -Schema 'Sales' -Table 'Order Details' -Column $cols
            $q.Sql | Should -Be 'SELECT [Id], [Name], [At] FROM [Sales].[Order Details]'
            $q.NanosecondTimes | Should -BeTrue
            $q.Columns[0].primary_key | Should -BeTrue
            $q.Columns[1].sql_type | Should -Be 'nvarchar(50)'
            $q.Columns[1].alias_type | Should -Be 'Name'
        }
    }

    It 'requires a folder destination and -Table for a parallel table export' {
        { Export-DuckDbSqlTable -Database x -Table t -Destination (Join-Path $TestDrive 't.parquet') -Parallel 4 } | Should -Throw '*must be a folder*'
        { Export-DuckDbSqlTable -Database x -Query 'SELECT 1 AS a' -Destination (Join-Path $TestDrive 'q') -Parallel 4 } | Should -Throw '*only be used with -Table*'
    }

    It 'rejects a compression level outside 1 to 22 and a label with path characters' {
        { Export-DuckDbSqlTable -Database x -Table t -Destination C:\nope\t.parquet -CompressionLevel 23 } | Should -Throw
        { Export-DuckDbSqlDatabase -Database x -Destination C:\nope -Label '..\up' } | Should -Throw
    }
}

Describe 'Direct queries through the driver' -Skip:(-not (Get-DuckDbOdbcDriver)) {
    It 'returns rows as objects, including NULLs' {
        $r = Invoke-DuckDbQuery "SELECT 42 AS a, NULL AS b, 'x''y' AS c"
        $r.a | Should -Be 42
        $r.b | Should -BeNullOrEmpty
        $r.c | Should -Be "x'y"
    }
    It 'applies settings passed with -Setting' {
        (Invoke-DuckDbQuery "SELECT current_setting('threads') AS t" -Setting @{ threads = 2 }).t | Should -Be 2
    }
    It 'surfaces the DuckDB error message' {
        { Invoke-DuckDbQuery 'SELEC 1' } | Should -Throw '*syntax error*'
    }
}
