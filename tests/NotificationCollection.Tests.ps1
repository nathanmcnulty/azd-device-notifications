BeforeAll {
    $script:enable = Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts/Enable-NotificationCollection.ps1'
    foreach ($module in 'Tenant.Guards', 'Configuration.Validation', 'Exchange.Management') {
        Import-Module (Join-Path (Split-Path $enable) "$module.psm1") -Force
    }
}

Describe 'Collection enablement' {
    BeforeEach {
        $script:priorEnvironment = @{}
        foreach ($entry in @{
            AZD_NON_INTERACTIVE = 'true'
            AZURE_FUNCTION_APP_NAME = 'notification-test'
            AZURE_WORKLOAD_CLIENT_ID = '22222222-2222-4222-8222-222222222222'
            DEVICE_NOTIFICATION_ROUTING_JSON = '{}'
            ENTRA_POLL_SCHEDULE = '0 */5 * * * *'
            INTUNE_POLL_SCHEDULE = '30 */15 * * * *'
            ENROLLMENT_LOOKBACK_HOURS = '0'
            ENTRA_AUDIT_OVERLAP_MINUTES = '15'
            DEVICE_NOTIFICATION_ENABLE_CONFIRMATION = 'ENABLE SELECTED SCOPE'
            DEVICE_NOTIFICATION_DELIVERY_TESTED = 'true'
            DEVICE_NOTIFICATION_DELIVERY_TEST_FINGERPRINT = 'test-fingerprint'
            DEVICE_NOTIFICATION_COLLECTION_ENABLED = 'false'
            DEVICE_NOTIFICATION_ONBOARDING_STATUS = 'delivery-tested'
        }.GetEnumerator()) {
            $script:priorEnvironment[$entry.Key] = [Environment]::GetEnvironmentVariable($entry.Key)
            [Environment]::SetEnvironmentVariable($entry.Key, $entry.Value)
        }
        $global:notificationCollectionTest = @{
            live = 'false'
            reads = 0
            writes = [System.Collections.Generic.List[string]]::new()
            bookkeeping = @{
                DEVICE_NOTIFICATION_COLLECTION_ENABLED = 'false'
                DEVICE_NOTIFICATION_ONBOARDING_STATUS = 'delivery-tested'
            }
            failEnableWrite = $false
            ignoreEnableWrite = $false
            failRead = 0
            failRestoreWrite = $false
            failPersistence = ''
            persistBeforeFail = $false
            failLocalRestore = $false
            localWrites = [System.Collections.Generic.List[string]]::new()
            stalePersistence = ''
        }
        Mock Import-Module {}
        Mock Get-AzdEnvironmentValue {
            if ($Authoritative) { return $global:notificationCollectionTest.bookkeeping[$Name] }
            [Environment]::GetEnvironmentVariable($Name)
        }
        Mock Assert-AzdTenantContext {}
        Mock Get-AzdFunctionTarget {}
        Mock Get-NotificationConfiguration {
            @{ Routing = @{ monitoredUserIds = @('selected'); monitoredGroupIds = @() }; EnabledRouteCount = 1; UsesEmail = $false }
        }
        Mock Get-NotificationDeliveryFingerprint { 'test-fingerprint' }
        Mock az {
            $global:LASTEXITCODE = 0
            if ($args -contains 'list') {
                $global:notificationCollectionTest.reads++
                if ($global:notificationCollectionTest.reads -eq $global:notificationCollectionTest.failRead) { $global:LASTEXITCODE = 1; return }
                return $global:notificationCollectionTest.live
            }
            $setting = @($args | Where-Object { $_ -like 'DEVICE_NOTIFICATION_COLLECTION_ENABLED=*' })
            if ($args -notcontains 'set' -or $setting.Count -ne 1) { throw 'Unexpected Azure CLI invocation' }
            $value = $setting[0].Split('=')[1]
            $global:notificationCollectionTest.writes.Add($value)
            if ($value -eq 'false' -and $global:notificationCollectionTest.failRestoreWrite) { $global:LASTEXITCODE = 1; return }
            if ($value -eq 'true' -and $global:notificationCollectionTest.ignoreEnableWrite) {
                if ($global:notificationCollectionTest.failEnableWrite) { $global:LASTEXITCODE = 1 }
                return
            }
            $global:notificationCollectionTest.live = $value
            if ($value -eq 'true' -and $global:notificationCollectionTest.failEnableWrite) { $global:LASTEXITCODE = 1 }
        }
        Mock Set-AzdEnvironmentValue {
            $state = $global:notificationCollectionTest
            $state.localWrites.Add("$Name=$Value")
            $enabling = $Value -in @('true', 'enabled-awaiting-live-event-validation')
            if ($enabling -and $state.failPersistence -eq $Name) {
                if ($state.persistBeforeFail) { $state.bookkeeping[$Name] = $Value }
                throw 'Inert exception text must stay out of the operator error'
            }
            if (-not $enabling -and $state.failLocalRestore -and $Name -eq 'DEVICE_NOTIFICATION_COLLECTION_ENABLED') {
                throw 'Simulated azd restore failure'
            }
            if ($state.stalePersistence -ne $Name) { $state.bookkeeping[$Name] = $Value }
        }
    }

    AfterEach {
        Remove-Variable notificationCollectionTest -Scope Global
        foreach ($entry in $script:priorEnvironment.GetEnumerator()) {
            [Environment]::SetEnvironmentVariable($entry.Key, $entry.Value)
        }
    }

    It 'verifies live enablement before persisting both azd values (initially <initial>)' -ForEach @(
        @{ initial = 'false'; reads = 2; writes = @('true') }
        @{ initial = 'true'; reads = 1; writes = @() }
    ) {
        $global:notificationCollectionTest.live = $initial
        Mock Set-AzdEnvironmentValue {
            if ($global:notificationCollectionTest.reads -ne $reads -or $global:notificationCollectionTest.live -ne 'true') {
                throw 'Persistence preceded live verification'
            }
            $global:notificationCollectionTest.localWrites.Add("$Name=$Value")
            $global:notificationCollectionTest.bookkeeping[$Name] = $Value
        }

        & $enable -Confirm:$false

        $global:notificationCollectionTest.writes.ToArray() | Should -Be $writes
        $global:notificationCollectionTest.localWrites.ToArray() | Should -Be @(
            'DEVICE_NOTIFICATION_ONBOARDING_STATUS=enabled-awaiting-live-event-validation'
            'DEVICE_NOTIFICATION_COLLECTION_ENABLED=true'
        )
        $global:notificationCollectionTest.bookkeeping.DEVICE_NOTIFICATION_COLLECTION_ENABLED | Should -Be 'true'
        $global:notificationCollectionTest.bookkeeping.DEVICE_NOTIFICATION_ONBOARDING_STATUS | Should -Be 'enabled-awaiting-live-event-validation'
    }

    It 'does not change live or local state under WhatIf or a failed tenant guard' {
        & $enable -WhatIf
        Mock Assert-AzdTenantContext { throw 'Simulated tenant mismatch' }
        { & $enable -Confirm:$false } | Should -Throw '*tenant mismatch*'

        Should -Invoke az -Times 0 -Exactly
        Should -Invoke Set-AzdEnvironmentValue -Times 0 -Exactly
    }

    It 'stops before mutation when the prior live setting cannot be read' {
        $global:notificationCollectionTest.failRead = 1

        { & $enable -Confirm:$false } | Should -Throw '*Unable to read an explicit live collection setting*'
        $global:notificationCollectionTest.writes.Count | Should -Be 0
        Should -Invoke Set-AzdEnvironmentValue -Times 0 -Exactly
    }

    It 'avoids a compensating write when readback confirms collection stayed paused' {
        $global:notificationCollectionTest.ignoreEnableWrite = $true
        $global:notificationCollectionTest.failEnableWrite = $true

        { & $enable -Confirm:$false } | Should -Throw '*still paused*'
        $global:notificationCollectionTest.reads | Should -Be 2
        $global:notificationCollectionTest.writes.ToArray() | Should -Be @('true')
        Should -Invoke Set-AzdEnvironmentValue -Times 0 -Exactly
    }

    It 'does not rewrite or disable a previously enabled Function when bookkeeping fails' {
        $state = $global:notificationCollectionTest
        $state.live = 'true'
        $state.bookkeeping.DEVICE_NOTIFICATION_COLLECTION_ENABLED = 'true'
        $state.failPersistence = 'DEVICE_NOTIFICATION_ONBOARDING_STATUS'

        { & $enable -Confirm:$false } | Should -Throw '*previously enabled*'
        $state.writes.Count | Should -Be 0
        $state.live | Should -Be 'true'
        $state.bookkeeping.DEVICE_NOTIFICATION_COLLECTION_ENABLED | Should -Be 'true'
    }

    It 'verifies restoration after enablement uncertainty (<scenario>)' -ForEach @(
        @{ scenario = 'write failed after applying'; failWrite = $true; failRead = 0 }
        @{ scenario = 'enable readback unavailable'; failWrite = $false; failRead = 2 }
    ) {
        $global:notificationCollectionTest.failEnableWrite = $failWrite
        $global:notificationCollectionTest.failRead = $failRead

        { & $enable -Confirm:$false } | Should -Throw '*restored and verified*'
        $global:notificationCollectionTest.writes.ToArray() | Should -Be @('true', 'false')
        $global:notificationCollectionTest.live | Should -Be 'false'
        Should -Invoke Set-AzdEnvironmentValue -Times 0 -Exactly
    }

    It 'restores both prior states after an azd write applies but reports failure (<key>)' -ForEach @(
        @{ key = 'DEVICE_NOTIFICATION_COLLECTION_ENABLED'; attempted = @(
            'DEVICE_NOTIFICATION_ONBOARDING_STATUS=enabled-awaiting-live-event-validation'
            'DEVICE_NOTIFICATION_COLLECTION_ENABLED=true'
            'DEVICE_NOTIFICATION_COLLECTION_ENABLED=false'
            'DEVICE_NOTIFICATION_ONBOARDING_STATUS=delivery-tested'
        ) }
        @{ key = 'DEVICE_NOTIFICATION_ONBOARDING_STATUS'; attempted = @(
            'DEVICE_NOTIFICATION_ONBOARDING_STATUS=enabled-awaiting-live-event-validation'
            'DEVICE_NOTIFICATION_ONBOARDING_STATUS=delivery-tested'
        ) }
    ) {
        $state = $global:notificationCollectionTest
        $state.failPersistence = $key
        $state.persistBeforeFail = $true

        $failure = { & $enable -Confirm:$false } | Should -Throw '*restored and verified*azd bookkeeping values were verified at their prior values*' -PassThru
        $failure.Exception.Message | Should -Not -Match 'Inert exception text'
        $state.writes.ToArray() | Should -Be @('true', 'false')
        $state.localWrites.ToArray() | Should -Be $attempted
        $state.live | Should -Be 'false'
        $state.bookkeeping.DEVICE_NOTIFICATION_COLLECTION_ENABLED | Should -Be 'false'
        $state.bookkeeping.DEVICE_NOTIFICATION_ONBOARDING_STATUS | Should -Be 'delivery-tested'
    }

    It 'reports unresolved azd state if the collection flag cannot be restored' {
        $state = $global:notificationCollectionTest
        $state.failPersistence = 'DEVICE_NOTIFICATION_COLLECTION_ENABLED'
        $state.persistBeforeFail = $true
        $state.failLocalRestore = $true

        { & $enable -Confirm:$false } | Should -Throw '*restored and verified*azd bookkeeping is unresolved for DEVICE_NOTIFICATION_COLLECTION_ENABLED*'
        $state.writes.ToArray() | Should -Be @('true', 'false')
        @($state.localWrites | Where-Object { $_ -eq 'DEVICE_NOTIFICATION_COLLECTION_ENABLED=false' }).Count | Should -Be 1
        $state.bookkeeping.DEVICE_NOTIFICATION_COLLECTION_ENABLED | Should -Be 'true'
        $state.bookkeeping.DEVICE_NOTIFICATION_ONBOARDING_STATUS | Should -Be 'delivery-tested'
    }

    It 'reports an unknown prior onboarding value and leaves the collection flag paused' {
        $state = $global:notificationCollectionTest
        $state.bookkeeping.Remove('DEVICE_NOTIFICATION_ONBOARDING_STATUS')
        $state.failPersistence = 'DEVICE_NOTIFICATION_ONBOARDING_STATUS'
        $state.persistBeforeFail = $true

        { & $enable -Confirm:$false } | Should -Throw '*azd bookkeeping is unresolved for DEVICE_NOTIFICATION_ONBOARDING_STATUS*'
        $state.localWrites.ToArray() | Should -Be @('DEVICE_NOTIFICATION_ONBOARDING_STATUS=enabled-awaiting-live-event-validation')
        $state.live | Should -Be 'false'
        $state.bookkeeping.DEVICE_NOTIFICATION_COLLECTION_ENABLED | Should -Be 'false'
    }

    It 'treats a successful azd write with stale readback as a bookkeeping failure' {
        $global:notificationCollectionTest.stalePersistence = 'DEVICE_NOTIFICATION_ONBOARDING_STATUS'

        { & $enable -Confirm:$false } | Should -Throw '*restored and verified*azd bookkeeping*'
        $global:notificationCollectionTest.writes.ToArray() | Should -Be @('true', 'false')
        $global:notificationCollectionTest.bookkeeping.DEVICE_NOTIFICATION_ONBOARDING_STATUS | Should -Be 'delivery-tested'
        $global:notificationCollectionTest.bookkeeping.DEVICE_NOTIFICATION_COLLECTION_ENABLED | Should -Be 'false'
    }

    It 'reports unresolved live state without retrying restoration (<scenario>)' -ForEach @(
        @{ scenario = 'restore command failed'; failRestore = $true; failRead = 0 }
        @{ scenario = 'restore readback unavailable'; failRestore = $false; failRead = 3 }
    ) {
        $global:notificationCollectionTest.failPersistence = 'DEVICE_NOTIFICATION_COLLECTION_ENABLED'
        $global:notificationCollectionTest.failRestoreWrite = $failRestore
        $global:notificationCollectionTest.failRead = $failRead

        { & $enable -Confirm:$false } | Should -Throw '*live*unresolved*'
        $global:notificationCollectionTest.writes.ToArray() | Should -Be @('true', 'false')
    }
}
