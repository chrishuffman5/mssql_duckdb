function New-DuckDbS3Secret {
    <#
    .SYNOPSIS
    Creates or replaces a persistent DuckDB S3 secret that the SQL Server service can use.

    .DESCRIPTION
    Writes the secret into the secrets folder the DSN points at, so queries run by SQL Server
    find it. DuckDB picks the secret for an s3:// URL automatically; with several secrets, the one
    whose -Scope matches the URL most closely wins.

    Two modes:

    - Credential chain (default). DuckDB's aws extension finds credentials the way the AWS SDK
      does. On EC2 this picks up the instance role, so there are no keys for you to store or
      rotate. DuckDB validates the chain when the secret is created, so this fails on a host
      where no AWS credentials are available.
    - Static keys. Pass -Credential with the access key ID as the user name and the secret
      access key as the password.

    DuckDB stores persistent secrets unencrypted on disk. Run Grant-DuckDbServiceAccess so the
    secrets folder is readable only by Administrators, SYSTEM and the service account.

    Needs the httpfs extension, and aws for the credential chain, installed in the extension
    folder. An existing secret with the same name is replaced.

    .PARAMETER Name
    Name of the secret. Default 'aws_s3'. Letters, digits and underscores.

    .PARAMETER Credential
    Static keys: user name = access key ID, password = secret access key. Selects static-key mode.

    .PARAMETER Chain
    Restrict the credential chain to specific providers, separated by semicolons, for example 'instance' or 'env;config'. Default: DuckDB's standard chain.

    .PARAMETER RefreshAuto
    Add REFRESH auto to the secret, which asks DuckDB to fetch new credentials when temporary ones expire.

    .PARAMETER Region
    AWS region of the bucket, for example 'us-east-1'.

    .PARAMETER Scope
    Limit the secret to a bucket or prefix, for example 's3://reports-bucket/'. Include the trailing slash: DuckDB 2.0.1 and later match scopes on whole path segments.

    .PARAMETER Endpoint
    Custom S3 endpoint host for S3-compatible storage or a VPC endpoint.

    .PARAMETER InstallPath
    Install folder; the secrets and extension folders default to subfolders of it. Default 'C:\duckdb'.

    .PARAMETER SecretDirectory
    Where to write the secret. Default '<InstallPath>\secrets'. Must match the DSN's secret_directory.

    .PARAMETER ExtensionDirectory
    Where the httpfs and aws extensions are installed. Default '<InstallPath>\extensions'.

    .PARAMETER DriverName
    Name the driver is registered under in ODBC. Default 'DuckDB Driver'. Change it only to keep two driver versions side by side.

    .EXAMPLE
    New-DuckDbS3Secret -Region us-east-1

    Name            : aws_s3
    Type            : s3
    Provider        : credential_chain
    Scope           :
    SecretDirectory : C:\duckdb\secrets

    On EC2: use the instance role for every bucket.

    .EXAMPLE
    New-DuckDbS3Secret -Name reports -Credential (Get-Credential) -Region eu-west-1 -Scope 's3://reports-bucket/'

    Name            : reports
    Type            : s3
    Provider        : config
    Scope           : s3://reports-bucket/
    SecretDirectory : C:\duckdb\secrets

    Static keys that apply to one bucket only. Enter the access key ID as the user name and the secret access key as the password.

    .EXAMPLE
    New-DuckDbS3Secret -Name instance_role -Chain instance -RefreshAuto -Region us-east-1

    Use only the EC2 instance metadata provider, and refresh the temporary credentials automatically.

    .EXAMPLE
    Invoke-DuckDbLinkedServerQuery -TrustServerCertificate -Query "SELECT name, provider, scope::VARCHAR AS scope FROM duckdb_secrets() WHERE persistent"

    name    provider scope
    ----    -------- -----
    reports config   ['s3://reports-bucket/']

    Confirm that SQL Server can see the secret. Key values are never returned.

    .OUTPUTS
    An object with Name, Type, Provider, Scope and SecretDirectory. The key values are not returned.

    .NOTES
    Needs write access to the secrets folder, which after Grant-DuckDbServiceAccess means an elevated session. The credential-chain mode could not be exercised on EC2 during development; the static-key mode was tested end to end.

    .LINK
    Remove-DuckDbSecret

    .LINK
    Grant-DuckDbServiceAccess

    .LINK
    Install-DuckDbExtension
    #>
    [CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Chain')]
    param(
        [ValidatePattern('^[A-Za-z_][A-Za-z0-9_]*$')][string]$Name = 'aws_s3',
        [Parameter(ParameterSetName = 'Static', Mandatory)][pscredential]$Credential,
        [Parameter(ParameterSetName = 'Chain')][ValidatePattern('^[a-z_;]+$')][string]$Chain,
        [Parameter(ParameterSetName = 'Chain')][switch]$RefreshAuto,
        [ValidatePattern('^[a-z0-9-]+$')][string]$Region,
        [string]$Scope,
        [string]$Endpoint,
        [string]$InstallPath = 'C:\duckdb',
        [string]$SecretDirectory,
        [string]$ExtensionDirectory,
        [ValidatePattern('^[^{};=]+$')][string]$DriverName = 'DuckDB Driver'
    )
    if (-not $SecretDirectory)    { $SecretDirectory    = Join-Path $InstallPath 'secrets' }
    if (-not $ExtensionDirectory) { $ExtensionDirectory = Join-Path $InstallPath 'extensions' }
    if (-not (Test-Path -LiteralPath $SecretDirectory)) {
        New-Item -ItemType Directory -Path $SecretDirectory -Force | Out-Null
    }

    $options = @('TYPE s3')
    if ($PSCmdlet.ParameterSetName -eq 'Static') {
        $options += "KEY_ID '$(ConvertTo-SqlLiteral $Credential.UserName)'"
        $options += "SECRET '$(ConvertTo-SqlLiteral $Credential.GetNetworkCredential().Password)'"
    } else {
        $options += 'PROVIDER credential_chain'
        if ($Chain)       { $options += "CHAIN '$Chain'" }
        if ($RefreshAuto) { $options += 'REFRESH auto' }
    }
    if ($Region)   { $options += "REGION '$Region'" }
    if ($Scope)    { $options += "SCOPE '$(ConvertTo-SqlLiteral $Scope)'" }
    if ($Endpoint) { $options += "ENDPOINT '$(ConvertTo-SqlLiteral $Endpoint)'" }
    $sql = "CREATE OR REPLACE PERSISTENT SECRET $Name ($($options -join ', '))"

    $connStr = New-DuckDbConnectionString -DriverName $DriverName -Setting @{
        extension_directory          = $ExtensionDirectory
        secret_directory             = $SecretDirectory
        autoinstall_known_extensions = 'false'
        autoload_known_extensions    = 'true'
    }
    if ($PSCmdlet.ShouldProcess("$SecretDirectory\$Name", 'Create persistent DuckDB S3 secret')) {
        Invoke-OdbcInternal -ConnectionString $connStr -Query $sql -Mode NonQuery
        [pscustomobject]@{
            Name            = $Name
            Type            = 's3'
            Provider        = if ($PSCmdlet.ParameterSetName -eq 'Static') { 'config' } else { 'credential_chain' }
            Scope           = $Scope
            SecretDirectory = $SecretDirectory
        }
    }
}

function Remove-DuckDbSecret {
    <#
    .SYNOPSIS
    Deletes a persistent DuckDB secret from the secrets folder.

    .DESCRIPTION
    Runs DROP PERSISTENT SECRET IF EXISTS. Does nothing if no secret has that name.

    SQL Server keeps the DuckDB instance it has already opened, so a secret that instance has
    loaded may stay usable until the SQL Server service restarts.

    .PARAMETER Name
    Name of the secret to delete.

    .PARAMETER InstallPath
    Install folder; the secrets folder defaults to a subfolder of it. Default 'C:\duckdb'.

    .PARAMETER SecretDirectory
    Folder the secret is stored in. Default '<InstallPath>\secrets'.

    .PARAMETER DriverName
    Name the driver is registered under in ODBC. Default 'DuckDB Driver'. Change it only to keep two driver versions side by side.

    .EXAMPLE
    Remove-DuckDbSecret -Name reports

    Delete one secret.

    .EXAMPLE
    Remove-DuckDbSecret -Name aws_s3 -WhatIf

    Show what would be deleted.

    .EXAMPLE
    Invoke-DuckDbQuery -DsnName DuckDB -Query 'SELECT name FROM duckdb_secrets() WHERE persistent' | ForEach-Object { Remove-DuckDbSecret -Name $_.name }

    Delete every persistent secret the DSN can see.

    .OUTPUTS
    None.

    .NOTES
    Needs write access to the secrets folder.

    .LINK
    New-DuckDbS3Secret
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][ValidatePattern('^[A-Za-z_][A-Za-z0-9_]*$')][string]$Name,
        [string]$InstallPath = 'C:\duckdb',
        [string]$SecretDirectory,
        [ValidatePattern('^[^{};=]+$')][string]$DriverName = 'DuckDB Driver'
    )
    if (-not $SecretDirectory) { $SecretDirectory = Join-Path $InstallPath 'secrets' }
    $connStr = New-DuckDbConnectionString -DriverName $DriverName -Setting @{ secret_directory = $SecretDirectory }
    if ($PSCmdlet.ShouldProcess("$SecretDirectory\$Name", 'Drop persistent DuckDB secret')) {
        Invoke-OdbcInternal -ConnectionString $connStr -Query "DROP PERSISTENT SECRET IF EXISTS $Name" -Mode NonQuery
    }
}
