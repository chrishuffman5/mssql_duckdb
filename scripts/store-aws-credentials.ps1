# scripts/store-aws-credentials.ps1
# Run once to store AWS credentials in the vault.
# Credentials are never written to disk in plain text.

param(
    [Parameter(Mandatory)][string]$AccessKeyId,
    [Parameter(Mandatory)][SecureString]$SecretAccessKey,
    [string]$Region    = 'us-east-1',
    [string]$VaultName = 'LocalVault'
)

Set-Secret -Name 'AWS_ACCESS_KEY_ID'     -Secret $AccessKeyId     -Vault $VaultName
Set-Secret -Name 'AWS_SECRET_ACCESS_KEY' -Secret $SecretAccessKey -Vault $VaultName
Set-Secret -Name 'AWS_REGION'            -Secret $Region          -Vault $VaultName

Write-Host "AWS credentials stored in vault '$VaultName'."
Get-SecretInfo -Vault $VaultName | Format-Table
