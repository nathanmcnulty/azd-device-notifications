# Exercise the production personal-app branches without running any setup,
# authentication, packaging or tenant code. Every request must be scripted.
BeforeAll {
    $scripts = Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts'
    . (Join-Path $scripts 'Teams.PersonalInstallation.ps1')
    $install = Get-Content (Join-Path $scripts 'Install-TeamsPersonalApp.ps1') -Raw
    $cleanup = Get-Content (Join-Path $scripts 'Remove-TeamsPersonalApp.ps1') -Raw
    $script:installBranch = [scriptblock]::Create($install.Substring($install.IndexOf('$catalogId = $catalogApp.id')))
    $bindingStart = $install.IndexOf('$bindings = [ordered]')
    $script:bindingsBranch = [scriptblock]::Create($install.Substring($bindingStart, $install.IndexOf('if ($Plan)') - $bindingStart))
    $functions = $cleanup.IndexOf('function Test-GraphNotFound')
    $end = $cleanup.IndexOf('foreach ($name in @(')
    . ([scriptblock]::Create($cleanup.Substring($functions, $end - $functions)))
    $script:receipts = $stateNames
    $remove = "[CmdletBinding(SupportsShouldProcess)]param()`n" +
        $cleanup.Substring($cleanup.IndexOf('$catalogOwnership = $env:'))
    $script:removeBranch = [scriptblock]::Create($remove)
    $script:declineBranch = [scriptblock]::Create($remove.Replace('$PSCmdlet.ShouldProcess', '$denied.ShouldProcess'))

    function New-Installation($Id = 'item+1=', $Version = '1.2.3') {
        [pscustomobject]@{
            id = $Id
            teamsApp = [pscustomobject]@{ id = 'catalog'; externalId = 'workload' }
            teamsAppDefinition = [pscustomobject]@{ version = $Version }
        }
    }
    function New-Page([array] $Rows = @(), $Next) {
        $page = [pscustomobject]@{ value = $Rows }
        if ($null -ne $Next) { $page | Add-Member -NotePropertyName '@odata.nextLink' -NotePropertyValue $Next }
        $page
    }
    function Add-Step($Request, $Result) {
        $script:steps.Enqueue(@{ Request = $Request; Result = $Result })
    }
    function Invoke-MgGraphRequest {
        param($Method, $Uri, $OutputType, $Body, $ContentType)
        $request = "$Method $Uri"
        if (-not $script:steps.Count -or ($step = $script:steps.Dequeue()).Request -cne $request) {
            $script:unexpected += $request
            throw "Unexpected request $request"
        }
        if ($request -ceq "POST $collection") {
            if ($OutputType -cne 'HttpResponseMessage' -or
                $Body['teamsApp@odata.bind'] -cne "https://graph.microsoft.com$catalogUri") {
                throw 'Unexpected create request'
            }
        }
        if ($step.Result -is [Exception]) { throw $step.Result }
        return $step.Result
    }
    function Start-Sleep { param($Seconds) }
    function Set-TeamsBindings { }
    function Set-AzdEnvironmentValue($Name, $Value) {
        if ($Value -ne 'create-pending' -and $steps.Count) { throw 'Premature receipt change' }
        $script:writes += "$Name=$Value"
        [Environment]::SetEnvironmentVariable($Name, $Value)
    }
    function Invoke-InstallBranch([switch] $AdoptExisting) {
        Set-StrictMode -Version Latest
        $ErrorActionPreference = 'Stop'
        $encodedUserId = $UserId
        $packageVersionText = '1.2.3'
        & $bindingsBranch
        & $installBranch
    }
    function Invoke-RemoveBranch([switch] $Preview, [switch] $Decline) {
        Set-StrictMode -Version Latest
        $ErrorActionPreference = 'Stop'
        $targetUserId = $UserId
        $stateNames = $receipts
        if ($Decline) {
            $denied = [pscustomobject]@{}
            $denied | Add-Member ScriptMethod ShouldProcess { $false }
            & $declineBranch
        } else {
            & $removeBranch -WhatIf:$Preview
        }
    }
    function Set-Receipt($Ownership = 'created', $Id = 'item+1=') {
        $env:DEVICE_NOTIFICATION_TEAMS_INSTALL_OWNERSHIP = $Ownership
        $env:DEVICE_NOTIFICATION_TEAMS_INSTALLATION_ID = $Id
    }
    function Add-Create {
        Add-Step $inventory (New-Page)
        Add-Step "POST $collection" ([Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]::Created))
    }
    function Add-Verification {
        Add-Step $read $item
        Add-Step $inventory (New-Page @($item))
    }
    function Add-CleanupReads {
        Add-Step $catalogRead $catalogApp
        Add-Step $cleanupInventory (New-Page @($item))
        Add-Step $cleanupRead $item
    }
    function Assert-Pending {
        $env:DEVICE_NOTIFICATION_TEAMS_INSTALL_OWNERSHIP | Should -Be 'create-pending'
        $env:DEVICE_NOTIFICATION_TEAMS_INSTALLATION_ID | Should -BeNullOrEmpty
        $writes | Should -HaveCount 1
    }
}

