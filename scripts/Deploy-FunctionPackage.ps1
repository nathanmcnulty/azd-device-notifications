#Requires -Version 7.6

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'Tenant.Guards.psm1') -Force
foreach ($name in @('AZURE_SUBSCRIPTION_ID', 'AZURE_RESOURCE_GROUP', 'AZURE_FUNCTION_APP_NAME')) {
    [void](Get-AzdEnvironmentValue $name)
    if (-not [Environment]::GetEnvironmentVariable($name)) { throw "$name is required to deploy the Function package." }
}
Assert-AzdTenantContext
$target = Get-AzdFunctionTarget

$packageRoot = Join-Path (Split-Path $PSScriptRoot -Parent) 'function-package'
$requiredFiles = @(
    'host.json',
    'index.cjs',
    'index.cjs.LEGAL.txt',
    'package.json',
    'THIRD-PARTY-NOTICES.txt',
    'UNLICENSE.txt'
)
foreach ($file in $requiredFiles) {
    if (-not (Test-Path -LiteralPath (Join-Path $packageRoot $file) -PathType Leaf)) {
        throw "The repository deployment artifact is incomplete: function-package/$file is missing."
    }
}

$submissionId = [guid]::NewGuid().ToString('N')
$archivePath = Join-Path ([IO.Path]::GetTempPath()) "device-notifications-$submissionId.zip"
$receiptDirectory = Join-Path (Split-Path -Parent $packageRoot) 'reports/deployment-submissions'
New-Item -ItemType Directory -Path $receiptDirectory -Force | Out-Null
$receiptPath = Join-Path $receiptDirectory "$submissionId.json"
$pendingReceiptPath = "$receiptPath.tmp"
try {
    Compress-Archive -LiteralPath ($requiredFiles | ForEach-Object { Join-Path $packageRoot $_ }) `
        -DestinationPath $archivePath -CompressionLevel Optimal
    $submittedHash = (Get-FileHash -LiteralPath $archivePath -Algorithm SHA256).Hash.ToLowerInvariant()

    Write-Host 'Deploying the reviewed Function package included with this repository (remote build disabled)...'
    & az functionapp deployment source config-zip --subscription $env:AZURE_SUBSCRIPTION_ID `
        --resource-group $env:AZURE_RESOURCE_GROUP --name $env:AZURE_FUNCTION_APP_NAME `
        --src $archivePath --build-remote false --only-show-errors
    if ($LASTEXITCODE -ne 0) { throw 'Azure Function package deployment failed.' }

    [ordered]@{
        functionResourceId = $target.id
        submittedSha256 = $submittedHash
        uploadCompletedAtUtc = [DateTimeOffset]::UtcNow.ToString('o')
    } | ConvertTo-Json | Set-Content -LiteralPath $pendingReceiptPath -Encoding utf8
    Move-Item -LiteralPath $pendingReceiptPath -Destination $receiptPath
    Write-Host "Submitted Function ZIP SHA-256: $submittedHash"
}
finally {
    if (Test-Path -LiteralPath $archivePath) { Remove-Item -LiteralPath $archivePath -Force }
    if (Test-Path -LiteralPath $pendingReceiptPath) { Remove-Item -LiteralPath $pendingReceiptPath -Force }
}
