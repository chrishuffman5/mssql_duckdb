# Private helpers. Nothing in this file is exported.

$script:OdbcRegistryRoot   = 'HKLM:\SOFTWARE\ODBC'
$script:DriverZipName      = 'duckdb_odbc-windows-amd64.zip'
$script:DuckDbPlatform     = 'windows_amd64'
$script:DefaultOdbcVersion = 'v2.0.1.0'
$script:OdbcReleaseBaseUri = 'https://github.com/duckdb/duckdb-odbc/releases'
$script:ExtensionBaseUri   = 'http://extensions.duckdb.org'

# SHA-256 of duckdb_odbc-windows-amd64.zip for releases this module has been tested with.
# Used to verify downloads when the caller does not pass -Sha256.
$script:KnownDriverSha256 = @{
    'v2.0.1.0' = '75a216dd175cbad31f308448974149d29cba204ae6f54121ee357958c76b3ddf'
}

function Test-IsAdministrator {
    $identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Assert-Administrator {
    param([Parameter(Mandatory)][string]$Action)
    if (-not (Test-IsAdministrator)) {
        throw "$Action requires an elevated (Run as Administrator) PowerShell session."
    }
}

function Resolve-SqlServiceName {
    # 'SERVER\INST' -> 'MSSQL$INST'; 'SERVER', 'localhost', 'tcp:SERVER,1433' -> 'MSSQLSERVER'
    param([Parameter(Mandatory)][string]$SqlInstance)
    $name = $SqlInstance -replace '^(tcp|lpc|np):', '' -replace ',\d+$', ''
    if ($name -match '\\([^\\]+)$' -and $Matches[1] -ne 'MSSQLSERVER') {
        return 'MSSQL$' + $Matches[1]
    }
    'MSSQLSERVER'
}

function Get-SqlServiceAccount {
    # Returns the Windows account the local SQL Server service runs as, in a form icacls accepts.
    param([Parameter(Mandatory)][string]$SqlInstance)
    $svcName = Resolve-SqlServiceName -SqlInstance $SqlInstance
    $svc = Get-CimInstance -ClassName Win32_Service -Filter "Name='$svcName'" -ErrorAction SilentlyContinue
    if (-not $svc) {
        throw "SQL Server service '$svcName' was not found on this computer. Run this on the SQL Server host, or pass -Account."
    }
    $account = $svc.StartName
    if ($account -eq 'LocalSystem') { return 'NT AUTHORITY\SYSTEM' }
    if ($account -like '.\*')       { return "$env:COMPUTERNAME\" + $account.Substring(2) }
    $account
}

function Get-EngineVersionFromTag {
    # duckdb-odbc tags are the engine version plus a driver patch number: 'v2.0.1.0' -> 'v2.0.1'
    param([Parameter(Mandatory)][string]$Tag)
    if ($Tag -notmatch '^v?(\d+)\.(\d+)\.(\d+)(\.\d+)?$') {
        throw "'$Tag' is not a duckdb-odbc release tag (expected something like 'v2.0.1.0')."
    }
    'v{0}.{1}.{2}' -f $Matches[1], $Matches[2], $Matches[3]
}

function Format-OdbcValue {
    # Wraps a connection-string value in braces when it contains characters ODBC treats specially.
    param([AllowEmptyString()][string]$Value)
    if ($Value -match '[;{}]' -or $Value -match '^\s|\s$') {
        return '{' + ($Value -replace '}', '}}') + '}'
    }
    $Value
}

function ConvertTo-SqlLiteral {
    # Doubles single quotes for embedding in a T-SQL or DuckDB string literal.
    param([AllowEmptyString()][string]$Value)
    $Value -replace "'", "''"
}

function Get-SqlOdbcDriverName {
    # Newest 'ODBC Driver NN for SQL Server' installed, else the legacy 'SQL Server' driver.
    $key = Join-Path $script:OdbcRegistryRoot 'ODBCINST.INI\ODBC Drivers'
    $names = @()
    if (Test-Path $key) {
        $names = @((Get-Item $key).GetValueNames() | Where-Object { $_ -match '^ODBC Driver (\d+) for SQL Server$' })
    }
    if ($names.Count -gt 0) {
        return $names | Sort-Object { [int]($_ -replace '\D', '') } -Descending | Select-Object -First 1
    }
    'SQL Server'
}

function New-SqlConnectionString {
    param(
        [Parameter(Mandatory)][string]$SqlInstance,
        [string]$Database = 'master',
        [pscredential]$SqlCredential,
        [switch]$TrustServerCertificate,
        [string]$OdbcDriver
    )
    if (-not $OdbcDriver) { $OdbcDriver = Get-SqlOdbcDriverName }
    $parts = @("Driver={$OdbcDriver}", "Server=$(Format-OdbcValue $SqlInstance)", "Database=$(Format-OdbcValue $Database)")
    if ($SqlCredential) {
        $parts += "UID=$(Format-OdbcValue $SqlCredential.UserName)"
        $parts += "PWD=$(Format-OdbcValue $SqlCredential.GetNetworkCredential().Password)"
    } else {
        $parts += 'Trusted_Connection=yes'
    }
    if ($OdbcDriver -like 'ODBC Driver*' -and $TrustServerCertificate) {
        $parts += 'TrustServerCertificate=yes'
    }
    ($parts -join ';') + ';'
}

function New-DuckDbConnectionString {
    param(
        [string]$DsnName,
        [string]$DriverName = 'DuckDB Driver',
        [string]$Database = ':memory:',
        [hashtable]$Setting
    )
    if ($DsnName) {
        $parts = @("DSN=$(Format-OdbcValue $DsnName)")
    } else {
        $parts = @("Driver={$DriverName}", "Database=$(Format-OdbcValue $Database)")
    }
    if ($Setting) {
        foreach ($k in ($Setting.Keys | Sort-Object)) {
            $parts += "$k=$(Format-OdbcValue ([string]$Setting[$k]))"
        }
    }
    ($parts -join ';') + ';'
}

function Invoke-OdbcInternal {
    # Runs one statement over ODBC. Mode: Table (DataTable), Scalar, or NonQuery.
    param(
        [Parameter(Mandatory)][string]$ConnectionString,
        [Parameter(Mandatory)][string]$Query,
        [ValidateSet('Table', 'Scalar', 'NonQuery')][string]$Mode = 'Table',
        [int]$QueryTimeout = -1
    )
    $conn = New-Object System.Data.Odbc.OdbcConnection($ConnectionString)
    try {
        $conn.Open()
        $cmd = $conn.CreateCommand()
        $cmd.CommandText = $Query
        if ($QueryTimeout -ge 0) { $cmd.CommandTimeout = $QueryTimeout }
        switch ($Mode) {
            'NonQuery' { $null = $cmd.ExecuteNonQuery() }
            'Scalar'   { $cmd.ExecuteScalar() }
            'Table'    {
                $reader = $cmd.ExecuteReader()
                # Load through a DataSet with constraints off: DataTable.Load otherwise infers
                # NOT NULL / key constraints from driver metadata and rejects valid rows.
                $set = New-Object System.Data.DataSet
                $set.EnforceConstraints = $false
                $table = $set.Tables.Add('result')
                try { $table.Load($reader) } finally { $reader.Dispose() }
                , $table
            }
        }
    } catch [System.Management.Automation.MethodInvocationException] {
        # Surface the driver's message instead of 'Exception calling "Open" with "0" argument(s)'.
        if ($_.Exception.InnerException) { throw $_.Exception.InnerException }
        throw
    } finally {
        $conn.Dispose()
    }
}

function ConvertFrom-DataTable {
    param([Parameter(Mandatory)][AllowNull()][System.Data.DataTable]$Table)
    if (-not $Table) { return }
    foreach ($row in $Table.Rows) {
        $o = [ordered]@{}
        foreach ($col in $Table.Columns) {
            $v = $row[$col]
            if ($v -is [DBNull]) { $v = $null }
            $o[$col.ColumnName] = $v
        }
        [pscustomobject]$o
    }
}

function Get-DriverRegistration {
    param([Parameter(Mandatory)][string]$DriverName)
    $key = Join-Path $script:OdbcRegistryRoot "ODBCINST.INI\$DriverName"
    if (-not (Test-Path $key)) { return $null }
    Get-ItemProperty -Path $key
}

function Get-DriverEngineVersion {
    # Asks the driver for version() from a short-lived child process, so the calling session
    # does not load (and therefore lock) duckdb_odbc.dll.
    param([Parameter(Mandatory)][string]$DriverName)
    $code = @"
`$ErrorActionPreference = 'Stop'
`$c = New-Object System.Data.Odbc.OdbcConnection('Driver={$DriverName};Database=:memory:;')
`$c.Open(); `$k = `$c.CreateCommand(); `$k.CommandText = 'SELECT version()'
`$k.ExecuteScalar(); `$c.Close()
"@
    $exe     = (Get-Process -Id $PID).Path
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code))
    try {
        $out = & $exe -NoProfile -NonInteractive -EncodedCommand $encoded 2>$null
        if ($LASTEXITCODE -eq 0 -and $out) { return ([string]($out | Select-Object -Last 1)).Trim() }
    } catch {
        Write-Verbose "Could not query engine version: $_"
    }
    $null
}

