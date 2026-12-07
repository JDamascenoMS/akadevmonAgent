#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    $script:root = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:root 'scripts\AzureDevVm.psm1') -Force
    $script:devBoxExamplePath = Join-Path $script:root '.agency\devbox.example.json'
    $script:vmExamplePath = Join-Path $script:root '.agency\azure-dev-vm.example.json'
    $script:testDropCommit = '388a917efff9133063f280b465c3353c65d837e2'
    $script:testDropId = 'ef1dc867-4161-a54b-e605-3b8a94809892'
    $script:testDropBase = "https://vsdrop.microsoft.com/file/v1/Products/DevDiv/VS/$($script:testDropCommit)/$($script:testDropId);x86ret/enu"
    $script:testToken = 'eyJ0eXAiOiJKV1QifQ.eyJhdWQiOiJ0ZXN0In0.c2lnbmF0dXJlLXZhbHVl'
    # Built at run time so that the source never contains a token-shaped literal.
    $script:fakeGitHubToken = 'gh' + 'o_' + ('Ab1' * 12)
    $script:testRunId = '20261204-171819-abcd'
    $script:testRsa = [System.Security.Cryptography.RSA]::Create(3072)
    $script:testPublicKey = $script:testRsa.ToXmlString($false)

    function New-TestDevBoxConfigFile {
        param(
            [Parameter(Mandatory)][scriptblock] $Mutate,
            [string] $BasePath = $script:devBoxPinnedPath
        )
        $config = Get-Content -LiteralPath $BasePath -Raw | ConvertFrom-Json
        & $Mutate $config
        $path = Join-Path $TestDrive ('devbox-' + [Guid]::NewGuid().ToString('n') + '.json')
        $config | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $path
        return $path
    }

    $script:devBoxPinnedPath = New-TestDevBoxConfigFile -BasePath $script:devBoxExamplePath -Mutate {
        param($c)
        $c.visualStudio.minimumVersion = '18.15.12503.192'
    }

    function New-TestDevBoxPlan {
        param([scriptblock] $Mutate)
        $path = if ($Mutate) { New-TestDevBoxConfigFile -Mutate $Mutate } else { $script:devBoxPinnedPath }
        $config = Assert-DevBoxConfig -ConfigPath $path
        New-DevBoxPlan -Config $config -VisualStudioTarget (Resolve-DevBoxVisualStudioTarget -Config $config -Offline)
    }

    $script:devBoxSystemExamplePath = Join-Path $script:root '.agency\devbox.system.example.json'

    function New-TestSystemPlan {
        param([scriptblock] $Mutate)
        $path = if ($Mutate) { New-TestDevBoxConfigFile -BasePath $script:devBoxSystemExamplePath -Mutate $Mutate } else { $script:devBoxSystemExamplePath }
        $config = Assert-DevBoxConfig -ConfigPath $path
        New-DevBoxPlan -Config $config -DotnetSdks (Resolve-DevBoxDotnetSdk -Config $config -Offline)
    }

    # What Set-DevBoxLocale.ps1 prints in verify mode once the System example's settings are applied.
    $script:testLocaleLines = [string[]] @('SYSTEM_LOCALE=ja-JP', 'UI_LANGUAGE=ja-JP,en-US', 'TIME_ZONE=Tokyo Standard Time', 'CULTURE=ja-JP',
        'DEFAULT_LOCALE=ja-JP', 'DEFAULTUSER_LOCALE=ja-JP', 'REBOOT_PENDING=False', 'LOCALE_VERIFIED')

    function New-TestSystemHostFacts {
        param([Parameter(Mandatory)][string] $RunId)
        [pscustomobject]@{
            schemaVersion = 1
            runId         = $RunId
            mode          = 'system'
            dotnetSdks    = @([pscustomobject]@{ version = '10.0.404'; state = 'installed' })
            windows       = [pscustomobject]@{
                languagePackStarts = 1
                systemLocale       = 'ja-JP'
                uiLanguages        = @('ja-JP', 'en-US')
                timeZone           = 'Tokyo Standard Time'
                culture            = 'ja-JP'
                defaultLocale      = 'ja-JP'
                defaultUserLocale  = 'ja-JP'
                rebootPending      = $false
            }
        }
    }

    function Get-TestSha256 {
        param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]] $Bytes)
        [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant()
    }

    function New-TestGzipBytes {
        param([Parameter(Mandatory)][string] $Text)
        $output = [System.IO.MemoryStream]::new()
        $gzip = [System.IO.Compression.GZipStream]::new($output, [System.IO.Compression.CompressionMode]::Compress, $true)
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
        $gzip.Write($bytes, 0, $bytes.Length)
        $gzip.Dispose()
        return , $output.ToArray()
    }

    function New-TestZipBytes {
        param([Parameter(Mandatory)][System.Collections.IDictionary] $Entries)
        $memory = [System.IO.MemoryStream]::new()
        $archive = [System.IO.Compression.ZipArchive]::new($memory, [System.IO.Compression.ZipArchiveMode]::Create, $true)
        try {
            foreach ($name in $Entries.Keys) {
                $value = $Entries[$name]
                $bytes = if ($value -is [byte[]]) { $value } else { [System.Text.Encoding]::UTF8.GetBytes([string] $value) }
                $stream = $archive.CreateEntry($name).Open()
                try {
                    $stream.Write($bytes, 0, $bytes.Length)
                }
                finally {
                    $stream.Dispose()
                }
            }
        }
        finally {
            $archive.Dispose()
        }
        return , $memory.ToArray()
    }

    function New-TestDirectoryZipBytes {
        param([Parameter(Mandatory)][string] $Directory)
        $entries = [ordered]@{}
        foreach ($file in @(Get-ChildItem -LiteralPath $Directory -Recurse -File | Sort-Object FullName)) {
            $entries[[System.IO.Path]::GetRelativePath($Directory, $file.FullName).Replace('\', '/')] = [System.IO.File]::ReadAllBytes($file.FullName)
        }
        return , (New-TestZipBytes -Entries $entries)
    }

    function ConvertFrom-TestDevBoxCommand {
        param([Parameter(Mandatory)][string] $Command)
        $match = [regex]::Match($Command, "FromBase64String\('([^']+)'\)")
        $match.Success | Should -BeTrue
        $memory = [System.IO.MemoryStream]::new([Convert]::FromBase64String($match.Groups[1].Value))
        $reader = [System.IO.StreamReader]::new([System.IO.Compression.GZipStream]::new($memory, [System.IO.Compression.CompressionMode]::Decompress))
        try {
            return $reader.ReadToEnd()
        }
        finally {
            $reader.Dispose()
        }
    }

    function Get-TestCommandArgument {
        param(
            [Parameter(Mandatory)][string] $Wrapper,
            [Parameter(Mandatory)][string] $Name
        )
        $match = [regex]::Match($Wrapper, "'$Name'='([^']*)'")
        if (-not $match.Success) {
            return $null
        }
        return $match.Groups[1].Value
    }

    function New-TestFetchLine {
        param(
            [Parameter(Mandatory)][string] $Command,
            [Parameter(Mandatory)][byte[]] $Bytes,
            [string] $ReportedSha256
        )
        $wrapper = ConvertFrom-TestDevBoxCommand -Command $Command
        $offset = [int] (Get-TestCommandArgument -Wrapper $wrapper -Name 'Offset')
        $length = [int] (Get-TestCommandArgument -Wrapper $wrapper -Name 'Length')
        $chunk = [byte[]]::new($length)
        [Array]::Copy($Bytes, $offset, $chunk, 0, $length)
        $sha = if ($ReportedSha256) { $ReportedSha256 } else { Get-TestSha256 -Bytes $Bytes }
        return [string[]] @("ZIP_LEN=$($Bytes.Length)", "ZIP_SHA=$sha", "CHUNK_OFFSET=$offset", "CHUNK_LEN=$length",
            "D:$([Convert]::ToBase64String($chunk))", 'CHUNK_END')
    }

    function Write-TestJson {
        param(
            [Parameter(Mandatory)][string] $Path,
            [Parameter(Mandatory)][AllowEmptyCollection()] $Value
        )
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path) | Out-Null
        ConvertTo-Json -InputObject $Value -Depth 10 | Set-Content -LiteralPath $Path
    }

    function Update-TestJson {
        param(
            [Parameter(Mandatory)][string] $Path,
            [Parameter(Mandatory)][scriptblock] $Mutate
        )
        $value = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
        & $Mutate $value
        Write-TestJson -Path $Path -Value $value
    }

    function New-TestVsInstance {
        param(
            [string] $Version = '18.15.12503.192',
            [string] $Channel = 'IntPreview',
            [bool] $Launchable = $true
        )
        $folder = if ($Channel -ceq 'IntPreview') { 'IntPreview' } else { 'IntMain' }
        [ordered]@{
            instanceId          = '0123abcd'
            installationPath    = "C:\Program Files\Microsoft Visual Studio\18\$folder"
            installationVersion = $Version
            productId           = 'Microsoft.VisualStudio.Product.Enterprise'
            channelId           = "VisualStudio.18.$Channel"
            isComplete          = $true
            isLaunchable        = $Launchable
        }
    }

    function New-TestDevBoxEvidence {
        param(
            [Parameter(Mandatory)][string] $Directory,
            [Parameter(Mandatory)][string] $RunId
        )
        Write-TestJson -Path (Join-Path $Directory 'system\facts.json') -Value ([ordered]@{
                schemaVersion   = 1
                runId           = $RunId
                completedUtc    = '2026-12-04T17:40:00.0000000Z'
                stoppedByHost   = $false
                skipped         = @()
                taskFound       = $true
                taskLastResult  = 0
                copilotExit     = '0'
                vswhereAllExit  = 0
                ddLogs          = @('dd_setup_20261204172000.log')
                manifestFailure = $false
            })
        Write-TestJson -Path (Join-Path $Directory 'system\vswhere-all.json') -Value @(New-TestVsInstance)
        Write-TestJson -Path (Join-Path $Directory 'system\vswhere-requires.json') -Value @(New-TestVsInstance)
        $pw = Join-Path $Directory 'run\pw'
        New-Item -ItemType Directory -Force -Path $pw | Out-Null
        [System.IO.File]::WriteAllBytes((Join-Path $pw 'pw-page.png'), [byte[]] @(0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3))
        [System.IO.File]::WriteAllBytes((Join-Path $pw 'pw-video.webm'), [byte[]] @(0x1A, 0x45, 0xDF, 0xA3, 1, 2, 3, 4))
        [System.IO.File]::WriteAllBytes((Join-Path $pw 'pw-trace.zip'), (New-TestZipBytes -Entries ([ordered]@{ 'trace.trace' = '{"type":"context-options"}' })))
        Write-TestJson -Path (Join-Path $pw 'pw-result.json') -Value ([ordered]@{ exitCode = 0; headed = $true; browser = 'msedge' })
        Write-TestJson -Path (Join-Path $Directory 'run\result.json') -Value ([ordered]@{ runId = $RunId; status = 'passed' })
    }

    function New-TestSystemEvidence {
        param(
            [Parameter(Mandatory)][string] $Directory,
            [Parameter(Mandatory)][string] $RunId
        )
        New-TestDevBoxEvidence -Directory $Directory -RunId $RunId
        Remove-Item -LiteralPath (Join-Path $Directory 'system\vswhere-all.json'), (Join-Path $Directory 'system\vswhere-requires.json'), (Join-Path $Directory 'run\result.json')
        Write-TestJson -Path (Join-Path $Directory 'system\facts.json') -Value ([ordered]@{
                schemaVersion = 1
                runId         = $RunId
                completedUtc  = '2026-12-04T17:40:00.0000000Z'
                skipped       = @()
            })
        Write-TestJson -Path (Join-Path $Directory 'system\smoke.json') -Value ([ordered]@{
                schemaVersion = 1
                runId         = $RunId
                dotnetVersion = '10.0.404'
                buildExit     = 0
                installExit   = 0
                smokeExit     = 0
                finishedUtc   = '2026-12-04T17:39:00.0000000Z'
            })
        Update-TestJson -Path (Join-Path $Directory 'run\pw\pw-result.json') -Mutate { param($r) $r.browser = 'chromium' }
    }

    function New-TestTaskLog {
        param(
            [Parameter(Mandatory)][AllowEmptyCollection()][string[]] $Lines,
            [int] $ExitCode = 0,
            [switch] $Incomplete
        )
        $all = [System.Collections.Generic.List[string]]::new()
        $all.Add("[2026-12-04T17:18:00.000Z] Running command 'powershell.exe -Command ...'")
        for ($index = 0; $index -lt $Lines.Count; $index++) {
            $all.Add(('[2026-12-04T17:18:01.000Z] L{0:D6}:{1}' -f $index, $Lines[$index]))
        }
        if (-not $Incomplete) {
            $all.Add(('[2026-12-04T17:18:02.000Z] L{0:D6}:AKADEVMON_END' -f $Lines.Count))
            $all.Add("[2026-12-04T17:18:02.000Z] Command exited with code $ExitCode")
        }
        return ConvertTo-Json -InputObject ($all -join "`n")
    }

    function Invoke-TestWindowsPowerShell {
        param([Parameter(Mandatory)][string] $Command)
        $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($Command))
        $output = @(powershell.exe -NoProfile -NonInteractive -EncodedCommand $encoded 2>&1 | ForEach-Object { [string] $_ })
        [pscustomobject]@{ Lines = [string[]] $output; ExitCode = $LASTEXITCODE }
    }
}

AfterAll {
    $script:testRsa.Dispose()
}

Describe 'Dev Box configuration' {
    It 'accepts the example' {
        $config = Assert-DevBoxConfig -ConfigPath $script:devBoxExamplePath
        $config.target | Should -BeExactly 'devbox'
        $config.devCenter.project | Should -BeExactly 'VSVendors'
        $config.devBox.name | Should -BeExactly 'akadevmon-spike-01'
    }

    It 'rejects an endpoint in another tenant' {
        $path = New-TestDevBoxConfigFile -Mutate {
            param($c)
            $c.devCenter.endpoint = 'https://11111111-1111-1111-1111-111111111111-devcenter-abc-dc.westus3.devcenter.azure.com/'
        }
        { Assert-DevBoxConfig -ConfigPath $path } | Should -Throw '*must be a Dev Center endpoint in tenant*'
    }

    It 'requires a pool when the box may be created' {
        $withoutPool = New-TestDevBoxConfigFile -Mutate { param($c) $c.devBox.createIfMissing = $true }
        { Assert-DevBoxConfig -ConfigPath $withoutPool } | Should -Throw
        $withPool = New-TestDevBoxConfigFile -Mutate {
            param($c)
            $c.devBox.createIfMissing = $true
            $c.devBox | Add-Member -NotePropertyName pool -NotePropertyValue 'VSVendors-Pool'
        }
        (Assert-DevBoxConfig -ConfigPath $withPool).devBox.pool | Should -BeExactly 'VSVendors-Pool'
    }

    It 'rejects <Case>' -ForEach @(
        @{ Case = 'Visual Studio 17'; Mutate = { param($c) $c.visualStudio.majorVersion = 17 } }
        @{ Case = 'an unknown workload'; Mutate = { param($c) $c.visualStudio.workloads = @('Microsoft.VisualStudio.Workload.Unknown') } }
        @{ Case = 'an http smoke URL'; Mutate = { param($c) $c.playwright.smokeUrl = 'http://playwright.dev' } }
        @{ Case = 'a quote in the smoke URL'; Mutate = { param($c) $c.playwright.smokeUrl = 'https://playwright.dev/"x' } }
        @{ Case = 'an unknown top-level property'; Mutate = { param($c) $c | Add-Member -NotePropertyName command -NotePropertyValue 'calc.exe' } }
        @{ Case = 'a five second poll'; Mutate = { param($c) $c.timeouts.pollSeconds = 5 } }
        @{ Case = 'an uppercase Copilot CLI SHA-256'; Mutate = { param($c) $c.copilotCli.sha256 = $c.copilotCli.sha256.ToUpperInvariant() } }
        @{ Case = 'a target other than devbox'; Mutate = { param($c) $c.target = 'vm' } }
    ) {
        $path = New-TestDevBoxConfigFile -Mutate $Mutate
        { Assert-DevBoxConfig -ConfigPath $path } | Should -Throw
    }

    It 'keeps Dev Box configurations out of the VM entry points' {
        { Assert-Config -ConfigPath $script:devBoxExamplePath } | Should -Throw '*Invoke-DevBoxRun.ps1*'
        { Assert-TestRunConfig -ConfigPath $script:devBoxExamplePath } | Should -Throw '*Invoke-DevBoxRun.ps1*'
        { Assert-DevBoxConfig -ConfigPath $script:vmExamplePath } | Should -Throw
    }
}

