#Requires -Version 7.6

[CmdletBinding(SupportsShouldProcess)]
param()

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'Tenant.Guards.psm1') -Force

function Test-GraphNotFound {
    param([Parameter(Mandatory)] $ErrorRecord)

    $exception = $ErrorRecord.Exception
    $candidates = @()
    foreach ($propertyName in @('ResponseStatusCode', 'StatusCode')) {
        $property = $exception.PSObject.Properties[$propertyName]
        if ($property) { $candidates += ,$property.Value }
    }
    $responseProperty = $exception.PSObject.Properties['Response']
    if ($responseProperty -and $responseProperty.Value) {
        $statusProperty = $responseProperty.Value.PSObject.Properties['StatusCode']
        if ($statusProperty) { $candidates += ,$statusProperty.Value }
    }
    if (-not $candidates.Count) { return $false }
    foreach ($candidate in $candidates) {
        if (($candidate -isnot [int] -and $candidate -isnot [Net.HttpStatusCode]) -or
            [int]$candidate -ne 404) { return $false }
    }
    return $true
}

function Invoke-GraphGetOrNull {
    param([Parameter(Mandatory)][string] $Uri)

    try {
        $result = Invoke-MgGraphRequest -Method GET -Uri $Uri -OutputType PSObject
        if ($null -eq $result -or $result.GetType() -ne [System.Management.Automation.PSCustomObject]) {
            throw 'Missing or invalid Graph response. Cleanup receipts were preserved.'
        }
        return $result
    }
    catch {
        if (Test-GraphNotFound $_) { return $null }
        throw
    }
}

function Wait-TeamsGraphResourceAbsent {
    param(
        [Parameter(Mandatory)][string] $Uri,
        [Parameter(Mandatory)][string] $Description,
        [Parameter(Mandatory)][string] $ExpectedId
    )

    for ($attempt = 1; $attempt -le 12; $attempt++) {
        $remaining = Invoke-GraphGetOrNull -Uri $Uri
        if ($null -eq $remaining) { return }
        if ($remaining.id -isnot [string] -or -not [string]::Equals($remaining.id, $ExpectedId, [StringComparison]::Ordinal)) {
            throw 'Unexpected resource during removal. Cleanup receipts were preserved.'
        }
        if ($attempt -lt 12) { Start-Sleep -Seconds 5 }
    }
    throw "$Description still exists after the delete request. Cleanup receipts were preserved."
}

$stateNames = @(
    'DEVICE_NOTIFICATION_TEAMS_ADMIN_UPN',
    'DEVICE_NOTIFICATION_TEAMS_TENANT_ID',
    'DEVICE_NOTIFICATION_TEAMS_USER_UPN',
    'DEVICE_NOTIFICATION_TEAMS_USER_ID',
    'DEVICE_NOTIFICATION_TEAMS_WORKLOAD_CLIENT_ID',
    'DEVICE_NOTIFICATION_TEAMS_PACKAGE_VERSION',
    'DEVICE_NOTIFICATION_TEAMS_PACKAGE_SHA256',
    'DEVICE_NOTIFICATION_TEAMS_PACKAGE_HASH_FORMAT',
    'DEVICE_NOTIFICATION_TEAMS_CATALOG_APP_ID',
    'DEVICE_NOTIFICATION_TEAMS_CATALOG_OWNERSHIP',
    'DEVICE_NOTIFICATION_TEAMS_CATALOG_UPDATE_STATUS',
    'DEVICE_NOTIFICATION_TEAMS_AVAILABILITY_OWNERSHIP',
    'DEVICE_NOTIFICATION_TEAMS_INSTALLATION_ID',
    'DEVICE_NOTIFICATION_TEAMS_INSTALL_OWNERSHIP'
)
foreach ($name in @('AZURE_TENANT_ID', 'AZURE_WORKLOAD_CLIENT_ID') + $stateNames) {
    [void](Get-AzdEnvironmentValue $name -Authoritative)
}

$ownershipNames = @(
    'DEVICE_NOTIFICATION_TEAMS_CATALOG_OWNERSHIP',
    'DEVICE_NOTIFICATION_TEAMS_AVAILABILITY_OWNERSHIP',
    'DEVICE_NOTIFICATION_TEAMS_INSTALL_OWNERSHIP'
)
foreach ($name in $ownershipNames) {
    $value = [Environment]::GetEnvironmentVariable($name)
    if ($value -and $value -notin @('create-pending', 'created', 'adopted')) {
        throw "Teams cleanup ownership state '$name' has unsupported value '$value'."
    }
}

