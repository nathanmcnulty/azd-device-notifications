BeforeAll {
    $script:repoRoot = Split-Path $PSScriptRoot -Parent
    $script:enginePath = Join-Path $repoRoot 'scripts/vendor/Azd.DeploymentValidation/Azd.DeploymentValidation.psd1'
    Import-Module $enginePath -Force
    Import-Module (Join-Path $repoRoot 'scripts/Deployment.Validation.psm1') -Force
}

Describe 'Deployment validation adapter' {
    It 'defines stable checks with explicit side-effect classifications' {
        $definitions = @(Get-ProjectValidationDefinition)

        $definitions.Count | Should -Be 10
        @($definitions.id | Select-Object -Unique).Count | Should -Be 10
        ($definitions | Where-Object id -eq 'security.bot-rejects-unauthenticated').sideEffect |
            Should -Be 'negativeProbe'
        ($definitions | Where-Object id -eq 'delivery.synthetic-notification').sideEffect |
            Should -Be 'syntheticDelivery'
        @($definitions | Where-Object sideEffect -eq 'syntheticDelivery').Count | Should -Be 1
    }

    It 'plans every check without Azure, azd, web, or delivery calls' {
        if (-not (Get-Command azd -ErrorAction SilentlyContinue)) {
            function global:azd { throw 'azd must not run in Plan mode.' }
        }
        Mock az { throw 'az must not run in Plan mode.' }
        Mock azd { throw 'azd must not run in Plan mode.' }
        Mock Invoke-WebRequest { throw 'HTTP must not run in Plan mode.' }

        $report = & (Join-Path $repoRoot 'scripts/Test-Deployment.ps1') -Plan -PassThru `
            -OutputPath 'reports/pester-plan.json'

        $report.schemaVersion | Should -Be '1.0'
        $report.mode | Should -Be 'plan'
        $report.outcome | Should -Be 'planned'
        $report.summary.planned | Should -Be 10
        $report.summary.fail | Should -Be 0
        Should -Invoke az -Times 0 -Exactly
        Should -Invoke azd -Times 0 -Exactly
        Should -Invoke Invoke-WebRequest -Times 0 -Exactly
    }

    It 'rejects an empty synthetic event selection' {
        {
            & (Join-Path $repoRoot 'scripts/Test-Deployment.ps1') -Plan -EventType @() `
                -OutputPath 'reports/invalid-empty-events.json'
        } | Should -Throw
    }

    It 'blocks every dependent action when exact context validation fails' {
        InModuleScope Deployment.Validation {
            $script:ValidationContextReady = $false
            Mock Initialize-DeviceNotificationValidationContext { throw 'simulated unavailable context' }
            Mock Get-DeviceNotificationValidationConfiguration { throw 'configuration must remain gated' }
            Mock az { throw 'Azure CLI must remain gated' }
            Mock Invoke-GraphJson { throw 'Graph must remain gated' }
            Mock Invoke-WebRequest { throw 'HTTP must remain gated' }

            $definitions = @(Get-ProjectValidationDefinition)
            $results = @(Invoke-AzdValidationSet -Definitions $definitions -AllowSyntheticDelivery)

            ($results | Where-Object id -eq 'context.azure-session').actual.failureCode |
                Should -Be 'context.sessionUnavailable'
            $unexpected = @(
                foreach ($result in $results | Where-Object {
                        $_.id -ne 'context.template-root' -and $_.id -ne 'context.azure-session'
                    }) {
                    if ($result.status -ne 'skipped' -or $result.summary -notmatch 'context\.azure-session') {
                        "$($result.id):$($result.status)"
                    }
                }
            )
            $unexpected | Should -BeNullOrEmpty
            Should -Invoke Get-DeviceNotificationValidationConfiguration -Times 0 -Exactly
            Should -Invoke az -Times 0 -Exactly
            Should -Invoke Invoke-GraphJson -Times 0 -Exactly
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
        }
    }

    It 'gates delivery and proof on actual Graph role validation (<failureCode>)' -ForEach @(
        @{ failureCode = 'identity.graphRoleQueryFailed'; assignment = 'denied' }
        @{ failureCode = 'identity.requiredGraphRoleMissing'; assignment = 'missing' }
        @{ failureCode = 'identity.requiredGraphRoleMissing'; assignment = 'empty' }
        @{ failureCode = 'identity.requiredGraphRoleMissing'; assignment = 'foreign-resource' }
        @{ failureCode = 'identity.requiredGraphRoleMissing'; assignment = 'foreign-principal' }
        @{ failureCode = 'identity.graphRoleQueryFailed'; assignment = 'paged' }
        @{ failureCode = ''; assignment = 'authorized' }
    ) {
        InModuleScope Deployment.Validation -Parameters @{ failureCode = $failureCode; assignment = $assignment } {
            $priorEnvironment = @{}
            foreach ($entry in @{
                DEVICE_NOTIFICATION_COLLECTION_ENABLED = 'false'
                AZURE_SUBSCRIPTION_ID = '11111111-1111-4111-8111-111111111111'
                AZURE_FUNCTION_APP_URL = 'https://notification-test.invalid'
                AZURE_FUNCTION_APP_NAME = 'notification-test'
                AZURE_WORKLOAD_CLIENT_ID = '22222222-2222-4222-8222-222222222222'
                AZURE_WORKLOAD_PRINCIPAL_ID = '33333333-3333-4333-8333-333333333333'
                DEVICE_NOTIFICATION_ROUTING_JSON = '{}'
                ENTRA_POLL_SCHEDULE = '0 */5 * * * *'
                INTUNE_POLL_SCHEDULE = '30 */15 * * * *'
                ENROLLMENT_LOOKBACK_HOURS = '0'
                ENTRA_AUDIT_OVERLAP_MINUTES = '15'
            }.GetEnumerator()) {
                $priorEnvironment[$entry.Key] = [Environment]::GetEnvironmentVariable($entry.Key)
                [Environment]::SetEnvironmentVariable($entry.Key, $entry.Value)
            }
            try {
                $roles = @(
                    @{ value = 'AuditLog.Read.All'; id = 'audit'; allowedMemberTypes = @('Application') }
                    @{ value = 'DeviceManagementManagedDevices.Read.All'; id = 'devices'; allowedMemberTypes = @('Application') }
                    @{ value = 'User.ReadBasic.All'; id = 'users'; allowedMemberTypes = @('Application') }
                    @{ value = 'GroupMember.Read.All'; id = 'groups'; allowedMemberTypes = @('Application') }
                )
                Mock Initialize-DeviceNotificationValidationContext {}
                Mock Get-DeviceNotificationValidationConfiguration {
                    @{ UsesTeamsDm = $false; EnabledRouteCount = 1; Routing = @{ monitoredGroupIds = @() } }
                }
                Mock Invoke-GraphJson {
                    if ($Uri -like '*/appRoleAssignments?*') {
                        if ($assignment -eq 'denied') { throw 'Simulated Graph authorization denial' }
                        if ($assignment -eq 'empty') { return [pscustomobject]@{ value = @() } }
                        $assigned = @(@{ appRoleId = 'audit'; resourceId = 'graph'; principalId = $env:AZURE_WORKLOAD_PRINCIPAL_ID })
                        if ($assignment -eq 'paged') {
                            return [pscustomobject]@{ value = $assigned; '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/next' }
                        }
                        if ($assignment -in @('authorized', 'foreign-resource', 'foreign-principal')) {
                            $resourceId = if ($assignment -eq 'foreign-resource') { 'other' } else { 'graph' }
                            $principalId = if ($assignment -eq 'foreign-principal') { 'other' } else { $env:AZURE_WORKLOAD_PRINCIPAL_ID }
                            $assigned += @{ appRoleId = 'devices'; resourceId = $resourceId; principalId = $principalId }
                        }
                        return @{ value = $assigned }
                    }
                    @{ value = @(@{ id = 'graph'; appRoles = $roles }) }
                }
                Mock Import-Module {}
                Mock Get-AzdEnvironmentValue {}
                Mock Assert-AzdTenantContext {}
                Mock Get-AzdFunctionTarget {}
                Mock Get-NotificationConfiguration {
                    @{ Routing = [pscustomobject]@{ events = [pscustomobject]@{
                        deviceRegistered = @{ user = @() }
                        deviceEnrolled = @{ user = @() }
                        deviceNoncompliant = @{ user = @() }
                    } } }
                }
                Mock Get-NotificationDeliveryFingerprint { 'inert-proof-fingerprint' }
                Mock Set-AzdEnvironmentValue {}
                Mock az {
                    $global:LASTEXITCODE = 0
                    switch -Wildcard ($args -join ' ') {
                        '*properties.state*' { 'Running' }
                        '*resource list*' { '0' }
                        '*properties.allow*' { 'false' }
                        '*appsettings list*' { 'false' }
                        '*keys list*' { '{"functionKeys":{"default":"inert-test-key"}}' }
                        default { throw 'Unexpected Azure CLI invocation' }
                    }
                }
                Mock Invoke-WebRequest {
                    if ($Uri -ne 'https://notification-test.invalid/api/test-notification-delivery') {
                        throw 'Unexpected HTTP invocation'
                    }
                    @{ StatusCode = 200; Content = '{"success":true}' }
                }

                $definitions = @(Get-ProjectValidationDefinition -DeliveryParameters @{
                    EventType = @('deviceRegistered', 'deviceEnrolled', 'deviceNoncompliant')
                })
                $results = @(Invoke-AzdValidationSet -Definitions $definitions -AllowSyntheticDelivery)
                $graph = $results | Where-Object id -eq 'identity.graph-app-roles'
                $delivery = $results | Where-Object id -eq 'delivery.synthetic-notification'
                ($results | Where-Object id -eq 'runtime.collection-readiness').status | Should -Be 'warning'
                Should -Invoke Invoke-GraphJson -Times 2 -Exactly
                if ($failureCode) {
                    $graph.status | Should -Be 'fail'
                    $graph.actual.failureCode | Should -Be $failureCode
                    Should -Invoke Get-AzdFunctionTarget -Times 0 -Exactly -ErrorAction Continue
                    Should -Invoke Invoke-WebRequest -Times 0 -Exactly -ErrorAction Continue
                    Should -Invoke Set-AzdEnvironmentValue -Times 0 -Exactly -ErrorAction Continue
                    $delivery.status | Should -Be 'skipped'
                    $delivery.summary | Should -Match 'identity\.graph-app-roles'
                } else {
                    $graph.status | Should -Be 'pass'
                    $delivery.status | Should -Be 'pass'
                    Should -Invoke Get-AzdFunctionTarget -Times 1 -Exactly
                    Should -Invoke Invoke-WebRequest -Times 3 -Exactly
                    Should -Invoke Set-AzdEnvironmentValue -Times 3 -Exactly
                    Should -Invoke Set-AzdEnvironmentValue -Times 1 -Exactly -ParameterFilter {
                        $Name -eq 'DEVICE_NOTIFICATION_DELIVERY_TESTED' -and $Value -eq 'true'
                    }
                }
            }
            finally {
                foreach ($entry in $priorEnvironment.GetEnumerator()) {
                    [Environment]::SetEnvironmentVariable($entry.Key, $entry.Value)
                }
            }
        }
    }

    It 'accepts only authentication-specific Bot rejections as proof' {
        InModuleScope Deployment.Validation {
            Mock Initialize-DeviceNotificationValidationContext
            Mock Get-DeviceNotificationValidationConfiguration {
                [pscustomobject] @{ UsesTeamsDm = $true }
            }
            $definitions = @(Get-ProjectValidationDefinition | Where-Object id -in @(
                    'context.azure-session',
                    'security.bot-rejects-unauthenticated'
                ))

            Mock Invoke-WebRequest { [pscustomobject] @{ StatusCode = 404 } }
            $notFound = @(Invoke-AzdValidationSet -Definitions $definitions) |
                Where-Object id -eq 'security.bot-rejects-unauthenticated'
            $notFound.status | Should -Be 'fail'
            $notFound.actual.failureCode | Should -Be 'security.botUnexpectedStatus'

            Mock Invoke-WebRequest { [pscustomobject] @{ StatusCode = 401 } }
            $unauthorized = @(Invoke-AzdValidationSet -Definitions $definitions) |
                Where-Object id -eq 'security.bot-rejects-unauthenticated'
            $unauthorized.status | Should -Be 'pass'
            $unauthorized.actual | Should -Be 401
        }
    }

    It 'does not require or probe Bot Service for email-only delivery' {
        InModuleScope Deployment.Validation {
            $env:TEAMS_BOT_NAME = $null
            Mock Initialize-DeviceNotificationValidationContext
            Mock Get-DeviceNotificationValidationConfiguration {
                [pscustomobject] @{ UsesTeamsDm = $false }
            }
            Mock az { $global:LASTEXITCODE = 0; '0' }
            Mock Invoke-WebRequest { throw 'Bot probing is not applicable.' }

            $definitions = @(Get-ProjectValidationDefinition | Where-Object id -in @(
                    'context.azure-session',
                    'configuration.bot-endpoint',
                    'security.bot-rejects-unauthenticated'
                ))
            $results = @(Invoke-AzdValidationSet -Definitions $definitions)

            ($results | Where-Object id -eq 'configuration.bot-endpoint').status | Should -Be 'pass'
            ($results | Where-Object id -eq 'security.bot-rejects-unauthenticated').status | Should -Be 'info'
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
        }
    }

    It 'requires the exact workload identity, tenant, and enabled Microsoft Teams channel' {
        InModuleScope Deployment.Validation {
            $env:AZURE_SUBSCRIPTION_ID = '11111111-1111-4111-8111-111111111111'
            $env:AZURE_TENANT_ID = '22222222-2222-4222-8222-222222222222'
            $env:AZURE_RESOURCE_GROUP = 'rg-test'
            $env:AZURE_FUNCTION_APP_NAME = 'func-test'
            $env:AZURE_FUNCTION_APP_URL = 'https://func-test.azurewebsites.net'
            $env:AZURE_WORKLOAD_CLIENT_ID = '33333333-3333-4333-8333-333333333333'
            $env:AZURE_WORKLOAD_PRINCIPAL_ID = '44444444-4444-4444-8444-444444444444'
            $env:TEAMS_BOT_NAME = 'bot-test'
            $identityResourceId = '/subscriptions/11111111-1111-4111-8111-111111111111/resourceGroups/rg-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-test'
            Mock Initialize-DeviceNotificationValidationContext
            Mock Get-DeviceNotificationValidationConfiguration {
                [pscustomobject] @{ UsesTeamsDm = $true }
            }
            Mock az {
                $global:LASTEXITCODE = 0
                if ($args -contains 'identity') {
                    "{`"userAssignedIdentities`":{`"$identityResourceId`":{`"clientId`":`"$env:AZURE_WORKLOAD_CLIENT_ID`",`"principalId`":`"$env:AZURE_WORKLOAD_PRINCIPAL_ID`"}}}"
                } elseif (($args -join ' ') -match '/channels/MsTeamsChannel') {
                    '{"properties":{"channelName":"MsTeamsChannel","properties":{"isEnabled":true}}}'
                } else {
                    "{`"properties`":{`"msaAppId`":`"$env:AZURE_WORKLOAD_CLIENT_ID`",`"msaAppMSIResourceId`":`"$identityResourceId`",`"msaAppTenantId`":`"$env:AZURE_TENANT_ID`",`"msaAppType`":`"UserAssignedMSI`",`"endpoint`":`"$env:AZURE_FUNCTION_APP_URL/api/messages`"}}"
                }
            }

            $definitions = @(Get-ProjectValidationDefinition | Where-Object id -in @(
                    'context.azure-session',
                    'configuration.bot-endpoint'
                ))
            $result = @(Invoke-AzdValidationSet -Definitions $definitions) | Where-Object id -eq 'configuration.bot-endpoint'

            $result.status | Should -Be 'pass'
            Should -Invoke az -Times 3 -Exactly
        }
    }

    It 'reads nested resources by full ARM id and the Flex Function state property' {
        $validation = Get-Content (Join-Path $repoRoot 'scripts/Deployment.Validation.psm1') -Raw
        $validation | Should -Match 'az resource show --ids \$functionResourceId --api-version 2024-04-01'
        $validation | Should -Match '--query properties.state'
        $validation | Should -Match 'az resource show --ids \$channelResourceId --api-version 2022-09-15'
        $validation | Should -Match 'az resource show --ids \$policyResourceId --api-version 2024-04-01'
        $validation | Should -Not -Match '--resource-type Microsoft\.Web/sites/basicPublishingCredentialsPolicies'
        $validation | Should -Not -Match '--resource-type Microsoft\.BotService/botServices/channels'
    }

    It 'keeps the default wrapper free of azd environment mutations' {
        $wrapper = Get-Content (Join-Path $repoRoot 'scripts/Test-Deployment.ps1') -Raw
        $wrapper | Should -Not -Match 'Set-AzdEnvironmentValue'
        $wrapper | Should -Match 'AllowSyntheticDelivery:\$TestDelivery'
        $wrapper | Should -Match "OutputPath = 'reports/deployment-validation.json'"
    }

    It 'matches every vendored file to its locked hash' {
        $lock = Get-Content (Join-Path $repoRoot 'azd-components.lock.json') -Raw | ConvertFrom-Json
        $component = @($lock.components | Where-Object id -eq 'deployment-validation')

        $component.Count | Should -Be 1
        $component[0].sourceRevision | Should -Match '^[0-9a-f]{40}$'
        $moduleFile = @($component[0].files | Where-Object target -eq 'scripts/vendor/Azd.DeploymentValidation/Azd.DeploymentValidation.psd1')
        $moduleFile.Count | Should -Be 1
        $moduleManifest = Import-PowerShellDataFile -LiteralPath (Join-Path $repoRoot $moduleFile[0].target)
        $moduleManifest.ModuleVersion.ToString() | Should -Be $component[0].version
        $moduleManifest.PowerShellVersion | Should -Be '7.6'
        foreach ($file in $component[0].files) {
            $actual = (Get-FileHash -LiteralPath (Join-Path $repoRoot $file.target) -Algorithm SHA256).Hash.ToLowerInvariant()
            $actual | Should -Be $file.sha256
        }
    }
}