Describe 'Dev Box plan' {
    BeforeAll {
        $script:pinnedPlan = New-TestDevBoxPlan
    }

    It 'never resolves latest offline' {
        Mock -ModuleName AzureDevVm Get-HttpRedirectLocation { throw 'not expected' }
        $config = Assert-DevBoxConfig -ConfigPath $script:devBoxExamplePath
        { Resolve-DevBoxVisualStudioTarget -Config $config -Offline } | Should -Throw '*only be resolved online*'
        Should -Invoke -ModuleName AzureDevVm Get-HttpRedirectLocation -Times 0 -Exactly
    }

    It 'builds a stable plan from a pinned configuration' {
        $plan = $script:pinnedPlan
        $plan.planHash | Should -Match '^[0-9a-f]{64}$'
        (New-TestDevBoxPlan).planHash | Should -BeExactly $plan.planHash
        $plan.kind | Should -BeExactly 'devbox-run'
        @($plan.artifacts).Count | Should -Be 11
        @($plan.steps).Count | Should -Be 9
        $plan.visualStudio.channelId | Should -BeExactly 'VisualStudio.18.IntPreview'
        $plan.visualStudio.productId | Should -BeExactly 'Microsoft.VisualStudio.Product.Enterprise'
        $plan.visualStudio.installationPath | Should -BeExactly 'C:\Program Files\Microsoft Visual Studio\18\IntPreview'
        $plan.visualStudio.minimumVersion | Should -BeExactly '18.15.12503.192'
        $plan.visualStudio.minimumVersionSource | Should -BeExactly 'pinned'
        @($plan.visualStudio.components) | Should -Be @('Microsoft.VisualStudio.Workload.ManagedDesktop')
        $plan.handoffSha256 | Should -Match '^[0-9a-f]{64}$'
        foreach ($artifact in $plan.artifacts) {
            (Get-FileHash -LiteralPath (Join-Path $script:root $artifact.path) -Algorithm SHA256).Hash.ToLowerInvariant() |
                Should -BeExactly $artifact.sha256
        }
    }

    It 'changes the plan hash when <Case> changes' -ForEach @(
        @{ Case = 'the smoke URL'; Mutate = { param($c) $c.playwright.smokeUrl = 'https://example.com/' } }
        @{ Case = 'the minimum version'; Mutate = { param($c) $c.visualStudio.minimumVersion = '18.15.12503.193' } }
        @{ Case = 'the channel'; Mutate = { param($c) $c.visualStudio.channel = 'int.main' } }
        @{ Case = 'the box'; Mutate = { param($c) $c.devBox.name = 'akadevmon-other' } }
        @{ Case = 'the Copilot CLI version'; Mutate = { param($c) $c.copilotCli.version = '1.0.121' } }
        @{ Case = 'the run timeout'; Mutate = { param($c) $c.timeouts.runMinutes = 60 } }
    ) {
        (New-TestDevBoxPlan -Mutate $Mutate).planHash | Should -Not -Be $script:pinnedPlan.planHash
    }

    It 'refuses artifacts that changed after planning' {
        $plan = $script:pinnedPlan | ConvertTo-Json -Depth 10 | ConvertFrom-Json
        $plan.artifacts[0].sha256 = '0' * 64
        { InModuleScope AzureDevVm -Parameters @{ Plan = $plan } { param($Plan) Get-DevBoxArtifactContent -Plan $Plan } } |
            Should -Throw '*changed after the plan was generated*'
    }

    It 'refuses a handoff that does not match the plan' {
        $plan = $script:pinnedPlan | ConvertTo-Json -Depth 10 | ConvertFrom-Json
        $plan.handoffSha256 = 'f' * 64
        {
            InModuleScope AzureDevVm -Parameters @{ Plan = $plan; RunId = $script:testRunId } {
                param($Plan, $RunId)
                Get-DevBoxRunFile -Plan $Plan -Contents (Get-DevBoxArtifactContent -Plan $Plan) -RunId $RunId
            }
        } | Should -Throw '*handoff does not match*'
    }

    It 'renders the handoff and prompt for a run' {
        $files = InModuleScope AzureDevVm -Parameters @{ Plan = $script:pinnedPlan; RunId = $script:testRunId } {
            param($Plan, $RunId)
            Get-DevBoxRunFile -Plan $Plan -Contents (Get-DevBoxArtifactContent -Plan $Plan) -RunId $RunId
        }
        @($files).Count | Should -Be 7
        @($files | ForEach-Object { "$($_.Destination)/$($_.Name)" }) | Should -Be @(
            'bin/Invoke-VsElevated.ps1', 'bin/Invoke-CopilotRun.ps1', 'run/HANDOFF.md', 'run/prompt.txt',
            'run/smoke/AkadevmonSmoke.csproj', 'run/smoke/Program.cs', 'run/smoke/nuget.config')
        foreach ($file in $files) {
            Get-TestSha256 -Bytes $file.Bytes | Should -BeExactly $file.Sha256
        }
        $handoff = [System.Text.Encoding]::UTF8.GetString(($files | Where-Object Name -ceq 'HANDOFF.md').Bytes)
        $handoff | Should -Match ([regex]::Escape("C:\ProgramData\akadevmon\runs\$($script:testRunId)"))
        $handoff | Should -Match ([regex]::Escape('18.15.12503.192'))
        $handoff | Should -Match ([regex]::Escape('VisualStudio.18.IntPreview'))
        $handoff | Should -Not -Match '\{\{|<!-- VS:'
        $prompt = [System.Text.Encoding]::UTF8.GetString(($files | Where-Object Name -ceq 'prompt.txt').Bytes)
        $prompt | Should -Not -Match '"'
        $prompt | Should -Match ([regex]::Escape("runId=$($script:testRunId)"))
    }

    It 'hashes the handoff without a run ID' {
        $handoff = InModuleScope AzureDevVm -Parameters @{ Plan = $script:pinnedPlan } {
            param($Plan)
            $template = ConvertFrom-DevBoxBytes -Bytes (Get-DevBoxArtifactContent -Plan $Plan)['scripts/devbox/HANDOFF.template.md']
            Format-DevBoxHandoff -Template $template -Plan $Plan
        }
        Get-TestSha256 -Bytes ([System.Text.UTF8Encoding]::new($false).GetBytes($handoff)) | Should -BeExactly $script:pinnedPlan.handoffSha256
        $handoff | Should -Match ([regex]::Escape('{{RUN_DIR}}'))
    }

    It 'rejects unknown placeholders and run IDs' {
        { InModuleScope AzureDevVm { Format-DevBoxTemplate -Text 'a {{NOPE}} b' -Values @{} } } | Should -Throw '*unknown placeholder*'
        { InModuleScope AzureDevVm { Format-DevBoxTemplate -Text '{{RUN_ID}}' -Values @{} -RunId '..\x' } } | Should -Throw '*is not a run ID*'
    }

    It 'leaves Visual Studio out when it is not configured' {
        $plan = New-TestDevBoxPlan -Mutate { param($c) $c.PSObject.Properties.Remove('visualStudio') }
        $plan.visualStudio | Should -BeNullOrEmpty
        $plan.planHash | Should -Not -Be $script:pinnedPlan.planHash
        ($plan.steps -join "`n") | Should -Not -Match 'Visual Studio 18'
        $result = InModuleScope AzureDevVm -Parameters @{ Plan = $plan; RunId = $script:testRunId } {
            param($Plan, $RunId)
            $files = Get-DevBoxRunFile -Plan $Plan -Contents (Get-DevBoxArtifactContent -Plan $Plan) -RunId $RunId
            [pscustomobject]@{
                Handoff   = ConvertFrom-DevBoxBytes -Bytes ($files | Where-Object Name -ceq 'HANDOFF.md').Bytes
                Arguments = Get-DevBoxStartArgument -Plan $Plan -Files $files -RunId $RunId -EncryptedToken ('A' * 512)
                Complete  = Get-DevBoxCompleteArgument -Plan $Plan -RunId $RunId -StopIfRunning $false
            }
        }
        $result.Handoff | Should -Match 'Not part of this run'
        $result.Handoff | Should -Not -Match '<!-- VS:|\{\{'
        $result.Arguments['VsChannel'] | Should -BeExactly 'none'
        $result.Arguments.Contains('VsEdition') | Should -BeFalse
        $result.Complete['VsChannel'] | Should -BeExactly 'none'
        $result.Complete['RequiredComponents'] | Should -BeExactly ''
    }

    It 'never reads the GitHub token while planning' {
        Mock -ModuleName AzureDevVm Get-DevBoxGitHubToken { throw 'not expected' }
        $saved = $env:COPILOT_GITHUB_TOKEN
        try {
            $env:COPILOT_GITHUB_TOKEN = $script:fakeGitHubToken
            $plan = New-TestDevBoxPlan
            ($plan | ConvertTo-Json -Depth 10) | Should -Not -Match ([regex]::Escape($script:fakeGitHubToken))
        }
        finally {
            $env:COPILOT_GITHUB_TOKEN = $saved
        }
        Should -Invoke -ModuleName AzureDevVm Get-DevBoxGitHubToken -Times 0 -Exactly
    }

    It 'stages every file with a command under the size limit' {
        $tasks = InModuleScope AzureDevVm -Parameters @{ Plan = $script:pinnedPlan; RunId = $script:testRunId } {
            param($Plan, $RunId)
            $contents = Get-DevBoxArtifactContent -Plan $Plan
            @(New-DevBoxStageTask -Contents $contents -Files (Get-DevBoxRunFile -Plan $Plan -Contents $contents -RunId $RunId) -RunId $RunId)
        }
        @($tasks | ForEach-Object displayName) | Should -Be @(1..7 | ForEach-Object { "write-$_" })
        foreach ($task in $tasks) {
            $task.command.Length | Should -BeLessOrEqual 7500
            $wrapper = ConvertFrom-TestDevBoxCommand -Command $task.command
            Get-TestCommandArgument -Wrapper $wrapper -Name 'Sha256' | Should -BeExactly $task.file.Sha256
            Get-TestCommandArgument -Wrapper $wrapper -Name 'Destination' | Should -BeExactly $task.file.Destination
        }
    }

    It 'prints the same plan hash from the entry point' {
        $json = & ([Environment]::ProcessPath) -NoProfile -File (Join-Path $script:root 'scripts\Invoke-DevBoxRun.ps1') `
            -ConfigPath $script:devBoxPinnedPath -Plan -Offline -OutputFormat Json
        $LASTEXITCODE | Should -Be 0
        (($json -join "`n") | ConvertFrom-Json).planHash | Should -BeExactly $script:pinnedPlan.planHash
    }
}

Describe 'Dev Box Visual Studio target' {
    BeforeEach {
        $script:redirectTarget = "$($script:testDropBase)/VisualStudio.18.IntPreview.Manifest/VisualStudio.18.IntPreview.chman"
        $script:manifestBytes = New-TestGzipBytes -Text '{"manifestVersion":"1.1","info":{"id":"VisualStudio.18.IntPreview/18.16.12601.12","buildVersion":"18.16.12601.12"}}'
        $script:readFailure = $null
        Mock -ModuleName AzureDevVm Get-HttpRedirectLocation {
            if ($Uri -ceq 'https://aka.ms/vs/18/intpreview/channel') {
                return $script:redirectTarget
            }
            throw "Unexpected redirect lookup for '$Uri'."
        }
        Mock -ModuleName AzureDevVm Get-EntraAccessToken {
            & (Get-Module AzureDevVm) { param($Token) Register-RuntimeSecret -Secret $Token } $script:testToken
            return $script:testToken
        }
        Mock -ModuleName AzureDevVm Read-VsDropBytes {
            if ($script:readFailure) {
                throw $script:readFailure
            }
            return , $script:manifestBytes
        }
        $script:latestConfig = Assert-DevBoxConfig -ConfigPath $script:devBoxExamplePath
    }

    AfterEach {
        & (Get-Module AzureDevVm) { $script:RuntimeSecrets.Clear() }
    }

    It 'resolves latest to the build in the current channel manifest' {
        $target = Resolve-DevBoxVisualStudioTarget -Config $script:latestConfig
        $target.minimumVersion | Should -BeExactly '18.16.12601.12'
        $target.source | Should -BeExactly 'latest'
        $target.dropCommit | Should -BeExactly $script:testDropCommit
        $target.dropId | Should -BeExactly $script:testDropId
        $target.channelManifest | Should -BeExactly $script:redirectTarget
        Should -Invoke -ModuleName AzureDevVm Read-VsDropBytes -Times 1 -Exactly -ParameterFilter {
            $Uri -ceq $script:redirectTarget -and $AccessToken -ceq $script:testToken
        }
        (& (Get-Module AzureDevVm) { $script:RuntimeSecrets.Count }) | Should -Be 0

        $plan = New-DevBoxPlan -Config $script:latestConfig -VisualStudioTarget $target
        $plan.visualStudio.minimumVersionSource | Should -BeExactly 'latest'
        $plan.visualStudio.dropId | Should -BeExactly $script:testDropId
        ($plan | ConvertTo-Json -Depth 10) | Should -Not -Match ([regex]::Escape($script:testToken))
    }

    It 'rejects a manifest for another major version' {
        $script:manifestBytes = [System.Text.Encoding]::UTF8.GetBytes('{"info":{"buildVersion":"17.14.36000.1"}}')
        { Resolve-DevBoxVisualStudioTarget -Config $script:latestConfig } | Should -Throw '*no Visual Studio 18 info.buildVersion*'
    }

    It 'rejects a redirect to another channel' {
        $script:redirectTarget = "$($script:testDropBase)/VisualStudio.18.int.main.Manifest/VisualStudio.18.int.main.chman"
        { Resolve-DevBoxVisualStudioTarget -Config $script:latestConfig } | Should -Throw '*not Visual Studio 18 IntPreview*'
        Should -Invoke -ModuleName AzureDevVm Read-VsDropBytes -Times 0 -Exactly
    }

    It 'redacts the token from read errors' {
        $script:readFailure = "401 Unauthorized for Bearer $($script:testToken)"
        $failure = { Resolve-DevBoxVisualStudioTarget -Config $script:latestConfig } |
            Should -Throw '*Unable to read the Visual Studio 18 IntPreview channel manifest*' -PassThru
        $failure.Exception.Message | Should -Not -Match ([regex]::Escape($script:testToken))
        (& (Get-Module AzureDevVm) { $script:RuntimeSecrets.Count }) | Should -Be 0
    }
}

Describe 'Dev Box commands' {
    It 'runs a wrapped script in Windows PowerShell and numbers its output' -Skip:(-not $IsWindows) {
        $command = InModuleScope AzureDevVm {
            ConvertTo-DevBoxCommand -ScriptText "param(`$Name)`n`"hello `$Name`"`n'two'" -Arguments ([ordered]@{ Name = 'world' }) -Name 'test'
        }
        $run = Invoke-TestWindowsPowerShell -Command $command
        $run.ExitCode | Should -Be 0
        $run.Lines | Should -Be @('L000000:hello world', 'L000001:two', 'L000002:AKADEVMON_END')
        $raw = (@($run.Lines) + "Command exited with code $($run.ExitCode)") -join "`n"
        $log = InModuleScope AzureDevVm -Parameters @{ Raw = $raw } { param($Raw) ConvertFrom-DevBoxTaskLog -Raw $Raw }
        $log.Ended | Should -BeTrue
        $log.ExitCode | Should -Be 0
        $log.Lines | Should -Be @('hello world', 'two')
    }

    It 'reports a failing script with exit code 1' -Skip:(-not $IsWindows) {
        $command = InModuleScope AzureDevVm {
            ConvertTo-DevBoxCommand -ScriptText "'before'`nthrow 'kaboom'" -Arguments ([ordered]@{}) -Name 'test'
        }
        $run = Invoke-TestWindowsPowerShell -Command $command
        $run.ExitCode | Should -Be 1
        $raw = (@($run.Lines) + "Command exited with code $($run.ExitCode)") -join "`n"
        $log = InModuleScope AzureDevVm -Parameters @{ Raw = $raw } { param($Raw) ConvertFrom-DevBoxTaskLog -Raw $Raw }
        $log.Ended | Should -BeTrue
        $log.Error | Should -BeExactly 'kaboom'
    }

    It 'rejects <Case>' -ForEach @(
        @{ Case = 'a quote in an argument'; Script = "'ok'"; Arguments = @{ Value = "it's" }; Expected = '*not allowed*' }
        @{ Case = 'a space in an argument'; Script = "'ok'"; Arguments = @{ Value = 'a b' }; Expected = '*not allowed*' }
        @{ Case = 'an invalid argument name'; Script = "'ok'"; Arguments = @{ '1x' = 'a' }; Expected = '*not a valid argument name*' }
        @{ Case = 'non-ASCII script text'; Script = "'caf$([char] 0xE9)'"; Arguments = @{}; Expected = '*plain ASCII*' }
        @{ Case = 'a here-string terminator'; Script = "`$a = @'`nhi`n'@`n`$a"; Arguments = @{}; Expected = "*must not contain a line starting with '@*" }
        @{ Case = 'exit'; Script = 'exit 3'; Arguments = @{}; Expected = '*must not use exit*' }
        @{ Case = 'a parse error'; Script = 'if ('; Arguments = @{}; Expected = '*does not parse*' }
    ) {
        {
            InModuleScope AzureDevVm -Parameters @{ Script = $Script; Arguments = $Arguments } {
                param($Script, $Arguments)
                ConvertTo-DevBoxCommand -ScriptText $Script -Arguments $Arguments -Name 'test'
            }
        } | Should -Throw $Expected
    }

    It 'rejects commands over the size limit' {
        $random = [Convert]::ToBase64String([System.Security.Cryptography.RandomNumberGenerator]::GetBytes(9000))
        {
            InModuleScope AzureDevVm -Parameters @{ Script = "# $random" } {
                param($Script)
                ConvertTo-DevBoxCommand -ScriptText $Script -Arguments @{} -Name 'test'
            }
        } | Should -Throw '*the limit is 7500*'
    }
}