$hasTeamsState = @($stateNames | Where-Object { [Environment]::GetEnvironmentVariable($_) }).Count -gt 0
if (-not $hasTeamsState) {
    Write-Host 'No recorded Teams personal-app intent requires cleanup.'
    return
}
if (($env:DEVICE_NOTIFICATION_TEAMS_CATALOG_APP_ID -and -not $env:DEVICE_NOTIFICATION_TEAMS_CATALOG_OWNERSHIP) -or
    ($env:DEVICE_NOTIFICATION_TEAMS_INSTALLATION_ID -and -not $env:DEVICE_NOTIFICATION_TEAMS_INSTALL_OWNERSHIP)) {
    throw 'Teams object IDs exist without ownership receipts. Refusing ambiguous tenant deletion.'
}
foreach ($name in @(
        'DEVICE_NOTIFICATION_TEAMS_ADMIN_UPN',
        'DEVICE_NOTIFICATION_TEAMS_TENANT_ID',
        'DEVICE_NOTIFICATION_TEAMS_USER_ID',
        'DEVICE_NOTIFICATION_TEAMS_WORKLOAD_CLIENT_ID',
        'DEVICE_NOTIFICATION_TEAMS_CATALOG_OWNERSHIP'
    )) {
    if (-not [Environment]::GetEnvironmentVariable($name)) {
        throw "Teams cleanup ownership state '$name' is missing. Refusing ambiguous tenant deletion."
    }
}
if ($env:DEVICE_NOTIFICATION_TEAMS_TENANT_ID -ine $env:AZURE_TENANT_ID -or
    $env:DEVICE_NOTIFICATION_TEAMS_WORKLOAD_CLIENT_ID -ine $env:AZURE_WORKLOAD_CLIENT_ID) {
    throw 'Recorded Teams app state does not match the exact deployed tenant and workload identity.'
}
Import-Module (Join-Path $PSScriptRoot 'Toolchain.Requirements.psm1') -Force
Import-AzdGraphAuthenticationModule
$requiredScopes = @('AppCatalog.ReadWrite.All', 'TeamsAppInstallation.ReadWriteForUser')
Connect-MgGraph -TenantId $env:AZURE_TENANT_ID -Scopes $requiredScopes -ContextScope Process -NoWelcome
$context = Get-MgContext
if (-not $context -or $context.TenantId -ine $env:AZURE_TENANT_ID -or
    [string]$context.Account -ine $env:DEVICE_NOTIFICATION_TEAMS_ADMIN_UPN) {
    throw 'Microsoft Graph is not connected as the recorded administrator in the exact deployment tenant.'
}
foreach ($scope in $requiredScopes) {
    if ($scope -notin @($context.Scopes)) { throw "Microsoft Graph scope '$scope' was not granted." }
}

$targetUserId = [uri]::EscapeDataString($env:DEVICE_NOTIFICATION_TEAMS_USER_ID)

. (Join-Path $PSScriptRoot 'Teams.PersonalInstallation.ps1')

$catalogOwnership = $env:DEVICE_NOTIFICATION_TEAMS_CATALOG_OWNERSHIP
$catalogApp = $null
if ($env:DEVICE_NOTIFICATION_TEAMS_CATALOG_APP_ID) {
    $catalogApp = Invoke-GraphGetOrNull `
        -Uri "/v1.0/appCatalogs/teamsApps/$($env:DEVICE_NOTIFICATION_TEAMS_CATALOG_APP_ID)?`$select=id,externalId,distributionMethod"
} elseif ($catalogOwnership -eq 'create-pending') {
    $encodedFilter = [uri]::EscapeDataString("externalId eq '$($env:AZURE_WORKLOAD_CLIENT_ID)'")
    $response = Invoke-MgGraphRequest -Method GET `
        -Uri "/v1.0/appCatalogs/teamsApps?`$filter=$encodedFilter&`$select=id,externalId,distributionMethod" `
        -OutputType PSObject
    $catalogMatches = @($response.value)
    if ($catalogMatches.Count -gt 1) { throw 'More than one catalog app matches the recorded workload identity.' }
    if ($catalogMatches.Count -eq 1) { $catalogApp = $catalogMatches[0] }
} else {
    throw "Catalog ownership '$catalogOwnership' requires a recorded catalog app ID."
}
if ($null -ne $catalogApp -and ($catalogApp.id -isnot [string] -or [string]::IsNullOrWhiteSpace($catalogApp.id) -or
        $catalogApp.externalId -isnot [string] -or $catalogApp.externalId -ine $env:AZURE_WORKLOAD_CLIENT_ID -or
        $catalogApp.distributionMethod -isnot [string] -or $catalogApp.distributionMethod -ine 'organization')) {
    throw 'The recorded catalog app does not resolve to the exact deployed organization app.'
}
$catalogId = $env:DEVICE_NOTIFICATION_TEAMS_CATALOG_APP_ID
if ($catalogApp -and $catalogId -and -not [string]::Equals($catalogApp.id, $catalogId, [StringComparison]::Ordinal)) {
    throw 'The resolved catalog app ID does not match the recorded catalog app ID.'
}

