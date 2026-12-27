#Requires -Version 7.6
<#
.SYNOPSIS
List or bind an independently managed workspace for Application Insights.
Based on the Reference 4d24e55 workspace selector.
#>
[CmdletBinding(DefaultParameterSetName = 'Select')]
param(
    [Parameter(Mandatory)]
    [ValidateScript({
        $_ -cmatch '\A[A-Za-z0-9_.()-]{1,64}\z' -and $_ -notmatch '\A\.+\z' -and
            -not ($IsWindows -and ($_.EndsWith('.') -or
                $_ -match '\A(?:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|\z)'))
    }, ErrorMessage = 'Specify a valid azd environment name.')]
    [string] $Environment,
    [Parameter(ParameterSetName = 'Select')][string] $ResourceId,
    [Parameter(ParameterSetName = 'Select')][switch] $Apply,
    [Parameter(Mandatory, ParameterSetName = 'Validate')][switch] $ValidateSaved
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$projectRoot = Split-Path -Parent $PSScriptRoot

$workspaceKey = 'AZD_MONITOR_WORKSPACE_RESOURCE_ID'
$locationKey = 'AZD_MONITOR_WORKSPACE_LOCATION'

function Get-Setting([string] $Key, [switch] $Optional) {
    $value = azd -C $projectRoot env get-value $Key -e $Environment --no-prompt 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $value) {
        if ($Optional) { return '' }
        throw "Missing $Key in the selected environment."
    }
    return "$value".Trim()
}

if ($ValidateSaved) {
    $ResourceId = Get-Setting $workspaceKey -Optional
    $savedLocation = Get-Setting $locationKey -Optional
    foreach ($pair in @(@($workspaceKey, $ResourceId), @($locationKey, $savedLocation))) {
        $inherited = [Environment]::GetEnvironmentVariable($pair[0])
        if ($inherited -and $inherited -ne $pair[1]) {
            throw "Remove the process override for $($pair[0]) and use the saved azd environment."
        }
    }
    if (-not $ResourceId -and -not $savedLocation) { return }
    if (-not $ResourceId -or -not $savedLocation) {
        throw "Set or clear both $workspaceKey and $locationKey in the selected azd environment."
    }
}

$subscription = [guid](Get-Setting AZURE_SUBSCRIPTION_ID)
$kind = 'Microsoft.OperationalInsights/workspaces'
if (-not $ResourceId) {
    if ($Apply) { throw 'Select an explicit workspace resource ID to apply.' }
    $rows = az resource list --subscription "$subscription" --resource-type $kind --query '[].{id:id,location:location,solution:tags.solution}' -o json --only-show-errors
    if ($LASTEXITCODE -ne 0) { throw 'Workspace listing failed. Supply an accessible resource ID directly.' }
    $rows | ConvertFrom-Json
    return
}

if ($ResourceId -notmatch "^/subscriptions/$subscription/resourceGroups/([^/]+)/providers/Microsoft\.OperationalInsights/workspaces/[A-Za-z0-9-]+$") {
    throw 'Choose a workspace in the selected subscription.'
}
$group = $Matches[1]
$targetGroup = "rg-$Environment"
if ($targetGroup -eq $group) { throw 'The deployment group cannot own the shared workspace.' }
$groupInfo = az group show --name $group --subscription "$subscription" --query '{environment:tags."azd-env-name"}' -o json --only-show-errors
if ($LASTEXITCODE -ne 0) { throw 'Cannot verify workspace resource group.' }
$groupMetadata = $groupInfo | ConvertFrom-Json -AsHashtable
if ($null -eq $groupMetadata -or -not $groupMetadata.Contains('environment')) {
    throw 'Cannot verify workspace resource group.'
}
if ($null -ne $groupMetadata.environment) { throw 'Choose an independently managed group outside azd teardown.' }
$raw = az resource show --ids $ResourceId --subscription "$subscription" --query '{id:id,location:location,state:properties.provisioningState}' -o json --only-show-errors
if ($LASTEXITCODE -ne 0) { throw 'Cannot read the selected workspace.' }
$workspace = $raw | ConvertFrom-Json
if ($workspace.id -ne $ResourceId -or $workspace.state -ne 'Succeeded' -or $workspace.location -notmatch '^[a-zA-Z0-9]+$') {
    throw 'Workspace identity, provisioning or location could not be validated.'
}
$deploymentLocation = Get-Setting AZURE_LOCATION
if ($workspace.location -ne $deploymentLocation) {
    throw "Choose a workspace in the deployment region ($deploymentLocation)."
}
if ($ValidateSaved -and $workspace.location -ne $savedLocation) {
    throw 'The saved workspace region does not match the selected workspace. Preview the binding again.'
}
if ($Apply) {
    azd -C $projectRoot env set "$workspaceKey=$ResourceId" "$locationKey=$($workspace.location)" -e $Environment --no-prompt
    if ($LASTEXITCODE -ne 0) { throw 'Failed to save workspace settings.' }
}
$workspace
