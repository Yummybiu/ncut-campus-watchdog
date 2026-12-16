<#
.SYNOPSIS
Remove the NCUT monitor tasks, managed routes and installation files.

.PARAMETER KeepData
Keep the per-user directory, including the app, settings, protected
credentials, logs and any portal browser data.

.EXAMPLE
.\uninstall.ps1 -KeepData
#>
[CmdletBinding()]
param(
    [switch]$KeepData
)

$ErrorActionPreference = 'Stop'
$taskName = 'NCUT Campus Watchdog'
$routeTaskName = 'NCUT Campus Route Helper'
$taskPath = '\'
$routeRoot = Join-Path $env:ProgramData 'NCUTCampusWatchdog'
$installRoot = Join-Path $env:LOCALAPPDATA 'NCUTCampusWatchdog'
$windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

function Test-IsExpectedTask {
    param(
        $Task,
        [Parameter(Mandatory = $true)][string]$ExpectedArguments,
        [Parameter(Mandatory = $true)][string[]]$ExpectedUserIds
    )
    if (-not $Task) { return $false }
    $actions = @($Task.Actions)
    return $actions.Count -eq 1 -and
        [string]$Task.TaskPath -eq $taskPath -and
        $ExpectedUserIds -contains [string]$Task.Principal.UserId -and
        [string]$actions[0].Execute -ieq $windowsPowerShell -and
        [string]$actions[0].Arguments -ieq $ExpectedArguments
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

function ConvertTo-SafeManagedRecord {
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

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Test-IsAdministrator)) {
    $arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $PSCommandPath))
    if ($KeepData) { $arguments += '-KeepData' }
    $elevated = Start-Process -FilePath $windowsPowerShell -ArgumentList $arguments -Verb RunAs -Wait -PassThru
    exit $elevated.ExitCode
}

$currentIdentity = [Security.Principal.WindowsIdentity]::GetCurrent()
$expectedMainScript = Join-Path (Join-Path $installRoot 'app') 'watchdog.ps1'
$expectedMainArguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -InstallRoot "{1}"' -f $expectedMainScript, $installRoot
$task = Get-ScheduledTask -TaskPath $taskPath -TaskName $taskName -ErrorAction SilentlyContinue
$mainTaskIsExpected = Test-IsExpectedTask `
    -Task $task `
    -ExpectedArguments $expectedMainArguments `
    -ExpectedUserIds @($currentIdentity.Name, $currentIdentity.User.Value)
if ($mainTaskIsExpected) {
    Stop-ScheduledTask -TaskPath $taskPath -TaskName $taskName -ErrorAction SilentlyContinue
    Assert-TaskStopped -Name $taskName
    Unregister-ScheduledTask -TaskPath $taskPath -TaskName $taskName -Confirm:$false
}
elseif ($task) {
    Write-Warning "The task named '$taskName' did not match this installation and was left in place."
}

$routeTask = Get-ScheduledTask -TaskPath $taskPath -TaskName $routeTaskName -ErrorAction SilentlyContinue
$expectedRouteHelper = Join-Path $routeRoot 'route-helper.ps1'
$expectedRouteArguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}"' -f $expectedRouteHelper
$routeTaskIsExpected = Test-IsExpectedTask `
    -Task $routeTask `
    -ExpectedArguments $expectedRouteArguments `
    -ExpectedUserIds @('SYSTEM', 'NT AUTHORITY\SYSTEM', 'S-1-5-18')
if ($routeTaskIsExpected) {
    Stop-ScheduledTask -TaskPath $taskPath -TaskName $routeTaskName -ErrorAction SilentlyContinue
    Assert-TaskStopped -Name $routeTaskName
    Unregister-ScheduledTask -TaskPath $taskPath -TaskName $routeTaskName -Confirm:$false
}
elseif ($routeTask) {
    Write-Warning "The task named '$routeTaskName' did not match this installation and was left in place."
}

$routeRecordPath = Join-Path $routeRoot 'managed-routes.json'
$routeRecordBackupPath = $routeRecordPath + '.bak'
$routeAddressPath = Join-Path $routeRoot 'route-addresses.json'
$records = @()
if ($routeTaskIsExpected -and (Test-Path -LiteralPath $routeAddressPath)) {
    try {
        $addressDocument = Get-Content -LiteralPath $routeAddressPath -Raw | ConvertFrom-Json
        $addresses = @($addressDocument.addresses | ForEach-Object { [string]$_ } | Sort-Object -Unique)
        if ($addresses.Count -eq 0 -or $addresses.Count -gt 10) {
            throw 'route address allowlist has an invalid size'
        }
        $allowedPrefixes = @()
        foreach ($address in $addresses) {
            $parsedAddress = $null
            if (-not [Net.IPAddress]::TryParse($address, [ref]$parsedAddress) -or
                $parsedAddress.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) {
                throw "route address is not IPv4: $address"
            }
            $allowedPrefixes += "$address/32"
        }
        foreach ($candidate in @($routeRecordPath, $routeRecordBackupPath)) {
            if (-not (Test-Path -LiteralPath $candidate)) { continue }
            if ((Get-Item -LiteralPath $candidate).Length -gt 65536) { continue }
            foreach ($record in @(Get-Content -LiteralPath $candidate -Raw | ConvertFrom-Json)) {
                $safeRecord = ConvertTo-SafeManagedRecord -Record $record -AllowedPrefixes $allowedPrefixes
                if ($safeRecord) { $records += $safeRecord }
            }
            break
        }
    }
    catch {
        Write-Warning "Could not validate route ownership state: $($_.Exception.Message)"
    }
}
elseif (Test-Path -LiteralPath $routeRoot) {
    Write-Warning 'The route helper task was missing or unexpected; untrusted route state will not be used.'
}
if ($records.Count -gt 0) {
    foreach ($record in $records) {
        Get-NetRoute `
            -AddressFamily IPv4 `
            -DestinationPrefix $record.destinationPrefix `
            -InterfaceIndex ([int]$record.interfaceIndex) `
            -ErrorAction SilentlyContinue |
            Where-Object { $_.NextHop -eq $record.nextHop } |
            Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue
    }
}

if ($routeTaskIsExpected -and (Test-Path -LiteralPath $routeRoot)) {
    Remove-TreeWithoutFollowingLinks -Path $routeRoot
}
elseif (Test-Path -LiteralPath $routeRoot) {
    Write-Warning "The untrusted route directory was left in place: $routeRoot"
}

if (-not $KeepData -and $task -and -not $mainTaskIsExpected) {
    Write-Warning "The local installation was kept because the unexpected '$taskName' task may still reference it: $installRoot"
}
elseif (-not $KeepData -and (Test-Path -LiteralPath $installRoot)) {
    Remove-TreeWithoutFollowingLinks -Path $installRoot
}

Write-Host 'NCUT Campus Watchdog uninstall finished. Check any warnings above for files or tasks left in place.'
if ($KeepData) {
    Write-Host "Kept the app, settings, saved credentials, logs and any browser data in $installRoot"
}
