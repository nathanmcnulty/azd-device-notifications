#Requires -Version 7.6

[CmdletBinding()]
param(
    [Parameter(Mandatory)][string] $TelemetryPath,
    [Parameter(Mandatory)][string] $DeploymentReportPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Assert-UniqueJsonMembers {
    param([System.Text.Json.JsonElement] $Element)

    switch ($Element.ValueKind) {
        'Object' {
            $names = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            foreach ($property in $Element.EnumerateObject()) {
                if (-not $names.Add($property.Name)) { throw 'Evidence contains duplicate JSON members.' }
                Assert-UniqueJsonMembers $property.Value
            }
        }
        'Array' {
            foreach ($child in $Element.EnumerateArray()) { Assert-UniqueJsonMembers $child }
        }
    }
}

function Assert-EvidenceObjectJson {
    param([string] $Json, [string] $Label)

    try {
        $document = [System.Text.Json.JsonDocument]::Parse($Json, [System.Text.Json.JsonDocumentOptions] @{ MaxDepth = 80 })
    }
    catch {
        throw "$Label must contain a readable JSON object."
    }
    try {
        if ($document.RootElement.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) {
            throw "$Label must contain a JSON object."
        }
        Assert-UniqueJsonMembers $document.RootElement
    }
    finally {
        $document.Dispose()
    }
}

function Read-EvidenceObject {
    param([string] $Path, [string] $Label)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @{} }
    try {
        $json = Get-Content -LiteralPath $Path -Raw
    }
    catch {
        throw "$Label must contain a readable JSON object."
    }
    Assert-EvidenceObjectJson $json $Label
    return ConvertFrom-Json -InputObject $json -AsHashtable -NoEnumerate -Depth 80 -DateKind String
}

$telemetry = Read-EvidenceObject $TelemetryPath 'Telemetry export'
$report = Read-EvidenceObject $DeploymentReportPath 'Deployment report'
$ordinal = [StringComparison]::Ordinal
$traces = $telemetry['traces']
$requests = $telemetry['requests']
$traceAvailable = $traces -is [array] -and $traces.Count -gt 0
$requestAvailable = $requests -is [array] -and $requests.Count -gt 0
$deliveryMarker = 'AZD_NOTIFICATION_DELIVERY_RESULT'
$deliverySchema = Join-Path $PSScriptRoot '../contracts/notifications/notification-delivery-result.schema.json'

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
        if ($message.StartsWith("$deliveryMarker ", $ordinal) -or [string]::Equals($message, $deliveryMarker, $ordinal)) {
            try {
                $resultJson = $message.Substring($deliveryMarker.Length)
                Assert-EvidenceObjectJson $resultJson 'Delivery result'
                if (-not (Test-Json -Json $resultJson -SchemaFile $deliverySchema -ErrorAction Stop)) {
                    throw 'Delivery result did not match the embedded notification contract.'
                }
                $traceCounts.deliveryResults++
            }
            catch {
                $traceAvailable = $false
            }
        }

        $invocation = [regex]::Match($message, "\A(Executing|Executed) 'Functions\.(dispatchDeviceNotification|testNotificationDelivery(?:ReceiptV1)?|pollDirectoryAudits|pollManagedDevices)'(?=\s|\z)")
        if (-not $invocation.Success) { continue }
        $starting = [string]::Equals($invocation.Groups[1].Value, 'Executing', $ordinal)
        switch -CaseSensitive ($invocation.Groups[2].Value) {
            'dispatchDeviceNotification' {
                if ($starting) { $traceCounts.dispatchStarts++ } else { $traceCounts.dispatchEnds++ }
            }
            { $_ -cin 'testNotificationDelivery', 'testNotificationDeliveryReceiptV1' } {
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
        if ($names -cmatch '\A(?:(?:Functions\.)?testNotificationDelivery(?:ReceiptV1)?|POST /api/test-notification-delivery(?:/receipt-v1)?)\z') {
            $requestCounts.syntheticRequests++
        }
    }
}

$checks = $report['checks']
$checksValid = $checks -is [array] -and $checks.Count -gt 0
$checksById = [System.Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
if ($checksValid) {
    foreach ($check in $checks) {
        if ($check -isnot [System.Collections.IDictionary] -or $check['id'] -isnot [string] -or
            $check['id'] -cnotmatch '\A[a-z][a-z0-9.-]+\z' -or $check['status'] -isnot [string] -or
            $check['status'] -cnotmatch '\A(?:planned|pass|fail|warning|info|skipped)\z' -or
            -not $checksById.TryAdd($check['id'], $check)) {
            $checksValid = $false
            break
        }
    }
}
$delivery = $null
$readiness = $null
[void] $checksById.TryGetValue('delivery.synthetic-notification', [ref] $delivery)
[void] $checksById.TryGetValue('runtime.collection-readiness', [ref] $readiness)
$verifyReport = $checksValid -and $report['reportType'] -is [string] -and
    [string]::Equals($report['reportType'], 'azdDeploymentValidation', $ordinal) -and
    $report['template'] -is [System.Collections.IDictionary] -and
    $report['template']['name'] -is [string] -and
    [string]::Equals($report['template']['name'], 'azd-device-notifications', $ordinal) -and
    $report['mode'] -is [string] -and
    [string]::Equals($report['mode'], 'verify', $ordinal)
$skipped = $verifyReport -and $null -ne $delivery -and [string]::Equals($delivery['status'], 'skipped', $ordinal)
$paused = $verifyReport -and $null -ne $readiness -and
    [string]::Equals($readiness['status'], 'warning', $ordinal) -and $readiness['actual'] -is [string] -and
    [string]::Equals($readiness['actual'], 'false', $ordinal)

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