Describe 'Dev Box task logs' {
    It 'sorts numbered lines and strips timestamps' {
        $raw = @(
            "[2026-12-04T17:18:00Z] Running command 'powershell.exe'"
            '[2026-12-04T17:18:03Z] L000002:AKADEVMON_END'
            '[2026-12-04T17:18:01Z] L000000:first'
            '[2026-12-04T17:18:02Z] L000001:second'
            '[2026-12-04T17:18:04Z] Command exited with code 0'
        ) -join "`n"
        $log = InModuleScope AzureDevVm -Parameters @{ Raw = $raw } { param($Raw) ConvertFrom-DevBoxTaskLog -Raw $Raw }
        $log.Lines | Should -Be @('first', 'second')
        $log.Ended | Should -BeTrue
        $log.ExitCode | Should -Be 0
        $log.Other | Should -BeNullOrEmpty
        $log.Error | Should -BeNullOrEmpty
    }

    It 'reads the Azure CLI JSON string after a warning' {
        $raw = "WARNING: This command is in preview.`n" + (New-TestTaskLog -Lines @('first', 'second'))
        $log = InModuleScope AzureDevVm -Parameters @{ Raw = $raw } { param($Raw) ConvertFrom-DevBoxTaskLog -Raw $Raw }
        $log.Lines | Should -Be @('first', 'second')
        $log.Ended | Should -BeTrue
        $log.ExitCode | Should -Be 0
    }

    It 'treats <Case> as incomplete' -ForEach @(
        @{ Case = 'a missing end line'; Raw = "L000000:first`nCommand exited with code 0" }
        @{ Case = 'a gap'; Raw = "L000000:first`nL000002:AKADEVMON_END`nCommand exited with code 0" }
        @{ Case = 'an empty log'; Raw = '' }
    ) {
        $log = InModuleScope AzureDevVm -Parameters @{ Raw = $Raw } { param($Raw) ConvertFrom-DevBoxTaskLog -Raw $Raw }
        $log.Ended | Should -BeFalse
    }

    It 'drops duplicate lines and reports errors' {
        $raw = "L000000:AKADEVMON_ERROR=boom`nL000000:AKADEVMON_ERROR=boom`nL000001:AKADEVMON_END`nCommand exited with code 1"
        $log = InModuleScope AzureDevVm -Parameters @{ Raw = $raw } { param($Raw) ConvertFrom-DevBoxTaskLog -Raw $Raw }
        @($log.Lines).Count | Should -Be 1
        $log.Error | Should -BeExactly 'boom'
        $log.ExitCode | Should -Be 1
    }
}

Describe 'Dev Box customization groups' {
    BeforeAll {
        function Invoke-TestTaskGroup {
            param(
                [object[]] $Tasks = @([pscustomobject]@{ displayName = 'initialize'; command = 'Write-Output 1' }),
                [switch] $AllowRestart,
                [switch] $NudgeAfterCreate
            )
            InModuleScope AzureDevVm -Parameters @{ Tasks = $Tasks; Private = $script:groupPrivate; HostDirectory = $script:groupHost; AllowRestart = [bool] $AllowRestart; Nudge = [bool] $NudgeAfterCreate } {
                param($Tasks, $Private, $HostDirectory, $AllowRestart, $Nudge)
                $context = New-DevBoxContext -Endpoint 'https://example.devcenter.azure.com/' -Project 'VSVendors' -DevBoxName 'akadevmon-spike-01' -TaskMinutes 5 -AllowRestart:$AllowRestart
                $context.PrivateDirectory = $Private
                $context.HostDirectory = $HostDirectory
                $context.NudgeAfterCreate = $Nudge
                Invoke-DevBoxTaskGroup -Context $context -Name 'akadevmon-test-1' -Tasks $Tasks
            }
        }

        function Add-TestGroupStatus {
            param([string] $Status, [int] $Count = 1)
            $json = New-TestGroupJson -Status $Status -TaskStatus $(if ($Status -in @('Succeeded', 'Failed')) { $Status } else { 'NotStarted' })
            1..$Count | ForEach-Object { $script:showResponses.Enqueue($json) }
        }

        function New-TestGroupJson {
            param([string] $Status, [string] $TaskStatus = 'Succeeded')
            ConvertTo-Json -Depth 5 -InputObject ([ordered]@{
                    name   = 'akadevmon-test-1'
                    status = $Status
                    tasks  = @([ordered]@{ id = 'task-01'; name = '~/powershell'; displayName = 'initialize'; status = $TaskStatus })
                })
        }
    }

    BeforeEach {
        $script:groupPrivate = (New-Item -ItemType Directory -Force -Path (Join-Path $TestDrive ('private-' + [Guid]::NewGuid().ToString('n')))).FullName
        $script:groupHost = (New-Item -ItemType Directory -Force -Path (Join-Path $TestDrive ('host-' + [Guid]::NewGuid().ToString('n')))).FullName
        $script:showResponses = [System.Collections.Generic.Queue[string]]::new()
        $script:logResponses = [System.Collections.Generic.Queue[string]]::new()
        $script:capturedTasks = $null
        $script:createdGroups = [System.Collections.Generic.List[string]]::new()
        $script:groupTasks = @{}
        $script:restarts = 0
        Mock -ModuleName AzureDevVm Wait-DevBoxInterval { }
        Mock -ModuleName AzureDevVm Invoke-AzCommand {
            if ($Arguments[2] -ceq 'dev-box') {
                switch ($Arguments[3]) {
                    'restart' { $script:restarts++; return '' }
                    'show' { return '{"name":"akadevmon-spike-01","provisioningState":"Succeeded","powerState":"Running"}' }
                }
            }
            switch ($Arguments[3]) {
                'create' {
                    $file = $Arguments[[Array]::IndexOf($Arguments, '--tasks') + 1]
                    $name = $Arguments[[Array]::IndexOf($Arguments, '--name') + 1]
                    $script:createdGroups.Add($name)
                    $script:groupTasks[$name] = Get-Content -LiteralPath $file.Substring(1) -Raw
                    if ($name -ceq 'akadevmon-test-1') {
                        $script:capturedTasks = $script:groupTasks[$name]
                    }
                    return ''
                }
                'show' { return $script:showResponses.Dequeue() }
                'show-logs' {
                    $response = $script:logResponses.Dequeue()
                    if ($response -ceq '<204>') {
                        throw "Azure CLI failed (exit 1): az devcenter dev customization-task show-logs`nERROR: Operation returned an invalid status 'No Content'"
                    }
                    if ($response -ceq '<403>') {
                        throw "Azure CLI failed (exit 1): az devcenter dev customization-task show-logs`nERROR: (Forbidden) Access denied."
                    }
                    return $response
                }
            }
            throw "Unexpected az call: $($Arguments -join ' ')"
        }
    }

    AfterEach {
        & (Get-Module AzureDevVm) { $script:RuntimeSecrets.Clear() }
    }

    It 'creates a System PowerShell task, waits for it and retries an incomplete log' {
        $script:showResponses.Enqueue((New-TestGroupJson -Status 'Running' -TaskStatus 'Running'))
        $script:showResponses.Enqueue((New-TestGroupJson -Status 'Succeeded'))
        $script:logResponses.Enqueue((New-TestTaskLog -Lines @('hello') -Incomplete))
        $script:logResponses.Enqueue((New-TestTaskLog -Lines @('hello', 'world')))

        $result = Invoke-TestTaskGroup
        $result['initialize'] | Should -Be @('hello', 'world')
        $tasks = @($script:capturedTasks | ConvertFrom-Json)
        $tasks.Count | Should -Be 1
        $tasks[0].name | Should -BeExactly '~/powershell'
        $tasks[0].runAs | Should -BeExactly 'System'
        $tasks[0].displayName | Should -BeExactly 'initialize'
        $tasks[0].parameters.command | Should -BeExactly 'Write-Output 1'
        @(Get-ChildItem -LiteralPath $script:groupPrivate -Force).Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path $script:groupHost 'akadevmon-test-1-initialize.log') | Should -BeTrue
        Should -Invoke -ModuleName AzureDevVm Invoke-AzCommand -Times 1 -Exactly -ParameterFilter {
            $Arguments[3] -ceq 'create' -and ($Arguments -join ' ') -like '*--dev-box-name akadevmon-spike-01 --user-id me --name akadevmon-test-1 --tasks @*'
        }
        Should -Invoke -ModuleName AzureDevVm Wait-DevBoxInterval -Times 1 -Exactly -ParameterFilter { $Seconds -eq 10 }
    }

    It 'retries while the log is not available yet' {
        $script:showResponses.Enqueue((New-TestGroupJson -Status 'Succeeded'))
        $script:logResponses.Enqueue('<204>')
        $script:logResponses.Enqueue('<204>')
        $script:logResponses.Enqueue((New-TestTaskLog -Lines @('ready')))

        (Invoke-TestTaskGroup)['initialize'] | Should -Be @('ready')
        Should -Invoke -ModuleName AzureDevVm Wait-DevBoxInterval -Times 2 -Exactly -ParameterFilter { $Seconds -eq 10 }
    }

    It 'fails when the log never becomes available' {
        $script:showResponses.Enqueue((New-TestGroupJson -Status 'Succeeded'))
        1..18 | ForEach-Object { $script:logResponses.Enqueue('<204>') }

        { Invoke-TestTaskGroup } | Should -Throw '*was not available after 18 attempts*'
    }

    It 'does not retry other log errors' {
        $script:showResponses.Enqueue((New-TestGroupJson -Status 'Succeeded'))
        $script:logResponses.Enqueue('<403>')
        $script:logResponses.Enqueue((New-TestTaskLog -Lines @('unused')))

        { Invoke-TestTaskGroup } | Should -Throw '*Access denied*'
        $script:logResponses.Count | Should -Be 1
    }

    It 'stops when the box has no user session' {
        $script:showResponses.Enqueue((New-TestGroupJson -Status 'WaitingForUserSession' -TaskStatus 'NotStarted'))
        { Invoke-TestTaskGroup } | Should -Throw '*Connect to Dev Box*'
    }

    It 'fails when Dev Center rejects the group' {
        $script:showResponses.Enqueue((New-TestGroupJson -Status 'ValidationFailed' -TaskStatus 'NotStarted'))
        { Invoke-TestTaskGroup } | Should -Throw '*ValidationFailed*'
    }

    It 'fails on a non-zero exit code' {
        $script:showResponses.Enqueue((New-TestGroupJson -Status 'Failed' -TaskStatus 'Failed'))
        $script:logResponses.Enqueue((New-TestTaskLog -Lines @('partial') -ExitCode 2))
        { Invoke-TestTaskGroup } | Should -Throw '*exit code 2*'
    }

    It 'redacts registered secrets from box errors and host logs' {
        & (Get-Module AzureDevVm) { param($Token) Register-RuntimeSecret -Secret $Token } $script:fakeGitHubToken
        $script:showResponses.Enqueue((New-TestGroupJson -Status 'Failed' -TaskStatus 'Failed'))
        $script:logResponses.Enqueue((New-TestTaskLog -Lines @("AKADEVMON_ERROR=bad credential $($script:fakeGitHubToken)") -ExitCode 1))
        $failure = { Invoke-TestTaskGroup } | Should -Throw '*bad credential `[REDACTED`]*' -PassThru
        $failure.Exception.Message | Should -Not -Match ([regex]::Escape($script:fakeGitHubToken))
        Get-Content -LiteralPath (Join-Path $script:groupHost 'akadevmon-test-1-initialize.log') -Raw |
            Should -Not -Match ([regex]::Escape($script:fakeGitHubToken))
    }

    It 'rejects task names that are not plain' {
        { Invoke-TestTaskGroup -Tasks @([pscustomobject]@{ displayName = 'Bad Name'; command = 'x' }) } | Should -Throw '*not a valid task name*'
        Should -Invoke -ModuleName AzureDevVm Invoke-AzCommand -Times 0 -Exactly
    }

    It 'nudges a group that stays NotStarted without creating it again' {
        Add-TestGroupStatus -Status 'NotStarted' -Count 12
        Add-TestGroupStatus -Status 'Succeeded'
        $script:logResponses.Enqueue((New-TestTaskLog -Lines @('ready')))

        (Invoke-TestTaskGroup)['initialize'] | Should -Be @('ready')
        $script:createdGroups | Should -Be @('akadevmon-test-1', 'akadevmon-test-1-n1')
        $nudge = @($script:groupTasks['akadevmon-test-1-n1'] | ConvertFrom-Json)
        $nudge.Count | Should -Be 1
        $nudge[0].runAs | Should -BeExactly 'System'
        $nudge[0].parameters.command | Should -BeExactly "Write-Output 'AKADEVMON_NUDGE'"
        $script:restarts | Should -Be 0
        Get-Content -LiteralPath (Join-Path $script:groupHost 'escalations.log') -Raw | Should -Match 'not started after 3 minutes; queued akadevmon-test-1-n1'
        @(Get-ChildItem -LiteralPath $script:groupPrivate -Force).Count | Should -Be 0
    }

    It 'restarts a System-only box and nudges again when a nudge does not help' {
        Add-TestGroupStatus -Status 'NotStarted' -Count 32
        Add-TestGroupStatus -Status 'Running'
        Add-TestGroupStatus -Status 'Succeeded'
        $script:logResponses.Enqueue((New-TestTaskLog -Lines @('ready')))

        (Invoke-TestTaskGroup -AllowRestart)['initialize'] | Should -Be @('ready')
        $script:restarts | Should -Be 1
        $script:createdGroups | Should -Be @('akadevmon-test-1', 'akadevmon-test-1-n1', 'akadevmon-test-1-n2')
        $log = Get-Content -LiteralPath (Join-Path $script:groupHost 'escalations.log') -Raw
        $log | Should -Match 'restarting Dev Box akadevmon-spike-01 \(restart 1 of 2\)'
        $log | Should -Match 'restarted; queued akadevmon-test-1-n2'
    }

    It 'gives up after two restarts' {
        Add-TestGroupStatus -Status 'NotStarted' -Count 72
        { Invoke-TestTaskGroup -AllowRestart } | Should -Throw '*not started after 18 minutes, even after 3 nudges and 2 restarts*'
        $script:restarts | Should -Be 2
        $script:createdGroups | Should -Be @('akadevmon-test-1', 'akadevmon-test-1-n1', 'akadevmon-test-1-n2', 'akadevmon-test-1-n3')
    }

    It 'never restarts a box whose run needs the user session' {
        Add-TestGroupStatus -Status 'NotStarted' -Count 32
        { Invoke-TestTaskGroup } | Should -Throw "*Restart Dev Box 'akadevmon-spike-01', connect to it once*"
        $script:restarts | Should -Be 0
        $script:createdGroups | Should -Be @('akadevmon-test-1', 'akadevmon-test-1-n1')
    }

    It 'nudges right after the box boots' {
        Add-TestGroupStatus -Status 'Succeeded'
        $script:logResponses.Enqueue((New-TestTaskLog -Lines @('ready')))

        $null = Invoke-TestTaskGroup -NudgeAfterCreate
        $script:createdGroups | Should -Be @('akadevmon-test-1', 'akadevmon-test-1-n1')
        Get-Content -LiteralPath (Join-Path $script:groupHost 'escalations.log') -Raw | Should -Match 'just booted; queued akadevmon-test-1-n1'
    }

    It 'only counts running time against the task budget' {
        Add-TestGroupStatus -Status 'NotStarted' -Count 11
        Add-TestGroupStatus -Status 'Running' -Count 79
        Add-TestGroupStatus -Status 'Succeeded'
        $script:logResponses.Enqueue((New-TestTaskLog -Lines @('ready')))
        (Invoke-TestTaskGroup)['initialize'] | Should -Be @('ready')

        $script:showResponses.Clear()
        Add-TestGroupStatus -Status 'Running' -Count 80
        { Invoke-TestTaskGroup } | Should -Throw '*did not finish within 20 minutes*'
    }

    It 'shortens nudge names that would be too long' {
        $name = InModuleScope AzureDevVm { Get-DevBoxNudgeName -Name ('akadevmon-' + ('a' * 53)) -Index 2 }
        $name | Should -Match '^akadevmon-n2-[0-9a-f]{16}$'
        InModuleScope AzureDevVm { Get-DevBoxNudgeName -Name 'akadevmon-20261206-120000-abcd-status-12' -Index 1 } |
            Should -BeExactly 'akadevmon-20261206-120000-abcd-status-12-n1'
    }
}

