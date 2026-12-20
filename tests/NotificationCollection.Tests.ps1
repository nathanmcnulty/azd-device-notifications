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
                DEVICE_NOTIFICATION_DELIVERY_TESTED = 'true'
                DEVICE_NOTIFICATION_DELIVERY_TEST_FINGERPRINT = 'test-fingerprint'
            }
            failEnableWrite = $false
            ignoreEnableWrite = $false
            staleLiveRead = $false
            pendingLiveRead = $null
            failRead = 0
            failRestoreWrite = $false
            failPersistence = ''
            persistBeforeFail = $false
            failLocalRestore = $false
            staleLocalRestoreRead = $false
            localWrites = [System.Collections.Generic.List[string]]::new()
            stalePersistence = ''
            pendingLocalRead = @{}
            liveAtLocalRestore = [System.Collections.Generic.List[string]]::new()
        }
        Mock Import-Module {}
        Mock Get-AzdEnvironmentValue {
            if ($Authoritative) {
                $state = $global:notificationCollectionTest
                if ($state.pendingLocalRead.ContainsKey($Name)) {
                    $prior = $state.pendingLocalRead[$Name]
                    $state.pendingLocalRead.Remove($Name)
                    return $prior
                }
                return $state.bookkeeping[$Name]
            }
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
                $state = $global:notificationCollectionTest
                if ($null -ne $state.pendingLiveRead) {
                    $prior = $state.pendingLiveRead
                    $state.pendingLiveRead = $null
                    return $prior
                }
                return $state.live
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
            $state = $global:notificationCollectionTest
            $state.pendingLiveRead = if ($value -eq 'true' -and $state.staleLiveRead) { $state.live }
            $state.live = $value
            if ($value -eq 'true' -and $global:notificationCollectionTest.failEnableWrite) { $global:LASTEXITCODE = 1 }
        }
        Mock Set-AzdEnvironmentValue {
            $state = $global:notificationCollectionTest
            $state.localWrites.Add("$Name=$Value")
            $enabling = $Value -in @('true', 'enabled-awaiting-live-event-validation')
            if ($enabling) {
                if ($state.stalePersistence -eq $Name) { $state.pendingLocalRead[$Name] = $state.bookkeeping[$Name] }
                if ($state.failPersistence -eq $Name) {
                    if ($state.persistBeforeFail) { $state.bookkeeping[$Name] = $Value }
                    throw 'Inert exception text must stay out of the operator error'
                }
            } else {
                $state.liveAtLocalRestore.Add($state.live)
                if ($state.failLocalRestore -and $Name -eq 'DEVICE_NOTIFICATION_COLLECTION_ENABLED') {
                    throw 'Simulated azd restore failure'
                }
                $state.pendingLocalRead.Remove($Name)
                if ($state.staleLocalRestoreRead -and $Name -eq 'DEVICE_NOTIFICATION_COLLECTION_ENABLED') {
                    $state.pendingLocalRead[$Name] = $state.bookkeeping[$Name]
                }
            }
            $state.bookkeeping[$Name] = $Value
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
        $global:notificationCollectionTest.bookkeeping.DEVICE_NOTIFICATION_COLLECTION_ENABLED = $initial
        Mock Set-AzdEnvironmentValue {
            if ($global:notificationCollectionTest.reads -ne $reads -or $global:notificationCollectionTest.live -ne 'true') {
                throw 'Persistence preceded live verification'
            }
            $global:notificationCollectionTest.localWrites.Add("$Name=$Value")
            $global:notificationCollectionTest.bookkeeping[$Name] = $Value
        }

        & $enable -Confirm:$false

        $global:notificationCollectionTest.writes.ToArray() | Should -Be $writes
        $expectedLocalWrites = @('DEVICE_NOTIFICATION_ONBOARDING_STATUS=enabled-awaiting-live-event-validation')
        if ($initial -eq 'false') { $expectedLocalWrites += 'DEVICE_NOTIFICATION_COLLECTION_ENABLED=true' }
        $global:notificationCollectionTest.localWrites.ToArray() | Should -Be $expectedLocalWrites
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

    It 'compensates once after an ambiguous enable error even if the write never applied' {
        $global:notificationCollectionTest.ignoreEnableWrite = $true
        $global:notificationCollectionTest.failEnableWrite = $true

        { & $enable -Confirm:$false } | Should -Throw '*restored and verified*'
        $global:notificationCollectionTest.reads | Should -Be 2
        $global:notificationCollectionTest.writes.ToArray() | Should -Be @('true', 'false')
        Should -Invoke Set-AzdEnvironmentValue -Times 0 -Exactly
    }

    It 'rejects inconsistent authoritative collection state before either write (live <live>, azd <persisted>)' -ForEach @(
        @{ live = 'false'; persisted = 'true' }
        @{ live = 'true'; persisted = 'false' }
    ) {
        $state = $global:notificationCollectionTest
        $state.live = $live
        $state.bookkeeping.DEVICE_NOTIFICATION_COLLECTION_ENABLED = $persisted

        { & $enable -Confirm:$false } | Should -Throw '*collection settings disagree*Reconcile*'
        $state.writes.Count | Should -Be 0
        $state.localWrites.Count | Should -Be 0
        $state.live | Should -Be $live
        $state.bookkeeping.DEVICE_NOTIFICATION_COLLECTION_ENABLED | Should -Be $persisted
    }

    It 'requires authoritative proof even with a valid inherited flag and fingerprint (<name>)' -ForEach @(
        @{ name = 'DEVICE_NOTIFICATION_DELIVERY_TESTED'; persisted = 'false' }
        @{ name = 'DEVICE_NOTIFICATION_DELIVERY_TEST_FINGERPRINT'; persisted = 'stale-fingerprint' }
    ) {
        $state = $global:notificationCollectionTest
        $state.bookkeeping[$name] = $persisted

        { & $enable -Confirm:$false } | Should -Throw '*has not passed Test-Deployment.ps1 -TestDelivery*'
        $state.writes.Count | Should -Be 0
        $state.localWrites.Count | Should -Be 0
        $state.bookkeeping[$name] | Should -Be $persisted
    }

    It 'allows the explicit proof override with scope confirmation intact' {
        $state = $global:notificationCollectionTest
        $state.bookkeeping.DEVICE_NOTIFICATION_DELIVERY_TESTED = 'false'
        $env:DEVICE_NOTIFICATION_ENABLE_CONFIRMATION = 'wrong scope'
        { & $enable -AllowUntestedDestination -Confirm:$false } | Should -Throw '*Noninteractive enablement requires*'
        $state.writes.Count | Should -Be 0
        $state.localWrites.Count | Should -Be 0

        $env:DEVICE_NOTIFICATION_ENABLE_CONFIRMATION = 'ENABLE SELECTED SCOPE'
        & $enable -AllowUntestedDestination -Confirm:$false
        $state.writes.ToArray() | Should -Be @('true')
        $state.bookkeeping.DEVICE_NOTIFICATION_COLLECTION_ENABLED | Should -Be 'true'
        $state.bookkeeping.DEVICE_NOTIFICATION_DELIVERY_TESTED | Should -Be 'false'
        $state.bookkeeping.DEVICE_NOTIFICATION_DELIVERY_TEST_FINGERPRINT | Should -Be 'test-fingerprint'
    }

    It 'compensates an applied live write when the first read can return the old value (<scenario>)' -ForEach @(
        @{ scenario = 'successful write'; failWrite = $false; readCount = 3 }
        @{ scenario = 'uncertain write'; failWrite = $true; readCount = 2 }
    ) {
        $state = $global:notificationCollectionTest
        $state.staleLiveRead = $true
        $state.failEnableWrite = $failWrite

        { & $enable -Confirm:$false } | Should -Throw '*restored and verified*'
        $state.writes.ToArray() | Should -Be @('true', 'false')
        $state.reads | Should -Be $readCount
        $state.live | Should -Be 'false'
        $state.localWrites.Count | Should -Be 0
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

    It 'reports unresolved azd state if restoration cannot be verified (<scenario>)' -ForEach @(
        @{ scenario = 'restore command failed'; restoreFails = $true; expectedFlag = 'true' }
        @{ scenario = 'restore readback stale'; restoreFails = $false; expectedFlag = 'false' }
    ) {
        $state = $global:notificationCollectionTest
        $state.failPersistence = 'DEVICE_NOTIFICATION_COLLECTION_ENABLED'
        $state.persistBeforeFail = $true
        $state.failLocalRestore = $restoreFails
        $state.staleLocalRestoreRead = -not $restoreFails

        { & $enable -Confirm:$false } | Should -Throw '*restored and verified*azd bookkeeping is unresolved for DEVICE_NOTIFICATION_COLLECTION_ENABLED*'
        $state.writes.ToArray() | Should -Be @('true', 'false')
        @($state.localWrites | Where-Object { $_ -eq 'DEVICE_NOTIFICATION_COLLECTION_ENABLED=false' }).Count | Should -Be 1
        $state.bookkeeping.DEVICE_NOTIFICATION_COLLECTION_ENABLED | Should -Be $expectedFlag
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

    It 'pauses live first and compensates an applied azd write with a stale first read (<scenario>)' -ForEach @(
        @{ scenario = 'successful write'; failWrite = $false }
        @{ scenario = 'uncertain write'; failWrite = $true }
    ) {
        $state = $global:notificationCollectionTest
        $state.stalePersistence = 'DEVICE_NOTIFICATION_COLLECTION_ENABLED'
        if ($failWrite) {
            $state.failPersistence = $state.stalePersistence
            $state.persistBeforeFail = $true
        }

        { & $enable -Confirm:$false } | Should -Throw '*restored and verified*azd bookkeeping values were verified at their prior values*'
        $state.writes.ToArray() | Should -Be @('true', 'false')
        $state.localWrites.ToArray() | Should -Be @(
            'DEVICE_NOTIFICATION_ONBOARDING_STATUS=enabled-awaiting-live-event-validation'
            'DEVICE_NOTIFICATION_COLLECTION_ENABLED=true'
            'DEVICE_NOTIFICATION_COLLECTION_ENABLED=false'
            'DEVICE_NOTIFICATION_ONBOARDING_STATUS=delivery-tested'
        )
        $state.liveAtLocalRestore.ToArray() | Should -Be @('false', 'false')
        $state.bookkeeping.DEVICE_NOTIFICATION_ONBOARDING_STATUS | Should -Be 'delivery-tested'
        $state.bookkeeping.DEVICE_NOTIFICATION_COLLECTION_ENABLED | Should -Be 'false'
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
