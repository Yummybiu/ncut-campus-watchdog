<#
.SYNOPSIS
Install or update the NCUT connectivity monitor for the current Windows user.

.PARAMETER Username
Campus account to monitor.

.PARAMETER DoNotStart
Leave the main task stopped after installation. The installer still runs
diagnostics and starts the route helper. The monitor can start at next logon.

.PARAMETER AllowFallbackRelogin
Allow a new login when the portal cannot report the remaining quota.
Omitting this switch preserves the current setting on upgrades.

.EXAMPLE
.\install.ps1 -DoNotStart
#>
[CmdletBinding()]
param(
    [string]$Username,
    [switch]$DoNotStart,
    [switch]$AllowFallbackRelogin,
    [Parameter(DontShow = $true)][string]$ExpectedUserSid
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$taskName = 'NCUT Campus Watchdog'
$routeTaskName = 'NCUT Campus Route Helper'
$taskPath = '\'
$installRoot = Join-Path $env:LOCALAPPDATA 'NCUTCampusWatchdog'
$appRoot = Join-Path $installRoot 'app'
$dataRoot = Join-Path $installRoot 'data'
$routeRoot = Join-Path $env:ProgramData 'NCUTCampusWatchdog'
$windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
if (-not (Test-Path -LiteralPath $windowsPowerShell)) {
    throw "Windows PowerShell 5.1 was not found: $windowsPowerShell"
}

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-CurrentUserIsLocalAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $userSid = $identity.User.Value
    $tokenGroupSids = @($identity.Groups | ForEach-Object { $_.Value })
    try {
        $members = @(Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction Stop)
        return [bool]($members | Where-Object {
            $_.SID.Value -eq $userSid -or $tokenGroupSids -contains $_.SID.Value
        })
    }
    catch {
        return $false
    }
}

function Quote-PowerShellArgument {
    param([Parameter(Mandatory = $true)][string]$Value)
    return '"' + ($Value -replace '"', '\"') + '"'
}

function New-InstallDirectorySecurity {
    $currentIdentity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $systemSid = New-Object Security.Principal.SecurityIdentifier('S-1-5-18')
    $inheritance = [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
    $propagation = [Security.AccessControl.PropagationFlags]::None
    $rights = [Security.AccessControl.FileSystemRights]::FullControl
    $allow = [Security.AccessControl.AccessControlType]::Allow
    $security = New-Object Security.AccessControl.DirectorySecurity
    $security.SetAccessRuleProtection($true, $false)
    $security.SetOwner($currentIdentity.User)
    $security.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($currentIdentity.User, $rights, $inheritance, $propagation, $allow)))
    $security.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($systemSid, $rights, $inheritance, $propagation, $allow)))
    return $security
}

function New-RouteHelperDirectorySecurity {
    $systemSid = New-Object Security.Principal.SecurityIdentifier('S-1-5-18')
    $administratorsSid = New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')
    $usersSid = New-Object Security.Principal.SecurityIdentifier('S-1-5-32-545')
    $inheritance = [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
    $propagation = [Security.AccessControl.PropagationFlags]::None
    $allow = [Security.AccessControl.AccessControlType]::Allow
    $security = New-Object Security.AccessControl.DirectorySecurity
    $security.SetAccessRuleProtection($true, $false)
    $security.SetOwner($administratorsSid)
    $security.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($systemSid, 'FullControl', $inheritance, $propagation, $allow)))
    $security.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($administratorsSid, 'FullControl', $inheritance, $propagation, $allow)))
    $security.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($usersSid, 'ReadAndExecute', $inheritance, $propagation, $allow)))
    return $security
}

function New-RouteHelperFileSecurity {
    $systemSid = New-Object Security.Principal.SecurityIdentifier('S-1-5-18')
    $administratorsSid = New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')
    $usersSid = New-Object Security.Principal.SecurityIdentifier('S-1-5-32-545')
    $allow = [Security.AccessControl.AccessControlType]::Allow
    $security = New-Object Security.AccessControl.FileSecurity
    $security.SetAccessRuleProtection($true, $false)
    $security.SetOwner($administratorsSid)
    $security.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($systemSid, 'FullControl', $allow)))
    $security.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($administratorsSid, 'FullControl', $allow)))
    $security.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($usersSid, 'ReadAndExecute', $allow)))
    return $security
}

function Protect-InstallDirectory {
    param([Parameter(Mandatory = $true)][string]$Path)
    [IO.Directory]::SetAccessControl($Path, (New-InstallDirectorySecurity))
}

