#Requires -Version 7.6

# Private helpers shared by personal installation and cleanup. Callers supply
# the already-bound recipient and catalog ID. Inventory never grants ownership.
function Assert-TeamsPersonalInstallation {
    param($Installation, [string] $CatalogId, [string] $ExpectedId, [switch] $IncludeDefinition)

    if ($null -eq $Installation -or $Installation.GetType() -ne [System.Management.Automation.PSCustomObject] -or
        $Installation.id -isnot [string] -or [string]::IsNullOrWhiteSpace($Installation.id) -or
        $Installation.id -in @('.', '..') -or
        ($ExpectedId -and -not [string]::Equals($Installation.id, $ExpectedId, [StringComparison]::Ordinal)) -or
        $null -eq $Installation.teamsApp -or $Installation.teamsApp.GetType() -ne [System.Management.Automation.PSCustomObject] -or
        $Installation.teamsApp.externalId -isnot [string] -or $Installation.teamsApp.id -isnot [string] -or
        [string]::IsNullOrWhiteSpace($CatalogId) -or
        -not [string]::Equals($Installation.teamsApp.id, $CatalogId, [StringComparison]::Ordinal) -or
        -not [string]::Equals($Installation.teamsApp.externalId, $env:AZURE_WORKLOAD_CLIENT_ID, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The personal installation does not match the exact installation, catalog and workload identity.'
    }
    if ($IncludeDefinition -and ($null -eq $Installation.teamsAppDefinition -or
            $Installation.teamsAppDefinition.GetType() -ne [System.Management.Automation.PSCustomObject] -or
            $Installation.teamsAppDefinition.version -isnot [string] -or
            [string]::IsNullOrWhiteSpace($Installation.teamsAppDefinition.version))) {
        throw 'Invalid personal installation definition.'
    }
}

function Get-TeamsPersonalInstallation {
    param([string] $EncodedUserId, [string] $CatalogId, [switch] $IncludeDefinition)

    $collection = "/v1.0/users/$EncodedUserId/teamwork/installedApps"
    $filter = [uri]::EscapeDataString("teamsApp/externalId eq '$($env:AZURE_WORKLOAD_CLIENT_ID)'")
    $expand = if ($IncludeDefinition) { 'teamsApp,teamsAppDefinition' } else { 'teamsApp' }
    $uri = "${collection}?`$filter=$filter&`$expand=$expand"
    $visited = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $installation = $null
    do {
        if ($visited.Count -ge 100 -or -not $visited.Add($uri)) { throw 'Incomplete personal installation inventory.' }
        $response = Invoke-MgGraphRequest -Method GET -Uri $uri -OutputType PSObject
        if ($null -eq $response -or $response.GetType() -ne [System.Management.Automation.PSCustomObject] -or
            $response.value -isnot [array]) { throw 'Invalid personal installation inventory.' }
        foreach ($item in $response.value) {
            if ($null -ne $installation) { throw 'More than one personal installation matches the Teams app.' }
            Assert-TeamsPersonalInstallation $item $CatalogId -IncludeDefinition:$IncludeDefinition
            $installation = $item
        }
        $uri = $response.PSObject.Properties['@odata.nextLink']?.Value
        if ($null -ne $uri -and ($uri -isnot [string] -or
            -not $uri.StartsWith("https://graph.microsoft.com${collection}?", [StringComparison]::Ordinal) -or
            $uri -match '[#\s]' -or $uri.EndsWith('?'))) {
            throw 'Unexpected continuation for the personal installation inventory.'
        }
    } while ($uri)
    return $installation
}

# Graph v1.0 documents 201 with an empty body. Location is optional and
# only identifies the created installation if it names this exact resource.
function Get-TeamsPersonalCreateEvidence {
    param([Net.Http.HttpResponseMessage] $Response, [string] $EncodedUserId)

    $collection = "/v1.0/users/$EncodedUserId/teamwork/installedApps"
    $endpoint = "https://graph.microsoft.com$collection"
    $request = $Response.RequestMessage
    if ($Response.StatusCode -ne [Net.HttpStatusCode]::Created -or
        ($null -ne $request -and ($request.Method.Method -cne 'POST' -or
            -not [string]::Equals($request.RequestUri.OriginalString, $endpoint, [StringComparison]::Ordinal)))) {
        throw 'Personal installation creation was not confirmed.'
    }
    if ($Response.Content.ReadAsStream().ReadByte() -ne -1) {
        throw 'Unexpected personal installation response body. Reconcile the pending installation.'
    }

    # Inspect raw values so malformed or repeated fields cannot look absent.
    # Other identity headers can veto ownership but cannot establish it.
    $reportedId = $null
    $hasLocation = $false
    foreach ($headers in @($Response.Headers, $Response.Content.Headers, $Response.TrailingHeaders)) {
        foreach ($name in 'Location', 'Content-Location', 'OData-EntityId') {
            if (-not $headers.NonValidated.Contains($name)) { continue }
            $values = $headers.NonValidated[$name]
            if ($values.Count -ne 1 -or ($name -eq 'Location' -and
                    -not [object]::ReferenceEquals($headers, $Response.Headers))) {
                throw 'Ambiguous personal installation response headers.'
            }
            $value = $values[0]
            if ($value.StartsWith("$endpoint/", [StringComparison]::Ordinal)) {
                $segment = $value.Substring($endpoint.Length + 1)
            } elseif ($value.StartsWith("$collection/", [StringComparison]::Ordinal)) {
                $segment = $value.Substring($collection.Length + 1)
            } else {
                throw 'Unscoped personal installation response identity.'
            }
            if ($segment -cnotmatch '\A(?:[A-Za-z0-9._~+=-]|%[A-Fa-f0-9]{2})+\z') {
                throw 'Invalid personal installation response identity.'
            }
            $id = [uri]::UnescapeDataString($segment)
            if ($id -in @('.', '..') -or $id -match '[\s\p{C}\uFFFD]' -or
                ($null -ne $reportedId -and -not [string]::Equals($reportedId, $id, [StringComparison]::Ordinal))) {
                throw 'Conflicting personal installation response identity.'
            }
            if ($name -eq 'Location') { $hasLocation = $true }
            $reportedId = $id
        }
    }
    return [pscustomobject]@{ Id = $reportedId; HasLocation = $hasLocation }
}
