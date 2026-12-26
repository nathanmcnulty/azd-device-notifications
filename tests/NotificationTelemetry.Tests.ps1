BeforeAll {
    $script:telemetryTest = Join-Path $PSScriptRoot '../scripts/Test-NotificationTelemetry.ps1'
    $script:telemetryFixture = Join-Path $PSScriptRoot 'fixtures/paused-notification-telemetry.json'

    function Invoke-TelemetryFixture {
        $capture | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $telemetryPath
        $report | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $reportPath
        & $script:telemetryTest -TelemetryPath $telemetryPath -DeploymentReportPath $reportPath
    }

    function New-SkippedTelemetryResult {
        @{
            schemaVersion = '1.0'
            eventId = 'synthetic-private-value'
            eventType = 'entra.device.registered'
            correlationId = 'synthetic-correlation'
            idempotencyKey = 'a' * 64
            route = @{ id = 'admin-teams-workflow'; audience = 'admin'; transport = 'teams.workflowWebhook' }
            status = 'skipped'
            attempt = 0
            recordedAt = '2025-01-01T00:00:00Z'
            isTest = $true
            environment = @{ name = 'synthetic-fixture'; tenantId = '11111111-1111-4111-8111-111111111111' }
            evidence = @{}
            skipReason = 'concurrentDelivery'
        }
    }
}