function New-ProtectedRouteStage {
    $path = Join-Path $env:ProgramData ('.NCUTCampusWatchdog.install.' + [Guid]::NewGuid().ToString('N'))
    [IO.Directory]::CreateDirectory($path, (New-RouteHelperDirectorySecurity)) | Out-Null
    return $path
}

function Protect-RouteHelperFile {
    param([Parameter(Mandatory = $true)][string]$Path)
    if ((Get-Item -LiteralPath $Path).PSIsContainer -or (Test-IsReparsePoint -Path $Path)) {
        throw "Expected a regular route helper file: $Path"
    }
    [IO.File]::SetAccessControl($Path, (New-RouteHelperFileSecurity))
}

function Test-IsReparsePoint {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    return ([IO.File]::GetAttributes($Path) -band [IO.FileAttributes]::ReparsePoint) -ne 0
}

function Remove-TreeWithoutFollowingLinks {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $attributes = [IO.File]::GetAttributes($Path)
    $isDirectory = ($attributes -band [IO.FileAttributes]::Directory) -ne 0
    $isReparsePoint = ($attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0
    if (-not $isDirectory) {
        [IO.File]::SetAttributes($Path, [IO.FileAttributes]::Normal)
        [IO.File]::Delete($Path)
        return
    }
    if ($isReparsePoint) {
        [IO.Directory]::Delete($Path)
        return
    }
    foreach ($entry in [IO.Directory]::EnumerateFileSystemEntries($Path)) {
        Remove-TreeWithoutFollowingLinks -Path $entry
    }
    [IO.Directory]::Delete($Path)
}

function Test-IsExpectedTask {
    param(
        $Task,
        [Parameter(Mandatory = $true)][string]$ExpectedExecutable,
        [Parameter(Mandatory = $true)][string]$ExpectedArguments,
        [Parameter(Mandatory = $true)][string[]]$ExpectedUserIds
    )
    if (-not $Task) { return $false }
    $actions = @($Task.Actions)
    $principalUserId = [string]$Task.Principal.UserId
    return $actions.Count -eq 1 -and
        [string]$Task.TaskPath -eq $taskPath -and
        $ExpectedUserIds -contains $principalUserId -and
        [string]$actions[0].Execute -ieq $ExpectedExecutable -and
        [string]$actions[0].Arguments -ieq $ExpectedArguments
}

function Get-FileSnapshot {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (Test-Path -LiteralPath $Path) {
        if ((Get-Item -LiteralPath $Path).PSIsContainer -or (Test-IsReparsePoint -Path $Path)) {
            throw "Expected a regular file: $Path"
        }
        return [pscustomobject]@{ exists = $true; bytes = [IO.File]::ReadAllBytes($Path) }
    }
    return [pscustomobject]@{ exists = $false; bytes = $null }
}

function Restore-FileSnapshot {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Snapshot
    )
    if ($Snapshot.exists) {
        [IO.File]::WriteAllBytes($Path, [byte[]]$Snapshot.bytes)
    }
    elseif (Test-Path -LiteralPath $Path) {
        Remove-Item -LiteralPath $Path -Force
    }
}

function Write-Utf8Text {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Value
    )
    [IO.File]::WriteAllText($Path, $Value, (New-Object Text.UTF8Encoding($false)))
}

function ConvertTo-SafeRouteRecord {
    param($Record, [string[]]$AllowedPrefixes)
    try {
        $destinationPrefix = [string]$Record.destinationPrefix
        $interfaceIndex = 0
        $nextHop = [string]$Record.nextHop
        $parsedNextHop = $null
        if ($AllowedPrefixes -notcontains $destinationPrefix -or
            -not [int]::TryParse([string]$Record.interfaceIndex, [ref]$interfaceIndex) -or
            $interfaceIndex -le 0 -or
            -not [Net.IPAddress]::TryParse($nextHop, [ref]$parsedNextHop) -or
            $parsedNextHop.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork -or
            $nextHop -eq '0.0.0.0') {
            return $null
        }
        return [pscustomobject]@{
            destinationPrefix = $destinationPrefix
            interfaceIndex = $interfaceIndex
            nextHop = $nextHop
        }
    }
    catch {
        return $null
    }
}