Describe 'Dev Box state' {
    BeforeAll {
        function Invoke-TestStart {
            param([bool] $Create = $false)
            $plan = [pscustomobject]@{ devBox = [pscustomobject]@{ createIfMissing = $Create; pool = $(if ($Create) { 'VSVendors-Pool' } else { $null }) } }
            InModuleScope AzureDevVm -Parameters @{ Plan = $plan } {
                param($Plan)
                $context = New-DevBoxContext -Endpoint 'https://example.devcenter.azure.com/' -Project 'VSVendors' -DevBoxName 'akadevmon-spike-01' -TaskMinutes 5
                Start-DevBoxIfNeeded -Context $context -Plan $Plan
            }
        }

        function New-TestBoxJson {
            param([string] $Power = 'Running', [string] $Provisioning = 'Succeeded')
            ConvertTo-Json -InputObject ([ordered]@{ name = 'akadevmon-spike-01'; provisioningState = $Provisioning; powerState = $Power })
        }
    }

    BeforeEach {
        $script:boxStates = [System.Collections.Generic.Queue[object]]::new()
        Mock -ModuleName AzureDevVm Invoke-AzCommand {
            if ($Arguments[3] -ceq 'show') {
                return $script:boxStates.Dequeue()
            }
            return ''
        }
    }

    It 'starts a stopped box' {
        $script:boxStates.Enqueue((New-TestBoxJson -Power 'Stopped'))
        $script:boxStates.Enqueue((New-TestBoxJson))
        $state = Invoke-TestStart
        $state.Started | Should -BeTrue
        $state.Created | Should -BeFalse
        Should -Invoke -ModuleName AzureDevVm Invoke-AzCommand -Times 1 -Exactly -ParameterFilter { $Arguments[3] -ceq 'start' }
    }

    It 'leaves a running box alone' {
        $script:boxStates.Enqueue((New-TestBoxJson))
        (Invoke-TestStart).Started | Should -BeFalse
        Should -Invoke -ModuleName AzureDevVm Invoke-AzCommand -Times 1 -Exactly
    }

    It 'never creates a box unless the configuration allows it' {
        $script:boxStates.Enqueue($null)
        { Invoke-TestStart } | Should -Throw '*does not exist*'
        Should -Invoke -ModuleName AzureDevVm Invoke-AzCommand -Times 0 -Exactly -ParameterFilter { $Arguments[3] -ceq 'create' }
    }

    It 'creates a missing box in the configured pool' {
        $script:boxStates.Enqueue($null)
        $script:boxStates.Enqueue((New-TestBoxJson))
        (Invoke-TestStart -Create $true).Created | Should -BeTrue
        Should -Invoke -ModuleName AzureDevVm Invoke-AzCommand -Times 1 -Exactly -ParameterFilter {
            $Arguments[3] -ceq 'create' -and ($Arguments -join ' ') -like '*--pool VSVendors-Pool*'
        }
    }

    It 'waits until a new box is provisioned' {
        Mock -ModuleName AzureDevVm Wait-DevBoxInterval { }
        $script:boxStates.Enqueue($null)
        $script:boxStates.Enqueue($null)
        $script:boxStates.Enqueue((New-TestBoxJson -Provisioning 'Creating' -Power 'Stopped'))
        $script:boxStates.Enqueue((New-TestBoxJson))
        $state = Invoke-TestStart -Create $true
        $state.Created | Should -BeTrue
        $state.Started | Should -BeFalse
        Should -Invoke -ModuleName AzureDevVm Invoke-AzCommand -Times 1 -Exactly -ParameterFilter { $Arguments[3] -ceq 'create' -and $Arguments -contains '--no-wait' }
        Should -Invoke -ModuleName AzureDevVm Wait-DevBoxInterval -Times 2 -Exactly
    }

    It 'gives up on a box that is still being created after the timeout, without deleting it' {
        Mock -ModuleName AzureDevVm Wait-DevBoxInterval { }
        foreach ($i in 1..4) { $script:boxStates.Enqueue((New-TestBoxJson -Provisioning 'Creating')) }
        InModuleScope AzureDevVm { $script:DevBoxCreateMinutes = 2 }
        try {
            { Invoke-TestStart } | Should -Throw "*still 'Creating' after 2 minutes*apply the same plan again*"
        }
        finally {
            InModuleScope AzureDevVm { $script:DevBoxCreateMinutes = 90 }
        }
        Should -Invoke -ModuleName AzureDevVm Wait-DevBoxInterval -Times 2 -Exactly
        Should -Invoke -ModuleName AzureDevVm Invoke-AzCommand -Times 0 -Exactly -ParameterFilter { $Arguments[3] -cne 'show' }
    }

    It 'reports why a box failed to provision' {
        $script:boxStates.Enqueue('{"name":"akadevmon-spike-01","provisioningState":"Failed","powerState":"Unknown","error":{"code":"QuotaExceeded","message":"No capacity."}}')
        { Invoke-TestStart } | Should -Throw "*not ready (provisioning state 'Failed'): QuotaExceeded No capacity. Apply does not delete*"
    }

    It 'treats a NotFound error as a missing box' {
        Mock -ModuleName AzureDevVm Invoke-AzCommand { throw '(ResourceNotFound) The Dev Box was not found.' } -ParameterFilter { $Arguments[3] -ceq 'show' }
        { Invoke-TestStart } | Should -Throw '*does not exist*'
    }

    It 'refuses a box that failed to provision' {
        $script:boxStates.Enqueue((New-TestBoxJson -Provisioning 'Failed'))
        { Invoke-TestStart } | Should -Throw '*not ready*'
    }

    It 'asks for a nudge only after the box was started or created' {
        $script:boxStates.Enqueue((New-TestBoxJson -Power 'Stopped'))
        $script:boxStates.Enqueue((New-TestBoxJson))
        $script:boxStates.Enqueue((New-TestBoxJson))
        $flags = InModuleScope AzureDevVm {
            $plan = [pscustomobject]@{ devBox = [pscustomobject]@{ createIfMissing = $false; pool = $null } }
            foreach ($attempt in 1..2) {
                $context = New-DevBoxContext -Endpoint 'https://example.devcenter.azure.com/' -Project 'VSVendors' -DevBoxName 'akadevmon-spike-01' -TaskMinutes 5
                $null = Start-DevBoxIfNeeded -Context $context -Plan $plan
                $context.NudgeAfterCreate
            }
        }
        $flags | Should -Be @($true, $false)
    }

    It 'restarts a box and checks that it is running again' {
        $script:boxStates.Enqueue((New-TestBoxJson))
        $script:boxStates.Enqueue((New-TestBoxJson -Power 'Stopped'))
        $results = InModuleScope AzureDevVm {
            $context = New-DevBoxContext -Endpoint 'https://example.devcenter.azure.com/' -Project 'VSVendors' -DevBoxName 'akadevmon-spike-01' -TaskMinutes 5 -AllowRestart
            Restart-DevBox -Context $context
            $context.NudgeAfterCreate
            try { Restart-DevBox -Context $context; 'no error' } catch { $_.Exception.Message }
        }
        $results[0] | Should -BeTrue
        $results[1] | Should -BeLike '*did not come back after the restart*'
        Should -Invoke -ModuleName AzureDevVm Invoke-AzCommand -Times 2 -Exactly -ParameterFilter {
            $Arguments[3] -ceq 'restart' -and ($Arguments -join ' ') -like '*--name akadevmon-spike-01 --user-id me --output none*'
        }
    }
}

Describe 'Dev Box GitHub token' {
    It 'rejects <Case>' -ForEach @(
        @{ Case = 'a classic token'; Prefix = 'ghp_'; Expected = '*classic personal access token*' }
        @{ Case = 'a server token'; Prefix = 'ghs_'; Expected = '*is not an OAuth*' }
    ) {
        $token = $Prefix + ('Ab1' * 12)
        { InModuleScope AzureDevVm -Parameters @{ Token = $token } { param($Token) Assert-DevBoxGitHubToken -Token $Token -Source 'test' } } |
            Should -Throw $Expected
    }

    It 'rejects a token with a space' {
        { InModuleScope AzureDevVm -Parameters @{ Token = $script:fakeGitHubToken + ' x' } { param($Token) Assert-DevBoxGitHubToken -Token $Token -Source 'test' } } |
            Should -Throw '*is not an OAuth*'
    }

    It 'accepts <Case>' -ForEach @(
        @{ Case = 'an OAuth token'; Prefix = 'gh' + 'o_' }
        @{ Case = 'a GitHub App user token'; Prefix = 'gh' + 'u_' }
        @{ Case = 'a fine-grained token'; Prefix = 'github' + '_pat_' }
    ) {
        $token = $Prefix + ('Ab1' * 12)
        { InModuleScope AzureDevVm -Parameters @{ Token = $token } { param($Token) Assert-DevBoxGitHubToken -Token $Token -Source 'test' } } |
            Should -Not -Throw
    }

    It 'reads COPILOT_GITHUB_TOKEN and registers it as a secret' {
        $saved = $env:COPILOT_GITHUB_TOKEN
        try {
            $env:COPILOT_GITHUB_TOKEN = $script:fakeGitHubToken
            $result = InModuleScope AzureDevVm {
                $github = Get-DevBoxGitHubToken
                [pscustomobject]@{ Source = $github.Source; Hidden = Hide-RuntimeSecret "token $($github.Token)" }
            }
            $result.Source | Should -BeExactly 'environment variable COPILOT_GITHUB_TOKEN'
            $result.Hidden | Should -BeExactly 'token [REDACTED]'
        }
        finally {
            $env:COPILOT_GITHUB_TOKEN = $saved
            & (Get-Module AzureDevVm) { $script:RuntimeSecrets.Clear() }
        }
    }

    It 'encrypts the token to the box key with RSA-OAEP' {
        $cipher = InModuleScope AzureDevVm -Parameters @{ Key = $script:testPublicKey; Token = $script:fakeGitHubToken } {
            param($Key, $Token)
            Protect-DevBoxToken -PublicKeyXml $Key -Token $Token
        }
        $plain = $script:testRsa.Decrypt([Convert]::FromBase64String($cipher), [System.Security.Cryptography.RSAEncryptionPadding]::OaepSHA1)
        [System.Text.Encoding]::UTF8.GetString($plain) | Should -BeExactly $script:fakeGitHubToken
    }

    It 'rejects <Case>' -ForEach @(
        @{ Case = 'a 2048-bit key'; Private = $false; Bits = 2048 }
        @{ Case = 'a private key'; Private = $true; Bits = 3072 }
    ) {
        $rsa = [System.Security.Cryptography.RSA]::Create($Bits)
        try {
            $key = $rsa.ToXmlString($Private)
            { InModuleScope AzureDevVm -Parameters @{ Key = $key; Token = $script:fakeGitHubToken } { param($Key, $Token) Protect-DevBoxToken -PublicKeyXml $Key -Token $Token } } |
                Should -Throw '*RSA-3072*'
        }
        finally {
            $rsa.Dispose()
        }
    }

    It 'produces ciphertext that Windows PowerShell 5.1 decrypts like the launcher' -Skip:(-not $IsWindows) {
        $cipher = InModuleScope AzureDevVm -Parameters @{ Key = $script:testPublicKey; Token = $script:fakeGitHubToken } {
            param($Key, $Token)
            Protect-DevBoxToken -PublicKeyXml $Key -Token $Token
        }
        $probe = "`$rsa = New-Object Security.Cryptography.RSACryptoServiceProvider; `$rsa.FromXmlString('$($script:testRsa.ToXmlString($true))'); " +
            "[Text.Encoding]::UTF8.GetString(`$rsa.Decrypt([Convert]::FromBase64String('$cipher'), `$true))"
        $run = Invoke-TestWindowsPowerShell -Command $probe
        $run.ExitCode | Should -Be 0
        ($run.Lines -join '') | Should -BeExactly $script:fakeGitHubToken
    }
}

Describe 'Dev Box evidence verification' {
    BeforeAll {
        $script:evidencePlan = New-TestDevBoxPlan

        function Invoke-TestEvidenceCheck {
            param($Plan = $script:evidencePlan)
            InModuleScope AzureDevVm -Parameters @{ Plan = $Plan; Directory = $script:evidenceDirectory; RunId = $script:testRunId } {
                param($Plan, $Directory, $RunId)
                Test-DevBoxEvidence -Plan $Plan -EvidenceDirectory $Directory -RunId $RunId
            }
        }
    }

    BeforeEach {
        $script:evidenceDirectory = Join-Path $TestDrive ('evidence-' + [Guid]::NewGuid().ToString('n'))
        New-TestDevBoxEvidence -Directory $script:evidenceDirectory -RunId $script:testRunId
    }

    It 'passes complete evidence' {
        $checks = @(Invoke-TestEvidenceCheck)
        @($checks | ForEach-Object name) | Should -Be @('facts', 'copilot-exit', 'copilot-task', 'finished-in-time', 'visual-studio',
            'visual-studio-components', 'visual-studio-manifest', 'playwright-png', 'playwright-webm', 'playwright-zip',
            'playwright-result', 'secret-scan')
        @($checks | Where-Object { -not $_.passed }) | Should -BeNullOrEmpty
    }

    It 'fails <Failed> when <Case>' -ForEach @(
        @{ Case = 'Visual Studio is one build too old'; Failed = @('visual-studio'); Mutate = { param($d) Write-TestJson -Path "$d\system\vswhere-all.json" -Value @(New-TestVsInstance -Version '18.15.12503.191') } }
        @{ Case = 'Visual Studio is not launchable'; Failed = @('visual-studio'); Mutate = { param($d) Write-TestJson -Path "$d\system\vswhere-all.json" -Value @(New-TestVsInstance -Launchable $false) } }
        @{ Case = 'only int.main is installed'; Failed = @('visual-studio', 'visual-studio-components'); Mutate = {
                param($d)
                Write-TestJson -Path "$d\system\vswhere-all.json" -Value @(New-TestVsInstance -Channel 'int.main')
                Write-TestJson -Path "$d\system\vswhere-requires.json" -Value @(New-TestVsInstance -Channel 'int.main')
            }
        }
        @{ Case = 'vswhere has no instance although result.json says passed'; Failed = @('visual-studio'); Mutate = { param($d) Set-Content -LiteralPath "$d\system\vswhere-all.json" -Value '[]' } }
        @{ Case = 'the installer could not download the channel manifest'; Failed = @('visual-studio-manifest'); Mutate = { param($d) Update-TestJson -Path "$d\system\facts.json" -Mutate { param($f) $f.manifestFailure = $true } } }
        @{ Case = 'the facts are for another run'; Failed = @('facts', 'copilot-exit', 'copilot-task', 'finished-in-time', 'visual-studio-manifest'); Mutate = { param($d) Update-TestJson -Path "$d\system\facts.json" -Mutate { param($f) $f.runId = '20261204-171819-ffff' } } }
        @{ Case = 'Copilot CLI failed'; Failed = @('copilot-exit'); Mutate = { param($d) Update-TestJson -Path "$d\system\facts.json" -Mutate { param($f) $f.copilotExit = '1' } } }
        @{ Case = 'the scheduled task failed'; Failed = @('copilot-task'); Mutate = { param($d) Update-TestJson -Path "$d\system\facts.json" -Mutate { param($f) $f.taskLastResult = 1 } } }
        @{ Case = 'the host stopped the run'; Failed = @('finished-in-time'); Mutate = { param($d) Update-TestJson -Path "$d\system\facts.json" -Mutate { param($f) $f.stoppedByHost = $true } } }
        @{ Case = 'the screenshot is not a PNG'; Failed = @('playwright-png'); Mutate = { param($d) Set-Content -LiteralPath "$d\run\pw\pw-page.png" -Value 'not a png' } }
        @{ Case = 'the video is missing'; Failed = @('playwright-webm'); Mutate = { param($d) Remove-Item -LiteralPath "$d\run\pw\pw-video.webm" } }
        @{ Case = 'the browser was headless'; Failed = @('playwright-result'); Mutate = { param($d) Update-TestJson -Path "$d\run\pw\pw-result.json" -Mutate { param($r) $r.headed = $false } } }
        @{ Case = 'result.json holds a token'; Failed = @('secret-scan'); Mutate = { param($d) Write-TestJson -Path "$d\run\result.json" -Value ([ordered]@{ note = $script:fakeGitHubToken }) } }
        @{ Case = 'a log holds a UTF-16 token'; Failed = @('secret-scan'); Mutate = {
                param($d)
                New-Item -ItemType Directory -Force -Path "$d\run\copilot-logs" | Out-Null
                [System.IO.File]::WriteAllBytes("$d\run\copilot-logs\process.log", [System.Text.Encoding]::Unicode.GetBytes("token $($script:fakeGitHubToken)"))
            }
        }
    ) {
        & $Mutate $script:evidenceDirectory
        $checks = @(Invoke-TestEvidenceCheck)
        @($checks | Where-Object { -not $_.passed } | ForEach-Object name) | Should -Be $Failed
    }

    It 'looks inside the Playwright trace for tokens' {
        [System.IO.File]::WriteAllBytes((Join-Path $script:evidenceDirectory 'run\pw\pw-trace.zip'),
            (New-TestZipBytes -Entries ([ordered]@{ 'resources/request.json' = "{""authorization"":""Bearer $($script:fakeGitHubToken)""}" })))
        $scan = @(Invoke-TestEvidenceCheck) | Where-Object name -ceq 'secret-scan'
        $scan.passed | Should -BeFalse
        $scan.detail | Should -Match ([regex]::Escape('run/pw/pw-trace.zip!resources/request.json (github-token)'))
        $scan.detail | Should -Not -Match ([regex]::Escape($script:fakeGitHubToken))
    }

    It 'skips the Visual Studio checks when the plan has no Visual Studio' {
        $plan = New-TestDevBoxPlan -Mutate { param($c) $c.PSObject.Properties.Remove('visualStudio') }
        Remove-Item -LiteralPath (Join-Path $script:evidenceDirectory 'system\vswhere-all.json')
        $checks = @(Invoke-TestEvidenceCheck -Plan $plan)
        @($checks | ForEach-Object name) | Should -Not -Contain 'visual-studio'
        @($checks).Count | Should -Be 9
        @($checks | Where-Object { -not $_.passed }) | Should -BeNullOrEmpty
    }
}

