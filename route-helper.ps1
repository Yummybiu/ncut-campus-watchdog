[CmdletBinding()]
param(
    [switch]$Once,
    [ValidateRange(15, 3600)][int]$IntervalSeconds = 30
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$addressConfigPath = Join-Path $PSScriptRoot 'route-addresses.json'
if (-not (Test-Path -LiteralPath $addressConfigPath)) {
    throw "Route address configuration is missing: $addressConfigPath"
}
$addressConfig = Get-Content -LiteralPath $addressConfigPath -Raw | ConvertFrom-Json
$managedAddresses = @($addressConfig.addresses | ForEach-Object { [string]$_ } | Sort-Object -Unique)
if ($managedAddresses.Count -eq 0) {
    throw 'Route address configuration is empty.'
}
$managedPrefixes = @()
foreach ($address in $managedAddresses) {
    $parsedAddress = $null
    if (-not [Net.IPAddress]::TryParse($address, [ref]$parsedAddress) -or
        $parsedAddress.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) {
        throw "Route address is not IPv4: $address"
    }
    $managedPrefixes += "$address/32"
}
$statePath = Join-Path $PSScriptRoot 'managed-routes.json'
$stateBackupPath = $statePath + '.bak'
$logPath = Join-Path $PSScriptRoot 'route-helper.log'

function Write-RouteLog {
    param([string]$Level, [string]$Message)
    if ((Test-Path -LiteralPath $logPath) -and (Get-Item -LiteralPath $logPath).Length -ge 1048576) {
        Move-Item -LiteralPath $logPath -Destination ($logPath + '.1') -Force
    }
    $line = '{0} [{1}] {2}' -f ([DateTime]::UtcNow.ToString('o')), $Level, $Message
    Add-Content -LiteralPath $logPath -Value $line -Encoding UTF8
}

function Get-PhysicalDefaultRoute {
    $candidates = foreach ($route in Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop) {
        if (-not $route.NextHop -or $route.NextHop -eq '0.0.0.0') { continue }
        $adapter = Get-NetAdapter -InterfaceIndex $route.InterfaceIndex -ErrorAction SilentlyContinue
        if (-not $adapter -or $adapter.Status -ne 'Up' -or -not $adapter.HardwareInterface) { continue }
        $ipInterface = Get-NetIPInterface -AddressFamily IPv4 -InterfaceIndex $route.InterfaceIndex -ErrorAction SilentlyContinue
        $interfaceMetric = if ($ipInterface) { [int]$ipInterface.InterfaceMetric } else { 9999 }
        [pscustomobject]@{
            interfaceIndex = [int]$route.InterfaceIndex
            nextHop = [string]$route.NextHop
            effectiveMetric = [int]$route.RouteMetric + $interfaceMetric
        }
    }
    return $candidates | Sort-Object effectiveMetric | Select-Object -First 1
}

function ConvertTo-SafeManagedRecord {
    param($Record)

    try {
        $destinationPrefix = [string]$Record.destinationPrefix
        $interfaceIndex = 0
        $nextHop = [string]$Record.nextHop
        $parsedNextHop = $null
        if ($managedPrefixes -notcontains $destinationPrefix -or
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

function Read-ManagedRecords {
    foreach ($candidate in @($statePath, $stateBackupPath)) {
        if (-not (Test-Path -LiteralPath $candidate)) { continue }
        try {
            if ((Get-Item -LiteralPath $candidate).Length -gt 65536) {
                throw 'route state exceeds 65536 bytes'
            }
            $records = @()
            foreach ($record in @(Get-Content -LiteralPath $candidate -Raw | ConvertFrom-Json)) {
                $safeRecord = ConvertTo-SafeManagedRecord -Record $record
                if (-not $safeRecord) {
                    Write-RouteLog 'WARN' "Ignoring an invalid or non-allowlisted route record in $candidate."
                    continue
                }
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
            Write-RouteLog 'WARN' "Ignoring invalid route state $candidate`: $($_.Exception.Message)"
        }
    }
    return @()
}

function Write-ManagedRecords {
    param([array]$Records)
    $temporaryPath = "$statePath.$([Guid]::NewGuid().ToString('N')).tmp"
    $json = ConvertTo-Json -InputObject @($Records) -Depth 4
    [IO.File]::WriteAllText($temporaryPath, $json + [Environment]::NewLine, (New-Object Text.UTF8Encoding($false)))
    try {
        if (Test-Path -LiteralPath $statePath) {
            [IO.File]::Replace($temporaryPath, $statePath, $stateBackupPath, $true)
        }
        else {
            [IO.File]::Move($temporaryPath, $statePath)
        }
    }
    finally {
        if (Test-Path -LiteralPath $temporaryPath) {
            Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Remove-RecordedRoute {
    param($Record)
    Get-NetRoute `
        -AddressFamily IPv4 `
        -DestinationPrefix $Record.destinationPrefix `
        -InterfaceIndex ([int]$Record.interfaceIndex) `
        -ErrorAction SilentlyContinue |
        Where-Object { $_.NextHop -eq $Record.nextHop } |
        Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue
}

function Sync-DirectRoutes {
    $physical = Get-PhysicalDefaultRoute
    if (-not $physical) {
        throw 'No active physical default route is available.'
    }

    $oldRecords = @(Read-ManagedRecords)
    $newRecords = @()
    foreach ($record in $oldRecords) {
        $address = ([string]$record.destinationPrefix).Split('/')[0]
        $stillDesired = $managedAddresses -contains $address
        $samePath =
            [int]$record.interfaceIndex -eq [int]$physical.interfaceIndex -and
            [string]$record.nextHop -eq [string]$physical.nextHop
        if (-not $stillDesired -or -not $samePath) {
            Remove-RecordedRoute -Record $record
        }
        else {
            $newRecords += $record
        }
    }

    foreach ($address in $managedAddresses) {
        $prefix = "$address/32"
        $existing = Get-NetRoute -AddressFamily IPv4 -DestinationPrefix $prefix -ErrorAction SilentlyContinue |
            Where-Object {
                [int]$_.InterfaceIndex -eq [int]$physical.interfaceIndex -and
                [string]$_.NextHop -eq [string]$physical.nextHop
            } |
            Select-Object -First 1
        $owned = $newRecords | Where-Object {
            $_.destinationPrefix -eq $prefix -and
            [int]$_.interfaceIndex -eq [int]$physical.interfaceIndex -and
            [string]$_.nextHop -eq [string]$physical.nextHop
        } | Select-Object -First 1

        if (-not $existing) {
            if (-not $owned) {
                $owned = [pscustomobject]@{
                    destinationPrefix = $prefix
                    interfaceIndex = [int]$physical.interfaceIndex
                    nextHop = [string]$physical.nextHop
                }
                $newRecords += $owned
                Write-ManagedRecords -Records $newRecords
            }
            New-NetRoute `
                -AddressFamily IPv4 `
                -DestinationPrefix $prefix `
                -InterfaceIndex $physical.interfaceIndex `
                -NextHop $physical.nextHop `
                -RouteMetric 1 `
                -PolicyStore ActiveStore `
                -Confirm:$false | Out-Null
            Write-RouteLog 'INFO' "Created $prefix via $($physical.nextHop) on interface $($physical.interfaceIndex)."
        }
    }

    Write-ManagedRecords -Records $newRecords
}

$hadError = $false
do {
    try {
        Sync-DirectRoutes
    }
    catch {
        $hadError = $true
        Write-RouteLog 'ERROR' $_.Exception.Message
    }
    if (-not $Once) { Start-Sleep -Seconds $IntervalSeconds }
} while (-not $Once)

if ($Once -and $hadError) {
    throw 'The route helper could not create or verify the direct portal route.'
}
