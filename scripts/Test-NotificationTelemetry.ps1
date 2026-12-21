#Requires -Version 7.6

[CmdletBinding()]
param(
    [Parameter(Mandatory)][string] $TelemetryPath,
    [Parameter(Mandatory)][string] $DeploymentReportPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Read-EvidenceObject {
    param([string] $Path, [string] $Label)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @{} }
    try {
        $value = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable -NoEnumerate -Depth 80
    }
    catch {
        throw "$Label must contain a readable JSON object."
    }
    if ($value -isnot [System.Collections.IDictionary]) {
        throw "$Label must contain a JSON object."
    }
    return $value
}

$telemetry = Read-EvidenceObject $TelemetryPath 'Telemetry export'
$report = Read-EvidenceObject $DeploymentReportPath 'Deployment report'
$ordinal = [StringComparison]::Ordinal
$traces = $telemetry['traces']
$requests = $telemetry['requests']
$traceAvailable = $traces -is [array] -and $traces.Count -gt 0
$requestAvailable = $requests -is [array] -and $requests.Count -gt 0

$traceCounts = [ordered]@{
    rows = 0
    dispatchMentions = 0
    syntheticMentions = 0
    dispatchStarts = 0
    dispatchEnds = 0
    syntheticStarts = 0
    syntheticEnds = 0
    timerStarts = 0
    deliveryResults = 0
}
if ($traces -is [array]) {
    foreach ($trace in $traces) {
        if ($trace -isnot [System.Collections.IDictionary] -or $trace['Message'] -isnot [string] -or
            [string]::IsNullOrWhiteSpace($trace['Message'])) {
            $traceAvailable = $false
            continue
        }
        $message = $trace['Message']
        $traceCounts.rows++
        if ($message.Contains('Functions.dispatchDeviceNotification', $ordinal)) { $traceCounts.dispatchMentions++ }
        if ($message.Contains('Functions.testNotificationDelivery', $ordinal)) { $traceCounts.syntheticMentions++ }
        if ($message.StartsWith('AZD_NOTIFICATION_DELIVERY_RESULT ', $ordinal)) { $traceCounts.deliveryResults++ }

        $invocation = [regex]::Match($message, "\A(Executing|Executed) 'Functions\.(dispatchDeviceNotification|testNotificationDelivery|pollDirectoryAudits|pollManagedDevices)'(?=\s|\z)")
        if (-not $invocation.Success) { continue }
        $starting = [string]::Equals($invocation.Groups[1].Value, 'Executing', $ordinal)
        switch -CaseSensitive ($invocation.Groups[2].Value) {
            'dispatchDeviceNotification' {
                if ($starting) { $traceCounts.dispatchStarts++ } else { $traceCounts.dispatchEnds++ }
            }
            'testNotificationDelivery' {
                if ($starting) { $traceCounts.syntheticStarts++ } else { $traceCounts.syntheticEnds++ }
            }
            default {
                if ($starting) { $traceCounts.timerStarts++ }
            }
        }
    }
}

$requestCounts = [ordered]@{ rows = 0; dispatchRequests = 0; syntheticRequests = 0 }
if ($requests -is [array]) {
    foreach ($request in $requests) {
        if ($request -isnot [System.Collections.IDictionary]) {
            $requestAvailable = $false
            continue
        }
        $fields = @($request['Name'], $request['OperationName'])
        $names = @($fields | Where-Object {
            $_ -is [string] -and -not [string]::IsNullOrWhiteSpace($_)
        })
        if ($names.Count -eq 0 -or @($fields | Where-Object { $null -ne $_ -and $_ -isnot [string] }).Count -gt 0) {
            $requestAvailable = $false
        }
        if ($names.Count -eq 0) { continue }
        $requestCounts.rows++
        if ($names -cmatch '\A(?:Functions\.)?dispatchDeviceNotification\z') { $requestCounts.dispatchRequests++ }
        if ($names -cmatch '\A(?:(?:Functions\.)?testNotificationDelivery|POST /api/test-notification-delivery)\z') {
            $requestCounts.syntheticRequests++
        }
    }
}

$checks = @($report['checks'] | Where-Object { $_ -is [System.Collections.IDictionary] })
$delivery = @($checks | Where-Object { [string]::Equals($_['id'], 'delivery.synthetic-notification', $ordinal) })
$readiness = @($checks | Where-Object { [string]::Equals($_['id'], 'runtime.collection-readiness', $ordinal) })
$verifyReport = $report['reportType'] -is [string] -and
    [string]::Equals($report['reportType'], 'azdDeploymentValidation', $ordinal) -and
    $report['template'] -is [System.Collections.IDictionary] -and
    $report['template']['name'] -is [string] -and
    [string]::Equals($report['template']['name'], 'azd-device-notifications', $ordinal) -and
    $report['mode'] -is [string] -and
    [string]::Equals($report['mode'], 'verify', $ordinal)
$skipped = $verifyReport -and $delivery.Count -eq 1 -and $delivery[0]['status'] -is [string] -and
    [string]::Equals($delivery[0]['status'], 'skipped', $ordinal)
$paused = $verifyReport -and $readiness.Count -eq 1 -and $readiness[0]['status'] -is [string] -and
    [string]::Equals($readiness[0]['status'], 'warning', $ordinal) -and $readiness[0]['actual'] -is [string] -and
    [string]::Equals($readiness[0]['actual'], 'false', $ordinal)

$activity = $traceCounts.dispatchStarts + $traceCounts.dispatchEnds + $traceCounts.syntheticStarts +
    $traceCounts.syntheticEnds + $traceCounts.deliveryResults + $requestCounts.dispatchRequests + $requestCounts.syntheticRequests
$status = if ($activity -gt 0) { 'activity-observed' }
    elseif ($traceAvailable -and $requestAvailable -and $skipped -and $paused) { 'no-activity-observed' }
    else { 'incomplete' }

[pscustomobject][ordered]@{
    status = $status
    tracesAvailable = $traceAvailable
    requestsAvailable = $requestAvailable
    collectionPaused = $paused
    syntheticDeliverySkipped = $skipped
    traces = [pscustomobject] $traceCounts
    requests = [pscustomobject] $requestCounts
}
