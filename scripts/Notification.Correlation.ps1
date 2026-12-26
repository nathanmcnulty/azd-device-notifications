#Requires -Version 7.6

# Match the case-sensitive wire routing keys, independent of PowerShell's
# case folding and last-property-wins JSON conversion.
function Get-CorrelationTransport {
    param([string] $EventName)

    $options = [Text.Json.JsonDocumentOptions]@{ AllowDuplicateProperties = $false; MaxDepth = 32 }
    $document = [Text.Json.JsonDocument]::Parse($env:DEVICE_NOTIFICATION_ROUTING_JSON, $options)
    try {
        $routes = $document.RootElement.GetProperty('events').GetProperty($EventName)
        $user = $routes.GetProperty('user')
        $admin = $routes.GetProperty('admin')
        if ($routes.GetPropertyCount() -eq 2) {
            if ($user.GetArrayLength() -eq 1 -and $admin.GetArrayLength() -eq 0 -and
                $user[0].GetString().Equals('teamsDm')) { return 'teamsDm' }
            if ($admin.GetArrayLength() -eq 1 -and $user.GetArrayLength() -eq 0 -and
                $admin[0].GetString().Equals('teamsWebhook')) { return 'teamsWebhook' }
        }
        throw 'Unexpected route selection.'
    } finally {
        $document.Dispose()
    }
}

# Reserve the actual destination before the single request. Never reopen a
# user-supplied path to write evidence, or replace an existing receipt.
function Open-PrivateCorrelationReceipt {
    param([string] $Path)

    if (-not [IO.Path]::IsPathFullyQualified($Path) -or $Path -match '[\x00-\x1f*?\[\]]' -or
        $Path -match '(^|[\\/])\.\.?([\\/]|$)' -or $Path.StartsWith('\\') -or $Path.StartsWith('//') -or
        [IO.Path]::GetExtension($Path) -cne '.json') {
        throw 'Choose an absolute local JSON file path.'
    }
    $file = [IO.FileInfo]::new($Path)
    $parent = $file.Directory
    $repo = [IO.Directory]::GetParent($PSScriptRoot).FullName
    if ($IsWindows) {
        if ($file.FullName.Substring(2).Contains(':') -or
            [IO.DriveInfo]::new($parent.Root.FullName).DriveType -ne [IO.DriveType]::Fixed) {
            throw 'A local fixed drive is required.'
        }
    }
    for ($dir = $parent; $null -ne $dir; $dir = $dir.Parent) {
        if (-not $dir.Exists -or ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            $dir.FullName -eq $repo -or $dir.Name -eq '.git' -or
            [IO.Path]::Exists([IO.Path]::Combine($dir.FullName, '.git'))) {
            throw 'Use a private directory outside source control without links.'
        }
    }

    if ($IsWindows) {
        $owner = [Security.Principal.WindowsIdentity]::GetCurrent().User
        $acl = [IO.FileSystemAclExtensions]::GetAccessControl($parent)
        if (-not $acl.GetOwner([Security.Principal.SecurityIdentifier]).Equals($owner)) {
            throw 'The private directory must belong to the current user.'
        }
        foreach ($rule in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
            if ($rule.AccessControlType -eq 'Allow' -and -not $rule.IdentityReference.Equals($owner)) {
                throw 'Use an owner-only receipt directory.'
            }
        }
        $security = [Security.AccessControl.FileSecurity]::new()
        $security.SetAccessRuleProtection($true, $false)
        $security.SetOwner($owner)
        $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($owner, 'FullControl', 'Allow'))
        $stream = [IO.FileSystemAclExtensions]::Create($file, 'CreateNew', 'Write, ReadPermissions', 'None', 4096, 'None', $security)
        return [pscustomobject]@{ Stream = $stream; Identity = $null }
    }

    $private = [IO.UnixFileMode]'UserRead, UserWrite'
    if ([IO.File]::GetUnixFileMode($parent.FullName) -ne ($private -bor [IO.UnixFileMode]::UserExecute)) {
        throw 'Use an owner-only receipt directory.'
    }
    $stream = [IO.FileStream]::new($file.FullName, [IO.FileStreamOptions]@{
        Mode = 'CreateNew'; Access = 'Write'; Share = 'None'; UnixCreateMode = $private
    })
    try {
        if ([IO.File]::GetUnixFileMode($stream.SafeFileHandle) -ne $private) {
            throw 'Unable to establish private receipt permissions.'
        }
        $identity = (Get-Item -LiteralPath $file.FullName -Force).UnixStat
        if ($identity.UserId -ne (Get-Item -LiteralPath $parent.FullName -Force).UnixStat.UserId) {
            throw 'Unexpected receipt directory owner.'
        }
        return [pscustomobject]@{ Stream = $stream; Identity = $identity }
    } catch {
        $stream.Dispose()
        throw
    }
}