function Get-SafeRouteRecords {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][string[]]$AllowedPrefixes
    )
    foreach ($candidate in @(
        (Join-Path $Root 'managed-routes.json'),
        (Join-Path $Root 'managed-routes.json.bak')
    )) {
        if (-not (Test-Path -LiteralPath $candidate)) { continue }
        try {
            $item = Get-Item -LiteralPath $candidate
            if ($item.PSIsContainer -or (Test-IsReparsePoint -Path $candidate) -or $item.Length -gt 65536) {
                throw 'route state is not a small regular file'
            }
            $records = @()
            foreach ($record in @(Get-Content -LiteralPath $candidate -Raw | ConvertFrom-Json)) {
                $safeRecord = ConvertTo-SafeRouteRecord -Record $record -AllowedPrefixes $AllowedPrefixes
                if (-not $safeRecord) { continue }
                $duplicate = $records | Where-Object {
                    $_.destinationPrefix -eq $safeRecord.destinationPrefix -and
                    $_.interfaceIndex -eq $safeRecord.interfaceIndex -and
                    $_.nextHop -eq $safeRecord.nextHop
                } | Select-Object -First 1
                if (-not $duplicate) { $records += $safeRecord }
            }
            return @($records)
        }
        catch {
            Write-Warning "Ignoring invalid existing route state $candidate`: $($_.Exception.Message)"
        }
    }
    return @()
}

function Get-SafeRoutePrefixes {
    param([Parameter(Mandatory = $true)][string]$Root)
    $path = Join-Path $Root 'route-addresses.json'
    if (-not (Test-Path -LiteralPath $path)) { return @() }
    try {
        $item = Get-Item -LiteralPath $path
        if ($item.PSIsContainer -or (Test-IsReparsePoint -Path $path) -or $item.Length -gt 65536) {
            throw 'route allowlist is not a small regular file'
        }
        $document = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        $addresses = @($document.addresses | ForEach-Object { [string]$_ } | Sort-Object -Unique)
        if ($addresses.Count -eq 0 -or $addresses.Count -gt 10) {
            throw 'route allowlist has an invalid size'
        }
        $prefixes = @()
        foreach ($address in $addresses) {
            $parsedAddress = $null
            if (-not [Net.IPAddress]::TryParse($address, [ref]$parsedAddress) -or
                $parsedAddress.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) {
                throw "route address is not IPv4: $address"
            }
            $prefixes += "$address/32"
        }
        return @($prefixes)
    }
    catch {
        Write-Warning "Ignoring invalid existing route allowlist $path`: $($_.Exception.Message)"
        return @()
    }
}

function Remove-SafeRouteRecords {
    param([array]$Records)
    foreach ($record in @($Records)) {
        Get-NetRoute `
            -AddressFamily IPv4 `
            -DestinationPrefix $record.destinationPrefix `
            -InterfaceIndex ([int]$record.interfaceIndex) `
            -ErrorAction SilentlyContinue |
            Where-Object { $_.NextHop -eq $record.nextHop } |
            Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue
    }
}

function Get-PresentSafeRouteRecords {
    param([array]$Records)
    $present = @()
    foreach ($record in @($Records)) {
        $existing = Get-NetRoute `
            -AddressFamily IPv4 `
            -DestinationPrefix $record.destinationPrefix `
            -InterfaceIndex ([int]$record.interfaceIndex) `
            -ErrorAction SilentlyContinue |
            Where-Object { $_.NextHop -eq $record.nextHop } |
            Select-Object -First 1
        if ($existing) { $present += $record }
    }
    return @($present)
}

