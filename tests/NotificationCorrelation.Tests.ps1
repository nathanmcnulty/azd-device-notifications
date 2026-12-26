# The actual wrapper, validator and receipt helper run in a disposable tree.
# The guard module, CLI and HTTP boundary are inert and have no credentials.
Describe 'Private synthetic Teams correlation' {
    BeforeAll {
        $root = Join-Path $TestDrive 'fixture'
        $scripts = Join-Path $root 'scripts'
        $null = New-Item -ItemType Directory -Path $scripts -Force
        foreach ($name in 'Test-NotificationDelivery.ps1', 'Configuration.Validation.psm1', 'Notification.Correlation.ps1') {
            Copy-Item -LiteralPath (Join-Path $PSScriptRoot "../scripts/$name") -Destination $scripts
        }
        $endpointFixture = Join-Path $PSScriptRoot 'receipt-endpoint.mjs'
        $wrapper = Join-Path $scripts 'Test-NotificationDelivery.ps1'
        @'
function Get-AzdEnvironmentValue { param($Name) }
function Assert-AzdTenantContext {}
function Get-AzdFunctionTarget {}
'@ | Set-Content -LiteralPath (Join-Path $scripts 'Tenant.Guards.psm1')

        function Set-AzdEnvironmentValue { param($Name, $Value) $fixture.Writes.Add($Name) }
        function az {
            $global:LASTEXITCODE = 0
            if ($args[1] -eq 'config') { return $fixture.PausedSetting }
            if ($args[1] -ne 'keys') { throw 'Unexpected CLI operation.' }
            $fixture.Keys++
            if ($fixture.ReplaceBefore) {
                [IO.File]::Delete($path)
                [IO.File]::WriteAllText($path, 'other')
            }
            return '{"functionKeys":{"default":"fixture-header"}}'
        }
        function Invoke-WebRequest {
            [CmdletBinding()]
            param($Uri, $Method, $Headers, $Body, $ContentType, [switch] $SkipHttpErrorCheck,
                $MaximumRetryCount, $MaximumRedirection)
            $fixture.Calls++
            $expectedUri = 'https://fixture.invalid/api/test-notification-delivery'
            $parsed = ConvertFrom-Json -InputObject $Body -AsHashtable
            if ($options.ContainsKey('CorrelationReceiptPath')) {
                $expectedUri += '/receipt-v1'
                $audience = if ($routing.events.deviceRegistered.user.Count) { 'user' } else { 'admin' }
                if ($parsed.expectedRoute.audience -cne $audience -or
                    $parsed.expectedRoute.transport -cne $routing.events.deviceRegistered.$audience[0]) {
                    throw 'Unexpected route binding.'
                }
            } elseif ($parsed.Contains('expectedRoute')) { throw 'Unexpected binding on the standard request.' }
            if ($Uri -cne $expectedUri -or $Method -ne 'Post' -or
                $Headers['x-functions-key'] -cne 'fixture-header' -or -not $SkipHttpErrorCheck -or
                $MaximumRetryCount -ne 0 -or $MaximumRedirection -ne 0 -or $Body.Contains($fixture.Marker)) {
                throw 'Unexpected synthetic request.'
            }
            if ($options.ContainsKey('CorrelationReceiptPath')) {
                $fixture.Reserved = [IO.File]::Exists($path)
                if (-not $IsWindows) { $fixture.Mode = [IO.File]::GetUnixFileMode($path) }
            }
            if ($fixture.Replace) {
                [IO.File]::Delete($path)
                [IO.File]::WriteAllText($path, 'replacement')
            }
            if ($fixture.Scenario) {
                $start = [Diagnostics.ProcessStartInfo]::new((Get-Command node -CommandType Application | Select-Object -First 1).Source)
                $start.UseShellExecute = $false
                $start.RedirectStandardInput = $start.RedirectStandardOutput = $start.RedirectStandardError = $true
                # Run the real source via Node 26's built-in type stripping before npm ci.
                $start.ArgumentList.Add('--no-warnings')
                $start.ArgumentList.Add($endpointFixture)
                foreach ($key in @($start.Environment.Keys)) {
                    if ($key -notin 'PATH','HOME','TMP','TEMP','TMPDIR','SystemRoot','UV_THREADPOOL_SIZE') {
                        $null = $start.Environment.Remove($key)
                    }
                }
                $process = [Diagnostics.Process]::Start($start)
                try {
                    $stderr = $process.StandardError.ReadToEndAsync()
                    $process.StandardInput.Write((@{
                        scenario = $fixture.Scenario; path = ([uri]$Uri).AbsolutePath; body = $Body
                    } | ConvertTo-Json -Compress))
                    $process.StandardInput.Close()
                    $wire = $process.StandardOutput.ReadToEnd()
                    $process.WaitForExit()
                    if ($process.ExitCode -ne 0 -or $stderr.Result) { throw 'Inert endpoint fixture failed.' }
                } finally { $process.Dispose() }
                $result = ConvertFrom-Json -InputObject $wire -AsHashtable
                $fixture.Sends = $result.sends
                $fixture.Reservations = $result.reservations
                $fixture.Http = [int]$result.response.status
                $fixture.Data = $result.response.jsonBody | ConvertTo-Json -Depth 8 -Compress
                $fixture.HasCard = $result.response.jsonBody.Contains('testCard')
                if ($fixture.HasCard) { $fixture.Marker = $result.response.jsonBody.testCard.marker }
            }
            if ($fixture.Timeout) { throw "untrusted-provider-detail $($fixture.Marker)" }
            return [pscustomobject]@{ StatusCode = $fixture.Http; Content = $fixture.Data }
        }
        function Set-PrivateDirectory($Directory) {
            $null = [IO.Directory]::CreateDirectory($Directory)
            if ($IsWindows) {
                $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
                $acl = [Security.AccessControl.DirectorySecurity]::new()
                $acl.SetAccessRuleProtection($true, $false)
                $acl.SetOwner($sid)
                $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid, 'FullControl', 'Allow'))
                [IO.FileSystemAclExtensions]::SetAccessControl([IO.DirectoryInfo]::new($Directory), $acl)
            } else {
                [IO.File]::SetUnixFileMode($Directory, [IO.UnixFileMode]'UserRead, UserWrite, UserExecute')
            }
        }
        function Invoke-Fixture {
            $env:DEVICE_NOTIFICATION_ROUTING_JSON = $routing | ConvertTo-Json -Depth 8 -Compress
            if ($fixture.DuplicateRoute) {
                $env:DEVICE_NOTIFICATION_ROUTING_JSON = $env:DEVICE_NOTIFICATION_ROUTING_JSON.Replace(
                    '"deviceRegistered":{', '"deviceRegistered":{"user":["email"],"admin":[]},"deviceRegistered":{')
            }
            if ($null -eq $fixture.Data) { $fixture.Data = $payload | ConvertTo-Json -Depth 8 -Compress }
            try {
                & $wrapper @options -Verbose *>&1 | ForEach-Object { $fixture.Output += [string]$_ }
            } catch {
                $fixture.Error = $_.Exception.Message
                $fixture.Output += ($_ | Out-String)
            }
        }
        function Set-Review($Acknowledgement) {
            $fixture.Http = 502
            $payload.success = $false
            $payload.status = 'failed'
            $payload.message = 'untrusted-provider-detail'
            $payload.summary.deliveredRoutes = 0
            $payload.summary.unavailableRoutes = 1
            $payload.summary.routes[0].status = 'reviewRequired'
            $payload.testCard.providerAcknowledgement = $Acknowledgement
        }
        function Assert-Receipt($Status, $Acknowledgement) {
            $fixture.Calls | Should -Be 1
            $fixture.Reserved | Should -BeTrue
            if (-not $IsWindows) {
                $fixture.Mode | Should -Be ([IO.UnixFileMode]'UserRead, UserWrite')
                [IO.File]::GetUnixFileMode($path) | Should -Be $fixture.Mode
            } else {
                $acl = [IO.FileSystemAclExtensions]::GetAccessControl([IO.FileInfo]::new($path))
                $acl.AreAccessRulesProtected | Should -BeTrue
                $rules = $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])
                $rules.Count | Should -Be 1
                $rules[0].IdentityReference.Equals([Security.Principal.WindowsIdentity]::GetCurrent().User) | Should -BeTrue
            }
            $text = [IO.File]::ReadAllText($path)
            $record = ConvertFrom-Json -InputObject $text -AsHashtable
            ($record.Keys | Sort-Object) -join ',' | Should -BeExactly 'audience,eventType,marker,providerAcknowledgement,recipientReceipt,routeStatus,transport'
            $record.eventType | Should -BeExactly 'deviceRegistered'
            $record.audience | Should -BeExactly $payload.summary.routes[0].audience
            $record.transport | Should -BeExactly $payload.summary.routes[0].transport
            $record.routeStatus | Should -BeExactly $Status
            $record.providerAcknowledgement | Should -BeExactly $Acknowledgement
            $record.recipientReceipt | Should -BeExactly 'unverified'
            $record.marker.Equals($fixture.Marker) | Should -BeTrue
            ($text -match 'untrusted-provider-detail|fixture-header|example\.invalid') | Should -BeFalse
        }
        $environment = @{
            AZURE_FUNCTION_APP_URL = 'https://fixture.invalid'
            AZURE_FUNCTION_APP_NAME = 'fixture'
            AZURE_SUBSCRIPTION_ID = 'fixture'
            AZURE_RESOURCE_GROUP = 'fixture'
            AZURE_TENANT_ID = 'fixture'
            AZURE_WORKLOAD_CLIENT_ID = 'workload'
            DEVICE_NOTIFICATION_COLLECTION_ENABLED = 'false'
            DEVICE_NOTIFICATION_ROUTING_JSON = ''
            TEAMS_ADMIN_WEBHOOK_URL = 'https://workflow.invalid'
            ADMIN_EMAIL_RECIPIENTS = 'admin@example.invalid'
            EMAIL_SENDER_UPN = 'sender@example.invalid'
            ENTRA_POLL_SCHEDULE = '0 */5 * * * *'
            INTUNE_POLL_SCHEDULE = '0 */5 * * * *'
            ENROLLMENT_LOOKBACK_HOURS = '24'
            ENTRA_AUDIT_OVERLAP_MINUTES = '5'
        }
        $saved = @{}
        foreach ($key in $environment.Keys) { $saved[$key] = [Environment]::GetEnvironmentVariable($key) }
        $previousExit = $global:LASTEXITCODE
    }
    AfterAll {
        foreach ($key in $saved.Keys) { [Environment]::SetEnvironmentVariable($key, $saved[$key]) }
        $global:LASTEXITCODE = $previousExit
    }
    BeforeEach {
        foreach ($key in $environment.Keys) { [Environment]::SetEnvironmentVariable($key, $environment[$key]) }
        $directory = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        Set-PrivateDirectory $directory
        $path = Join-Path $directory 'attempt.json'
        $options = @{
            EventType = @('deviceRegistered')
            TestUserId = [guid]::NewGuid()
            TestUserUpn = 'fixture@example.invalid'
            TestUserEmail = 'fixture@example.invalid'
            CorrelationReceiptPath = $path
        }
        $fixture = @{
            Marker = [guid]::NewGuid().ToString('N')
            Output = ''; Calls = 0; Keys = 0; Http = 200; PausedSetting = 'false'
            Writes = [Collections.Generic.List[string]]::new()
        }
        $routing = @{ events = @{
            deviceRegistered = @{ user = @('teamsDm'); admin = @() }
            deviceEnrolled = @{ user = @(); admin = @('teamsWebhook') }
            deviceNoncompliant = @{ user = @(); admin = @() }
        } }
        $payload = @{
            success = $true; status = 'succeeded'; eventType = 'deviceRegistered'
            summary = @{
                selectedRoutes = 1; deliveredRoutes = 1; alreadyDeliveredRoutes = 0; unavailableRoutes = 0
                routes = @(@{ audience = 'user'; transport = 'teamsDm'; status = 'delivered' })
            }
            testCard = @{ marker = $fixture.Marker; providerAcknowledgement = 'acknowledged'; recipientReceipt = 'unverified' }
        }
    }
    AfterEach {
        $fixture.Output.Contains($fixture.Marker) | Should -BeFalse
        ($fixture.Output -match 'untrusted-provider-detail|fixture-header|fixture@example\.invalid') | Should -BeFalse
        if ($options.ContainsKey('EventType') -or $options.ContainsKey('CorrelationReceiptPath')) {
            $fixture.Writes.Count | Should -Be 0
        }
        ([Environment]::GetEnvironmentVariables().Values -join '').Contains($fixture.Marker) | Should -BeFalse
    }

    It 'connects the wrapper to the registered endpoint and prevents delivery on <_>' -ForEach @(
        'fanout', 'swapToWebhook', 'swapToPersonal', 'email', 'none', 'old'
    ) {
        $fixture.Scenario = $_
        if ($_ -eq 'swapToPersonal') { $routing.events.deviceRegistered = @{ user = @(); admin = @('teamsWebhook') } }
        Invoke-Fixture
        $fixture.Calls | Should -Be 1
        $fixture.Error | Should -Match 'do not resend'
        $fixture.Http | Should -Be $(if ($fixture.Scenario -eq 'old') { 404 } else { 424 })
        $fixture.Reservations | Should -Be 0
        $fixture.Sends | Should -Be 0
        $fixture.HasCard | Should -BeFalse
        [IO.File]::Exists($path) | Should -BeFalse
    }

    It 'connects the wrapper to one matching <_> route and preserves the real response semantics' -ForEach 'personal','workflow','uncertain' {
        $fixture.Scenario = $_
        if ($_ -eq 'workflow') {
            $routing.events.deviceRegistered = @{ user = @(); admin = @('teamsWebhook') }
            $payload.summary.routes[0] = @{ audience = 'admin'; transport = 'teamsWebhook' }
        }
        Invoke-Fixture
        $fixture.Reservations | Should -Be 1
        $fixture.Sends | Should -Be 1
        if ($fixture.Scenario -eq 'uncertain') {
            $fixture.Http | Should -Be 502
            $fixture.Error | Should -Match 'requires review'
            Assert-Receipt 'reviewRequired' 'acknowledged'
        } else {
            $fixture.Http | Should -Be 200
            $fixture.Error | Should -BeNullOrEmpty
            Assert-Receipt 'delivered' 'acknowledged'
        }
    }

    It 'keeps the standard request on the original endpoint with its configured routes' {
        $fixture.Scenario = 'standard'
        $options.Remove('CorrelationReceiptPath')
        Invoke-Fixture
        $fixture.Error | Should -BeNullOrEmpty
        $fixture.Calls | Should -Be 1
        $fixture.Sends | Should -Be 2
        $fixture.HasCard | Should -BeFalse
        [IO.File]::Exists($path) | Should -BeFalse
    }

    It 'captures only the private allowlist on a single <_> acknowledgement' -ForEach 'teamsDm','teamsWebhook' {
        if ($_ -eq 'teamsWebhook') {
            $routing.events.deviceRegistered = @{ user = @(); admin = @('teamsWebhook') }
            $payload.summary.routes[0] = @{ audience = 'admin'; transport = 'teamsWebhook'; status = 'delivered' }
        }
        Invoke-Fixture
        $fixture.Error | Should -BeNullOrEmpty
        $fixture.Output | Should -Match 'provider acknowledged.*unverified'
        Assert-Receipt 'delivered' 'acknowledged'
    }

    It 'saves the marker and terminates on reviewRequired with provider <_>' -ForEach 'unconfirmed','acknowledged' {
        Set-Review $_
        Invoke-Fixture
        $fixture.Error | Should -Match 'requires review.*unverified.*Do not resend'
        $fixture.Output | Should -Not -Match 'delivery succeeded'
        Assert-Receipt 'reviewRequired' $payload.testCard.providerAcknowledgement
    }

    It 'withholds evidence after <_> without retrying or printing the response' -ForEach @(
        'timeout','non JSON','duplicate marker','duplicate summary','alias','nested extra','wrong HTTP',
        'wrong event','extra route','route object','wrapper array','incorrect audience','wrong transport',
        'suppressed','wrong route status','false success','truthy success','success array','status mismatch',
        'missing card','null marker','marker array','uppercase marker','short marker','marker newline',
        'human claim','unexpected acknowledgement','unconfirmed success','already delivered','wrong selected',
        'string count','float count','negative count','boolean count','array count','review delivered',
        'review success','review without marker','review on 200','failure with unavailable','oversize'
    ) {
        $card = $payload.testCard
        $summary = $payload.summary
        $route = $summary.routes[0]
        $json = $payload | ConvertTo-Json -Depth 8 -Compress
        switch ($_) {
            'timeout' { $fixture.Timeout = $true }
            'non JSON' { $fixture.Data = "untrusted-provider-detail $($fixture.Marker)" }
            'duplicate marker' { $fixture.Data = $json.Replace('"marker":', '"m\u0061rker":"other","marker":') }
            'duplicate summary' { $fixture.Data = $json.Replace('"summary":', '"summary":null,"summary":') }
            'alias' { $fixture.Data = $json.Replace('"marker":', '"Marker":"other","marker":') }
            'nested extra' { $card.providerId = 'untrusted-provider-detail' }
            'wrong HTTP' { $fixture.Http = 202 }
            'wrong event' { $payload.eventType = 'deviceEnrolled' }
            'extra route' { $summary.routes += $route }
            'route object' { $summary.routes = $route }
            'wrapper array' { $fixture.Data = "[$json]" }
            'incorrect audience' { $route.audience = 'admin' }
            'wrong transport' { $route.transport = 'email' }
            'suppressed' { $summary.suppressedReason = 'untrusted-provider-detail' }
            'wrong route status' { $route.status = 'pending' }
            'false success' { $payload.success = $false }
            'truthy success' { $payload.success = 'true' }
            'success array' { $payload.success = @($true) }
            'status mismatch' { $payload.status = 'failed' }
            'missing card' { $payload.Remove('testCard') }
            'null marker' { $card.marker = $null }
            'marker array' { $card.marker = @($fixture.Marker) }
            'uppercase marker' { $card.marker = 'A' * 32 }
            'short marker' { $card.marker = 'a' * 31 }
            'marker newline' { $card.marker += [char]10 }
            'human claim' { $card.recipientReceipt = 'verified' }
            'unexpected acknowledgement' { $card.providerAcknowledgement = 'unknown' }
            'unconfirmed success' { $card.providerAcknowledgement = 'unconfirmed' }
            'already delivered' { $summary.alreadyDeliveredRoutes = 1 }
            'wrong selected' { $summary.selectedRoutes = 2 }
            'string count' { $summary.deliveredRoutes = '1' }
            'float count' { $fixture.Data = $json.Replace('"selectedRoutes":1', '"selectedRoutes":1.0') }
            'negative count' { $summary.unavailableRoutes = -1 }
            'boolean count' { $summary.selectedRoutes = $true }
            'array count' { $summary.selectedRoutes = @(1) }
            'review delivered' { Set-Review 'acknowledged'; $summary.deliveredRoutes = 1 }
            'review success' { Set-Review 'acknowledged'; $payload.success = $true }
            'review without marker' { Set-Review 'unconfirmed'; $card.Remove('marker') }
            'review on 200' { Set-Review 'acknowledged'; $fixture.Http = 200 }
            'failure with unavailable' { Set-Review 'unconfirmed'; $route.status = 'unavailable' }
            'oversize' { $fixture.Data = $json + (' ' * 16384) }
        }
        Invoke-Fixture
        $fixture.Calls | Should -Be 1
        $fixture.Error | Should -Match 'do not resend'
        [IO.File]::Exists($path) | Should -BeFalse
    }

    It 'stops before requesting keys or sending on <_>' -ForEach @(
        'all events','repeated event','empty path','relative path','wrong extension','missing directory',
        'path traversal','wildcard','existing file','existing directory','source directory','mixed routes',
        'duplicate definition','incorrect audience case','email only','no destination','active collection','active local configuration'
    ) {
        $case = $_
        switch ($case) {
            'all events' { $options.Remove('EventType') }
            'repeated event' { $options.EventType *= 2 }
            'empty path' { $options.CorrelationReceiptPath = '' }
            'relative path' { $options.CorrelationReceiptPath = 'attempt.json' }
            'wrong extension' { $options.CorrelationReceiptPath = "$path.txt" }
            'missing directory' { $options.CorrelationReceiptPath = Join-Path $path 'attempt.json' }
            'path traversal' { $options.CorrelationReceiptPath = "$directory/../other.json" }
            'wildcard' { $options.CorrelationReceiptPath = "$directory/attempt*.json" }
            'existing file' { [IO.File]::WriteAllText($path, 'preserve') }
            'existing directory' { $null = [IO.Directory]::CreateDirectory($path) }
            'source directory' { $options.CorrelationReceiptPath = Join-Path $scripts 'attempt.json' }
            'mixed routes' { $routing.events.deviceRegistered.admin = @('teamsWebhook') }
            'duplicate definition' { $fixture.DuplicateRoute = $true }
            'incorrect audience case' { $routing.events.deviceRegistered = @{ User = @('teamsDm'); admin = @() } }
            'email only' { $routing.events.deviceRegistered.user = @('email') }
            'no destination' { $routing.events.deviceRegistered.user = @() }
            'active collection' { $fixture.PausedSetting = 'true' }
            'active local configuration' { $env:DEVICE_NOTIFICATION_COLLECTION_ENABLED = 'true' }
        }
        Invoke-Fixture
        $fixture.Error | Should -Not -BeNullOrEmpty
        $fixture.Calls | Should -Be 0
        $fixture.Keys | Should -Be 0
        if ($case -eq 'existing file') { [IO.File]::ReadAllText($path) | Should -BeExactly 'preserve' }
    }

    if (-not $IsWindows) {
        It 'rejects a <_> before a request' -ForEach 'shared directory','linked directory','dangling symlink' {
            switch ($_) {
                'shared directory' { [IO.File]::SetUnixFileMode($directory, [IO.UnixFileMode]'UserRead, UserWrite, UserExecute, GroupRead') }
                'linked directory' {
                    $link = "$directory-link"
                    $null = [IO.Directory]::CreateSymbolicLink($link, $directory)
                    $options.CorrelationReceiptPath = Join-Path $link 'other.json'
                }
                'dangling symlink' { $null = [IO.File]::CreateSymbolicLink($path, "$path-other") }
            }
            Invoke-Fixture
            $fixture.Error | Should -Match 'Cannot reserve'
            $fixture.Calls | Should -Be 0
            $fixture.Keys | Should -Be 0
            [IO.File]::Exists("$path-other") | Should -BeFalse
        }

        It 'rechecks the reserved file immediately before requesting delivery' {
            $fixture.ReplaceBefore = $true
            Invoke-Fixture
            $fixture.Error | Should -Match 'receipt changed'
            $fixture.Calls | Should -Be 0
            [IO.File]::ReadAllText($path) | Should -BeExactly 'other'
        }

        It 'never writes or unlinks a replacement path during the request' {
            $fixture.Replace = $true
            Invoke-Fixture
            $fixture.Error | Should -Match 'do not resend'
            $fixture.Calls | Should -Be 1
            [IO.File]::ReadAllText($path) | Should -BeExactly 'replacement'
        }
    }

    It 'keeps correlation opt-in for a selected event' {
        $options.Remove('CorrelationReceiptPath')
        Invoke-Fixture
        $fixture.Error | Should -BeNullOrEmpty
        $fixture.Calls | Should -Be 1
        [IO.File]::Exists($path) | Should -BeFalse
    }

    It 'keeps a failed response private without capture and stops the default run' {
        $options.Remove('CorrelationReceiptPath')
        $options.Remove('EventType')
        Set-Review 'acknowledged'
        Invoke-Fixture
        $fixture.Error | Should -Match 'failed'
        $fixture.Calls | Should -Be 1
        $fixture.Writes.Count | Should -Be 0
        [IO.File]::Exists($path) | Should -BeFalse
    }

    It 'preserves the existing full-run fingerprint gate without a receipt' {
        $options.Remove('EventType')
        $options.Remove('CorrelationReceiptPath')
        Invoke-Fixture
        $fixture.Error | Should -BeNullOrEmpty
        $fixture.Calls | Should -Be 3
        $fixture.Writes.Count | Should -Be 3
        $fixture.Writes | Should -Contain 'DEVICE_NOTIFICATION_DELIVERY_TEST_FINGERPRINT'
        $fixture.Writes | Should -Contain 'DEVICE_NOTIFICATION_DELIVERY_TESTED'
        [IO.File]::Exists($path) | Should -BeFalse
    }
}