function Test-PrivateCorrelationFile {
    param($Reservation)

    if ($IsWindows) {
        # FileShare.None also prevents replacement while the handle is open.
        $acl = [IO.FileSystemAclExtensions]::GetAccessControl($Reservation.Stream)
        $owner = [Security.Principal.WindowsIdentity]::GetCurrent().User
        $rules = $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])
        return $acl.AreAccessRulesProtected -and $acl.GetOwner([Security.Principal.SecurityIdentifier]).Equals($owner) -and
            $rules.Count -eq 1 -and $rules[0].AccessControlType -eq 'Allow' -and $rules[0].IdentityReference.Equals($owner)
    }
    $path = $Reservation.Stream.Name
    $item = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    if ($null -eq $item -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $false }
    $current = $item.UnixStat
    return [IO.File]::GetUnixFileMode($item.DirectoryName) -eq [IO.UnixFileMode]'UserRead, UserWrite, UserExecute' -and
        $null -ne $current -and $current.DeviceId -eq $Reservation.Identity.DeviceId -and
        $current.Inode -eq $Reservation.Identity.Inode -and $current.HardlinkCount -eq 1 -and
        [IO.File]::GetUnixFileMode($Reservation.Stream.SafeFileHandle) -eq [IO.UnixFileMode]'UserRead, UserWrite'
}

function Write-PrivateCorrelationReceipt {
    param($Response, [string] $EventName, [string] $Transport, [IO.FileStream] $Stream)

    # Use the exact wire schema. JsonDocument rejects duplicate members before
    # any case folding, singleton unwrapping or truthy string conversion.
    if ($Response -is [array] -or $Response.StatusCode -isnot [int] -or
        $Response.StatusCode -notin 200, 502 -or $Response.Content -isnot [string] -or
        $Response.Content.Length -gt 16384) { throw 'Invalid response.' }
    $options = [Text.Json.JsonDocumentOptions]@{ AllowDuplicateProperties = $false; MaxDepth = 8 }
    $document = [Text.Json.JsonDocument]::Parse($Response.Content, $options)
    try {
        $root = $document.RootElement
        $summary = $root.GetProperty('summary')
        $routes = $summary.GetProperty('routes')
        $card = $root.GetProperty('testCard')
        $review = $Response.StatusCode -eq 502
        $audience = if ($Transport -ceq 'teamsDm') { 'user' } else { 'admin' }
        $status = if ($review) { 'reviewRequired' } else { 'delivered' }
        $result = if ($review) { 'failed' } else { 'succeeded' }
        $ack = $card.GetProperty('providerAcknowledgement').GetString()
        $marker = $card.GetProperty('marker').GetString()

        # The failure can include a diagnostic message. Never copy it.
        if ($root.GetPropertyCount() -ne 5 -and -not ($review -and $root.GetPropertyCount() -eq 6 -and
                $root.GetProperty('message').ValueKind -eq 'String')) { throw 'Unexpected response fields.' }
        if (-not $root.GetProperty('eventType').GetString().Equals($EventName) -or
            -not $root.GetProperty('status').GetString().Equals($result) -or
            $root.GetProperty('success').GetBoolean() -ne (-not $review) -or
            $summary.GetPropertyCount() -ne 5 -or $routes.GetArrayLength() -ne 1 -or
            $summary.GetProperty('selectedRoutes').GetRawText() -cne '1' -or
            $summary.GetProperty('alreadyDeliveredRoutes').GetRawText() -cne '0' -or
            $summary.GetProperty('deliveredRoutes').GetRawText() -cne [string][int](-not $review) -or
            $summary.GetProperty('unavailableRoutes').GetRawText() -cne [string][int]$review) {
            throw 'Inconsistent synthetic summary.'
        }
        $route = $routes[0]
        if ($route.GetPropertyCount() -ne 3 -or
            -not $route.GetProperty('audience').GetString().Equals($audience) -or
            -not $route.GetProperty('transport').GetString().Equals($Transport) -or
            -not $route.GetProperty('status').GetString().Equals($status) -or
            $card.GetPropertyCount() -ne 3 -or $marker -cnotmatch '\A[0-9a-f]{32}\z' -or
            -not $card.GetProperty('recipientReceipt').GetString().Equals('unverified') -or
            -not ($ack.Equals('acknowledged') -or ($review -and $ack.Equals('unconfirmed')))) {
            throw 'Invalid synthetic card evidence.'
        }

        $receipt = [Collections.Generic.Dictionary[string,string]]::new()
        $receipt.Add('eventType', $EventName)
        $receipt.Add('audience', $audience)
        $receipt.Add('transport', $Transport)
        $receipt.Add('routeStatus', $status)
        $receipt.Add('providerAcknowledgement', $ack)
        $receipt.Add('recipientReceipt', 'unverified')
        $receipt.Add('marker', $marker)
        $bytes = [Text.Json.JsonSerializer]::SerializeToUtf8Bytes($receipt, $receipt.GetType())
        $Stream.Write($bytes, 0, $bytes.Length)
        $Stream.Flush($true)
        return $status
    } finally {
        $document.Dispose()
    }
}