Describe 'Offline paused notification telemetry' {
    BeforeEach {
        $telemetryPath = Join-Path $TestDrive 'capture.json'
        $reportPath = Join-Path $TestDrive 'deployment.json'
        $capture = Get-Content -LiteralPath $script:telemetryFixture -Raw | ConvertFrom-Json -AsHashtable
        $report = @{
            reportType = 'azdDeploymentValidation'
            template = @{ name = 'azd-device-notifications' }
            mode = 'verify'
            checks = @(
                @{ id = 'runtime.collection-readiness'; status = 'warning'; actual = 'false' }
                @{ id = 'delivery.synthetic-notification'; status = 'skipped' }
            )
        }
    }

    It 'counts ordinary mentions and timer starts without treating them as delivery activity' {
        $result = Invoke-TelemetryFixture

        $result.status | Should -BeExactly 'no-activity-observed'
        $result.tracesAvailable | Should -BeTrue
        $result.requestsAvailable | Should -BeTrue
        $result.collectionPaused | Should -BeTrue
        $result.syntheticDeliverySkipped | Should -BeTrue
        $result.traces.dispatchMentions | Should -Be 2
        $result.traces.syntheticMentions | Should -Be 2
        $result.traces.timerStarts | Should -Be 1
        $result.traces.dispatchStarts | Should -Be 0
        $result.traces.syntheticStarts | Should -Be 0
        $result.traces.deliveryResults | Should -Be 0
    }

    It 'distinguishes host invocation starts and ends for dispatch and synthetic functions' {
        $capture.traces += @(
            @{ Message = "Executing 'Functions.dispatchDeviceNotification' (Reason='New queue message')" }
            @{ Message = "Executed 'Functions.dispatchDeviceNotification' (Succeeded)" }
            @{ Message = "Executing 'Functions.testNotificationDelivery' (Reason='HTTP invocation')" }
            @{ Message = "Executed 'Functions.testNotificationDelivery' (Succeeded)" }
            @{ Message = "Executing 'Functions.dispatchDeviceNotificationHelper' (Reason='Synthetic near match')" }
        )

        $result = Invoke-TelemetryFixture

        $result.status | Should -BeExactly 'activity-observed'
        $result.traces.dispatchStarts | Should -Be 1
        $result.traces.dispatchEnds | Should -Be 1
        $result.traces.syntheticStarts | Should -Be 1
        $result.traces.syntheticEnds | Should -Be 1
    }

    It 'counts the versioned receipt endpoint as synthetic activity without accepting near matches' {
        $capture.traces += @(
            @{ Message = "Executing 'Functions.testNotificationDeliveryReceiptV1' (Reason='HTTP invocation')" }
            @{ Message = "Executed 'Functions.testNotificationDeliveryReceiptV1' (Failed)" }
            @{ Message = "Executing 'Functions.testNotificationDeliveryReceiptV10'" }
        )
        $capture.requests += @(
            @{ Name = 'POST /api/test-notification-delivery/receipt-v1' }
            @{ Name = 'Functions.testNotificationDeliveryReceiptV1' }
            @{ Name = 'POST /api/test-notification-delivery/receipt-v10' }
        )
        $result = Invoke-TelemetryFixture
        $result.status | Should -BeExactly 'activity-observed'
        $result.traces.syntheticStarts | Should -Be 1
        $result.traces.syntheticEnds | Should -Be 1
        $result.requests.syntheticRequests | Should -Be 2
    }

    It 'counts requests independently of trace starts and counts each request once per function' {
        $capture.requests += @(
            @{ Name = 'dispatchDeviceNotification'; OperationName = 'Functions.dispatchDeviceNotification' }
            @{ Name = 'POST /api/test-notification-delivery'; OperationName = 'testNotificationDelivery' }
            @{ Name = 'placeholder-testNotificationDelivery'; OperationName = 'unrelated' }
            @{ Name = $null; OperationName = 'Functions.dispatchDeviceNotification' }
        )

        $result = Invoke-TelemetryFixture

        $result.status | Should -BeExactly 'activity-observed'
        $result.requests.dispatchRequests | Should -Be 2
        $result.requests.syntheticRequests | Should -Be 1
        $result.traces.dispatchStarts | Should -Be 0
        $result.traces.syntheticStarts | Should -Be 0
    }

    It 'counts a structured skipped result as observed activity without returning the log body' {
        $routeResult = New-SkippedTelemetryResult
        $capture.traces += @{ Message = 'AZD_NOTIFICATION_DELIVERY_RESULT ' + (ConvertTo-Json $routeResult -Depth 10 -Compress) }

        $result = Invoke-TelemetryFixture

        $result.status | Should -BeExactly 'activity-observed'
        $result.traces.deliveryResults | Should -Be 1
        $result.syntheticDeliverySkipped | Should -BeTrue
        ($result | ConvertTo-Json -Depth 10) | Should -Not -Match 'synthetic-private-value'
    }

    It 'reports incomplete evidence when a telemetry source is <Condition>' -ForEach @(
        @{ Source = 'traces'; Condition = 'absent'; Value = $null }
        @{ Source = 'requests'; Condition = 'empty'; Value = @() }
        @{ Source = 'requests'; Condition = 'malformed'; Value = @(@{ Name = @('pollDirectoryAudits') }) }
    ) {
        $capture[$Source] = $Value

        $result = Invoke-TelemetryFixture

        $result.status | Should -BeExactly 'incomplete'
        $result.PSObject.Properties[$Source + 'Available'].Value | Should -BeFalse
        $result.syntheticDeliverySkipped | Should -BeTrue
    }

    It 'reports observed dispatch even when request telemetry is absent' {
        $capture.Remove('requests')
        $capture.traces += @{ Message = "Executing 'Functions.dispatchDeviceNotification' (Reason='New queue message')" }

        $result = Invoke-TelemetryFixture

        $result.status | Should -BeExactly 'activity-observed'
        $result.requestsAvailable | Should -BeFalse
    }

    It 'does not count a malformed delivery marker with <Suffix>' -ForEach @(
        @{ Suffix = 'plain text'; Message = 'AZD_NOTIFICATION_DELIVERY_RESULT not JSON' }
        @{ Suffix = 'no suffix'; Message = 'AZD_NOTIFICATION_DELIVERY_RESULT' }
        @{ Suffix = 'an unsupported status'; Message = 'AZD_NOTIFICATION_DELIVERY_RESULT {"schemaVersion":"1.0","status":"other"}' }
        @{ Suffix = 'duplicate fields'; Message = 'AZD_NOTIFICATION_DELIVERY_RESULT {"schemaVersion":"1.0","status":"other","status":"skipped"}' }
        @{ Suffix = 'only version and status'; Message = 'AZD_NOTIFICATION_DELIVERY_RESULT {"schemaVersion":"1.0","status":"skipped"}' }
    ) {
        $capture.traces += @{ Message = $Message }

        $result = Invoke-TelemetryFixture

        $result.status | Should -BeExactly 'incomplete'
        $result.tracesAvailable | Should -BeFalse
        $result.traces.deliveryResults | Should -Be 0
    }

    It 'rejects a result with <Defect> under the embedded delivery schema' -ForEach @(
        @{ Defect = 'no conditional skip reason' }
        @{ Defect = 'an invalid transport namespace' }
    ) {
        $routeResult = New-SkippedTelemetryResult
        if ($Defect -eq 'no conditional skip reason') {
            $routeResult.Remove('skipReason')
        }
        else {
            $routeResult.route.transport = 'unqualified'
        }
        $capture.traces += @{ Message = 'AZD_NOTIFICATION_DELIVERY_RESULT ' + (ConvertTo-Json $routeResult -Depth 10 -Compress) }

        $result = Invoke-TelemetryFixture

        $result.status | Should -BeExactly 'incomplete'
        $result.tracesAvailable | Should -BeFalse
        $result.traces.deliveryResults | Should -Be 0
    }

    It 'does not report negative evidence when a deployment check is malformed' {
        $report.checks += 42

        $result = Invoke-TelemetryFixture

        $result.status | Should -BeExactly 'incomplete'
        $result.syntheticDeliverySkipped | Should -BeFalse
    }

    It 'rejects duplicate evidence members before values can be overwritten' -ForEach @(
        @{ Target = 'capture' }
        @{ Target = 'report' }
    ) {
        $telemetryJson = ConvertTo-Json -InputObject $capture -Depth 10 -Compress
        $reportJson = ConvertTo-Json -InputObject $report -Depth 10 -Compress
        if ($Target -eq 'capture') {
            $telemetryJson = '{"traces":[{"Message":"Executing ''Functions.dispatchDeviceNotification''"}],' + $telemetryJson.Substring(1)
        }
        else {
            $reportJson = '{"mode":"delivery",' + $reportJson.Substring(1)
        }
        Set-Content -LiteralPath $telemetryPath -Value $telemetryJson
        Set-Content -LiteralPath $reportPath -Value $reportJson

        { & $script:telemetryTest -TelemetryPath $telemetryPath -DeploymentReportPath $reportPath } |
            Should -Throw '*duplicate JSON members*'
    }

    It 'does not treat an unexecuted plan as proof of a skipped verify-mode check' {
        $report.mode = 'plan'

        $result = Invoke-TelemetryFixture

        $result.status | Should -BeExactly 'incomplete'
        $result.syntheticDeliverySkipped | Should -BeFalse
    }

    It 'requires the verify report to show both an exact skip and a paused collection setting' {
        $report.checks[0].actual = 'true'
        $result = Invoke-TelemetryFixture
        $result.status | Should -BeExactly 'incomplete'
        $result.collectionPaused | Should -BeFalse

        $report.checks[0].actual = 'false'
        $report.checks[1].status = 'pass'
        $result = Invoke-TelemetryFixture
        $result.status | Should -BeExactly 'incomplete'
        $result.syntheticDeliverySkipped | Should -BeFalse
    }

    It 'preserves the deployment report and reports missing capture files as incomplete' {
        $report | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $reportPath
        $originalHash = (Get-FileHash -LiteralPath $reportPath).Hash
        $missingPath = Join-Path $TestDrive 'missing-telemetry.json'

        $result = & $script:telemetryTest -TelemetryPath $missingPath -DeploymentReportPath $reportPath

        $result.status | Should -BeExactly 'incomplete'
        $result.tracesAvailable | Should -BeFalse
        $result.requestsAvailable | Should -BeFalse
        (Get-FileHash -LiteralPath $reportPath).Hash | Should -BeExactly $originalHash
        Test-Path -LiteralPath $missingPath | Should -BeFalse
    }
}
