BeforeAll {
    $script:telemetryTest = Join-Path $PSScriptRoot '../scripts/Test-NotificationTelemetry.ps1'
    $script:telemetryFixture = Join-Path $PSScriptRoot 'fixtures/paused-notification-telemetry.json'

    function Invoke-TelemetryFixture {
        $capture | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $telemetryPath
        $report | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $reportPath
        & $script:telemetryTest -TelemetryPath $telemetryPath -DeploymentReportPath $reportPath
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
        $capture.traces += @{ Message = 'AZD_NOTIFICATION_DELIVERY_RESULT {"outcome":"skipped","fixture":"synthetic-private-value"}' }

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
