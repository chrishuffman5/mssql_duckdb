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
        $defined = Get-ChildItem (Join-Path $PSScriptRoot '..\MssqlDuckDb\Public\*.ps1') |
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
    Get-ChildItem (Join-Path $PSScriptRoot '..\MssqlDuckDb\Public\*.ps1') |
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
