#Requires -Version 7.6

[CmdletBinding(SupportsShouldProcess)]
param(
    [switch] $AllowUntestedDestination
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Tenant.Guards.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Configuration.Validation.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Exchange.Management.psm1') -Force
foreach ($name in @('AZURE_SUBSCRIPTION_ID', 'AZURE_TENANT_ID', 'AZURE_RESOURCE_GROUP', 'AZURE_FUNCTION_APP_NAME',
        'DEVICE_NOTIFICATION_ROUTING_JSON', 'TEAMS_ADMIN_WEBHOOK_URL', 'ADMIN_EMAIL_RECIPIENTS', 'EMAIL_SENDER_UPN',
        'ENTRA_POLL_SCHEDULE', 'INTUNE_POLL_SCHEDULE', 'ENROLLMENT_LOOKBACK_HOURS', 'ENTRA_AUDIT_OVERLAP_MINUTES',
        'DEVICE_NOTIFICATION_TENANT_WIDE_CONFIRMED', 'DEVICE_NOTIFICATION_EXCHANGE_CONFIGURED',
        'DEVICE_NOTIFICATION_EXCHANGE_INTENT_STATUS', 'DEVICE_NOTIFICATION_EXCHANGE_ADMIN_UPN',
        'DEVICE_NOTIFICATION_EXCHANGE_TENANT_ID', 'DEVICE_NOTIFICATION_EXCHANGE_SENDER_UPN',
        'DEVICE_NOTIFICATION_EXCHANGE_WORKLOAD_CLIENT_ID', 'DEVICE_NOTIFICATION_EXCHANGE_WORKLOAD_PRINCIPAL_ID',
        'DEVICE_NOTIFICATION_ONBOARDING_STATUS', 'DEVICE_NOTIFICATION_DELIVERY_TESTED', 'DEVICE_NOTIFICATION_DELIVERY_TEST_FINGERPRINT',
        'AZURE_WORKLOAD_CLIENT_ID')) {
    [void](Get-AzdEnvironmentValue $name)
}
Assert-AzdTenantContext
Get-AzdFunctionTarget | Out-Null
$configuration = Get-NotificationConfiguration -RoutingJson $env:DEVICE_NOTIFICATION_ROUTING_JSON `
    -TeamsWebhookUrl $env:TEAMS_ADMIN_WEBHOOK_URL -AdminEmailRecipients $env:ADMIN_EMAIL_RECIPIENTS `
    -EmailSenderUpn $env:EMAIL_SENDER_UPN -EntraPollSchedule $env:ENTRA_POLL_SCHEDULE `
    -IntunePollSchedule $env:INTUNE_POLL_SCHEDULE -EnrollmentLookbackHours $env:ENROLLMENT_LOOKBACK_HOURS `
    -AuditOverlapMinutes $env:ENTRA_AUDIT_OVERLAP_MINUTES
$userCount = @($configuration.Routing.monitoredUserIds).Count
$groupCount = @($configuration.Routing.monitoredGroupIds).Count
$tenantWide = $userCount -eq 0 -and $groupCount -eq 0
if ($tenantWide -and $env:DEVICE_NOTIFICATION_TENANT_WIDE_CONFIRMED -ne 'true') { throw 'Tenant-wide collection was not explicitly confirmed.' }
if ($configuration.UsesEmail) {
    if ($env:DEVICE_NOTIFICATION_EXCHANGE_CONFIGURED -ne 'true' -or $env:DEVICE_NOTIFICATION_EXCHANGE_INTENT_STATUS -ne 'complete') {
        throw 'Email is routed but exact Exchange Application RBAC setup is not recorded as complete.'
    }
    Assert-RecordedExchangeBinding `
        -RecordedClientId $env:DEVICE_NOTIFICATION_EXCHANGE_WORKLOAD_CLIENT_ID `
        -RecordedPrincipalId $env:DEVICE_NOTIFICATION_EXCHANGE_WORKLOAD_PRINCIPAL_ID `
        -RecordedAdminUpn $env:DEVICE_NOTIFICATION_EXCHANGE_ADMIN_UPN `
        -RecordedTenantId $env:DEVICE_NOTIFICATION_EXCHANGE_TENANT_ID `
        -RecordedSenderMailbox $env:DEVICE_NOTIFICATION_EXCHANGE_SENDER_UPN `
        -ExpectedClientId $env:AZURE_WORKLOAD_CLIENT_ID -ExpectedPrincipalId $env:AZURE_WORKLOAD_PRINCIPAL_ID `
        -ExpectedAdminUpn $env:DEVICE_NOTIFICATION_EXCHANGE_ADMIN_UPN -ExpectedTenantId $env:AZURE_TENANT_ID `
        -ExpectedSenderMailbox $env:EMAIL_SENDER_UPN -RequireRecorded
}

Write-Host 'Collection enablement review:'
Write-Host "  Tenant: $($env:AZURE_TENANT_ID)"
Write-Host "  Subscription: $($env:AZURE_SUBSCRIPTION_ID)"
Write-Host "  Scope: $(if ($tenantWide) { 'ALL USERS' } else { "selected users $userCount, groups $groupCount" })"
Write-Host "  Enrollment: $(if ([int]$env:ENROLLMENT_LOOKBACK_HOURS -eq 0) { 'baseline only' } else { "backfill $($env:ENROLLMENT_LOOKBACK_HOURS) hours" })"
Write-Host "  Routes: $($configuration.EnabledRouteCount)"
$expectedFingerprint = Get-NotificationDeliveryFingerprint -RoutingJson $env:DEVICE_NOTIFICATION_ROUTING_JSON `
    -TeamsWebhookUrl $env:TEAMS_ADMIN_WEBHOOK_URL -AdminEmailRecipients $env:ADMIN_EMAIL_RECIPIENTS `
    -EmailSenderUpn $env:EMAIL_SENDER_UPN -FunctionAppName $env:AZURE_FUNCTION_APP_NAME -WorkloadClientId $env:AZURE_WORKLOAD_CLIENT_ID
$proofValid = $env:DEVICE_NOTIFICATION_DELIVERY_TESTED -eq 'true' -and $env:DEVICE_NOTIFICATION_DELIVERY_TEST_FINGERPRINT -ceq $expectedFingerprint
if (-not $proofValid -and -not $AllowUntestedDestination) {
    throw 'Current delivery configuration has not passed Test-Deployment.ps1 -TestDelivery. Collection remains paused.'
}
if (-not $proofValid) { Write-Warning 'OVERRIDE: collection will start without proof that every configured destination can deliver. Events can be permanently missed.' }
$expected = if ($tenantWide) { 'ENABLE ALL USERS' } else { 'ENABLE SELECTED SCOPE' }
if ($env:AZD_NON_INTERACTIVE -eq 'true' -or $env:CI -eq 'true') {
    if ($env:DEVICE_NOTIFICATION_ENABLE_CONFIRMATION -cne $expected) { throw "Noninteractive enablement requires DEVICE_NOTIFICATION_ENABLE_CONFIRMATION='$expected'." }
} elseif ((Read-Host "Type $expected after reviewing scope and backfill").Trim() -cne $expected) {
    throw 'Collection enablement was not confirmed.'
}
if ($AllowUntestedDestination -and ($env:AZD_NON_INTERACTIVE -ne 'true' -and $env:CI -ne 'true') -and
    (Read-Host 'Type ENABLE WITHOUT DELIVERY PROOF to accept possible notification loss').Trim() -cne 'ENABLE WITHOUT DELIVERY PROOF') {
    throw 'Untested destination override was not confirmed.'
}

function Get-LiveCollectionSetting {
    param([string[]] $TargetArguments)

    $value = & az functionapp config appsettings list @TargetArguments `
        --query "[?name=='DEVICE_NOTIFICATION_COLLECTION_ENABLED'].value | [0]" --only-show-errors -o tsv
    if ($LASTEXITCODE -ne 0 -or ($value -isnot [string]) -or $value -notin @('true', 'false')) {
        throw 'Unable to read an explicit live collection setting on the Function App.'
    }
    return $value
}

function Read-CollectionBookkeepingValue {
    param([string] $Name)

    try { Get-AzdEnvironmentValue $Name -Authoritative }
    catch { return $null }
}

if ($PSCmdlet.ShouldProcess($env:AZURE_FUNCTION_APP_NAME, 'Enable device notification collection')) {
    $targetArguments = @('--subscription', $env:AZURE_SUBSCRIPTION_ID, '--resource-group', $env:AZURE_RESOURCE_GROUP,
        '--name', $env:AZURE_FUNCTION_APP_NAME)
    $priorSetting = Get-LiveCollectionSetting -TargetArguments $targetArguments
    $desiredBookkeeping = [ordered]@{
        DEVICE_NOTIFICATION_ONBOARDING_STATUS = 'enabled-awaiting-live-event-validation'
        DEVICE_NOTIFICATION_COLLECTION_ENABLED = 'true'
    }
    $priorBookkeeping = @{}
    foreach ($name in $desiredBookkeeping.Keys) {
        $priorBookkeeping[$name] = Read-CollectionBookkeepingValue $name
    }
    if ($priorBookkeeping.DEVICE_NOTIFICATION_COLLECTION_ENABLED -notin @('true', 'false')) {
        throw 'Unable to read the prior azd DEVICE_NOTIFICATION_COLLECTION_ENABLED value. Confirm the selected azd environment has an explicit collection setting before retrying.'
    }

    $actual = $priorSetting
    $attemptedBookkeeping = [System.Collections.Generic.List[string]]::new()
    try {
        if ($priorSetting -eq 'false') {
            # A failed write may still have applied. Treat the live value as unknown until readback.
            $actual = $null
            $failure = 'The Function App enablement write failed.'
            & az functionapp config appsettings set @targetArguments `
                --settings DEVICE_NOTIFICATION_COLLECTION_ENABLED=true --only-show-errors | Out-Null
            if ($LASTEXITCODE -ne 0) { throw $failure }
            $failure = 'The Function App enablement readback did not verify true.'
            $actual = Get-LiveCollectionSetting -TargetArguments $targetArguments
            if ($actual -ne 'true') { throw $failure }
        }

        # Provisioning consumes the azd collection flag. Record and verify onboarding first.
        foreach ($name in $desiredBookkeeping.Keys) {
            $failure = "Unable to write azd bookkeeping value '$name'."
            $attemptedBookkeeping.Add($name)
            Set-AzdEnvironmentValue $name $desiredBookkeeping[$name]
            $failure = "Unable to verify azd bookkeeping value '$name'."
            if ((Read-CollectionBookkeepingValue $name) -cne $desiredBookkeeping[$name]) { throw $failure }
        }
    }
    catch {
        $unresolvedBookkeeping = [System.Collections.Generic.List[string]]::new()
        # Restore the deployment flag first if persistence may have changed it.
        for ($index = $attemptedBookkeeping.Count - 1; $index -ge 0; $index--) {
            $name = $attemptedBookkeeping[$index]
            $priorValue = $priorBookkeeping[$name]
            $recordedValue = Read-CollectionBookkeepingValue $name
            if ($null -eq $priorValue) {
                $unresolvedBookkeeping.Add($name)
            } elseif ($recordedValue -cne $priorValue) {
                $restored = $false
                try {
                    Set-AzdEnvironmentValue $name $priorValue
                    $restored = $true
                }
                catch { $restored = $false }
                $readback = Read-CollectionBookkeepingValue $name
                if (-not $restored -or $readback -cne $priorValue) { $unresolvedBookkeeping.Add($name) }
            }
        }

        if ($null -eq $actual) {
            try { $actual = Get-LiveCollectionSetting -TargetArguments $targetArguments }
            catch { $actual = $null }
        }
        if ($priorSetting -eq 'true') {
            $liveState = 'The previously enabled Function setting was preserved.'
        } elseif ($actual -eq $priorSetting) {
            $liveState = 'Readback confirmed that the live Function setting is still paused.'
        } else {
            $restoreSucceeded = $false
            try {
                # One compensating write to the known prior value, followed by an independent readback.
                & az functionapp config appsettings set @targetArguments `
                    --settings "DEVICE_NOTIFICATION_COLLECTION_ENABLED=$priorSetting" --only-show-errors | Out-Null
                $restoreSucceeded = $LASTEXITCODE -eq 0
            }
            catch { $restoreSucceeded = $false }
            $restoredSetting = 'unavailable'
            try { $restoredSetting = Get-LiveCollectionSetting -TargetArguments $targetArguments }
            catch { $restoredSetting = 'unavailable' }
            if ($restoreSucceeded -and $restoredSetting -eq $priorSetting) {
                $liveState = 'The live Function setting was restored and verified as paused.'
            } else {
                $liveState = "The live Function setting is unresolved (restore command succeeded: $restoreSucceeded, readback: $restoredSetting). Inspect the Function setting before retrying."
            }
        }

        if ($unresolvedBookkeeping.Count -gt 0) {
            $names = $unresolvedBookkeeping -join ', '
            throw "$failure $liveState azd bookkeeping is unresolved for $names. Reconcile the selected azd environment before retrying or provisioning."
        }
        if ($attemptedBookkeeping.Count -gt 0) {
            throw "$failure $liveState The attempted azd bookkeeping values were verified at their prior values."
        }
        throw "$failure $liveState"
    }
    Write-Host 'Collection is ENABLED. Trigger a real Graph-backed event for every selected delivery path; monitor the poison queue and Function logs.'
}