$installOwnership = $env:DEVICE_NOTIFICATION_TEAMS_INSTALL_OWNERSHIP
$installation = $null
if ($installOwnership) {
    $installationId = $env:DEVICE_NOTIFICATION_TEAMS_INSTALLATION_ID
    if ($installOwnership -eq 'create-pending') {
        throw 'Pending personal installation is not proof of creation. Verify ownership before cleanup. Receipts were preserved.'
    }
    if ($installOwnership -cnotin @('created', 'adopted') -or
        [string]::IsNullOrWhiteSpace($installationId) -or $installationId -in @('.', '..') -or
        [string]::IsNullOrWhiteSpace($catalogId)) {
        throw 'Personal cleanup requires a recorded ownership, installation ID and catalog ID.'
    }

    # Discovery can veto deletion, never choose its target.
    $installationUri = "/v1.0/users/$targetUserId/teamwork/installedApps/$([uri]::EscapeDataString($installationId))"
    $listed = Get-TeamsPersonalInstallation $targetUserId $catalogId
    $installation = Invoke-GraphGetOrNull -Uri "${installationUri}?`$expand=teamsApp"
    if ($null -ne $listed -or $null -ne $installation) {
        Assert-TeamsPersonalInstallation $listed $catalogId $installationId
        Assert-TeamsPersonalInstallation $installation $catalogId $installationId
    }
} elseif ($catalogApp -and $catalogOwnership -in @('create-pending', 'created') -and
    $null -ne (Get-TeamsPersonalInstallation $targetUserId $catalogApp.id)) {
    throw 'Cannot remove a catalog app with an unrecorded personal installation.'
}
if ($installation -and $installOwnership -eq 'adopted' -and
    $catalogOwnership -in @('create-pending', 'created')) {
    throw 'The catalog app cannot be removed while its recorded personal installation is adopted.'
}

if ($installation -and $installOwnership -ceq 'created') {
    if ($PSCmdlet.ShouldProcess($installation.id, 'Remove solution-owned personal Teams app installation')) {
        Invoke-MgGraphRequest -Method DELETE -Uri $installationUri | Out-Null
        Wait-TeamsGraphResourceAbsent -Uri $installationUri -ExpectedId $installationId -Description "Personal Teams app installation '$($installation.id)'"
        if ($null -ne (Get-TeamsPersonalInstallation $targetUserId $catalogId)) {
            throw 'A personal installation remains after deletion. Cleanup receipts were preserved.'
        }
    } elseif (-not $WhatIfPreference) {
        throw 'Personal installation removal was declined. Cleanup receipts were preserved.'
    }
}

if ($catalogApp -and $catalogOwnership -in @('create-pending', 'created')) {
    if ($PSCmdlet.ShouldProcess($catalogApp.id, 'Remove solution-owned Teams catalog app')) {
        $catalogUri = "/v1.0/appCatalogs/teamsApps/$($catalogApp.id)"
        Invoke-MgGraphRequest -Method DELETE -Uri $catalogUri | Out-Null
        Wait-TeamsGraphResourceAbsent -Uri $catalogUri -ExpectedId $catalogApp.id -Description "Teams catalog app '$($catalogApp.id)'"
    } elseif (-not $WhatIfPreference) {
        throw 'Catalog removal was declined. Cleanup receipts were preserved.'
    }
}

if (-not $WhatIfPreference) {
    foreach ($name in $stateNames) { Set-AzdEnvironmentValue $name '' }
    Write-Host 'Recorded solution-owned Teams personal-app objects are absent. Adopted objects were preserved.'
}