function Restore-SafeRouteRecords {
    param([array]$Records)
    foreach ($record in @($Records)) {
        try {
            $existing = Get-NetRoute `
                -AddressFamily IPv4 `
                -DestinationPrefix $record.destinationPrefix `
                -InterfaceIndex ([int]$record.interfaceIndex) `
                -ErrorAction SilentlyContinue |
                Where-Object { $_.NextHop -eq $record.nextHop } |
                Select-Object -First 1
            if (-not $existing) {
                New-NetRoute `
                    -AddressFamily IPv4 `
                    -DestinationPrefix $record.destinationPrefix `
                    -InterfaceIndex ([int]$record.interfaceIndex) `
                    -NextHop $record.nextHop `
                    -RouteMetric 1 `
                    -PolicyStore ActiveStore `
                    -Confirm:$false | Out-Null
            }
        }
        catch {
            Write-Warning "Could not restore route $($record.destinationPrefix): $($_.Exception.Message)"
        }
    }
}

function Remove-TaskIfPresent {
    param([Parameter(Mandatory = $true)][string]$Name)
    if (Get-ScheduledTask -TaskPath $taskPath -TaskName $Name -ErrorAction SilentlyContinue) {
        Stop-ScheduledTask -TaskPath $taskPath -TaskName $Name -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskPath $taskPath -TaskName $Name -Confirm:$false -ErrorAction SilentlyContinue
    }
}

function Assert-TaskRunning {
    param([Parameter(Mandatory = $true)][string]$Name)
    $consecutiveRunningSamples = 0
    for ($attempt = 0; $attempt -lt 40; $attempt++) {
        Start-Sleep -Milliseconds 250
        $task = Get-ScheduledTask -TaskPath $taskPath -TaskName $Name -ErrorAction Stop
        if ($task.State -eq 'Running') {
            $consecutiveRunningSamples += 1
            if ($consecutiveRunningSamples -ge 8) { return }
        }
        else {
            $consecutiveRunningSamples = 0
        }
    }
    $info = Get-ScheduledTaskInfo -TaskPath $taskPath -TaskName $Name -ErrorAction SilentlyContinue
    $result = if ($info) { $info.LastTaskResult } else { 'unknown' }
    throw "Scheduled task $Name did not remain running (last result: $result)."
}

function Assert-TaskStopped {
    param([Parameter(Mandatory = $true)][string]$Name)
    for ($attempt = 0; $attempt -lt 20; $attempt++) {
        $task = Get-ScheduledTask -TaskPath $taskPath -TaskName $Name -ErrorAction SilentlyContinue
        if (-not $task -or $task.State -ne 'Running') { return }
        Start-Sleep -Milliseconds 250
    }
    throw "Scheduled task $Name did not stop."
}

$currentIdentity = [Security.Principal.WindowsIdentity]::GetCurrent()
$currentUserSid = $currentIdentity.User.Value
if (-not (Test-IsAdministrator)) {
    if (-not (Test-CurrentUserIsLocalAdministrator)) {
        throw 'The current Windows account must be a local administrator. Do not install by entering credentials for a different administrator account, because DPAPI credentials must remain bound to the logged-in user.'
    }
    $arguments = @(
        '-NoProfile',
        '-ExecutionPolicy', 'Bypass',
        '-File', (Quote-PowerShellArgument $PSCommandPath),
        '-ExpectedUserSid', (Quote-PowerShellArgument $currentUserSid)
    )
    if ($Username) {
        $arguments += '-Username'
        $arguments += Quote-PowerShellArgument $Username
    }
    if ($DoNotStart) { $arguments += '-DoNotStart' }
    if ($AllowFallbackRelogin) { $arguments += '-AllowFallbackRelogin' }
    $elevated = Start-Process -FilePath $windowsPowerShell -ArgumentList $arguments -Verb RunAs -Wait -PassThru
    exit $elevated.ExitCode
}
if ($ExpectedUserSid -and $ExpectedUserSid -ne $currentUserSid) {
    throw 'UAC switched to a different Windows account. Installation was stopped so DPAPI credentials and the scheduled task cannot be bound to the wrong user.'
}

$node = Get-Command node.exe -ErrorAction SilentlyContinue
if (-not $node) { $node = Get-Command node -ErrorAction SilentlyContinue }
if (-not $node) {
    throw 'Node.js 18 or newer is required before installation.'
}
$nodeVersion = (& $node.Source --version).TrimStart('v').Split('.')[0]
if ([int]$nodeVersion -lt 18) {
    throw "Node.js 18 or newer is required; found $(& $node.Source --version)."
}

$currentIdentity = [Security.Principal.WindowsIdentity]::GetCurrent()
$currentUserName = $currentIdentity.Name
$expectedWatchdogScript = Join-Path $appRoot 'watchdog.ps1'
$expectedRouteHelper = Join-Path $routeRoot 'route-helper.ps1'
$expectedMainTaskArguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -InstallRoot "{1}"' -f $expectedWatchdogScript, $installRoot
$expectedRouteTaskArguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}"' -f $expectedRouteHelper
$existingMainTask = Get-ScheduledTask -TaskPath $taskPath -TaskName $taskName -ErrorAction SilentlyContinue
$existingRouteTask = Get-ScheduledTask -TaskPath $taskPath -TaskName $routeTaskName -ErrorAction SilentlyContinue
$mainTaskIsExpected = Test-IsExpectedTask `
    -Task $existingMainTask `
    -ExpectedExecutable $windowsPowerShell `
    -ExpectedArguments $expectedMainTaskArguments `
    -ExpectedUserIds @($currentUserName, $currentUserSid)
$routeTaskIsExpected = Test-IsExpectedTask `
    -Task $existingRouteTask `
    -ExpectedExecutable $windowsPowerShell `
    -ExpectedArguments $expectedRouteTaskArguments `
    -ExpectedUserIds @('SYSTEM', 'NT AUTHORITY\SYSTEM', 'S-1-5-18')
if ($existingMainTask -and -not $mainTaskIsExpected) {
    throw "A different scheduled task already uses the name '$taskName'."
}
if ($existingRouteTask -and -not $routeTaskIsExpected) {
    throw "A different scheduled task already uses the name '$routeTaskName'."
}
if ((Test-Path -LiteralPath $routeRoot) -and -not $routeTaskIsExpected) {
    throw "An untrusted pre-existing route directory was found: $routeRoot. Rename or remove it after inspection, then rerun the installer."
}
if ((Test-Path -LiteralPath $routeRoot) -and (Test-IsReparsePoint -Path $routeRoot)) {
    throw "The existing route directory is a reparse point and will not be trusted: $routeRoot"
}
if ((Test-Path -LiteralPath $installRoot) -and (Test-IsReparsePoint -Path $installRoot)) {
    throw "The install directory is a reparse point and will not be used: $installRoot"
}

$existingMainXml = if ($existingMainTask) { Export-ScheduledTask -TaskPath $taskPath -TaskName $taskName } else { $null }
$existingRouteXml = if ($existingRouteTask) { Export-ScheduledTask -TaskPath $taskPath -TaskName $routeTaskName } else { $null }
$mainWasRunning = [bool]($existingMainTask -and $existingMainTask.State -eq 'Running')
$routeWasRunning = [bool]($existingRouteTask -and $existingRouteTask.State -eq 'Running')

if (-not (Test-Path -LiteralPath $installRoot)) {
    [IO.Directory]::CreateDirectory($installRoot, (New-InstallDirectorySecurity)) | Out-Null
}
else {
    Protect-InstallDirectory -Path $installRoot
}
New-Item -ItemType Directory -Path $dataRoot -Force | Out-Null

$configPath = Join-Path $installRoot 'config.json'
$credentialPath = Join-Path $installRoot 'credentials.json'
$configSnapshot = Get-FileSnapshot -Path $configPath
$credentialSnapshot = Get-FileSnapshot -Path $credentialPath
$appStage = Join-Path $installRoot ('.app.install.' + [Guid]::NewGuid().ToString('N'))
$routeStage = $null
$appBackup = Join-Path $installRoot ('.app.backup.' + [Guid]::NewGuid().ToString('N'))
$routeBackup = Join-Path $env:ProgramData ('.NCUTCampusWatchdog.backup.' + [Guid]::NewGuid().ToString('N'))
$taskChangesStarted = $false
$appCommitted = $false
$routeCommitted = $false
$appBackupCreated = $false
$routeBackupCreated = $false
$installationSucceeded = $false
$allowedPrefixes = @()
$obsoleteRouteRecords = @()
$originalRouteRecords = @()
$originalPresentRouteRecords = @()

try {
    if (-not $configSnapshot.exists) {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'config.example.json') -Destination $configPath
    }
    if ($AllowFallbackRelogin) {
        $configDocument = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
        $configDocument.monitor.fallbackReloginWhenQuotaUnknown = $true
        $configJson = ConvertTo-Json -InputObject $configDocument -Depth 10
        Write-Utf8Text -Path $configPath -Value ($configJson + [Environment]::NewLine)
    }

    $routeConfig = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
    $routeAddresses = @($routeConfig.portal.address)
    $routeAddresses = @($routeAddresses | Where-Object { $_ } | ForEach-Object { [string]$_ } | Sort-Object -Unique)
    if ($routeAddresses.Count -eq 0 -or $routeAddresses.Count -gt 10) {
        throw 'The route allowlist must contain between 1 and 10 addresses.'
    }
    foreach ($address in $routeAddresses) {
        $parsedAddress = $null
        if (-not [Net.IPAddress]::TryParse($address, [ref]$parsedAddress) -or
            $parsedAddress.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) {
            throw "Route address is not IPv4: $address"
        }
        $allowedPrefixes += "$address/32"
    }

    if (-not $Username) {
        $Username = Read-Host 'Campus network username/student ID'
    }
    if ([string]::IsNullOrWhiteSpace($Username)) {
        throw 'The campus network username cannot be empty.'
    }
    $securePassword = Read-Host 'Campus network password (stored with Windows DPAPI)' -AsSecureString
    if ($securePassword.Length -eq 0) {
        throw 'The campus network password cannot be empty.'
    }
    $credentialDocument = [pscustomobject]@{
        username = $Username.Trim()
        protectedPassword = ConvertFrom-SecureString -SecureString $securePassword
    }
    $credentialJson = ConvertTo-Json -InputObject $credentialDocument -Depth 3
    Write-Utf8Text -Path $credentialPath -Value ($credentialJson + [Environment]::NewLine)

    New-Item -ItemType Directory -Path $appStage | Out-Null
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'src') -Destination $appStage -Recurse
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'watchdog.ps1') -Destination $appStage
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'open-portal.ps1') -Destination $appStage
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'config.example.json') -Destination $appStage
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'uninstall.ps1') -Destination $appStage

    $routeStage = New-ProtectedRouteStage
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'route-helper.ps1') -Destination $routeStage
    $routeAddressDocument = [pscustomobject]@{ addresses = $routeAddresses }
    Write-Utf8Text `
        -Path (Join-Path $routeStage 'route-addresses.json') `
        -Value ((ConvertTo-Json -InputObject $routeAddressDocument -Depth 3) + [Environment]::NewLine)

    if ($existingRouteTask) {
        Stop-ScheduledTask -TaskPath $taskPath -TaskName $routeTaskName -ErrorAction SilentlyContinue
        Assert-TaskStopped -Name $routeTaskName
    }
    if ($routeTaskIsExpected -and (Test-Path -LiteralPath $routeRoot)) {
        $oldAllowedPrefixes = @(Get-SafeRoutePrefixes -Root $routeRoot)
        $oldRecords = @()
        if ($oldAllowedPrefixes.Count -gt 0) {
            $oldRecords = @(Get-SafeRouteRecords -Root $routeRoot -AllowedPrefixes $oldAllowedPrefixes)
        }
        $originalRouteRecords = @($oldRecords)
        $originalPresentRouteRecords = @(Get-PresentSafeRouteRecords -Records $oldRecords)
        $preservedRecords = @($oldRecords | Where-Object { $allowedPrefixes -contains $_.destinationPrefix })
        $obsoleteRouteRecords = @($oldRecords | Where-Object { $allowedPrefixes -notcontains $_.destinationPrefix })
        if ($preservedRecords.Count -gt 0) {
            Write-Utf8Text `
                -Path (Join-Path $routeStage 'managed-routes.json') `
                -Value ((ConvertTo-Json -InputObject @($preservedRecords) -Depth 4) + [Environment]::NewLine)
        }
    }
    foreach ($protectedFile in @(
        (Join-Path $routeStage 'route-helper.ps1'),
        (Join-Path $routeStage 'route-addresses.json'),
        (Join-Path $routeStage 'managed-routes.json')
    )) {
        if (Test-Path -LiteralPath $protectedFile) {
            Protect-RouteHelperFile -Path $protectedFile
        }
    }

    if ($existingMainTask) {
        Stop-ScheduledTask -TaskPath $taskPath -TaskName $taskName -ErrorAction SilentlyContinue
        Assert-TaskStopped -Name $taskName
    }
    $watchdogScript = Join-Path $appStage 'watchdog.ps1'
    $routeHelper = Join-Path $routeStage 'route-helper.ps1'
    Write-Host 'Setting up the portal route and checking connectivity without signing in...'
    & $routeHelper -Once
    & $watchdogScript -Diagnose -InstallRoot $installRoot
    if ($LASTEXITCODE -ne 0) {
        throw 'Portal diagnosis failed. No watchdog task was started; fix the reported portal/configuration error and rerun install.ps1.'
    }

    if (Test-Path -LiteralPath $appRoot) {
        [IO.Directory]::Move($appRoot, $appBackup)
        $appBackupCreated = $true
    }
    [IO.Directory]::Move($appStage, $appRoot)
    $appCommitted = $true

    if (Test-Path -LiteralPath $routeRoot) {
        [IO.Directory]::Move($routeRoot, $routeBackup)
        $routeBackupCreated = $true
    }
    [IO.Directory]::Move($routeStage, $routeRoot)
    $routeCommitted = $true

    $taskChangesStarted = $true
    $action = New-ScheduledTaskAction -Execute $windowsPowerShell -Argument $expectedMainTaskArguments
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $currentUserName
    $principal = New-ScheduledTaskPrincipal -UserId $currentUserName -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -RestartCount 10 `
        -RestartInterval (New-TimeSpan -Minutes 1) `
        -ExecutionTimeLimit (New-TimeSpan -Days 3650) `
        -MultipleInstances IgnoreNew
    Register-ScheduledTask `
        -TaskPath $taskPath `
        -TaskName $taskName `
        -Action $action `
        -Trigger $trigger `
        -Principal $principal `
        -Settings $settings `
        -Description 'Checks internet access and the NCUT portal session before attempting to reconnect.' `
        -Force | Out-Null

    $routeAction = New-ScheduledTaskAction -Execute $windowsPowerShell -Argument $expectedRouteTaskArguments
    $routeTrigger = New-ScheduledTaskTrigger -AtStartup
    $routePrincipal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $routeSettings = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -RestartCount 10 `
        -RestartInterval (New-TimeSpan -Minutes 1) `
        -ExecutionTimeLimit (New-TimeSpan -Days 3650) `
        -MultipleInstances IgnoreNew
    Register-ScheduledTask `
        -TaskPath $taskPath `
        -TaskName $routeTaskName `
        -Action $routeAction `
        -Trigger $routeTrigger `
        -Principal $routePrincipal `
        -Settings $routeSettings `
        -Description 'Routes NCUT portal requests through the physical network adapter.' `
        -Force | Out-Null

    Start-ScheduledTask -TaskPath $taskPath -TaskName $routeTaskName
    Assert-TaskRunning -Name $routeTaskName
    if (-not $DoNotStart) {
        Start-ScheduledTask -TaskPath $taskPath -TaskName $taskName
        Assert-TaskRunning -Name $taskName
    }

    Remove-SafeRouteRecords -Records $obsoleteRouteRecords

    $installationSucceeded = $true
}
catch {
    $installationError = $_
    $routeDirectoryRestored = -not $routeBackupCreated
    $appDirectoryRestored = -not $appBackupCreated
    $configRestored = $true
    $credentialRestored = $true
    try { Stop-ScheduledTask -TaskPath $taskPath -TaskName $routeTaskName -ErrorAction SilentlyContinue }
    catch { Write-Warning "Could not stop $routeTaskName during rollback: $($_.Exception.Message)" }
    try { Stop-ScheduledTask -TaskPath $taskPath -TaskName $taskName -ErrorAction SilentlyContinue }
    catch { Write-Warning "Could not stop $taskName during rollback: $($_.Exception.Message)" }
    if ($taskChangesStarted) {
        try { Remove-TaskIfPresent -Name $routeTaskName }
        catch { Write-Warning "Could not remove the new $routeTaskName task: $($_.Exception.Message)" }
        try { Remove-TaskIfPresent -Name $taskName }
        catch { Write-Warning "Could not remove the new $taskName task: $($_.Exception.Message)" }
    }

    $newRouteRoot = if ($routeCommitted) { $routeRoot } else { $routeStage }
    if ($newRouteRoot -and (Test-Path -LiteralPath $newRouteRoot)) {
        try {
            $newRecords = @(Get-SafeRouteRecords -Root $newRouteRoot -AllowedPrefixes $allowedPrefixes)
            $createdRecords = @($newRecords | Where-Object {
                $candidate = $_
                -not ($originalPresentRouteRecords | Where-Object {
                    $_.destinationPrefix -eq $candidate.destinationPrefix -and
                    $_.interfaceIndex -eq $candidate.interfaceIndex -and
                    $_.nextHop -eq $candidate.nextHop
                } | Select-Object -First 1)
            })
            Remove-SafeRouteRecords -Records $createdRecords
            Restore-SafeRouteRecords -Records $originalPresentRouteRecords
        }
        catch {
            Write-Warning "Could not reconcile routes during rollback: $($_.Exception.Message)"
        }
        try {
            Remove-TreeWithoutFollowingLinks -Path $newRouteRoot
        }
        catch {
            Write-Warning "Could not remove the new route helper directory: $($_.Exception.Message)"
        }
    }
    if ($routeBackupCreated -and (Test-Path -LiteralPath $routeBackup)) {
        try {
            [IO.Directory]::Move($routeBackup, $routeRoot)
            $routeDirectoryRestored = $true
        }
        catch {
            Write-Warning "Could not restore the old route helper directory: $($_.Exception.Message)"
        }
    }

    try {
        if ($appCommitted -and (Test-Path -LiteralPath $appRoot)) {
            Remove-TreeWithoutFollowingLinks -Path $appRoot
        }
        elseif ((-not $appCommitted) -and (Test-Path -LiteralPath $appStage)) {
            Remove-TreeWithoutFollowingLinks -Path $appStage
        }
        if ($appBackupCreated -and (Test-Path -LiteralPath $appBackup)) {
            [IO.Directory]::Move($appBackup, $appRoot)
            $appDirectoryRestored = $true
        }
    }
    catch {
        Write-Warning "Could not restore the application directory: $($_.Exception.Message)"
    }

    try { Restore-FileSnapshot -Path $configPath -Snapshot $configSnapshot }
    catch {
        $configRestored = $false
        Write-Warning "Could not restore $configPath`: $($_.Exception.Message)"
    }
    try { Restore-FileSnapshot -Path $credentialPath -Snapshot $credentialSnapshot }
    catch {
        $credentialRestored = $false
        Write-Warning "Could not restore $credentialPath`: $($_.Exception.Message)"
    }
    $mainRestoreReady = $appDirectoryRestored -and $configRestored -and $credentialRestored

    if ($taskChangesStarted) {
        try {
            if ($existingMainXml -and $mainRestoreReady) {
                Register-ScheduledTask -TaskPath $taskPath -TaskName $taskName -Xml $existingMainXml -Force | Out-Null
            }
        }
        catch { Write-Warning "Could not restore the old $taskName definition: $($_.Exception.Message)" }
        try {
            if ($existingRouteXml -and $routeDirectoryRestored) {
                Register-ScheduledTask -TaskPath $taskPath -TaskName $routeTaskName -Xml $existingRouteXml -Force | Out-Null
            }
        }
        catch { Write-Warning "Could not restore the old $routeTaskName definition: $($_.Exception.Message)" }
    }
    else {
        if (-not $routeDirectoryRestored) {
            try { Remove-TaskIfPresent -Name $routeTaskName }
            catch { Write-Warning "Could not disable the unrestored $routeTaskName task: $($_.Exception.Message)" }
        }
        if (-not $mainRestoreReady) {
            try { Remove-TaskIfPresent -Name $taskName }
            catch { Write-Warning "Could not disable the unrestored $taskName task: $($_.Exception.Message)" }
        }
    }
    if ($routeWasRunning -and $routeDirectoryRestored -and (Get-ScheduledTask -TaskPath $taskPath -TaskName $routeTaskName -ErrorAction SilentlyContinue)) {
        try {
            Start-ScheduledTask -TaskPath $taskPath -TaskName $routeTaskName -ErrorAction Stop
            Assert-TaskRunning -Name $routeTaskName
        }
        catch { Write-Warning "Could not restart the old $routeTaskName task: $($_.Exception.Message)" }
    }
    if ($mainWasRunning -and $mainRestoreReady -and (Get-ScheduledTask -TaskPath $taskPath -TaskName $taskName -ErrorAction SilentlyContinue)) {
        try {
            Start-ScheduledTask -TaskPath $taskPath -TaskName $taskName -ErrorAction Stop
            Assert-TaskRunning -Name $taskName
        }
        catch { Write-Warning "Could not restart the old $taskName task: $($_.Exception.Message)" }
    }
    throw $installationError
}
finally {
    if ($installationSucceeded) {
        foreach ($backup in @($appBackup, $routeBackup)) {
            if (Test-Path -LiteralPath $backup) {
                try { Remove-TreeWithoutFollowingLinks -Path $backup }
                catch { Write-Warning "Could not remove installation backup $backup`: $($_.Exception.Message)" }
            }
        }
    }
    else {
        foreach ($stage in @($appStage, $routeStage)) {
            if ($stage -and (Test-Path -LiteralPath $stage)) {
                try { Remove-TreeWithoutFollowingLinks -Path $stage }
                catch { Write-Warning "Could not remove installation stage $stage`: $($_.Exception.Message)" }
            }
        }
    }
}

Write-Host "Installed in $installRoot"
Write-Host "Route helper running: $routeTaskName"
Write-Host "Log file: $(Join-Path $dataRoot 'watchdog.log')"
if ($DoNotStart) {
    Write-Host "The monitor is registered but was not started. It can start at your next Windows logon."
    Write-Host 'To check connectivity once without signing in or out, run the following in PowerShell.'
    Write-Host 'The check still sends network requests and updates local state.'
    Write-Host ('  & "{0}" -Once -DryRun' -f $expectedWatchdogScript)
    Write-Host 'To start monitoring now, run'
    Write-Host ("  Start-ScheduledTask -TaskPath '{0}' -TaskName '{1}'" -f $taskPath, $taskName)
}
else {
    Write-Host "Monitor running: $taskName"
}