Describe 'Personal Teams installation ownership' {
    BeforeEach {
        $script:original = @{}
        foreach ($name in ($receipts + @('AZURE_TENANT_ID', 'AZURE_WORKLOAD_CLIENT_ID'))) {
            $script:original[$name] = [Environment]::GetEnvironmentVariable($name)
            [Environment]::SetEnvironmentVariable($name, $null)
        }
        $AdminUpn = 'test@example.invalid'
        $UserId = '11111111-1111-4111-8111-111111111111'
        $env:AZURE_TENANT_ID = $env:DEVICE_NOTIFICATION_TEAMS_TENANT_ID = 'tenant'
        $env:AZURE_WORKLOAD_CLIENT_ID = $env:DEVICE_NOTIFICATION_TEAMS_WORKLOAD_CLIENT_ID = 'workload'
        $env:DEVICE_NOTIFICATION_TEAMS_ADMIN_UPN = $AdminUpn
        $env:DEVICE_NOTIFICATION_TEAMS_USER_ID = $UserId
        $env:DEVICE_NOTIFICATION_TEAMS_CATALOG_APP_ID = 'catalog'
        $env:DEVICE_NOTIFICATION_TEAMS_CATALOG_OWNERSHIP = 'created'
        $catalogApp = [pscustomobject]@{ id = 'catalog'; externalId = 'workload'; distributionMethod = 'organization' }
        $item = New-Installation
        $catalogUri = '/v1.0/appCatalogs/teamsApps/catalog'
        $catalogRead = "GET $catalogUri" + '?$select=id,externalId,distributionMethod'
        $collection = "/v1.0/users/$UserId/teamwork/installedApps"
        $point = "$collection/item%2B1%3D"
        $cleanupRead = "GET $point" + '?$expand=teamsApp'
        $read = "$cleanupRead,teamsAppDefinition"
        $cleanupInventory = "GET $collection" + '?$filter=teamsApp%2FexternalId%20eq%20%27workload%27&$expand=teamsApp'
        $inventory = "$cleanupInventory,teamsAppDefinition"
        $next = "https://graph.microsoft.com$collection" + '?$skiptoken=next'
        $absent = [Net.Http.HttpRequestException]::new('absent', $null, [Net.HttpStatusCode]::NotFound)
        $script:steps = [Collections.Generic.Queue[object]]::new()
        $script:unexpected = @()
        $script:writes = @()
    }
    AfterEach {
        foreach ($entry in $original.GetEnumerator()) {
            [Environment]::SetEnvironmentVariable($entry.Key, $entry.Value)
        }
        $unexpected | Should -HaveCount 0
        $steps.Count | Should -Be 0
    }

    It 'records a confirmed create after delayed, paginated propagation and exact verification' {
        Add-Create
        Add-Step $inventory (New-Page)
        Add-Step $inventory (New-Page @() $next)
        Add-Step "GET $next" (New-Page @($item))
        Add-Verification
        Invoke-InstallBranch
        $env:DEVICE_NOTIFICATION_TEAMS_INSTALL_OWNERSHIP | Should -Be 'created'
        $env:DEVICE_NOTIFICATION_TEAMS_INSTALLATION_ID | Should -BeExactly $item.id
        $env:DEVICE_NOTIFICATION_TEAMS_CATALOG_UPDATE_STATUS | Should -Be 'complete'
    }

    It 'retries a policy block and requires a confirmed create before issuing a receipt' {
        Add-Step $inventory (New-Page)
        Add-Step "POST $collection" ([Exception]::new('app is blocked'))
        Add-Step "POST $collection" ([Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]::Created))
        Add-Step $inventory (New-Page @($item))
        Add-Verification
        Invoke-InstallBranch
        $env:DEVICE_NOTIFICATION_TEAMS_INSTALL_OWNERSHIP | Should -Be 'created'
    }

    It 'rejects duplicate matches at <_>' -ForEach 'initial lookup','propagation','later page','version verification' {
        if ($_ -ne 'initial lookup') { Add-Create }
        if ($_ -eq 'version verification') {
            Add-Step $inventory (New-Page @($item))
            Add-Step $read $item
        }
        if ($_ -eq 'later page') {
            Add-Step $inventory (New-Page @($item) $next)
            Add-Step "GET $next" (New-Page @($item))
        } else {
            Add-Step $inventory (New-Page @($item, (New-Installation 'second')))
        }
        { Invoke-InstallBranch -AdoptExisting } | Should -Throw '*More than one*'
        if ($_ -eq 'initial lookup') { $writes | Should -HaveCount 0 } else { Assert-Pending }
    }

    It 'withholds creation on <_>' -ForEach 'conflict','lost response','accepted','null response' {
        Add-Step $inventory (New-Page)
        $response = switch ($_) {
            'conflict' { [Exception]::new('409 Conflict') }
            'lost response' { [Exception]::new('timeout') }
            'accepted' { [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]::Accepted) }
        }
        Add-Step "POST $collection" $response
        { Invoke-InstallBranch -AdoptExisting } | Should -Throw
        Assert-Pending
        Add-Step $inventory (New-Page @($item))
        { Invoke-InstallBranch } | Should -Throw '*AdoptExisting*'
        Assert-Pending
    }

    It 'rejects an uncertain inventory or readback with <_>' -ForEach @(
        'missing array','array definition','foreign page','cycle','other catalog','other workload','array ID',
        'changed point ID','replacement','missing during verification','version disagreement','no propagation'
    ) {
        Add-Create
        switch ($_) {
            'array definition' { $item.teamsAppDefinition = @($item.teamsAppDefinition); Add-Step $inventory (New-Page @($item)) }
            'missing array' { Add-Step $inventory ([pscustomobject]@{ value = $item }) }
            'foreign page' { Add-Step $inventory (New-Page @($item) $next.Replace($UserId, 'someone')) }
            'cycle' {
                Add-Step $inventory (New-Page @($item) $next)
                Add-Step "GET $next" (New-Page @() $next)
            }
            'other catalog' { $item.teamsApp.id = 'another'; Add-Step $inventory (New-Page @($item)) }
            'other workload' { $item.teamsApp.externalId = 'foreign'; Add-Step $inventory (New-Page @($item)) }
            'array ID' { $item.id = @($item.id); Add-Step $inventory (New-Page @($item)) }
            'no propagation' { 1..12 | ForEach-Object { Add-Step $inventory (New-Page) } }
            default {
                Add-Step $inventory (New-Page @($item))
                if ($_ -eq 'changed point ID') { Add-Step $read (New-Installation 'ITEM+1=') }
                if ($_ -eq 'replacement') {
                    Add-Step $read $item
                    Add-Step $inventory (New-Page @((New-Installation 'second')))
                }
                if ($_ -eq 'missing during verification') {
                    Add-Step $read $item
                    Add-Step $inventory (New-Page)
                }
                if ($_ -eq 'version disagreement') {
                    1..12 | ForEach-Object {
                        Add-Step $read $item
                        Add-Step $inventory (New-Page @((New-Installation -Version '1.0.0')))
                    }
                }
            }
        }
        { Invoke-InstallBranch } | Should -Throw
        Assert-Pending
    }

    It 'requires explicit adoption for <_> and never upgrades it to created' -ForEach 'unowned','pending','pending with ID' {
        if ($_ -eq 'pending') { Set-Receipt 'create-pending' '' }
        if ($_ -eq 'pending with ID') { Set-Receipt 'create-pending' }
        Add-Step $inventory (New-Page @($item))
        { Invoke-InstallBranch } | Should -Throw '*AdoptExisting*'
        $writes | Should -HaveCount 0
        Add-Step $inventory (New-Page @($item))
        Add-Verification
        Invoke-InstallBranch -AdoptExisting
        $env:DEVICE_NOTIFICATION_TEAMS_INSTALL_OWNERSHIP | Should -Be 'adopted'
    }

    It 'retains <_> ownership on exact retry and upgrade' -ForEach 'adopted','created' {
        Set-Receipt $_
        Add-Step $inventory (New-Page @((New-Installation -Version '1.0.0')))
        Add-Step "POST $point/upgrade" $null
        Add-Verification
        Invoke-InstallBranch
        $env:DEVICE_NOTIFICATION_TEAMS_INSTALL_OWNERSHIP | Should -Be $_
    }

    It 'never replaces a receipt with <_> even under explicit adoption' -ForEach 'stale ID','no match','missing user','foreign tenant','missing ID' {
        Set-Receipt
        switch ($_) {
            'stale ID' { Add-Step $inventory (New-Page @((New-Installation 'different'))) }
            'no match' { Add-Step $inventory (New-Page) }
            'missing user' { $env:DEVICE_NOTIFICATION_TEAMS_USER_ID = '' }
            'foreign tenant' { $env:DEVICE_NOTIFICATION_TEAMS_TENANT_ID = 'other' }
            'missing ID' { $env:DEVICE_NOTIFICATION_TEAMS_INSTALLATION_ID = '' }
        }
        { Invoke-InstallBranch -AdoptExisting } | Should -Throw
        $writes | Should -HaveCount 0
    }

    It 'blocks cleanup before deletion for <_>' -ForEach @(
        'pending','pending with ID','missing ID','adopted under owned catalog','duplicate',
        'replacement','wrong point ID','wrong app','wrong catalog','list only','point only','unowned'
    ) {
        Set-Receipt
        Add-Step $catalogRead $catalogApp
        switch ($_) {
            'pending' { Set-Receipt 'create-pending' '' }
            'pending with ID' { Set-Receipt 'create-pending' }
            'missing ID' { Set-Receipt 'created' '' }
            'unowned' { Set-Receipt '' ''; Add-Step $cleanupInventory (New-Page @($item)) }
            'duplicate' { Add-Step $cleanupInventory (New-Page @($item, $item)) }
            default {
                $listed = New-Installation
                $found = New-Installation
                switch ($_) {
                    'adopted under owned catalog' { Set-Receipt 'adopted' }
                    'replacement' { $listed.id = 'new' }
                    'wrong point ID' { $found.id = 'other' }
                    'wrong app' { $found.teamsApp.externalId = 'foreign' }
                    'wrong catalog' { $found.teamsApp.id = 'foreign' }
                    'list only' { $found = $absent }
                    'point only' { $listed = $null }
                }
                Add-Step $cleanupInventory (New-Page @($listed | Where-Object { $_ }))
                Add-Step $cleanupRead $found
            }
        }
        { Invoke-RemoveBranch } | Should -Throw
        $writes | Should -HaveCount 0
    }

    It 'preserves receipts on <_>' -ForEach 'WhatIf','declined installation','declined catalog' {
        Set-Receipt
        if ($_ -eq 'declined catalog') {
            Add-Step $catalogRead $catalogApp
            Add-Step $cleanupInventory (New-Page)
            Add-Step $cleanupRead $absent
        } else { Add-CleanupReads }
        if ($_ -eq 'WhatIf') { Invoke-RemoveBranch -Preview }
        else { { Invoke-RemoveBranch -Decline } | Should -Throw '*declined*' }
        $writes | Should -HaveCount 0
    }

    It 'rejects conflicting or non-scalar status codes as proof of absence' {
        foreach ($status in @(403, '404', @(404))) {
            $record = [pscustomobject]@{ Exception = [pscustomobject]@{
                ResponseStatusCode = $status
                Response = [pscustomobject]@{ StatusCode = [Net.HttpStatusCode]::NotFound }
            } }
            Test-GraphNotFound $record | Should -BeFalse
        }
    }

    It 'keeps all receipts after <_>' -ForEach @(
        'delete error','403','text 404','empty success','wrong ID during removal','still visible','replacement after 404',
        'partial inventory','catalog still visible'
    ) {
        Set-Receipt
        Add-CleanupReads
        if ($_ -eq 'delete error') {
            Add-Step "DELETE $point" ([Exception]::new('failed'))
        } else {
            Add-Step "DELETE $point" $null
            switch ($_) {
                '403' { Add-Step "GET $point" ([Net.Http.HttpRequestException]::new('404', $null, [Net.HttpStatusCode]::Forbidden)) }
                'text 404' { Add-Step "GET $point" ([Exception]::new('404')) }
                'wrong ID during removal' { Add-Step "GET $point" (New-Installation 'different') }
                'empty success' { Add-Step "GET $point" $null }
                'still visible' { 1..12 | ForEach-Object { Add-Step "GET $point" $item } }
                default {
                    Add-Step "GET $point" $absent
                    if ($_ -eq 'replacement after 404') {
                        Add-Step $cleanupInventory (New-Page @((New-Installation 'another')))
                    } elseif ($_ -eq 'partial inventory') {
                        Add-Step $cleanupInventory (New-Page @() $next)
                        Add-Step "GET $next" ([Exception]::new('unavailable'))
                    } else {
                        Add-Step $cleanupInventory (New-Page)
                        Add-Step "DELETE $catalogUri" $null
                        1..12 | ForEach-Object { Add-Step "GET $catalogUri" $catalogApp }
                    }
                }
            }
        }
        { Invoke-RemoveBranch } | Should -Throw
        $writes | Should -HaveCount 0
    }

    It 'clears receipts only after both exact deletes and complete readbacks' {
        Set-Receipt
        Add-CleanupReads
        Add-Step "DELETE $point" $null
        Add-Step "GET $point" $item
        Add-Step "GET $point" $absent
        Add-Step $cleanupInventory (New-Page)
        Add-Step "DELETE $catalogUri" $null
        Add-Step "GET $catalogUri" $absent
        Invoke-RemoveBranch
        $writes | Should -HaveCount $receipts.Count
        $writes | Should -Contain 'DEVICE_NOTIFICATION_TEAMS_INSTALLATION_ID='
    }

    It 'avoids deleting an <_> personal installation' -ForEach 'adopted','absent' {
        $env:DEVICE_NOTIFICATION_TEAMS_CATALOG_OWNERSHIP = 'adopted'
        if ($_ -eq 'adopted') {
            Set-Receipt 'adopted'
            Add-CleanupReads
        } else {
            Set-Receipt
            Add-Step $catalogRead $catalogApp
            Add-Step $cleanupInventory (New-Page)
            Add-Step $cleanupRead $absent
        }
        Invoke-RemoveBranch
        $writes | Should -HaveCount $receipts.Count
    }
}