Describe 'Dev Box evidence download' {
    BeforeEach {
        $script:fetchBytes = [byte[]] @(1..25)
        $script:fetchReportedSha = $null
        $script:fetchChangeAfterFirst = $false
        $script:fetchCalls = 0
        Mock -ModuleName AzureDevVm Invoke-DevBoxTaskGroup {
            $script:fetchCalls++
            $reported = if ($script:fetchChangeAfterFirst -and $script:fetchCalls -gt 1) { 'e' * 64 } else { $script:fetchReportedSha }
            @{ $Tasks[0].displayName = New-TestFetchLine -Command $Tasks[0].command -Bytes $script:fetchBytes -ReportedSha256 $reported }
        }

        function Invoke-TestDownload {
            param([long] $Length, [string] $Sha256)
            $path = Join-Path $TestDrive ('download-' + [Guid]::NewGuid().ToString('n') + '.zip')
            InModuleScope AzureDevVm -Parameters @{ Length = $Length; Sha256 = $Sha256; Path = $path; RunId = $script:testRunId } {
                param($Length, $Sha256, $Path, $RunId)
                $saved = $script:DevBoxChunkBytes
                $script:DevBoxChunkBytes = 10
                try {
                    $relative = 'scripts/devbox/Read-DevBoxEvidence.ps1'
                    $contents = @{ $relative = [System.IO.File]::ReadAllBytes((Join-Path $script:BundleRoot $relative)) }
                    $context = New-DevBoxContext -Endpoint 'https://example.devcenter.azure.com/' -Project 'VSVendors' -DevBoxName 'akadevmon-spike-01' -TaskMinutes 5
                    Get-DevBoxEvidence -Context $context -Contents $contents -RunId $RunId -Length $Length -Sha256 $Sha256 -Path $Path
                }
                finally {
                    $script:DevBoxChunkBytes = $saved
                }
            }
            return $path
        }
    }

    It 'downloads the zip in chunks and checks its hash' {
        $path = Invoke-TestDownload -Length 25 -Sha256 (Get-TestSha256 -Bytes $script:fetchBytes)
        [System.IO.File]::ReadAllBytes($path) | Should -Be $script:fetchBytes
        Should -Invoke -ModuleName AzureDevVm Invoke-DevBoxTaskGroup -Times 3 -Exactly
        Should -Invoke -ModuleName AzureDevVm Invoke-DevBoxTaskGroup -Times 1 -Exactly -ParameterFilter {
            $Name -ceq "akadevmon-$($script:testRunId)-fetch-3" -and $NoLog
        }
    }

    It 'stops when the zip changes on the box' {
        $script:fetchChangeAfterFirst = $true
        { Invoke-TestDownload -Length 25 -Sha256 (Get-TestSha256 -Bytes $script:fetchBytes) } | Should -Throw '*changed on the box*'
    }

    It 'rejects a zip whose content does not match the reported hash' {
        $script:fetchReportedSha = 'f' * 64
        { Invoke-TestDownload -Length 25 -Sha256 ('f' * 64) } | Should -Throw '*has SHA-256*'
    }

    It 'refuses evidence over the size limit' {
        { Invoke-TestDownload -Length 41MB -Sha256 ('f' * 64) } | Should -Throw '*limit*'
        Should -Invoke -ModuleName AzureDevVm Invoke-DevBoxTaskGroup -Times 0 -Exactly
    }
}

Describe 'Dev Box apply' {
    BeforeAll {
        $script:applyPlan = New-TestDevBoxPlan
    }

    BeforeEach {
        $script:applyRoot = Join-Path $TestDrive ('apply-' + [Guid]::NewGuid().ToString('n'))
        $script:groupNames = [System.Collections.Generic.List[string]]::new()
        $script:initLines = [string[]] @('USER=CONTOSO\tester', 'CLI=1.0.120', "PUBKEY=$($script:testPublicKey)", 'BOOTSTRAP_OK')
        $script:statusFailure = $null
        $script:evidenceMutation = $null
        $script:startCommand = $null
        $script:stagedFiles = $null
        $script:applyZip = $null
        Mock -ModuleName AzureDevVm Get-DevBoxGitHubToken {
            & (Get-Module AzureDevVm) { param($Token) Register-RuntimeSecret -Secret $Token } $script:fakeGitHubToken
            [pscustomobject]@{ Token = $script:fakeGitHubToken; Source = 'test' }
        }
        Mock -ModuleName AzureDevVm Start-DevBoxIfNeeded { [pscustomobject]@{ Created = $false; Started = $false } }
        Mock -ModuleName AzureDevVm Wait-DevBoxInterval { }
        Mock -ModuleName AzureDevVm Invoke-DevBoxTaskGroup {
            $script:groupNames.Add($Name)
            $runId = [regex]::Match($Name, '^akadevmon-(\d{8}-\d{6}-[0-9a-f]{4})-').Groups[1].Value
            $stage = $Name.Substring("akadevmon-$runId-".Length)
            $result = [ordered]@{}
            if ($stage -ceq 'init') {
                $result['initialize'] = $script:initLines
            }
            elseif ($stage -ceq 'stage') {
                $script:stagedFiles = @($Tasks | ForEach-Object file)
                foreach ($task in $Tasks) {
                    $result[$task.displayName] = [string[]] @("FILE_OK=$($task.file.Destination)/$($task.file.Name) $($task.file.Sha256)")
                }
            }
            elseif ($stage -ceq 'start') {
                $script:startCommand = $Tasks[0].command
                $result['start'] = [string[]] @('LAUNCH_OK')
            }
            elseif ($stage -like 'status-*') {
                if ($script:statusFailure) {
                    throw $script:statusFailure
                }
                $result['status'] = [string[]] @('RUN_STATE=finished', 'TASK_STATE=Ready', 'VS_ATTEMPTS=1')
            }
            elseif ($stage -ceq 'complete') {
                $box = Join-Path $script:applyRoot "box-$runId"
                New-TestDevBoxEvidence -Directory $box -RunId $runId
                if ($script:evidenceMutation) {
                    & $script:evidenceMutation $box
                }
                $script:applyZip = New-TestDirectoryZipBytes -Directory $box
                $result['complete'] = [string[]] @("ZIP_LEN=$($script:applyZip.Length)", "ZIP_SHA=$(Get-TestSha256 -Bytes $script:applyZip)", 'COMPLETE_OK')
            }
            elseif ($stage -ceq 'stop') {
                $result['complete'] = [string[]] @('COMPLETE_OK')
            }
            elseif ($stage -like 'fetch-*') {
                $result[$Tasks[0].displayName] = New-TestFetchLine -Command $Tasks[0].command -Bytes $script:applyZip
            }
            else {
                throw "Unexpected customization group '$Name'."
            }
            return $result
        }
    }

    AfterEach {
        & (Get-Module AzureDevVm) { $script:RuntimeSecrets.Clear() }
    }

    It 'refuses a plan hash that was not approved' {
        { Invoke-DevBoxRunPlan -Plan $script:applyPlan -ExpectedPlanHash ('0' * 64) -EvidenceDirectory $script:applyRoot } |
            Should -Throw '*Approval hash mismatch*'
        Should -Invoke -ModuleName AzureDevVm Get-DevBoxGitHubToken -Times 0 -Exactly
        Should -Invoke -ModuleName AzureDevVm Invoke-DevBoxTaskGroup -Times 0 -Exactly
    }

    It 'runs the whole flow and verifies the evidence' {
        $result = Invoke-DevBoxRunPlan -Plan $script:applyPlan -ExpectedPlanHash $script:applyPlan.planHash -EvidenceDirectory $script:applyRoot
        $result.status | Should -BeExactly 'Passed'
        $result.runId | Should -Match '^\d{8}-\d{6}-[0-9a-f]{4}$'
        @($result.checks).Count | Should -Be 12
        @($script:groupNames | ForEach-Object { $_ -replace '^akadevmon-\d{8}-\d{6}-[0-9a-f]{4}-', '' }) |
            Should -Be @('init', 'stage', 'start', 'status-1', 'complete', 'fetch-1')

        @($script:stagedFiles).Count | Should -Be 7
        $handoff = [System.Text.Encoding]::UTF8.GetString(($script:stagedFiles | Where-Object Name -ceq 'HANDOFF.md').Bytes)
        $handoff | Should -Match ([regex]::Escape("C:\ProgramData\akadevmon\runs\$($result.runId)"))

        $wrapper = ConvertFrom-TestDevBoxCommand -Command $script:startCommand
        $wrapper | Should -Not -Match ([regex]::Escape($script:fakeGitHubToken))
        Get-TestCommandArgument -Wrapper $wrapper -Name 'RunId' | Should -BeExactly $result.runId
        Get-TestCommandArgument -Wrapper $wrapper -Name 'VsChannel' | Should -BeExactly 'IntPreview'
        $cipher = Get-TestCommandArgument -Wrapper $wrapper -Name 'EncryptedToken'
        $plain = $script:testRsa.Decrypt([Convert]::FromBase64String($cipher), [System.Security.Cryptography.RSAEncryptionPadding]::OaepSHA1)
        [System.Text.Encoding]::UTF8.GetString($plain) | Should -BeExactly $script:fakeGitHubToken

        $runDirectory = Join-Path $script:applyRoot $result.runId
        $verification = Get-Content -LiteralPath (Join-Path $runDirectory 'verification.json') -Raw
        ($verification | ConvertFrom-Json).status | Should -BeExactly 'Passed'
        $verification | Should -Not -Match ([regex]::Escape($script:fakeGitHubToken))
        Test-Path -LiteralPath (Join-Path $runDirectory 'evidence\run\pw\pw-page.png') | Should -BeTrue
        (& (Get-Module AzureDevVm) { $script:RuntimeSecrets.Count }) | Should -Be 0
    }

    It 'stops with NoUserSession when nobody is signed in to the box' {
        $script:initLines = [string[]] @('NO_USER_SESSION')
        $result = Invoke-DevBoxRunPlan -Plan $script:applyPlan -ExpectedPlanHash $script:applyPlan.planHash -EvidenceDirectory $script:applyRoot
        $result.status | Should -BeExactly 'NoUserSession'
        $result.message | Should -BeLike '*Connect to it once*'
        Should -Invoke -ModuleName AzureDevVm Invoke-DevBoxTaskGroup -Times 1 -Exactly
        (& (Get-Module AzureDevVm) { $script:RuntimeSecrets.Count }) | Should -Be 0
    }

    It 'reports a failed Visual Studio check' {
        $script:evidenceMutation = { param($d) Set-Content -LiteralPath "$d\system\vswhere-all.json" -Value '[]' }
        $result = Invoke-DevBoxRunPlan -Plan $script:applyPlan -ExpectedPlanHash $script:applyPlan.planHash -EvidenceDirectory $script:applyRoot
        $result.status | Should -BeExactly 'Failed'
        $result.message | Should -BeExactly 'Failed checks: visual-studio.'
    }

    It 'stops the run on the box when the status checks keep failing' {
        $script:statusFailure = 'status task failed'
        { Invoke-DevBoxRunPlan -Plan $script:applyPlan -ExpectedPlanHash $script:applyPlan.planHash -EvidenceDirectory $script:applyRoot } |
            Should -Throw '*status task failed*The run was stopped*'
        Should -Invoke -ModuleName AzureDevVm Invoke-DevBoxTaskGroup -Times 3 -Exactly -ParameterFilter { $Name -like '*-status-*' }
        Should -Invoke -ModuleName AzureDevVm Invoke-DevBoxTaskGroup -Times 1 -Exactly -ParameterFilter { $Name -like '*-stop' }
        (& (Get-Module AzureDevVm) { $script:RuntimeSecrets.Count }) | Should -Be 0
    }
}

