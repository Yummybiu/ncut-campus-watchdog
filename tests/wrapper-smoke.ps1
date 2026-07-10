$ErrorActionPreference = 'Stop'
$sourceRoot = Split-Path -Parent $PSScriptRoot
$temporaryRoot = Join-Path $env:TEMP ('ncut-wrapper-' + [Guid]::NewGuid().ToString('N'))

try {
    New-Item -ItemType Directory -Path (Join-Path $temporaryRoot 'data') -Force | Out-Null
    $config = [pscustomobject]@{
        portal = [pscustomobject]@{
            baseUrls = @('http://portal.test:9')
            address = '127.0.0.1'
            adapter = 'srun'
            acId = '1'
            n = '200'
            type = '1'
            encVer = 'srun_bx1'
            requestTimeoutSeconds = 2
            ignoreTlsErrors = $false
            allowInsecureHttp = $true
        }
        probes = @(
            [pscustomobject]@{ name = 'probe-one'; url = 'https://127.0.0.1:9/one'; address = '127.0.0.1'; expectedText = 'one'; required = $true },
            [pscustomobject]@{ name = 'probe-two'; url = 'https://127.0.0.2:9/two'; address = '127.0.0.2'; expectedText = 'two'; required = $true }
        )
        monitor = [pscustomobject]@{
            intervalSeconds = 30
            failureThreshold = 20
            cooldownMinutes = 15
            maxActionsPerHour = 3
            postLoginDelaySeconds = 0
            fallbackReloginWhenQuotaUnknown = $false
        }
        logging = [pscustomobject]@{ maxBytes = 1048576; keepFiles = 2 }
    }
    $utf8 = New-Object Text.UTF8Encoding($false)
    [IO.File]::WriteAllText(
        (Join-Path $temporaryRoot 'config.json'),
        (ConvertTo-Json -InputObject $config -Depth 10),
        $utf8
    )
    $securePassword = ConvertTo-SecureString 'test-password-unicode-安全' -AsPlainText -Force
    $credentials = [pscustomobject]@{
        username = '20260001'
        protectedPassword = ConvertFrom-SecureString -SecureString $securePassword
    }
    [IO.File]::WriteAllText(
        (Join-Path $temporaryRoot 'credentials.json'),
        (ConvertTo-Json -InputObject $credentials),
        $utf8
    )

    & (Join-Path $PSHOME 'powershell.exe') `
        -NoProfile `
        -ExecutionPolicy Bypass `
        -File (Join-Path $sourceRoot 'watchdog.ps1') `
        -Once `
        -DryRun `
        -InstallRoot $temporaryRoot
    if ($LASTEXITCODE -ne 0) {
        throw "watchdog.ps1 exited with code $LASTEXITCODE"
    }
    $logPath = Join-Path $temporaryRoot 'data\watchdog.log'
    if (-not (Test-Path -LiteralPath $logPath)) {
        throw 'watchdog.ps1 did not create its log file.'
    }
    & (Join-Path $PSHOME 'powershell.exe') `
        -NoProfile `
        -ExecutionPolicy Bypass `
        -File (Join-Path $sourceRoot 'watchdog.ps1') `
        -Diagnose `
        -InstallRoot $temporaryRoot
    if ($LASTEXITCODE -ne 2) {
        throw "An unreachable portal diagnosis should exit with code 2, got $LASTEXITCODE"
    }
    $portalLaunch = & (Join-Path $sourceRoot 'open-portal.ps1') -InstallRoot $temporaryRoot -DryRun
    if ($portalLaunch.portalUrl -ne 'http://portal.test:9/srun_portal_pc?ac_id=1&theme=pro') {
        throw "open-portal.ps1 built an unexpected URL: $($portalLaunch.portalUrl)"
    }

    foreach ($functionSpec in @(
        [pscustomobject]@{ Path = (Join-Path $sourceRoot 'route-helper.ps1'); Name = 'ConvertTo-SafeManagedRecord' },
        [pscustomobject]@{ Path = (Join-Path $sourceRoot 'uninstall.ps1'); Name = 'Remove-TreeWithoutFollowingLinks' },
        [pscustomobject]@{ Path = (Join-Path $sourceRoot 'install.ps1'); Name = 'Test-IsExpectedTask' }
    )) {
        $tokens = $null
        $parseErrors = $null
        $ast = [Management.Automation.Language.Parser]::ParseFile(
            $functionSpec.Path,
            [ref]$tokens,
            [ref]$parseErrors
        )
        if ($parseErrors.Count -gt 0) { throw $parseErrors[0] }
        $functionAst = $ast.Find({
            param($node)
            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
                $node.Name -eq $functionSpec.Name
        }, $true)
        if (-not $functionAst) { throw "Function not found: $($functionSpec.Name)" }
        Invoke-Expression $functionAst.Extent.Text
    }

    $managedPrefixes = @('10.0.0.250/32')
    $safeRecord = ConvertTo-SafeManagedRecord -Record ([pscustomobject]@{
        destinationPrefix = '10.0.0.250/32'
        interfaceIndex = 7
        nextHop = '10.0.0.1'
    })
    $unsafeRecord = ConvertTo-SafeManagedRecord -Record ([pscustomobject]@{
        destinationPrefix = '0.0.0.0/0'
        interfaceIndex = 7
        nextHop = '10.0.0.1'
    })
    if (-not $safeRecord -or $unsafeRecord) {
        throw 'Route state validation did not enforce the /32 allowlist.'
    }

    $deleteRoot = Join-Path $temporaryRoot 'link-delete-root'
    $linkTarget = Join-Path $temporaryRoot 'link-target'
    New-Item -ItemType Directory -Path $deleteRoot, $linkTarget | Out-Null
    [IO.File]::WriteAllText((Join-Path $linkTarget 'sentinel.txt'), 'keep')
    New-Item -ItemType Junction -Path (Join-Path $deleteRoot 'linked-target') -Target $linkTarget | Out-Null
    Remove-TreeWithoutFollowingLinks -Path $deleteRoot
    if (-not (Test-Path -LiteralPath (Join-Path $linkTarget 'sentinel.txt'))) {
        throw 'Link-safe cleanup traversed a junction target.'
    }

    $taskPath = '\'
    $windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $expectedArguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\trusted.ps1"'
    $mockTask = [pscustomobject]@{
        TaskPath = '\'
        Principal = [pscustomobject]@{ UserId = 'SYSTEM' }
        Actions = @([pscustomobject]@{
            Execute = $windowsPowerShell
            Arguments = $expectedArguments
        })
    }
    if (-not (Test-IsExpectedTask -Task $mockTask -ExpectedExecutable $windowsPowerShell -ExpectedArguments $expectedArguments -ExpectedUserIds @('SYSTEM'))) {
        throw 'Expected task identity was rejected.'
    }
    $mockTask.Actions[0].Execute = 'cmd.exe'
    if (Test-IsExpectedTask -Task $mockTask -ExpectedExecutable $windowsPowerShell -ExpectedArguments $expectedArguments -ExpectedUserIds @('SYSTEM')) {
        throw 'Unexpected task executable was accepted.'
    }

    Write-Output 'PowerShell wrapper smoke test passed.'
}
finally {
    if (Test-Path -LiteralPath $temporaryRoot) {
        Remove-Item -LiteralPath $temporaryRoot -Recurse -Force
    }
}
