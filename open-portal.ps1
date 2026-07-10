[CmdletBinding()]
param(
    [string]$InstallRoot = (Join-Path $env:LOCALAPPDATA 'NCUTCampusWatchdog'),
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$configPath = Join-Path $InstallRoot 'config.json'
if (-not (Test-Path -LiteralPath $configPath)) {
    throw "Configuration not found: $configPath. Run install.ps1 first."
}
$config = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
$baseUrl = [Uri](@($config.portal.baseUrls)[0])
$portalAddress = [string]$config.portal.address
$acId = [Uri]::EscapeDataString([string]$config.portal.acId)
$portalUrl = New-Object Uri($baseUrl, "/srun_portal_pc?ac_id=$acId&theme=pro")
$edgeCandidates = @(
    (Join-Path ${env:ProgramFiles(x86)} 'Microsoft\Edge\Application\msedge.exe'),
    (Join-Path $env:ProgramFiles 'Microsoft\Edge\Application\msedge.exe'),
    (Join-Path $env:LOCALAPPDATA 'Microsoft\Edge\Application\msedge.exe')
)
$edge = $edgeCandidates | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
if (-not $edge) {
    $edgeCommand = Get-Command msedge.exe -ErrorAction SilentlyContinue
    if ($edgeCommand) { $edge = $edgeCommand.Source }
}
if (-not $edge) {
    throw 'Microsoft Edge was not found.'
}

$profileDirectory = Join-Path $InstallRoot 'portal-browser'
New-Item -ItemType Directory -Path $profileDirectory -Force | Out-Null
$arguments = @(
    ('--user-data-dir="{0}"' -f $profileDirectory),
    '--no-proxy-server',
    ('--host-resolver-rules="MAP {0} {1}, EXCLUDE localhost"' -f $baseUrl.DnsSafeHost, $portalAddress),
    '--new-window',
    $portalUrl.AbsoluteUri
)
if ($DryRun) {
    return [pscustomobject]@{
        edge = $edge
        portalUrl = $portalUrl.AbsoluteUri
        arguments = $arguments
    }
}
Start-Process -FilePath $edge -ArgumentList $arguments