Describe 'Dev Box System-only runs' {
    BeforeAll {
        $script:systemPlan = New-TestSystemPlan
        $script:visualStudioConfig = [pscustomobject]@{
            majorVersion = 18
            channel      = 'IntPreview'
            edition      = 'Enterprise'
            workloads    = @('Microsoft.VisualStudio.Workload.ManagedDesktop')
        }
    }

    Context 'configuration' {
        It 'accepts the System-only example' {
            $config = Assert-DevBoxConfig -ConfigPath $script:devBoxSystemExamplePath
            $config.playwright.browser | Should -BeExactly 'chromium'
            $config.devBox.name | Should -BeExactly 'akadevmon-spike-02'
        }

        It 'rejects <Case>' -ForEach @(
            @{ Case = 'Visual Studio in a System-only run'; Base = 'system'; Expected = '*Visual Studio Installer must never run as SYSTEM*'; Mutate = { param($c) $c | Add-Member -NotePropertyName visualStudio -NotePropertyValue $script:visualStudioConfig } }
            @{ Case = 'Copilot CLI in a System-only run'; Base = 'system'; Expected = '*copilotCli is not used with playwright.browser chromium*'; Mutate = { param($c) $c | Add-Member -NotePropertyName copilotCli -NotePropertyValue ([pscustomobject]@{ version = '1.0.120'; sha256 = 'a' * 64 }) } }
            @{ Case = 'an msedge run without Copilot CLI'; Base = 'system'; Expected = '*copilotCli is required with playwright.browser msedge*'; Mutate = { param($c) $c.playwright.browser = 'msedge' } }
            @{ Case = 'Windows settings in an msedge run'; Base = 'user'; Expected = '*windows is only allowed with playwright.browser chromium*'; Mutate = { param($c) $c | Add-Member -NotePropertyName windows -NotePropertyValue ([pscustomobject]@{ displayLanguage = 'ja-JP' }) } }
            @{ Case = 'a headless msedge run'; Base = 'user'; Expected = '*headless is only allowed with browser chromium*'; Mutate = { param($c) $c.playwright | Add-Member -NotePropertyName headless -NotePropertyValue $true } }
            @{ Case = 'the same .NET SDK channel twice'; Base = 'system'; Expected = '*must not list the same channel twice*'; Mutate = { param($c) $c.dotnetSdks = @($c.dotnetSdks[0], [pscustomobject]@{ channel = '10.0'; version = 'latest' }) } }
            @{ Case = 'a .NET SDK outside its channel'; Base = 'system'; Expected = "*version '10.0.404' is not in channel '9.0'*"; Mutate = { param($c) $c.dotnetSdks[0].channel = '9.0' } }
            @{ Case = 'a SHA-512 for the latest .NET SDK'; Base = 'system'; Expected = '*sha512 can only be given with a pinned version*'; Mutate = { param($c) $c.dotnetSdks[0].version = 'latest' } }
            @{ Case = 'an http NuGet source'; Base = 'system'; Expected = '*schema*'; Mutate = { param($c) $c.playwright.nugetSources = @('http://packagefeedproxy.microsoft.io/nuget/v3/index.json') } }
            @{ Case = 'a NuGet source with a query'; Base = 'system'; Expected = '*schema*'; Mutate = { param($c) $c.playwright.nugetSources = @('https://example.com/nuget?x=1') } }
            @{ Case = 'a time zone with a quote'; Base = 'system'; Expected = '*schema*'; Mutate = { param($c) $c.windows.timeZone = "Tokyo'; calc" } }
        ) {
            $basePath = if ($Base -ceq 'user') { $script:devBoxPinnedPath } else { $script:devBoxSystemExamplePath }
            $path = New-TestDevBoxConfigFile -BasePath $basePath -Mutate $Mutate
            { Assert-DevBoxConfig -ConfigPath $path } | Should -Throw $Expected
        }
    }

    Context 'plan' {
        It 'plans the example offline without Copilot CLI, Visual Studio or a handoff' {
            $plan = $script:systemPlan
            $plan.mode | Should -BeExactly 'system'
            $plan.planHash | Should -Match '^[0-9a-f]{64}$'
            (New-TestSystemPlan).planHash | Should -BeExactly $plan.planHash
            $plan.copilotCli | Should -BeNullOrEmpty
            $plan.visualStudio | Should -BeNullOrEmpty
            $plan.handoffSha256 | Should -BeNullOrEmpty
            $plan.promptSha256 | Should -BeNullOrEmpty
            @($plan.artifacts | ForEach-Object { "$($_.role)/$($_.name)" }) | Should -Be @(
                'system/Initialize', 'system/Write', 'system/Smoke', 'system/Complete', 'system/Read', 'system/Sdk', 'system/Language', 'system/Locale',
                'run/smoke/AkadevmonSmoke.csproj', 'run/smoke/Program.cs')
            $plan.playwright.browser | Should -BeExactly 'chromium'
            $plan.playwright.headless | Should -BeFalse
            $plan.dotnetSdks[0].version | Should -BeExactly '10.0.404'
            $plan.windows.timeZone | Should -BeExactly 'Tokyo Standard Time'
            @($plan.steps).Count | Should -Be 10
            ($plan.steps -join "`n") | Should -Not -Match 'Visual Studio|GitHub token|HANDOFF'
            $plan.steps[-1] | Should -BeExactly 'Host: verify the facts, the smoke build, the .NET SDK, the Windows language settings, the Playwright artifacts and scan the evidence for tokens'
        }

        It 'changes the plan hash when <Case> changes' -ForEach @(
            @{ Case = 'headless'; Mutate = { param($c) $c.playwright.headless = $true } }
            @{ Case = 'the NuGet sources'; Mutate = { param($c) $c.playwright.nugetSources = @('https://api.nuget.org/v3/index.json') } }
            @{ Case = 'the .NET SDK version'; Mutate = { param($c) $c.dotnetSdks[0].version = '10.0.403' } }
            @{ Case = 'the .NET SDK SHA-512'; Mutate = { param($c) $c.dotnetSdks[0].sha512 = 'f' * 128 } }
            @{ Case = 'the display language'; Mutate = { param($c) $c.windows.displayLanguage = 'de-DE' } }
            @{ Case = 'the time zone'; Mutate = { param($c) $c.windows.timeZone = 'UTC' } }
        ) {
            (New-TestSystemPlan -Mutate $Mutate).planHash | Should -Not -Be $script:systemPlan.planHash
        }

        It 'uses the feed proxy when no NuGet source is configured' {
            $plan = New-TestSystemPlan -Mutate { param($c) $c.playwright.PSObject.Properties.Remove('nugetSources') }
            @($plan.playwright.nugetSources) | Should -Be @('https://packagefeedproxy.microsoft.io/nuget/v3/index.json')
            $plan.planHash | Should -BeExactly $script:systemPlan.planHash
        }

        It 'leaves out the SDK and Windows steps when they are not configured' {
            $plan = New-TestSystemPlan -Mutate { param($c) $c.PSObject.Properties.Remove('dotnetSdks'); $c.PSObject.Properties.Remove('windows') }
            @($plan.artifacts | Where-Object role -ceq 'system' | ForEach-Object name) | Should -Be @('Initialize', 'Write', 'Smoke', 'Complete', 'Read')
            @($plan.dotnetSdks).Count | Should -Be 0
            $plan.windows | Should -BeNullOrEmpty
            $files = InModuleScope AzureDevVm -Parameters @{ Plan = $plan; RunId = $script:testRunId } {
                param($Plan, $RunId)
                Get-DevBoxRunFile -Plan $Plan -Contents (Get-DevBoxArtifactContent -Plan $Plan) -RunId $RunId
            }
            @($files | ForEach-Object Name) | Should -Be @('smoke/AkadevmonSmoke.csproj', 'smoke/Program.cs', 'smoke/nuget.config')
        }

        It 'refuses Visual Studio in a System-only plan even without the configuration check' {
            $config = Assert-DevBoxConfig -ConfigPath $script:devBoxSystemExamplePath
            $sdks = Resolve-DevBoxDotnetSdk -Config $config -Offline
            $config | Add-Member -NotePropertyName visualStudio -NotePropertyValue $script:visualStudioConfig
            { New-DevBoxPlan -Config $config -DotnetSdks $sdks -VisualStudioTarget ([pscustomobject]@{ minimumVersion = '18.15.12503.192'; source = 'pinned' }) } |
                Should -Throw '*Visual Studio Installer must never run as SYSTEM*'
        }

        It 'needs the .NET SDKs resolved for the configuration' {
            $config = Assert-DevBoxConfig -ConfigPath $script:devBoxSystemExamplePath
            { New-DevBoxPlan -Config $config } | Should -Throw '*Resolve the .NET SDKs before creating the plan*'
            $other = [pscustomobject]@{ channel = '9.0'; requested = '9.0.308'; version = '9.0.308'; sha512 = 'a' * 128 }
            { New-DevBoxPlan -Config $config -DotnetSdks @($other) } | Should -Throw '*do not match the configuration*'
        }

        It 'stages global.json and a smoke project that uses only the planned NuGet sources' {
            $plan = New-TestSystemPlan -Mutate {
                param($c)
                $c.playwright.nugetSources = @('https://packagefeedproxy.microsoft.io/nuget/v3/index.json', 'https://pkgs.dev.azure.com/contoso/_packaging/feed/nuget/v3/index.json')
            }
            $files = InModuleScope AzureDevVm -Parameters @{ Plan = $plan; RunId = $script:testRunId } {
                param($Plan, $RunId)
                Get-DevBoxRunFile -Plan $Plan -Contents (Get-DevBoxArtifactContent -Plan $Plan) -RunId $RunId
            }
            @($files | ForEach-Object { "$($_.Destination)/$($_.Name)" }) | Should -Be @(
                'run/global.json', 'run/smoke/AkadevmonSmoke.csproj', 'run/smoke/Program.cs', 'run/smoke/nuget.config')
            foreach ($file in $files) {
                Get-TestSha256 -Bytes $file.Bytes | Should -BeExactly $file.Sha256
            }
            $global = [System.Text.Encoding]::UTF8.GetString(($files | Where-Object Name -ceq 'global.json').Bytes) | ConvertFrom-Json
            $global.sdk.version | Should -BeExactly '10.0.404'
            $global.sdk.rollForward | Should -BeExactly 'disable'
            $nuget = [xml] [System.Text.Encoding]::UTF8.GetString(($files | Where-Object Name -ceq 'smoke/nuget.config').Bytes)
            @($nuget.SelectNodes('/configuration/packageSources/*') | ForEach-Object { $_.LocalName }) | Should -Be @('clear', 'add', 'add')
            @($nuget.SelectNodes('/configuration/packageSources/add') | ForEach-Object { $_.GetAttribute('value') }) | Should -Be @($plan.playwright.nugetSources)
        }

        It 'passes the smoke task its files, URL and view, and prepares the box in System mode' {
            $plan = New-TestSystemPlan -Mutate { param($c) $c.playwright.headless = $true }
            $result = InModuleScope AzureDevVm -Parameters @{ Plan = $plan; RunId = $script:testRunId } {
                param($Plan, $RunId)
                $files = Get-DevBoxRunFile -Plan $Plan -Contents (Get-DevBoxArtifactContent -Plan $Plan) -RunId $RunId
                [pscustomobject]@{
                    Files    = $files
                    Smoke    = Get-DevBoxSmokeArgument -Plan $Plan -Files $files -RunId $RunId
                    Init     = Get-DevBoxInitArgument -Plan $Plan
                    Complete = Get-DevBoxCompleteArgument -Plan $Plan -RunId $RunId -StopIfRunning $false
                }
            }
            $result.Smoke['RunId'] | Should -BeExactly $script:testRunId
            $result.Smoke['Headless'] | Should -BeExactly 'true'
            [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($result.Smoke['UrlBase64'])) | Should -BeExactly 'https://playwright.dev'
            $result.Smoke['ExpectedFiles'] | Should -BeExactly (@($result.Files | ForEach-Object { "$($_.Name)=$($_.Sha256)" }) -join ';')
            @($result.Init.Keys) | Should -Be @('Mode')
            $result.Init['Mode'] | Should -BeExactly 'System'
            $result.Complete['VsChannel'] | Should -BeExactly 'none'
        }

        It 'prints the System-only plan from the entry point' {
            $output = @(& ([Environment]::ProcessPath) -NoProfile -File (Join-Path $script:root 'scripts\Invoke-DevBoxRun.ps1') `
                    -ConfigPath $script:devBoxSystemExamplePath -Plan -Offline 2>&1 | ForEach-Object { [string] $_ })
            $LASTEXITCODE | Should -Be 0
            $output | Should -Contain "Plan hash: $($script:systemPlan.planHash)"
            $output | Should -Contain 'Mode: System-only (no user session)'
            $output | Should -Contain 'Copilot CLI: not used'
            $output | Should -Contain 'Visual Studio: not part of this run'
            $output | Should -Contain "Playwright: headed Playwright's bundled Chromium smoke test of https://playwright.dev"
            $output | Should -Contain 'NuGet sources: https://packagefeedproxy.microsoft.io/nuget/v3/index.json'
            $output | Should -Contain ".NET SDK: 10.0.404 (10.0.404 in channel 10.0; SHA-512 $($script:systemPlan.dotnetSdks[0].sha512))"
            $output | Should -Contain 'Windows: display language ja-JP, formats ja-JP, system locale ja-JP, time zone Tokyo Standard Time'
            ($output -join "`n") | Should -Not -Match 'Handoff SHA-256'
        }
    }

    Context 'NuGet sources' {
        It 'refuses <Case> as a NuGet source' -ForEach @(
            @{ Case = 'http'; Source = 'http://packagefeedproxy.microsoft.io/nuget/v3/index.json' }
            @{ Case = 'XML markup'; Source = 'https://example.com/feed" /><add key="x" value="https://example.org' }
            @{ Case = 'a space'; Source = 'https://example.com/my feed' }
            @{ Case = 'a query string'; Source = 'https://example.com/feed?api-version=1&x=2' }
            @{ Case = 'credentials'; Source = 'https://user:secret@example.com/feed' }
            @{ Case = 'a local folder'; Source = 'file:///C:/feeds' }
        ) {
            { InModuleScope AzureDevVm -Parameters @{ Source = $Source } { param($Source) Format-DevBoxNugetConfig -Sources @('https://api.nuget.org/v3/index.json', $Source) } } |
                Should -Throw '*is not an allowed NuGet source*'
        }
    }

    Context '.NET SDKs' {
        BeforeAll {
            function New-TestSdkConfig {
                param([Parameter(Mandatory)][object[]] $Sdks)
                $script:testSdks = $Sdks
                Assert-DevBoxConfig -ConfigPath (New-TestDevBoxConfigFile -BasePath $script:devBoxSystemExamplePath -Mutate { param($c) $c.dotnetSdks = $script:testSdks })
            }

            function Invoke-TestSdkStep {
                InModuleScope AzureDevVm -Parameters @{ Plan = $script:systemPlan; RunId = $script:testRunId } {
                    param($Plan, $RunId)
                    $context = New-DevBoxContext -Endpoint $Plan.devCenter.endpoint -Project $Plan.devCenter.project -DevBoxName $Plan.devBox.name -TaskMinutes 20 -AllowRestart
                    Invoke-DevBoxSdkStep -Context $context -Plan $Plan -Contents (Get-DevBoxArtifactContent -Plan $Plan) -RunId $RunId
                }
            }
        }

        BeforeEach {
            $script:restUris = [System.Collections.Generic.List[string]]::new()
            $script:sdkInstaller = [pscustomobject]@{
                name = 'dotnet-sdk-win-x64.exe'
                url  = 'https://builds.dotnet.microsoft.com/dotnet/Sdk/10.0.404/dotnet-sdk-10.0.404-win-x64.exe'
                hash = 'AB' * 64
            }
            $script:sdkIndex = [pscustomobject]@{
                'releases-index' = @(
                    [pscustomobject]@{ 'channel-version' = '11.0'; 'releases.json' = 'https://builds.dotnet.microsoft.com/dotnet/release-metadata/11.0/releases.json' }
                    [pscustomobject]@{ 'channel-version' = '10.0'; 'releases.json' = 'https://builds.dotnet.microsoft.com/dotnet/release-metadata/10.0/releases.json' }
                )
            }
            $script:sdkReleases = [pscustomobject]@{
                'latest-sdk' = '10.0.404'
                releases     = @(
                    [pscustomobject]@{
                        sdk  = [pscustomobject]@{ version = '10.0.404'; files = @($script:sdkInstaller) }
                        sdks = @([pscustomobject]@{
                                version = '10.0.404'
                                files   = @(
                                    [pscustomobject]@{ name = 'dotnet-sdk-win-arm64.exe'; url = 'https://builds.dotnet.microsoft.com/dotnet/Sdk/10.0.404/dotnet-sdk-10.0.404-win-arm64.exe'; hash = 'cd' * 64 }
                                    $script:sdkInstaller
                                )
                            })
                    }
                    [pscustomobject]@{
                        sdks = @([pscustomobject]@{
                                version = '10.0.403'
                                files   = @([pscustomobject]@{ name = 'dotnet-sdk-win-x64.exe'; url = 'https://builds.dotnet.microsoft.com/dotnet/Sdk/10.0.403/dotnet-sdk-10.0.403-win-x64.exe'; hash = 'ef' * 64 })
                            })
                    }
                )
            }
            Mock -ModuleName AzureDevVm Invoke-RestMethod {
                $requested = [string] $Uri
                $script:restUris.Add($requested)
                if ($requested -ceq 'https://builds.dotnet.microsoft.com/dotnet/release-metadata/releases-index.json') {
                    return $script:sdkIndex
                }
                if ($requested -ceq 'https://builds.dotnet.microsoft.com/dotnet/release-metadata/10.0/releases.json') {
                    return $script:sdkReleases
                }
                throw "Unexpected request: $requested"
            }
            $script:sdkLines = [string[]] @('SDK_OK=10.0.404')
            $script:sdkTasks = $null
            Mock -ModuleName AzureDevVm Invoke-DevBoxTaskGroup {
                $script:sdkTasks = $Tasks
                @{ 'sdk-1' = $script:sdkLines }
            }
        }

        It 'resolves the latest SDK and its SHA-512 from the release metadata' {
            $config = New-TestSdkConfig -Sdks @([pscustomobject]@{ channel = '10.0'; version = 'latest' })
            $sdks = @(Resolve-DevBoxDotnetSdk -Config $config)
            $sdks.Count | Should -Be 1
            $sdks[0].channel | Should -BeExactly '10.0'
            $sdks[0].requested | Should -BeExactly 'latest'
            $sdks[0].version | Should -BeExactly '10.0.404'
            $sdks[0].sha512 | Should -BeExactly ('ab' * 64)
            @($script:restUris) | Should -Be @(
                'https://builds.dotnet.microsoft.com/dotnet/release-metadata/releases-index.json',
                'https://builds.dotnet.microsoft.com/dotnet/release-metadata/10.0/releases.json')
            (New-DevBoxPlan -Config $config -DotnetSdks $sdks).dotnetSdks[0].sha512 | Should -BeExactly ('ab' * 64)
        }

        It 'checks a pinned SHA-512 against the release metadata' {
            $matching = New-TestSdkConfig -Sdks @([pscustomobject]@{ channel = '10.0'; version = '10.0.403'; sha512 = 'ef' * 64 })
            @(Resolve-DevBoxDotnetSdk -Config $matching)[0].sha512 | Should -BeExactly ('ef' * 64)
            $config = Assert-DevBoxConfig -ConfigPath $script:devBoxSystemExamplePath
            { Resolve-DevBoxDotnetSdk -Config $config } | Should -Throw '*sha512 for .NET SDK 10.0.404 does not match the release metadata*'
        }

        It 'refuses release metadata where <Case>' -ForEach @(
            @{ Case = 'the channel is missing'; Expected = '*has no channel 10.0*'; Mutate = { $script:sdkIndex.'releases-index' = @($script:sdkIndex.'releases-index'[0]) } }
            @{ Case = 'the channel points elsewhere'; Expected = '*points channel 10.0 to an unexpected location*'; Mutate = { $script:sdkIndex.'releases-index'[1].'releases.json' = 'https://example.com/dotnet/release-metadata/10.0/releases.json' } }
            @{ Case = 'the latest SDK is in another channel'; Expected = "*reports SDK '11.0.100' for channel 10.0*"; Mutate = { $script:sdkReleases.'latest-sdk' = '11.0.100' } }
            @{ Case = 'there is no Windows x64 installer'; Expected = '*no Windows x64 installer for SDK 10.0.404*'; Mutate = { $script:sdkInstaller.name = 'dotnet-sdk-win-x86.exe' } }
            @{ Case = 'the installer is for another version'; Expected = '*unexpected installer for SDK 10.0.404*'; Mutate = { $script:sdkInstaller.url = 'https://builds.dotnet.microsoft.com/dotnet/Sdk/10.0.403/dotnet-sdk-10.0.403-win-x64.exe' } }
            @{ Case = 'the SHA-512 is missing'; Expected = '*no SHA-512 for SDK 10.0.404*'; Mutate = { $script:sdkInstaller.hash = '' } }
        ) {
            & $Mutate
            $config = New-TestSdkConfig -Sdks @([pscustomobject]@{ channel = '10.0'; version = 'latest' })
            { Resolve-DevBoxDotnetSdk -Config $config } | Should -Throw $Expected
        }

        It 'resolves pinned SDKs offline without a request and refuses the rest' {
            $config = Assert-DevBoxConfig -ConfigPath $script:devBoxSystemExamplePath
            $sdks = @(Resolve-DevBoxDotnetSdk -Config $config -Offline)
            $sdks[0].version | Should -BeExactly '10.0.404'
            $sdks[0].sha512 | Should -BeExactly $config.dotnetSdks[0].sha512
            $latest = New-TestSdkConfig -Sdks @([pscustomobject]@{ channel = '10.0'; version = 'latest' })
            { Resolve-DevBoxDotnetSdk -Config $latest -Offline } | Should -Throw '*can only be resolved online*'
            $unhashed = New-TestSdkConfig -Sdks @([pscustomobject]@{ channel = '10.0'; version = '10.0.404' })
            { Resolve-DevBoxDotnetSdk -Config $unhashed -Offline } | Should -Throw '*can only be resolved online*'
            Should -Invoke -ModuleName AzureDevVm Invoke-RestMethod -Times 0 -Exactly
        }

        It 'refuses to write anything but an SDK version to global.json' {
            { InModuleScope AzureDevVm { Format-DevBoxGlobalJson -Version '10.0.404", "rollForward": "latestMajor' } } | Should -Throw '*is not a .NET SDK version*'
        }

        It 'reports the SDK as <State>' -ForEach @(
            @{ State = 'present'; Lines = @('SDK_PRESENT=10.0.404', 'SDK_OK=10.0.404') }
            @{ State = 'installed'; Lines = @('SDK_OK=10.0.404') }
        ) {
            $script:sdkLines = [string[]] $Lines
            $result = @(Invoke-TestSdkStep)
            $result.Count | Should -Be 1
            $result[0].version | Should -BeExactly '10.0.404'
            $result[0].state | Should -BeExactly $State
            Should -Invoke -ModuleName AzureDevVm Invoke-DevBoxTaskGroup -Times 1 -Exactly -ParameterFilter { $Name -ceq "akadevmon-$($script:testRunId)-sdk" }
            $wrapper = ConvertFrom-TestDevBoxCommand -Command $script:sdkTasks[0].command
            Get-TestCommandArgument -Wrapper $wrapper -Name 'Version' | Should -BeExactly '10.0.404'
            Get-TestCommandArgument -Wrapper $wrapper -Name 'Sha512' | Should -BeExactly $script:systemPlan.dotnetSdks[0].sha512
        }

        It 'fails when the SDK task does not confirm the planned version' {
            $script:sdkLines = [string[]] @('SDK_OK=10.0.403')
            { Invoke-TestSdkStep } | Should -Throw '*.NET SDK 10.0.404 was not installed*'
        }
    }

    Context 'Windows settings' {
        BeforeAll {
            function Invoke-TestWindowsStep {
                InModuleScope AzureDevVm -Parameters @{ Plan = $script:systemPlan; RunId = $script:testRunId } {
                    param($Plan, $RunId)
                    $context = New-DevBoxContext -Endpoint $Plan.devCenter.endpoint -Project $Plan.devCenter.project -DevBoxName $Plan.devBox.name -TaskMinutes 20 -AllowRestart
                    Invoke-DevBoxWindowsStep -Context $context -Plan $Plan -Contents (Get-DevBoxArtifactContent -Plan $Plan) -RunId $RunId
                }
            }

            function Add-TestLanguageState {
                param([Parameter(Mandatory)][string[]] $States)
                foreach ($state in $States) {
                    $script:languageLines.Enqueue([string[]] @("LANG_STATE=$state"))
                }
            }
        }

        BeforeEach {
            $script:windowsGroups = [System.Collections.Generic.List[string]]::new()
            $script:windowsCommands = @{}
            $script:languageLines = [System.Collections.Generic.Queue[object]]::new()
            $script:localeApplyLines = [string[]] @('LOCALE_APPLIED')
            $script:localeVerifyLines = $script:testLocaleLines
            $script:boxPower = 'Running'
            $script:restartCount = 0
            $script:nudgeOnVerify = $null
            Mock -ModuleName AzureDevVm Wait-DevBoxInterval { }
            Mock -ModuleName AzureDevVm Invoke-AzCommand {
                if ($Arguments[2] -ceq 'dev-box' -and $Arguments[3] -ceq 'restart') {
                    $script:restartCount++
                    return ''
                }
                if ($Arguments[2] -ceq 'dev-box' -and $Arguments[3] -ceq 'show') {
                    return "{""name"":""akadevmon-spike-02"",""provisioningState"":""Succeeded"",""powerState"":""$($script:boxPower)""}"
                }
                throw "Unexpected az call: $($Arguments -join ' ')"
            }
            Mock -ModuleName AzureDevVm Invoke-DevBoxTaskGroup {
                $script:windowsGroups.Add(($Name -replace '^akadevmon-\d{8}-\d{6}-[0-9a-f]{4}-', ''))
                $task = $Tasks[0]
                $script:windowsCommands[$task.displayName] = $task.command
                $result = @{}
                if ($task.displayName -in @('lang-start', 'lang-status')) {
                    $result[$task.displayName] = $script:languageLines.Dequeue()
                }
                elseif ($task.displayName -ceq 'locale-apply') {
                    $result['locale-apply'] = $script:localeApplyLines
                }
                elseif ($task.displayName -ceq 'locale-verify') {
                    $script:nudgeOnVerify = $Context.NudgeAfterCreate
                    $result['locale-verify'] = $script:localeVerifyLines
                }
                else {
                    throw "Unexpected task '$($task.displayName)'."
                }
                return $result
            }
        }

        It 'installs the language pack, applies the settings, restarts the box and reads them back' {
            Add-TestLanguageState -States @('started', 'running', 'done')
            $facts = Invoke-TestWindowsStep
            @($script:windowsGroups) | Should -Be @('lang-start', 'lang-status-1', 'lang-status-2', 'locale', 'locale-verify')
            Should -Invoke -ModuleName AzureDevVm Wait-DevBoxInterval -Times 2 -Exactly -ParameterFilter { $Seconds -eq 60 }
            $script:restartCount | Should -Be 1
            # The first group after a boot needs a nudge to start.
            $script:nudgeOnVerify | Should -BeTrue

            $start = ConvertFrom-TestDevBoxCommand -Command $script:windowsCommands['lang-start']
            Get-TestCommandArgument -Wrapper $start -Name 'Language' | Should -BeExactly 'ja-JP'
            Get-TestCommandArgument -Wrapper $start -Name 'Action' | Should -BeExactly 'start'
            $apply = ConvertFrom-TestDevBoxCommand -Command $script:windowsCommands['locale-apply']
            Get-TestCommandArgument -Wrapper $apply -Name 'Mode' | Should -BeExactly 'apply'
            [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String((Get-TestCommandArgument -Wrapper $apply -Name 'TimeZoneBase64'))) |
                Should -BeExactly 'Tokyo Standard Time'
            Get-TestCommandArgument -Wrapper (ConvertFrom-TestDevBoxCommand -Command $script:windowsCommands['locale-verify']) -Name 'Mode' | Should -BeExactly 'verify'

            $facts.languagePackStarts | Should -Be 1
            $facts.systemLocale | Should -BeExactly 'ja-JP'
            @($facts.uiLanguages) | Should -Be @('ja-JP', 'en-US')
            $facts.timeZone | Should -BeExactly 'Tokyo Standard Time'
            $facts.culture | Should -BeExactly 'ja-JP'
            $facts.defaultLocale | Should -BeExactly 'ja-JP'
            $facts.defaultUserLocale | Should -BeExactly 'ja-JP'
            $facts.rebootPending | Should -BeFalse
        }

        It 'starts the language pack install again after it was interrupted' {
            Add-TestLanguageState -States @('started', 'interrupted', 'started', 'done')
            $facts = Invoke-TestWindowsStep
            @($script:windowsGroups) | Should -Be @('lang-start', 'lang-status-1', 'lang-start-2', 'lang-status-2', 'locale', 'locale-verify')
            $facts.languagePackStarts | Should -Be 2
        }

        It 'gives up after the language pack install was interrupted three times' {
            Add-TestLanguageState -States @('interrupted', 'interrupted', 'interrupted')
            { Invoke-TestWindowsStep } | Should -Throw '*ja-JP language pack install stopped before it finished 3 times*'
            @($script:windowsGroups) | Should -Be @('lang-start', 'lang-start-2', 'lang-start-3')
            $script:restartCount | Should -Be 0
        }

        It 'reports the notes of a failed language pack install' {
            $script:languageLines.Enqueue([string[]] @('NOTE:2026-12-04T17:20:00Z START ja-JP', 'NOTE:2026-12-04T17:21:00Z FAILED 0x800f0954', 'LANG_STATE=failed'))
            { Invoke-TestWindowsStep } | Should -Throw '*ja-JP language pack failed: 2026-12-04T17:20:00Z START ja-JP | 2026-12-04T17:21:00Z FAILED 0x800f0954'
            $script:restartCount | Should -Be 0
        }

        It 'gives up when the language pack is not installed within an hour' {
            Add-TestLanguageState -States (@('started') + @('running') * 60)
            { Invoke-TestWindowsStep } | Should -Throw '*ja-JP language pack was not installed within 60 minutes*'
            Should -Invoke -ModuleName AzureDevVm Wait-DevBoxInterval -Times 60 -Exactly
        }

        It 'stops when <Case>' -ForEach @(
            @{ Case = 'the language step reports an unknown state'; Expected = "*language pack step reported 'paused'*"; Restarts = 0; Arrange = { $script:languageLines.Enqueue([string[]] @('LANG_STATE=paused')) } }
            @{ Case = 'the settings were not applied'; Expected = '*settings were not applied*'; Restarts = 0; Arrange = { $script:languageLines.Enqueue([string[]] @('LANG_STATE=done')); $script:localeApplyLines = [string[]] @('NOTE:Set-WinSystemLocale failed') } }
            @{ Case = 'the box does not come back after the restart'; Expected = "*did not come back after the restart (power state 'Stopped')*"; Restarts = 1; Arrange = { $script:languageLines.Enqueue([string[]] @('LANG_STATE=done')); $script:boxPower = 'Stopped' } }
            @{ Case = 'the settings are not read back'; Expected = '*were not read back after the restart*'; Restarts = 1; Arrange = { $script:languageLines.Enqueue([string[]] @('LANG_STATE=done')); $script:localeVerifyLines = [string[]] @('SYSTEM_LOCALE=ja-JP') } }
        ) {
            & $Arrange
            { Invoke-TestWindowsStep } | Should -Throw $Expected
            $script:restartCount | Should -Be $Restarts
        }
    }

    Context 'evidence' {
        BeforeAll {
            function Invoke-TestSystemEvidenceCheck {
                param($Plan = $script:systemPlan)
                InModuleScope AzureDevVm -Parameters @{ Plan = $Plan; Directory = $script:systemEvidence; RunId = $script:testRunId; HostFacts = $script:systemHostFacts } {
                    param($Plan, $Directory, $RunId, $HostFacts)
                    Test-DevBoxEvidence -Plan $Plan -EvidenceDirectory $Directory -RunId $RunId -HostFacts $HostFacts
                }
            }
        }

        BeforeEach {
            $script:systemEvidence = Join-Path $TestDrive ('system-evidence-' + [Guid]::NewGuid().ToString('n'))
            New-TestSystemEvidence -Directory $script:systemEvidence -RunId $script:testRunId
            $script:systemHostFacts = New-TestSystemHostFacts -RunId $script:testRunId
        }

        It 'passes the evidence of a good run' {
            $checks = @(Invoke-TestSystemEvidenceCheck)
            @($checks | ForEach-Object name) | Should -Be @('facts', 'smoke', 'dotnet-sdk', 'windows-locale', 'playwright-png', 'playwright-webm', 'playwright-zip', 'playwright-result', 'secret-scan')
            @($checks | Where-Object { -not $_.passed }) | Should -BeNullOrEmpty
        }

        It 'accepts the neutral UI language that Windows can report after the restart' {
            $script:systemHostFacts.windows.uiLanguages = @('ja')
            @(Invoke-TestSystemEvidenceCheck | Where-Object { -not $_.passed }) | Should -BeNullOrEmpty
        }

        It 'expects a headless browser only when the plan is headless' {
            Update-TestJson -Path (Join-Path $script:systemEvidence 'run\pw\pw-result.json') -Mutate { param($r) $r.headed = $false }
            $headless = New-TestSystemPlan -Mutate { param($c) $c.playwright.headless = $true }
            @(Invoke-TestSystemEvidenceCheck -Plan $headless | Where-Object { -not $_.passed }) | Should -BeNullOrEmpty
            @(Invoke-TestSystemEvidenceCheck | Where-Object { -not $_.passed } | ForEach-Object name) | Should -Be @('playwright-result')
        }

        It 'fails when <Case>' -ForEach @(
            @{ Case = 'Chromium was not installed'; Failed = @('smoke'); Mutate = { param($d, $f) Update-TestJson -Path "$d\system\smoke.json" -Mutate { param($s) $s.installExit = 1 } } }
            @{ Case = 'the build exit code is a string'; Failed = @('smoke'); Mutate = { param($d, $f) Update-TestJson -Path "$d\system\smoke.json" -Mutate { param($s) $s.buildExit = '0' } } }
            @{ Case = 'the smoke test did not run'; Failed = @('smoke'); Mutate = { param($d, $f) Update-TestJson -Path "$d\system\smoke.json" -Mutate { param($s) $s.smokeExit = $null } } }
            @{ Case = 'smoke.json is for another run'; Failed = @('smoke', 'dotnet-sdk'); Mutate = { param($d, $f) Update-TestJson -Path "$d\system\smoke.json" -Mutate { param($s) $s.runId = '20261204-171819-ffff' } } }
            @{ Case = 'the smoke build used another SDK'; Failed = @('dotnet-sdk'); Mutate = { param($d, $f) Update-TestJson -Path "$d\system\smoke.json" -Mutate { param($s) $s.dotnetVersion = '11.0.100' } } }
            @{ Case = 'the SDK task did not report the SDK'; Failed = @('dotnet-sdk'); Mutate = { param($d, $f) $f.dotnetSdks = @() } }
            @{ Case = 'Edge ran instead of Chromium'; Failed = @('playwright-result'); Mutate = { param($d, $f) Update-TestJson -Path "$d\run\pw\pw-result.json" -Mutate { param($r) $r.browser = 'msedge' } } }
            @{ Case = 'the system locale was not set'; Failed = @('windows-locale'); Mutate = { param($d, $f) $f.windows.systemLocale = 'en-US' } }
            @{ Case = 'English is the first UI language'; Failed = @('windows-locale'); Mutate = { param($d, $f) $f.windows.uiLanguages = @('en-US', 'ja-JP') } }
            @{ Case = 'the time zone was not set'; Failed = @('windows-locale'); Mutate = { param($d, $f) $f.windows.timeZone = 'UTC' } }
            @{ Case = 'new users do not get the formats'; Failed = @('windows-locale'); Mutate = { param($d, $f) $f.windows.defaultUserLocale = 'en-US' } }
            @{ Case = 'the settings were not read back'; Failed = @('windows-locale'); Mutate = { param($d, $f) $f.windows = $null } }
        ) {
            & $Mutate $script:systemEvidence $script:systemHostFacts
            @(Invoke-TestSystemEvidenceCheck | Where-Object { -not $_.passed } | ForEach-Object name) | Should -Be $Failed
        }
    }

    Context 'apply' {
        BeforeEach {
            $script:applyRoot = Join-Path $TestDrive ('system-apply-' + [Guid]::NewGuid().ToString('n'))
            $script:groupNames = [System.Collections.Generic.List[string]]::new()
            $script:groupCommands = @{}
            $script:smokeLines = [string[]] @('DOTNET_VERSION=10.0.404', 'BUILD_EXIT=0', 'INSTALL_EXIT=0', 'SMOKE_EXIT=0', 'SMOKE_DONE')
            $script:evidenceMutation = $null
            $script:stagedFiles = $null
            $script:applyZip = $null
            $script:restartCount = 0
            Mock -ModuleName AzureDevVm Get-DevBoxGitHubToken { throw 'A System-only run must not read the GitHub token.' }
            Mock -ModuleName AzureDevVm Start-DevBoxIfNeeded { [pscustomobject]@{ Created = $false; Started = $false } }
            Mock -ModuleName AzureDevVm Wait-DevBoxInterval { }
            Mock -ModuleName AzureDevVm Invoke-AzCommand {
                if ($Arguments[2] -ceq 'dev-box' -and $Arguments[3] -ceq 'restart') {
                    $script:restartCount++
                    return ''
                }
                if ($Arguments[2] -ceq 'dev-box' -and $Arguments[3] -ceq 'show') {
                    return '{"name":"akadevmon-spike-02","provisioningState":"Succeeded","powerState":"Running"}'
                }
                throw "Unexpected az call: $($Arguments -join ' ')"
            }
            Mock -ModuleName AzureDevVm Invoke-DevBoxTaskGroup {
                $script:groupNames.Add($Name)
                $runId = [regex]::Match($Name, '^akadevmon-(\d{8}-\d{6}-[0-9a-f]{4})-').Groups[1].Value
                $stage = $Name.Substring("akadevmon-$runId-".Length)
                foreach ($task in $Tasks) {
                    $script:groupCommands[$task.displayName] = $task.command
                }
                $result = [ordered]@{}
                if ($stage -ceq 'lang-start') {
                    $result['lang-start'] = [string[]] @('LANG_STATE=started')
                }
                elseif ($stage -ceq 'lang-status-1') {
                    $result['lang-status'] = [string[]] @('LANG_STATE=done')
                }
                elseif ($stage -ceq 'locale') {
                    $result['locale-apply'] = [string[]] @('LOCALE_APPLIED')
                }
                elseif ($stage -ceq 'locale-verify') {
                    $result['locale-verify'] = $script:testLocaleLines
                }
                elseif ($stage -ceq 'init') {
                    $result['initialize'] = [string[]] @('SYSTEM_OK')
                }
                elseif ($stage -ceq 'sdk') {
                    $result['sdk-1'] = [string[]] @('SDK_OK=10.0.404')
                }
                elseif ($stage -ceq 'stage') {
                    $script:stagedFiles = @($Tasks | ForEach-Object file)
                    foreach ($task in $Tasks) {
                        $result[$task.displayName] = [string[]] @("FILE_OK=$($task.file.Destination)/$($task.file.Name) $($task.file.Sha256)")
                    }
                }
                elseif ($stage -ceq 'smoke') {
                    $result['smoke'] = $script:smokeLines
                }
                elseif ($stage -ceq 'complete') {
                    $box = Join-Path $script:applyRoot "box-$runId"
                    New-TestSystemEvidence -Directory $box -RunId $runId
                    if ($script:evidenceMutation) {
                        & $script:evidenceMutation $box
                    }
                    $script:applyZip = New-TestDirectoryZipBytes -Directory $box
                    $result['complete'] = [string[]] @("ZIP_LEN=$($script:applyZip.Length)", "ZIP_SHA=$(Get-TestSha256 -Bytes $script:applyZip)", 'COMPLETE_OK')
                }
                elseif ($stage -ceq 'stop') {
                    $result['complete'] = [string[]] @('COMPLETE_OK')
                }
                elseif ($stage -like 'fetch-*') {
                    $result[$Tasks[0].displayName] = New-TestFetchLine -Command $Tasks[0].command -Bytes $script:applyZip
                }
                else {
                    throw "Unexpected customization group '$Name'."
                }
                return $result
            }
        }

        AfterEach {
            & (Get-Module AzureDevVm) { $script:RuntimeSecrets.Clear() }
        }

        It 'runs every step as SYSTEM without a user session or token and verifies the evidence' {
            $plan = $script:systemPlan
            $result = Invoke-DevBoxRunPlan -Plan $plan -ExpectedPlanHash $plan.planHash -EvidenceDirectory $script:applyRoot
            $result.status | Should -BeExactly 'Passed'
            $result.mode | Should -BeExactly 'system'
            @($result.checks | ForEach-Object name) | Should -Be @('facts', 'smoke', 'dotnet-sdk', 'windows-locale', 'playwright-png', 'playwright-webm', 'playwright-zip', 'playwright-result', 'secret-scan')
            @($script:groupNames | ForEach-Object { $_ -replace '^akadevmon-\d{8}-\d{6}-[0-9a-f]{4}-', '' }) |
                Should -Be @('lang-start', 'lang-status-1', 'locale', 'locale-verify', 'init', 'sdk', 'stage', 'smoke', 'complete', 'fetch-1')
            Should -Invoke -ModuleName AzureDevVm Get-DevBoxGitHubToken -Times 0 -Exactly
            $script:restartCount | Should -Be 1
            @($script:stagedFiles | ForEach-Object { "$($_.Destination)/$($_.Name)" }) | Should -Be @(
                'run/global.json', 'run/smoke/AkadevmonSmoke.csproj', 'run/smoke/Program.cs', 'run/smoke/nuget.config')
            Get-TestCommandArgument -Wrapper (ConvertFrom-TestDevBoxCommand -Command $script:groupCommands['initialize']) -Name 'Mode' | Should -BeExactly 'System'
            $smoke = ConvertFrom-TestDevBoxCommand -Command $script:groupCommands['smoke']
            Get-TestCommandArgument -Wrapper $smoke -Name 'RunId' | Should -BeExactly $result.runId
            Get-TestCommandArgument -Wrapper $smoke -Name 'Headless' | Should -BeExactly 'false'

            $runDirectory = Join-Path $script:applyRoot $result.runId
            $hostFacts = Get-Content -LiteralPath (Join-Path $runDirectory 'host-facts.json') -Raw | ConvertFrom-Json
            $hostFacts.runId | Should -BeExactly $result.runId
            $hostFacts.mode | Should -BeExactly 'system'
            $hostFacts.dotnetSdks[0].version | Should -BeExactly '10.0.404'
            $hostFacts.dotnetSdks[0].state | Should -BeExactly 'installed'
            $hostFacts.windows.languagePackStarts | Should -Be 1
            $hostFacts.windows.systemLocale | Should -BeExactly 'ja-JP'
            (Get-Content -LiteralPath (Join-Path $runDirectory 'verification.json') -Raw | ConvertFrom-Json).status | Should -BeExactly 'Passed'
        }

        It 'runs only the steps that a plan without SDKs or Windows settings has' {
            $plan = New-TestSystemPlan -Mutate { param($c) $c.PSObject.Properties.Remove('dotnetSdks'); $c.PSObject.Properties.Remove('windows') }
            $result = Invoke-DevBoxRunPlan -Plan $plan -ExpectedPlanHash $plan.planHash -EvidenceDirectory $script:applyRoot
            $result.status | Should -BeExactly 'Passed'
            @($result.checks | ForEach-Object name) | Should -Not -Contain 'dotnet-sdk'
            @($result.checks | ForEach-Object name) | Should -Not -Contain 'windows-locale'
            @($script:groupNames | ForEach-Object { $_ -replace '^akadevmon-\d{8}-\d{6}-[0-9a-f]{4}-', '' }) |
                Should -Be @('init', 'stage', 'smoke', 'complete', 'fetch-1')
            $script:restartCount | Should -Be 0
        }

        It 'reports a failed smoke test' {
            $script:smokeLines = [string[]] @('DOTNET_VERSION=10.0.404', 'BUILD_EXIT=0', 'INSTALL_EXIT=0', 'SMOKE_EXIT=1', 'SMOKE_DONE')
            $script:evidenceMutation = { param($d) Update-TestJson -Path "$d\system\smoke.json" -Mutate { param($s) $s.smokeExit = 1 } }
            $result = Invoke-DevBoxRunPlan -Plan $script:systemPlan -ExpectedPlanHash $script:systemPlan.planHash -EvidenceDirectory $script:applyRoot
            $result.status | Should -BeExactly 'Failed'
            $result.message | Should -BeExactly 'Failed checks: smoke.'
        }

        It 'collects the evidence on the box when the smoke task does not finish' {
            $script:smokeLines = [string[]] @('DOTNET_VERSION=10.0.404', 'BUILD_EXIT=1')
            { Invoke-DevBoxRunPlan -Plan $script:systemPlan -ExpectedPlanHash $script:systemPlan.planHash -EvidenceDirectory $script:applyRoot } |
                Should -Throw '*The smoke test did not finish.*The run was stopped*'
            Should -Invoke -ModuleName AzureDevVm Invoke-DevBoxTaskGroup -Times 1 -Exactly -ParameterFilter { $Name -like '*-stop' }
        }
    }
}

Describe 'Dev Box scripts' {
    BeforeAll {
        function New-TestInstalledLanguageMock {
            param([Parameter(Mandatory)][string[]] $Language)
            # As SYSTEM on a Dev Box, Get-InstalledLanguage writes one List object instead of its items.
            $items = ($Language | ForEach-Object {
                    $id, $packs = $_ -split '='
                    "`$list.Add([pscustomobject] @{ LanguageId = '$id'; LanguagePacks = '$packs' })"
                }) -join '; '
            "function Get-InstalledLanguage { `$list = New-Object 'Collections.Generic.List[object]'; $items; Write-Output -NoEnumerate `$list }"
        }
    }

    It 'parse with the Windows PowerShell 5.1 parser' -Skip:(-not $IsWindows) {
        $paths = @(Get-ChildItem -LiteralPath (Join-Path $script:root 'scripts\devbox') -Filter '*.ps1' | ForEach-Object FullName)
        $paths.Count | Should -Be 14
        $list = ($paths | ForEach-Object { "'$_'" }) -join ','
        $probe = "foreach (`$p in @($list)) { `$e = `$null; [void] [Management.Automation.Language.Parser]::ParseFile(`$p, [ref] `$null, [ref] `$e); if (`$e) { `$p + ': ' + `$e[0].Message } }; 'parsed'"
        (Invoke-TestWindowsPowerShell -Command $probe).Lines | Should -Be @('parsed')
    }

    It 'share the channel map with the Visual Studio helper' {
        $helper = Get-Content -LiteralPath (Join-Path $script:root 'scripts\devbox\Invoke-VsElevated.ps1') -Raw
        $channels = & (Get-Module AzureDevVm) { $script:DevBoxChannels }
        foreach ($channel in $channels.Values) {
            $helper | Should -Match ([regex]::Escape($channel.ChannelId))
            $helper | Should -Match ([regex]::Escape($channel.InstallationPath))
        }
    }

    It 'never start the Visual Studio Installer from a System-only script' {
        $scripts = & (Get-Module AzureDevVm) { $script:DevBoxSystemScripts }
        foreach ($key in @('Initialize', 'Write', 'Smoke', 'Complete', 'Read', 'Sdk', 'Language', 'Locale')) {
            $text = Get-Content -LiteralPath (Join-Path $script:root $scripts[$key]) -Raw
            $text | Should -Not -Match '(?i)setup\.exe|vs_installer|vs_[a-z]+\.exe' -Because "$($scripts[$key]) runs as SYSTEM in System-only runs"
        }
    }

    It 'refuse to run the Visual Studio Installer as SYSTEM before it is touched' {
        $helper = Get-Content -LiteralPath (Join-Path $script:root 'scripts\devbox\Invoke-VsElevated.ps1') -Raw
        $refusal = $helper.IndexOf("GetCurrent().IsSystem) { throw 'The Visual Studio Installer must never run as SYSTEM on Dev Box.' }", [StringComparison]::Ordinal)
        $refusal | Should -BeGreaterThan 0
        $refusal | Should -BeLessThan $helper.IndexOf('setup.exe', [StringComparison]::Ordinal)
        $refusal | Should -BeLessThan $helper.IndexOf('Remove-Item', [StringComparison]::Ordinal)
        $refusal | Should -BeLessThan $helper.IndexOf('Test-Path -LiteralPath $requestPath', [StringComparison]::Ordinal)
    }

    It 'register the Visual Studio helper only in User mode' {
        $initialize = (Get-Content -LiteralPath (Join-Path $script:root 'scripts\devbox\Initialize-DevBox.ps1') -Raw) -replace "`r`n", "`n"
        $systemReturn = $initialize.IndexOf("if (`$Mode -ceq 'System') {`n    'SYSTEM_OK'`n    return`n", [StringComparison]::Ordinal)
        $systemReturn | Should -BeGreaterThan 0
        $systemReturn | Should -BeLessThan $initialize.IndexOf('Register-ScheduledTask', [StringComparison]::Ordinal)
        $systemReturn | Should -BeLessThan $initialize.IndexOf('Invoke-WebRequest', [StringComparison]::Ordinal)
    }

    It 'report the language pack <Expected> when <Case>' -Skip:(-not $IsWindows) -TestCases @(
        @{ Case = 'it is in the list Get-InstalledLanguage returns'; Languages = @('en-US=LpCab', 'ja-JP=LpCab', 'und-Jpan=None'); Expected = 'done'; Note = $null }
        @{ Case = 'the install finished but it has no language pack'; Languages = @('en-US=LpCab', 'ja-JP=None'); Expected = 'failed'; Note = 'NOTE:Install-Language finished, but the ja-JP language pack is not installed. Installed: en-US (LpCab), ja-JP (None)' }
    ) {
        $path = Join-Path $script:root 'scripts\devbox\Install-DevBoxLanguage.ps1'
        $command = @(
            "`$script = [scriptblock]::Create([IO.File]::ReadAllText('$path'))"
            'function Import-Module {}'
            'function Get-ScheduledTask { [CmdletBinding()] param($TaskName) }'
            "foreach (`$name in 'Register-ScheduledTask', 'Start-ScheduledTask', 'Unregister-ScheduledTask', 'Remove-Item', 'New-Item') { Set-Item -Path `"function:`$name`" -Value { throw 'unexpected change' } }"
            'function Test-Path { [CmdletBinding()] param($LiteralPath) $true }'
            "function Get-Content { [CmdletBinding()] param(`$LiteralPath, `$Tail) 'T1 START ja-JP'; 'T2 DONE' }"
            (New-TestInstalledLanguageMock -Language $Languages)
            '& $script -Language ja-JP -Action status'
        ) -join [Environment]::NewLine
        $expected = @('NOTE:T1 START ja-JP', 'NOTE:T2 DONE') + @($Note | Where-Object { $_ }) + @("LANG_STATE=$Expected")
        $result = Invoke-TestWindowsPowerShell -Command $command
        $result.Lines | Should -Be $expected
        $result.ExitCode | Should -Be 0
    }

    It 'find the installed languages for the locale settings when Get-InstalledLanguage returns one list' -Skip:(-not $IsWindows) {
        $path = Join-Path $script:root 'scripts\devbox\Set-DevBoxLocale.ps1'
        $ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref] $null, [ref] $null)
        $function = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Get-InstalledLanguageId' }, $true)
        $command = @(
            (New-TestInstalledLanguageMock -Language @('en-US=LpCab', 'ja-JP=LpCab', 'und-Jpan=None'))
            $function.Extent.Text
            "@(Get-InstalledLanguageId) -join '|'"
        ) -join [Environment]::NewLine
        (Invoke-TestWindowsPowerShell -Command $command).Lines | Should -Be @('en-US|ja-JP|und-Jpan')
    }
}
