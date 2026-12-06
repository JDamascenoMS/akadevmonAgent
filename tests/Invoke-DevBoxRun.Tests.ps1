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
        @($plan.artifacts).Count | Should -Be 12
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
            'run/smoke/AkadevmonSmoke.csproj', 'run/smoke/nuget.config', 'run/smoke/Program.cs')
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

Describe 'Dev Box scripts' {
    It 'parse with the Windows PowerShell 5.1 parser' -Skip:(-not $IsWindows) {
        $paths = @(Get-ChildItem -LiteralPath (Join-Path $script:root 'scripts\devbox') -Filter '*.ps1' | ForEach-Object FullName)
        $paths.Count | Should -Be 8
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
}