function Test-FileLocked {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    try {
        $fs = [IO.File]::Open($Path, 'Open', 'ReadWrite', 'None')
        $fs.Dispose()
        $false
    } catch [IO.IOException] {
        $true
    }
}

function Get-FileSha256 {
    param([Parameter(Mandatory)][string]$Path)
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Invoke-Download {
    param([Parameter(Mandatory)][string]$Uri, [Parameter(Mandatory)][string]$OutFile)
    $oldProgress = $ProgressPreference
    $ProgressPreference = 'SilentlyContinue'
    try {
        if ($PSVersionTable.PSVersion.Major -lt 6) {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        }
        Write-Verbose "Downloading $Uri"
        Invoke-WebRequest -Uri $Uri -OutFile $OutFile -UseBasicParsing
    } finally {
        $ProgressPreference = $oldProgress
    }
}

function Expand-GzipFile {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Destination)
    $in = [IO.File]::OpenRead($Path)
    try {
        $gz = New-Object IO.Compression.GZipStream($in, [IO.Compression.CompressionMode]::Decompress)
        try {
            $out = [IO.File]::Create($Destination)
            try { $gz.CopyTo($out) } finally { $out.Dispose() }
        } finally { $gz.Dispose() }
    } finally { $in.Dispose() }
}

function New-TempDirectory {
    $path = Join-Path ([IO.Path]::GetTempPath()) ('MssqlDuckDb-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $path -Force | Out-Null
    $path
}

function Invoke-Icacls {
    param([Parameter(Mandatory)][string[]]$ArgumentList)
    $output = & icacls.exe @ArgumentList 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "icacls $($ArgumentList -join ' ') failed: $($output -join ' ')"
    }
}

