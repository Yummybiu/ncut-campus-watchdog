<#
.SYNOPSIS
Check NCUT connectivity and reconnect the configured account when needed.

.DESCRIPTION
Each check tests internet access first. After repeated failures the monitor
queries the campus portal before deciding whether to sign in again.

.PARAMETER Once
Run one check and exit. A check can sign in or out unless you add -DryRun.

.PARAMETER DryRun
Skip sign-in and sign-out. Network requests, local state updates and logging
still take place. Combine with -Once for a single check.

.PARAMETER Diagnose
Print probe and portal diagnostics as JSON and exit without signing in or out.

.PARAMETER InstallRoot
Directory containing config.json, credentials.json and the data folder.

.EXAMPLE
.\watchdog.ps1 -Once -DryRun

.EXAMPLE
.\watchdog.ps1 -Diagnose
#>
[CmdletBinding()]
param(
    [switch]$Once,
    [switch]$Diagnose,
    [switch]$DryRun,
    [string]$InstallRoot = (Join-Path $env:LOCALAPPDATA 'NCUTCampusWatchdog')
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

function Read-WatchdogCredential {
    param([Parameter(Mandatory = $true)][string]$CredentialPath)

    if (-not (Test-Path -LiteralPath $CredentialPath)) {
        throw "Credential file not found: $CredentialPath. Run install.ps1 first."
    }
    $stored = Get-Content -LiteralPath $CredentialPath -Raw | ConvertFrom-Json
    if (-not $stored.username -or -not $stored.protectedPassword) {
        throw 'Credential file is invalid. Run install.ps1 again.'
    }
    $securePassword = ConvertTo-SecureString -String $stored.protectedPassword
    $credential = New-Object Management.Automation.PSCredential($stored.username, $securePassword)
    return $credential
}

function Quote-NativeArgument {
    param([Parameter(Mandatory = $true)][string]$Value)
    return '"' + ($Value -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
}

$applicationRoot = $PSScriptRoot
$configPath = Join-Path $InstallRoot 'config.json'
$credentialPath = Join-Path $InstallRoot 'credentials.json'
$dataDirectory = Join-Path $InstallRoot 'data'
if (-not (Test-Path -LiteralPath $configPath)) {
    $configPath = Join-Path $applicationRoot 'config.example.json'
}
if (-not (Test-Path -LiteralPath $dataDirectory)) {
    New-Item -ItemType Directory -Path $dataDirectory -Force | Out-Null
}

$credential = Read-WatchdogCredential -CredentialPath $credentialPath
$nodeCommand = Get-Command node.exe -ErrorAction SilentlyContinue
if (-not $nodeCommand) {
    $nodeCommand = Get-Command node -ErrorAction SilentlyContinue
}
if (-not $nodeCommand) {
    throw 'Node.js 18 or newer is required. Install Node.js and run install.ps1 again.'
}

$nodeScript = Join-Path $applicationRoot 'src\watchdog.js'
$nativeArguments = @(
    (Quote-NativeArgument $nodeScript),
    '--config', (Quote-NativeArgument $configPath),
    '--data-dir', (Quote-NativeArgument $dataDirectory)
)
if ($Once) { $nativeArguments += '--once' }
if ($Diagnose) { $nativeArguments += '--diagnose' }
if ($DryRun) { $nativeArguments += '--dry-run' }

$plainPassword = $credential.GetNetworkCredential().Password
$payload = ConvertTo-Json -Compress -InputObject @{
    username = $credential.UserName
    password = $plainPassword
}

$startInfo = New-Object Diagnostics.ProcessStartInfo
$startInfo.FileName = $nodeCommand.Source
$startInfo.Arguments = $nativeArguments -join ' '
$startInfo.UseShellExecute = $false
$startInfo.RedirectStandardInput = $true
$process = New-Object Diagnostics.Process
$process.StartInfo = $startInfo
try {
    if (-not $process.Start()) {
        throw 'Failed to start the watchdog process.'
    }
    $utf8 = New-Object Text.UTF8Encoding($false)
    $writer = New-Object IO.StreamWriter($process.StandardInput.BaseStream, $utf8)
    $writer.Write($payload)
    $writer.Close()
    $payload = $null
    $plainPassword = $null
    $process.WaitForExit()
    exit $process.ExitCode
}
finally {
    $payload = $null
    $plainPassword = $null
    if ($process) { $process.Dispose() }
}