function Get-DefaultMemoryLimit {
    # A quarter of physical memory, at least 1 GB. DuckDB's own default (80%) is unsafe inside sqlservr.exe.
    $bytes = (Get-CimInstance -ClassName Win32_ComputerSystem).TotalPhysicalMemory
    $mb = [Math]::Max(1024, [int][Math]::Floor($bytes / 1MB / 4))
    "${mb}MB"
}

function Get-DefaultThreadCount {
    [Math]::Max(1, [Math]::Min(8, [int][Math]::Floor([Environment]::ProcessorCount / 2)))
}

function Format-ErrorDetail {
    # ODBC errors repeat the same lines many times; keep each distinct line once.
    param([AllowEmptyString()][string]$Message, [int]$MaxLength = 400)
    $seen  = @{}
    $lines = foreach ($line in ($Message -split "\r?\n")) {
        $t = ($line -replace 'ERROR \[\w+\]\s*', '' -replace '(ODBC_DuckDB->\w+\s*)+', '' -replace 'No database connection found', '').Trim()
        if ($t -and -not $seen.ContainsKey($t)) { $seen[$t] = $true; $t }
    }
    $text = ($lines -join ' ')
    if ($text.Length -gt $MaxLength) { $text = $text.Substring(0, $MaxLength) + '...' }
    $text
}
