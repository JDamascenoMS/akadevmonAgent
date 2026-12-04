#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    $script:root = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:root 'scripts\AzureDevVm.psm1') -Force
    $script:examplePath = Join-Path $script:root '.agency\azure-dev-vm.example.json'
    $script:internalExamplePath = Join-Path $script:root '.agency\azure-dev-vm.internal-playwright.example.json'
    $script:installerPath = Join-Path $script:root 'scripts\Install-DeveloperToolchain.ps1'
    $script:downloaderPath = Join-Path $script:root 'scripts\Get-InternalVisualStudioBuild.ps1'
    $script:sessionScriptPath = Join-Path $script:root 'scripts\Enable-InteractiveTestSession.ps1'
    $script:testDropCommit = '388a917efff9133063f280b465c3353c65d837e2'
    $script:testDropId = 'ef1dc867-4161-a54b-e605-3b8a94809892'
    $script:testDropBase = "https://vsdrop.microsoft.com/file/v1/Products/DevDiv/VS/$($script:testDropCommit)/$($script:testDropId);x86ret/enu"
    $script:testToken = 'eyJ0eXAiOiJKV1QifQ.eyJhdWQiOiJ0ZXN0In0.c2lnbmF0dXJlLXZhbHVl'
    $script:testRunExamplePath = Join-Path $script:root '.agency\vm-test-run.example.json'
    $script:testRunScriptPath = Join-Path $script:root 'scripts\Invoke-PlaywrightTestRun.ps1'
    $script:testCommit = '0123456789abcdef0123456789abcdef01234567'
    $script:evidenceGroupId = '/subscriptions/22222222-2222-4222-8222-222222222222/resourceGroups/rg-devvm-evidence-example'
    $script:storageAccountId = "$($script:evidenceGroupId)/providers/Microsoft.Storage/storageAccounts/stdevvmevidence"
    $script:containerScope = "$($script:storageAccountId)/blobServices/default/containers/playwright-evidence"
    $script:identityId = "$($script:evidenceGroupId)/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-devvm-evidence"

    function New-TestRunSource {
        param(
            [string] $Commit = $script:testCommit,
            [bool] $Verified = $true,
            [string] $Branch
        )
        [pscustomobject]@{
            organization = 'contoso'
            project      = 'WebApp'
            repository   = 'WebApp.UITests'
            branch       = if ($Branch) { $Branch } else { $null }
            commit       = $Commit
            verified     = $Verified
        }
    }

    function ConvertFrom-TestBase64Url {
        param([Parameter(Mandatory)][string] $Value)
        $text = $Value.Replace('-', '+').Replace('_', '/')
        $text += '=' * ((4 - $text.Length % 4) % 4)
        return [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($text))
    }

    function New-TestZipBytes {
        param([Parameter(Mandatory)][System.Collections.IDictionary] $Entries)
        Add-Type -AssemblyName System.IO.Compression
        $memory = [System.IO.MemoryStream]::new()
        $archive = [System.IO.Compression.ZipArchive]::new($memory, [System.IO.Compression.ZipArchiveMode]::Create, $true)
        try {
            foreach ($name in $Entries.Keys) {
                $writer = [System.IO.StreamWriter]::new($archive.CreateEntry($name).Open())
                try {
                    $writer.Write([string] $Entries[$name])
                }
                finally {
                    $writer.Dispose()
                }
            }
        }
        finally {
            $archive.Dispose()
        }
        return , $memory.ToArray()
    }

    function New-TestConfigFile {
        param(
            [Parameter(Mandatory)][string] $Name,
            [Parameter(Mandatory)][scriptblock] $Mutate,
            [string] $BasePath = $script:examplePath
        )
        $config = Get-Content -LiteralPath $BasePath -Raw | ConvertFrom-Json
        & $Mutate $config
        $path = Join-Path $TestDrive $Name
        $config | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $path
        return $path
    }

    function New-SessionConfigFile {
        param(
            [Parameter(Mandatory)][string] $Name,
            [string] $Username = 'pwtester',
            [bool] $Enabled = $true,
            [string] $Image
        )
        $session = [pscustomobject]@{ enabled = $Enabled; username = $Username }
        New-TestConfigFile -Name $Name -Mutate {
            param($c)
            $c | Add-Member -NotePropertyName interactiveTestSession -NotePropertyValue $session
            if ($Image) {
                $c.vm.image = $Image
            }
        }.GetNewClosure()
    }

    function New-PinnedBuild {
        [pscustomobject]@{
            dropCommit         = $script:testDropCommit
            dropId             = $script:testDropId
            bootstrapperSha256 = 'b' * 64
            preinstallBuild    = '16035525'
            preinstallSha256   = 'c' * 64
        }
    }

    function New-ResolvedBuild {
        param(
            [string] $DropId = $script:testDropId,
            [bool] $Verified = $true
        )
        [pscustomobject]@{
            majorVersion       = 18
            channel            = 'int.main'
            edition            = 'Enterprise'
            dropCommit         = $script:testDropCommit
            dropId             = $DropId
            bootstrapperSha256 = 'b' * 64
            preinstallBuild    = '16035525'
            preinstallSha256   = 'c' * 64
            verified           = $Verified
        }
    }

    function Invoke-WindowsPowerShellScript {
        param(
            [Parameter(Mandatory)][string] $Path,
            [Parameter(Mandatory)][hashtable] $Parameters,
            [Parameter(Mandatory)][string] $ProgramData
        )
        $json = ($Parameters | ConvertTo-Json -Compress).Replace("'", "''")
        $probe = @"
`$env:ProgramData = '$ProgramData'
`$parameters = @{}
('$json' | ConvertFrom-Json).PSObject.Properties | ForEach-Object { `$parameters[`$_.Name] = [string] `$_.Value }
try { & '$Path' @parameters | Out-Null; 'completed' } catch { `$_.Exception.Message }
"@
        $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($probe))
        return (powershell.exe -NoProfile -NonInteractive -EncodedCommand $encoded) -join "`n"
    }

    function Get-ScriptFunctionText {
        param(
            [Parameter(Mandatory)][string] $Path,
            [Parameter(Mandatory)][string[]] $Name
        )
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref] $null, [ref] $null)
        $definitions = $ast.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -in $Name
        }, $true)
        $definitions.Count | Should -Be $Name.Count
        return ($definitions | ForEach-Object { $_.Extent.Text }) -join [Environment]::NewLine
    }

    function New-FakeAzInvocation {
        param([Parameter(Mandatory)][string] $ScriptText)
        $scriptPath = Join-Path $TestDrive ('fake-az-' + [Guid]::NewGuid().ToString('n') + '.ps1')
        Set-Content -LiteralPath $scriptPath -Value $ScriptText
        [pscustomobject]@{
            FilePath        = [Environment]::ProcessPath
            PrefixArguments = @('-NoProfile', '-NonInteractive', '-File', $scriptPath)
            Environment     = @{}
        }
    }
}

Describe 'Azure development VM configuration' {
    It 'accepts the checked-in example' {
        $config = Assert-Config -ConfigPath $script:examplePath
        $config.schemaVersion | Should -Be 1
    }

    It 'rejects properties outside the schema' {
        $path = New-TestConfigFile -Name 'extra-property.json' -Mutate {
            param($c) $c.azure | Add-Member -NotePropertyName arbitraryCommand -NotePropertyValue 'do-something'
        }
        { Assert-Config -ConfigPath $path } | Should -Throw
    }

    It 'rejects non-allowlisted SDK packages' {
        $path = New-TestConfigFile -Name 'bad-sdk.json' -Mutate {
            param($c) $c.toolchain.sdkPackages = @('Contoso.Untrusted.Tool')
        }
        { Assert-Config -ConfigPath $path } | Should -Throw
    }

    It 'rejects reserved Azure administrator names' {
        $path = New-TestConfigFile -Name 'reserved-admin.json' -Mutate {
            param($c) $c.vm.adminUsername = 'admin'
        }
        { Assert-Config -ConfigPath $path } | Should -Throw '*reserved*'
    }

    It 'rejects time zones that the shutdown schedule cannot use' {
        $path = New-TestConfigFile -Name 'iana-time-zone.json' -Mutate {
            param($c) $c.autoShutdown.timeZone = 'America/Los_Angeles'
        }
        { Assert-Config -ConfigPath $path } | Should -Throw '*Windows time zone ID*'
    }
}

Describe 'Agency plugin package' {
    It 'declares the Copilot agent in the plugin manifest' {
        $manifest = Get-Content -LiteralPath (Join-Path $script:root '.github\plugin\plugin.json') -Raw | ConvertFrom-Json
        $manifest.name | Should -Be 'azure-dev-vm'
        $manifest.agents | Should -Contain 'agents/azure-dev-vm.md'
        Join-Path $script:root $manifest.agents[0] | Should -Exist
    }

    It 'declares the Claude agent in the Claude plugin manifest' {
        $manifestPath = Join-Path $script:root '.claude-plugin\plugin.json'
        $manifestPath | Should -Exist
        $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
        $manifest.name | Should -Be 'azure-dev-vm'
        Join-Path $script:root $manifest.agents[0] | Should -Exist
    }

    It 'points both engine manifests at the same agent definition' {
        $copilotManifest = Get-Content -LiteralPath (Join-Path $script:root '.github\plugin\plugin.json') -Raw | ConvertFrom-Json
        $claudeManifest = Get-Content -LiteralPath (Join-Path $script:root '.claude-plugin\plugin.json') -Raw | ConvertFrom-Json
        $claudeManifest.name | Should -Be $copilotManifest.name
        $claudeManifest.version | Should -Be $copilotManifest.version
        $claudeAgent = (Resolve-Path -LiteralPath (Join-Path $script:root $claudeManifest.agents[0])).Path
        $copilotAgent = (Resolve-Path -LiteralPath (Join-Path $script:root $copilotManifest.agents[0])).Path
        $claudeAgent | Should -Be $copilotAgent
    }

    It 'contributes the plugin through the marketplace catalog' {
        $catalog = Get-Content -LiteralPath (Join-Path $script:root '.claude-plugin\marketplace.json') -Raw | ConvertFrom-Json
        $catalog.name | Should -Be 'azure-dev-vm-marketplace'
        $catalog.plugins[0].name | Should -Be 'azure-dev-vm'
        $catalog.plugins[0].source | Should -Be './'
    }

    It 'resolves bundled scripts through the plugin root' {
        Get-Content -LiteralPath (Join-Path $script:root 'agents\azure-dev-vm.md') -Raw | Should -Match 'COPILOT_PLUGIN_ROOT'
    }

    It 'keeps repository and plugin agent definitions identical' {
        $repositoryAgent = Get-Content -LiteralPath (Join-Path $script:root '.github\agents\azure-dev-vm.md') -Raw
        $pluginAgent = Get-Content -LiteralPath (Join-Path $script:root 'agents\azure-dev-vm.md') -Raw
        $pluginAgent.Replace("`r`n", "`n") | Should -BeExactly $repositoryAgent.Replace("`r`n", "`n")
    }
}

Describe 'Azure development VM plan' {
    BeforeEach {
        $config = Assert-Config -ConfigPath $script:examplePath
        $plan = New-AzureDevVmPlan -Config $config
    }

    It 'is deterministic' {
        (New-AzureDevVmPlan -Config $config).planHash | Should -Be $plan.planHash
    }

    It 'does not depend on where the bundle is checked out' {
        $allArguments = @($plan.commands | ForEach-Object { $_.arguments; $_.resultArguments; $_.cleanupArguments })
        @($allArguments | Where-Object { $_ -and $_.Contains($script:root) }) | Should -BeNullOrEmpty
    }

    It 'binds VM-side script content into the approval hash' {
        $plan.artifacts.Count | Should -Be 1
        $plan.artifacts[0].path | Should -Be 'scripts/Install-DeveloperToolchain.ps1'
        $plan.artifacts[0].sha256 | Should -Match '^[0-9a-f]{64}$'

        Mock -ModuleName AzureDevVm Get-ArtifactRecord {
            [pscustomobject]@{ path = $RelativePath; sha256 = 'a' * 64 }
        }
        (New-AzureDevVmPlan -Config $config).planHash | Should -Not -Be $plan.planHash
    }

    It 'creates no public IP or NSG' {
        $vmCommand = $plan.commands | Where-Object step -eq 'Create private Windows VM'
        $vmCommand.arguments[[Array]::IndexOf($vmCommand.arguments, '--public-ip-address') + 1] | Should -BeExactly ''
        $vmCommand.arguments[[Array]::IndexOf($vmCommand.arguments, '--nsg') + 1] | Should -BeExactly ''
        $vmCommand.arguments | Should -Not -Contain '--open-ports'
    }

    It 'references the bootstrap password only through a declared runtime secret' {
        $vmCommand = $plan.commands | Where-Object step -eq 'Create private Windows VM'
        $passwordIndex = [Array]::IndexOf($vmCommand.arguments, '--admin-password')
        $passwordIndex | Should -BeGreaterThan 0
        $vmCommand.arguments[$passwordIndex + 1] | Should -BeExactly '__AGENCY_SECRET__:admin-password'
        $vmCommand.command | Should -Match '@<runtime-secret:admin-password>'
        $plan.secrets.name | Should -Contain 'admin-password'
    }

    It 'binds apply to the reviewed plan hash before Azure execution' {
        Mock -ModuleName AzureDevVm Invoke-AzCommand { throw 'Azure CLI must not run.' }
        { Invoke-AzureDevVmPlan -Plan $plan -ExpectedPlanHash ('0' * 64) } | Should -Throw '*Approval hash mismatch*'
        Should -Invoke -ModuleName AzureDevVm Invoke-AzCommand -Times 0 -Exactly
    }

    It 'escapes display-only tag values without changing argument boundaries' {
        $config.azure.tags.purpose = "team's vm"
        $groupCommand = (New-AzureDevVmPlan -Config $config).commands |
            Where-Object step -eq 'Create or update resource group'
        $groupCommand.command | Should -Match "'purpose=team''s vm'"
        $groupCommand.arguments | Should -Contain "purpose=team's vm"
    }

    It 'rejects values that Azure CLI would expand as file references' {
        foreach ($value in @('@C:\Users\someone\secret.txt', '@-')) {
            $config.azure.tags.purpose = $value
            { New-AzureDevVmPlan -Config $config } | Should -Throw '*file reference*'
        }
    }

    It 'creates the shutdown schedule in the configured time zone' {
        $shutdown = $plan.commands | Where-Object step -eq 'Configure automatic shutdown'
        $shutdown.arguments[0..2] -join ' ' | Should -Be 'rest --method put'
        $url = $shutdown.arguments[[Array]::IndexOf($shutdown.arguments, '--url') + 1]
        $url | Should -Match '/providers/Microsoft\.DevTestLab/schedules/shutdown-computevm-devvm-example\?api-version='
        $body = $shutdown.arguments[[Array]::IndexOf($shutdown.arguments, '--body') + 1] | ConvertFrom-Json
        $body.properties.timeZoneId | Should -BeExactly $config.autoShutdown.timeZone
        $body.properties.dailyRecurrence.time | Should -BeExactly $config.autoShutdown.time
        $body.properties.targetResourceId | Should -BeExactly $plan.resourceId
    }

    It 'runs the toolchain through a checked and cleaned-up Run Command' {
        $install = $plan.commands | Where-Object step -eq 'Install the approved developer toolchain'
        $install.kind | Should -Be 'runCommand'
        $install.arguments[0..2] -join ' ' | Should -Be 'vm run-command create'
        $install.arguments[[Array]::IndexOf($install.arguments, '--script') + 1] |
            Should -BeExactly '__AGENCY_ARTIFACT__:scripts/Install-DeveloperToolchain.ps1'
        $install.arguments[[Array]::IndexOf($install.arguments, '--timeout-in-seconds') + 1] | Should -Be '14400'
        $install.resultArguments | Should -Contain '--instance-view'
        $install.cleanupArguments[0..2] -join ' ' | Should -Be 'vm run-command delete'
        $install.cleanupArguments | Should -Contain '--yes'
        $install.command | Should -Match '@<verified-artifact:scripts/Install-DeveloperToolchain\.ps1>'
    }

    It 'omits empty Run Command parameters' {
        $config.toolchain.visualStudio.components = @()
        $install = (New-AzureDevVmPlan -Config $config).commands |
            Where-Object step -eq 'Install the approved developer toolchain'
        @($install.arguments | Where-Object { $_ -like 'VisualStudioComponents=*' }) | Should -BeNullOrEmpty
    }
}

Describe 'Azure CLI invocation' {
    It 'passes empty values and shell metacharacters through unchanged' {
        $fake = New-FakeAzInvocation '[Console]::Out.Write((ConvertTo-Json -InputObject @($args) -Compress))'
        Mock -ModuleName AzureDevVm Get-AzCliInvocation { $fake }
        $values = @('', 'a&b', '%PATH%', '{"k":"v"}', 'x y', 'c^d', 'q"')
        $output = InModuleScope AzureDevVm -Parameters @{ Values = $values } {
            param($Values)
            Invoke-AzCommand -Arguments $Values
        }
        $received = @($output | ConvertFrom-Json)
        $received.Count | Should -Be $values.Count
        for ($index = 0; $index -lt $values.Count; $index++) {
            $received[$index] | Should -BeExactly $values[$index]
        }
    }

    It 'calls the bundled Python instead of the az.cmd batch shim' {
        $cliRoot = Join-Path $TestDrive 'cli'
        $wbin = Join-Path $cliRoot 'wbin'
        New-Item -ItemType Directory -Path $wbin -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $wbin 'az.cmd') -Value '@echo off'
        $python = Join-Path $cliRoot 'python.exe'
        Set-Content -LiteralPath $python -Value ''
        $originalPath = $env:PATH
        try {
            $env:PATH = "$wbin$([System.IO.Path]::PathSeparator)$originalPath"
            $invocation = InModuleScope AzureDevVm { Get-AzCliInvocation }
            $invocation.FilePath | Should -Be $python
            $invocation.PrefixArguments | Should -Be @('-IBm', 'azure.cli')
            $invocation.Environment.AZ_INSTALLER | Should -Be 'MSI'

            Remove-Item -LiteralPath $python
            { InModuleScope AzureDevVm { Get-AzCliInvocation } } | Should -Throw '*batch shim*'
        }
        finally {
            $env:PATH = $originalPath
        }
    } -Skip:(-not $IsWindows)

    It 'returns nothing for missing resources when allowed' {
        $fake = New-FakeAzInvocation 'exit 3'
        Mock -ModuleName AzureDevVm Get-AzCliInvocation { $fake }
        InModuleScope AzureDevVm { Invoke-AzCommand -Arguments @('vm', 'show') -AllowNotFound } | Should -BeNullOrEmpty
    }

    It 'redacts runtime secrets from failures' {
        $fake = New-FakeAzInvocation '[Console]::Error.WriteLine("rejected $($args[0])"); exit 1'
        Mock -ModuleName AzureDevVm Get-AzCliInvocation { $fake }
        $message = InModuleScope AzureDevVm {
            Register-RuntimeSecret -Secret 'S3cretTokenValue'
            try {
                Invoke-AzCommand -Arguments @('S3cretTokenValue')
            }
            catch {
                $_.Exception.Message
            }
            finally {
                $script:RuntimeSecrets.Clear()
            }
        }
        $message | Should -Match 'exit 1'
        $message | Should -Match 'rejected \[REDACTED\]'
        $message | Should -Not -Match 'S3cretTokenValue'
    }
}

Describe 'Plan execution' {
    BeforeEach {
        $config = Assert-Config -ConfigPath $script:examplePath
        $plan = New-AzureDevVmPlan -Config $config
        $script:calls = [System.Collections.Generic.List[object]]::new()
        $script:password = $null
        $script:passwordPath = $null
        $script:runCommandState = 'Succeeded'
        $script:runCommandExitCode = 0
        Mock -ModuleName AzureDevVm Invoke-AzCommand {
            $script:calls.Add([string[]] $Arguments)
            $verb = $Arguments[0..2] -join ' '
            if ($verb -eq 'vm create --resource-group') {
                $reference = $Arguments[[Array]::IndexOf($Arguments, '--admin-password') + 1]
                $script:passwordPath = $reference.Substring(1)
                $script:password = Get-Content -LiteralPath $script:passwordPath -Raw
            }
            if ($verb -eq 'vm run-command show') {
                return (@{
                    instanceView = @{
                        executionState = $script:runCommandState
                        exitCode       = $script:runCommandExitCode
                        output         = "installer saw $script:password"
                        error          = 'setup failed'
                    }
                } | ConvertTo-Json -Depth 5)
            }
            return ''
        }
    }

    It 'runs every reviewed command and removes local secret files' {
        $completed = Invoke-AzureDevVmPlan -Plan $plan -ExpectedPlanHash $plan.planHash
        $completed | Should -Be @($plan.commands.step)
        $script:password | Should -Match '^A9!'
        $script:passwordPath | Should -Not -Exist
        Split-Path -Parent $script:passwordPath | Should -Not -Exist
        $script:calls | Where-Object { $_[2] -eq 'delete' } | Should -Not -BeNullOrEmpty
    }

    It 'fails when the VM-side script fails and still deletes the Run Command' {
        $script:runCommandState = 'Failed'
        $script:runCommandExitCode = 1
        $message = try {
            Invoke-AzureDevVmPlan -Plan $plan -ExpectedPlanHash $plan.planHash | Out-Null
        }
        catch {
            $_.Exception.Message
        }
        $message | Should -Match "Install the approved developer toolchain' failed"
        $message | Should -Match "exit code '1'"
        $message | Should -Match 'installer saw \[REDACTED\]'
        $message | Should -Not -Match ([regex]::Escape($script:password))
        @($script:calls | Where-Object { ($_[0..2] -join ' ') -eq 'vm run-command delete' }).Count | Should -Be 1
        $script:passwordPath | Should -Not -Exist
    }

    It 'refuses to upload a VM-side script that changed after planning' {
        $plan.artifacts[0].sha256 = 'f' * 64
        { Invoke-AzureDevVmPlan -Plan $plan -ExpectedPlanHash $plan.planHash } | Should -Throw '*changed after planning*'
        $script:calls.Count | Should -Be 0
    }
}

Describe 'Azure preflight' {
    It 'checks the tenant of the subscription after selecting it' {
        $config = Assert-Config -ConfigPath $script:examplePath
        $script:selected = $false
        Mock -ModuleName AzureDevVm Get-AzCliInvocation { [pscustomobject]@{ FilePath = 'az'; PrefixArguments = @(); Environment = @{} } }
        Mock -ModuleName AzureDevVm Invoke-AzCommand {
            if ($Arguments[1] -eq 'set') {
                $script:selected = $true
                return ''
            }
            if ($script:selected) {
                return (@{ state = 'Enabled'; id = $config.azure.subscriptionId; tenantId = '99999999-9999-4999-8999-999999999999' } | ConvertTo-Json)
            }
            return (@{ state = 'Enabled'; id = '00000000-0000-4000-8000-000000000000'; tenantId = $config.azure.tenantId } | ConvertTo-Json)
        }
        { Invoke-AzurePreflight -Config $config } | Should -Throw '*belongs to tenant*'
    }
}

Describe 'VM-side toolchain installer' {
    BeforeAll {
        $installer = Get-Content -LiteralPath $script:installerPath -Raw
    }

    It 'verifies every download before it is executed' {
        ([regex]::Matches($installer, 'Assert-MicrosoftSigned -Path')).Count | Should -Be 2

        $verifyDotnet = $installer.IndexOf('Assert-MicrosoftSigned -Path $dotnetInstallPath')
        $runDotnet = $installer.IndexOf('& $dotnetInstallPath')
        $verifyDotnet | Should -BeGreaterThan 0
        $verifyDotnet | Should -BeLessThan $runDotnet

        $verifyVs = $installer.IndexOf('Assert-MicrosoftSigned -Path $bootstrapperPath')
        $runVs = $installer.IndexOf('Start-Process -FilePath $bootstrapperPath')
        $verifyVs | Should -BeGreaterThan 0
        $verifyVs | Should -BeLessThan $runVs
    }

    It 'rejects a file that is not validly signed by Microsoft' {
        . ([scriptblock]::Create((Get-ScriptFunctionText -Path $script:installerPath -Name 'Assert-MicrosoftSigned')))
        $unsigned = Join-Path $TestDrive 'unsigned.ps1'
        Set-Content -LiteralPath $unsigned -Value 'Write-Output "not signed"'
        { Assert-MicrosoftSigned -Path $unsigned } | Should -Throw '*Authenticode*'
    }

    It 'accepts list parameters separated by commas or whitespace' {
        . ([scriptblock]::Create((Get-ScriptFunctionText -Path $script:installerPath -Name 'ConvertFrom-List')))
        ConvertFrom-List 'A,B C' | Should -Be @('A', 'B', 'C')
        @(ConvertFrom-List '').Count | Should -Be 0
    }

    It 'stages downloads only in directories that standard users cannot change' {
        $definitions = Get-ScriptFunctionText -Path $script:installerPath -Name @(
            'New-ProtectedDirectorySecurity', 'Initialize-ProtectedDirectory', 'New-ProtectedWorkDirectory'
        )
        $parent = Join-Path $TestDrive 'protected'
        New-Item -ItemType Directory -Path (Join-Path $parent 'target') -Force | Out-Null
        $probe = @"
`$ErrorActionPreference = 'Stop'
$definitions
`$parent = '$parent'
`$work = New-ProtectedWorkDirectory -Parent `$parent
`$acl = Get-Acl -LiteralPath `$work
`$sids = @(`$acl.Access | ForEach-Object { `$_.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value } | Sort-Object)
`$self = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
`$acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(`$self, 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow')))
[System.IO.Directory]::SetAccessControl(`$work, `$acl)
`$junction = Join-Path `$parent 'junction'
New-Item -ItemType Junction -Path `$junction -Target (Join-Path `$parent 'target') | Out-Null
`$junctionError = try { Initialize-ProtectedDirectory -Path `$junction; '' } catch { `$_.Exception.Message }
[System.IO.Directory]::Delete(`$junction, `$false)
[pscustomobject]@{ Protected = `$acl.AreAccessRulesProtected; Sids = `$sids; JunctionError = `$junctionError } | ConvertTo-Json -Compress
"@
        $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($probe))
        $result = powershell.exe -NoProfile -NonInteractive -EncodedCommand $encoded | ConvertFrom-Json
        $result.Protected | Should -BeTrue
        $result.Sids | Should -Be @('S-1-5-18', 'S-1-5-32-544')
        $result.JunctionError | Should -Match 'not a plain directory'
    } -Skip:(-not $IsWindows)

    It 'verifies an internal bootstrapper by its approved hash before running it' {
        $copy = $installer.IndexOf('Copy-Item -LiteralPath $stagedBootstrapper -Destination $bootstrapperPath')
        $verify = $installer.IndexOf('Assert-FileSha256 -Path $bootstrapperPath -ExpectedSha256 $BootstrapperSha256')
        $run = $installer.IndexOf('Start-Process -FilePath $bootstrapperPath')
        $copy | Should -BeGreaterThan 0
        $copy | Should -BeLessThan $verify
        $verify | Should -BeLessThan $run
    }

    It 'installs the approved drop but keeps the channel for updates' {
        $installer | Should -Match ([regex]::Escape("@('--channelUri', `$updateChannel, '--installChannelUri', `$channelManifest)"))
        $installer | Should -Match ([regex]::Escape('$updateChannel = "https://aka.ms/vs/$InternalMajorVersion/$($InternalChannel.ToLowerInvariant())/channel"'))
    }

    It 'rejects <Case> before changing the VM' -ForEach @(
        @{ Case = 'internal build parameters for the public source'; Source = 'public'; Channel = 'int.main'; Expected = '*require VisualStudioSource internal*' }
        @{ Case = 'an unknown source'; Source = 'Internal'; Channel = 'int.main'; Expected = "*Unsupported Visual Studio source 'Internal'*" }
        @{ Case = 'an unknown internal channel'; Source = 'internal'; Channel = 'main'; Expected = "*Unsupported InternalChannel 'main'*" }
    ) {
        $programData = Join-Path $TestDrive ('programdata-' + [Guid]::NewGuid().ToString('n'))
        New-Item -ItemType Directory -Path $programData | Out-Null
        $message = Invoke-WindowsPowerShellScript -Path $script:installerPath -ProgramData $programData -Parameters @{
            VisualStudioEdition   = 'Enterprise'
            VisualStudioWorkloads = 'Microsoft.VisualStudio.Workload.ManagedDesktop'
            IncludeRecommended    = 'True'
            AdminUsername         = 'vmbootstrap'
            VisualStudioSource    = $Source
            InternalMajorVersion  = '18'
            InternalChannel       = $Channel
            DropCommit            = $script:testDropCommit
            DropId                = $script:testDropId
            BootstrapperSha256    = 'b' * 64
        }
        $message | Should -BeLike $Expected
        @(Get-ChildItem -LiteralPath $programData -Force).Count | Should -Be 0
    } -Skip:(-not $IsWindows)
}

Describe 'Internal Visual Studio configuration' {
    BeforeAll {
        $script:pinnedConfigPath = New-TestConfigFile -Name 'pinned.json' -BasePath $script:internalExamplePath -Mutate {
            param($c) $c.toolchain.visualStudio.internal.build = New-PinnedBuild
        }
    }

    It 'accepts the checked-in internal example' {
        $config = Assert-Config -ConfigPath $script:internalExamplePath
        $config.toolchain.visualStudio.source | Should -BeExactly 'internal'
        $config.toolchain.visualStudio.internal.build | Should -BeExactly 'latest'
    }

    It 'accepts a pinned build' {
        (Assert-Config -ConfigPath $script:pinnedConfigPath).toolchain.visualStudio.internal.build.dropId |
            Should -BeExactly $script:testDropId
    }

    It 'requires internal build settings only for the internal source' {
        $missing = New-TestConfigFile -Name 'internal-missing.json' -BasePath $script:internalExamplePath -Mutate {
            param($c) $c.toolchain.visualStudio.PSObject.Properties.Remove('internal')
        }
        { Assert-Config -ConfigPath $missing } | Should -Throw
        $unexpected = New-TestConfigFile -Name 'public-with-internal.json' -BasePath $script:internalExamplePath -Mutate {
            param($c) $c.toolchain.visualStudio.source = 'public'
        }
        { Assert-Config -ConfigPath $unexpected } | Should -Throw
    }

    It 'rejects <Case>' -ForEach @(
        @{ Case = 'an unknown channel'; Mutate = { param($c) $c.toolchain.visualStudio.internal.channel = 'main' } }
        @{ Case = 'a channel in the wrong case'; Mutate = { param($c) $c.toolchain.visualStudio.internal.channel = 'intpreview' } }
        @{ Case = 'an unsupported major version'; Mutate = { param($c) $c.toolchain.visualStudio.internal.majorVersion = 16 } }
        @{ Case = 'an uppercase drop commit'; Mutate = { param($c) $c.toolchain.visualStudio.internal.build.dropCommit = 'A' * 40 } }
        @{ Case = 'a truncated hash'; Mutate = { param($c) $c.toolchain.visualStudio.internal.build.bootstrapperSha256 = 'b' * 63 } }
        @{ Case = 'a download URL'; Mutate = { param($c) $c.toolchain.visualStudio.internal.build | Add-Member -NotePropertyName url -NotePropertyValue 'https://example.com/vs.exe' } }
        @{ Case = 'another build keyword'; Mutate = { param($c) $c.toolchain.visualStudio.internal.build = 'newest' } }
    ) {
        $path = New-TestConfigFile -Name 'invalid-internal.json' -BasePath $script:pinnedConfigPath -Mutate $Mutate
        { Assert-Config -ConfigPath $path } | Should -Throw
    }
}

Describe 'Internal Visual Studio build resolution' {
    BeforeAll {
        $script:internalConfig = Assert-Config -ConfigPath $script:internalExamplePath
        $script:pinnedConfig = Assert-Config -ConfigPath (
            New-TestConfigFile -Name 'pinned-resolve.json' -BasePath $script:internalExamplePath -Mutate {
                param($c) $c.toolchain.visualStudio.internal.build = New-PinnedBuild
            }
        )
    }

    BeforeEach {
        Mock -ModuleName AzureDevVm Get-HttpRedirectLocation {
            switch ($Uri) {
                'https://aka.ms/vs/18/int.main/channel' {
                    return "$($script:testDropBase)/VisualStudio.18.int.main.Manifest/VisualStudio.18.int.main.chman"
                }
                'https://aka.ms/vspreinstall' {
                    return 'https://vsdrop.microsoft.com/file/v1/Products/DevDiv/Preinstall/main/16035525;Preinstall.exe'
                }
                default { throw "Unexpected redirect lookup for '$Uri'." }
            }
        }
        Mock -ModuleName AzureDevVm Get-EntraAccessToken {
            & (Get-Module AzureDevVm) { param($Token) Register-RuntimeSecret -Secret $Token } $script:testToken
            return $script:testToken
        }
        Mock -ModuleName AzureDevVm Get-RemoteFileSha256 {
            if ($Uri -like '*;Preinstall.exe') { return 'c' * 64 }
            return 'b' * 64
        }
        Mock -ModuleName AzureDevVm Test-RemoteFileAvailable { }
    }

    AfterEach {
        & (Get-Module AzureDevVm) { $script:RuntimeSecrets.Clear() }
    }

    It 'returns nothing for the public source' {
        Resolve-VisualStudioBuild -Config (Assert-Config -ConfigPath $script:examplePath) | Should -BeNullOrEmpty
        Should -Invoke -ModuleName AzureDevVm Get-EntraAccessToken -Times 0 -Exactly
    }

    It 'resolves latest from the channel link and takes the bootstrapper from the same drop' {
        $build = Resolve-VisualStudioBuild -Config $script:internalConfig
        $build.dropCommit | Should -BeExactly $script:testDropCommit
        $build.dropId | Should -BeExactly $script:testDropId
        $build.bootstrapperUri | Should -BeExactly "$($script:testDropBase)/VisualStudio.18.int.main.Bootstrappers.Enterprise/vs_Enterprise.exe"
        $build.preinstallBuild | Should -BeExactly '16035525'
        $build.bootstrapperSha256 | Should -BeExactly ('b' * 64)
        $build.preinstallSha256 | Should -BeExactly ('c' * 64)
        $build.verified | Should -BeTrue
        Should -Invoke -ModuleName AzureDevVm Get-HttpRedirectLocation -Times 2 -Exactly
        Should -Invoke -ModuleName AzureDevVm Get-RemoteFileSha256 -Times 2 -Exactly -ParameterFilter { $AccessToken -ceq $script:testToken }
        Should -Invoke -ModuleName AzureDevVm Test-RemoteFileAvailable -Times 1 -Exactly -ParameterFilter { $Uri -like '*/VisualStudio.18.int.main.chman' }
        ($build | ConvertTo-Json) | Should -Not -Match ([regex]::Escape($script:testToken))
        (& (Get-Module AzureDevVm) { $script:RuntimeSecrets.Count }) | Should -Be 0
    }

    It 'never resolves latest offline' {
        { Resolve-VisualStudioBuild -Config $script:internalConfig -Offline } | Should -Throw '*only be resolved online*'
        Should -Invoke -ModuleName AzureDevVm Get-HttpRedirectLocation -Times 0 -Exactly
    }

    It 'uses a pinned build offline without network access or tokens' {
        $build = Resolve-VisualStudioBuild -Config $script:pinnedConfig -Offline
        $build.dropId | Should -BeExactly $script:testDropId
        $build.verified | Should -BeFalse
        Should -Invoke -ModuleName AzureDevVm Get-HttpRedirectLocation -Times 0 -Exactly
        Should -Invoke -ModuleName AzureDevVm Get-EntraAccessToken -Times 0 -Exactly
    }

    It 'verifies a pinned build online without following aka.ms' {
        (Resolve-VisualStudioBuild -Config $script:pinnedConfig).verified | Should -BeTrue
        Should -Invoke -ModuleName AzureDevVm Get-HttpRedirectLocation -Times 0 -Exactly
        Should -Invoke -ModuleName AzureDevVm Get-RemoteFileSha256 -Times 2 -Exactly
    }

    It 'rejects a pinned build whose files changed on vsdrop' {
        Mock -ModuleName AzureDevVm Get-RemoteFileSha256 { 'd' * 64 }
        { Resolve-VisualStudioBuild -Config $script:pinnedConfig } | Should -Throw '*pinned bootstrapperSha256 does not match*'
    }

    It 'redacts and forgets the token when verification fails' {
        Mock -ModuleName AzureDevVm Get-RemoteFileSha256 { throw "server echoed $($script:testToken)" }
        $message = try { Resolve-VisualStudioBuild -Config $script:internalConfig } catch { $_.Exception.Message }
        $message | Should -Match 'Unable to verify internal Visual Studio build 18 int\.main'
        $message | Should -Match 'server echoed \[REDACTED\]'
        $message | Should -Not -Match ([regex]::Escape($script:testToken))
        (& (Get-Module AzureDevVm) { $script:RuntimeSecrets.Count }) | Should -Be 0
    }

    It 'accepts only the vsdrop location of the configured product' {
        InModuleScope AzureDevVm -Parameters @{ Base = $script:testDropBase; DropId = $script:testDropId } {
            param($Base, $DropId)
            $good = "$Base/VisualStudio.18.int.main.Manifest/VisualStudio.18.int.main.chman"
            (ConvertFrom-VsDropUri -Kind ChannelManifest -Uri $good -MajorVersion 18 -Channel int.main -Edition Enterprise).DropId |
                Should -BeExactly $DropId
            foreach ($bad in @(
                "$Base/VisualStudio.18.IntPreview.Manifest/VisualStudio.18.IntPreview.chman",
                "$Base/VisualStudio.17.int.main.Manifest/VisualStudio.17.int.main.chman",
                ($good -creplace 'int\.main', 'Int.Main'),
                ($good -creplace '^https://vsdrop\.microsoft\.com', 'https://vsdrop.microsoft.com.example.net'),
                ($good -creplace '^https', 'http'),
                "$good`?sig=1",
                $good.ToUpperInvariant()
            )) {
                { ConvertFrom-VsDropUri -Kind ChannelManifest -Uri $bad -MajorVersion 18 -Channel int.main -Edition Enterprise } |
                    Should -Throw
            }
            (ConvertFrom-VsDropUri -Kind Preinstall -Uri 'https://vsdrop.microsoft.com/file/v1/Products/DevDiv/Preinstall/main/16035525;Preinstall.exe').PreinstallBuild |
                Should -BeExactly '16035525'
            { ConvertFrom-VsDropUri -Kind Preinstall -Uri 'https://vsdrop.microsoft.com/file/v1/Products/DevDiv/Preinstall/main/0;Preinstall.exe' } |
                Should -Throw
        }
    }
}

Describe 'vsdrop requests' {
    BeforeAll {
        $script:fakeHandlerType = . ([scriptblock]::Create(@'
class AgencyFakeHttpHandler : System.Net.Http.HttpMessageHandler {
    [System.Collections.Generic.List[object]] $Seen = [System.Collections.Generic.List[object]]::new()
    [hashtable] $Routes

    AgencyFakeHttpHandler([hashtable] $routes) {
        $this.Routes = $routes
    }

    [System.Net.Http.HttpResponseMessage] Send([System.Net.Http.HttpRequestMessage] $request, [System.Threading.CancellationToken] $cancellationToken) {
        $authorization = ''
        if ($request.Headers.Authorization) {
            $authorization = $request.Headers.Authorization.ToString()
        }
        $this.Seen.Add([pscustomobject]@{ Uri = $request.RequestUri.AbsoluteUri; Authorization = $authorization })
        $route = $this.Routes[$request.RequestUri.AbsoluteUri]
        if (-not $route) {
            return [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::NotFound)
        }
        $response = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode] $route.Status)
        if ($route.Location) {
            $response.Headers.Location = [Uri]::new($route.Location, [UriKind]::RelativeOrAbsolute)
        }
        if ($null -ne $route.Body) {
            $response.Content = [System.Net.Http.ByteArrayContent]::new([System.Text.Encoding]::UTF8.GetBytes($route.Body))
        }
        return $response
    }

    [System.Threading.Tasks.Task[System.Net.Http.HttpResponseMessage]] SendAsync([System.Net.Http.HttpRequestMessage] $request, [System.Threading.CancellationToken] $cancellationToken) {
        return [System.Threading.Tasks.Task]::FromResult($this.Send($request, $cancellationToken))
    }
}
[AgencyFakeHttpHandler]
'@))
    }

    BeforeEach {
        $script:fakeHandler = $null
        Mock -ModuleName AzureDevVm New-VsDropHttpClient { [System.Net.Http.HttpClient]::new($script:fakeHandler) }
    }

    It 'sends the token to vsdrop but not to the locations it redirects to' {
        $script:fakeHandler = $script:fakeHandlerType::new(@{
            'https://vsdrop.microsoft.com/file/a;b.exe'             = @{ Status = 302; Location = '/file/moved' }
            'https://vsdrop.microsoft.com/file/moved'               = @{ Status = 307; Location = 'https://dropstore.blob.core.windows.net/c?sig=abc' }
            'https://dropstore.blob.core.windows.net/c?sig=abc'     = @{ Status = 200; Body = 'payload' }
        })
        $hash = InModuleScope AzureDevVm -Parameters @{ Token = $script:testToken } {
            param($Token)
            Get-RemoteFileSha256 -Uri 'https://vsdrop.microsoft.com/file/a;b.exe' -AccessToken $Token
        }
        $expected = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes('payload'))).ToLowerInvariant()
        $hash | Should -BeExactly $expected
        $script:fakeHandler.Seen.Uri | Should -Be @(
            'https://vsdrop.microsoft.com/file/a;b.exe',
            'https://vsdrop.microsoft.com/file/moved',
            'https://dropstore.blob.core.windows.net/c?sig=abc'
        )
        $script:fakeHandler.Seen.Authorization | Should -Be @("Bearer $($script:testToken)", "Bearer $($script:testToken)", '')
    }

    It 'refuses redirects to non-HTTPS locations' {
        $script:fakeHandler = $script:fakeHandlerType::new(@{
            'https://vsdrop.microsoft.com/file/a' = @{ Status = 302; Location = 'http://vsdrop.microsoft.com/file/a' }
        })
        { InModuleScope AzureDevVm { Test-RemoteFileAvailable -Uri 'https://vsdrop.microsoft.com/file/a' -AccessToken 'a.b.c' } } |
            Should -Throw '*non-HTTPS*'
        $script:fakeHandler.Seen.Count | Should -Be 1
    }

    It 'stops following redirect loops' {
        $script:fakeHandler = $script:fakeHandlerType::new(@{
            'https://vsdrop.microsoft.com/file/loop' = @{ Status = 302; Location = 'https://vsdrop.microsoft.com/file/loop' }
        })
        { InModuleScope AzureDevVm { Test-RemoteFileAvailable -Uri 'https://vsdrop.microsoft.com/file/loop' -AccessToken 'a.b.c' } } |
            Should -Throw '*Too many redirects*'
    }

    It 'explains rejected tokens without showing query strings' -ForEach @(
        @{ Status = 401; Expected = '*rejected the access token*az login --tenant 72f988bf-86f1-41af-91ab-2d7cd011db47*' }
        @{ Status = 403; Expected = '*may not read*' }
    ) {
        $script:fakeHandler = $script:fakeHandlerType::new(@{
            'https://vsdrop.microsoft.com/file/a?sig=hidden' = @{ Status = $Status }
        })
        $message = try {
            InModuleScope AzureDevVm { Test-RemoteFileAvailable -Uri 'https://vsdrop.microsoft.com/file/a?sig=hidden' -AccessToken 'a.b.c' }
        }
        catch {
            $_.Exception.Message
        }
        $message | Should -BeLike $Expected
        $message | Should -Not -Match 'sig=hidden'
    }

    It 'refuses files larger than the download limit' {
        $script:fakeHandler = $script:fakeHandlerType::new(@{
            'https://vsdrop.microsoft.com/file/big' = @{ Status = 200; Body = 'larger than four bytes' }
        })
        InModuleScope AzureDevVm {
            $limit = $script:MaxRemoteFileBytes
            try {
                $script:MaxRemoteFileBytes = 4
                { Get-RemoteFileSha256 -Uri 'https://vsdrop.microsoft.com/file/big' -AccessToken 'a.b.c' } | Should -Throw '*larger than*'
            }
            finally {
                $script:MaxRemoteFileBytes = $limit
            }
        }
    }

    It 'treats only vsdrop itself as a token audience: <Uri>' -ForEach @(
        @{ Uri = 'https://vsdrop.microsoft.com/file/a'; Expected = $true }
        @{ Uri = 'http://vsdrop.microsoft.com/file/a'; Expected = $false }
        @{ Uri = 'https://vsdrop.microsoft.com:8443/file/a'; Expected = $false }
        @{ Uri = 'https://user@vsdrop.microsoft.com/file/a'; Expected = $false }
        @{ Uri = 'https://vsdrop.microsoft.com.example.net/file/a'; Expected = $false }
        @{ Uri = 'https://dropstore.blob.core.windows.net/c'; Expected = $false }
    ) {
        InModuleScope AzureDevVm -Parameters @{ Uri = $Uri } { param($Uri) Test-VsDropAuthorizationTarget -Uri $Uri } |
            Should -Be $Expected
        $vsDropHost = 'vsdrop.microsoft.com'
        . ([scriptblock]::Create((Get-ScriptFunctionText -Path $script:downloaderPath -Name 'Test-VsDropAuthorizationTarget')))
        Test-VsDropAuthorizationTarget -Uri $Uri | Should -Be $Expected
    }
}

Describe 'Microsoft Entra access tokens' {
    BeforeEach {
        $script:tokenResponse = @{
            accessToken = $script:testToken
            expires_on  = [DateTimeOffset]::UtcNow.AddHours(1).ToUnixTimeSeconds()
            tokenType   = 'Bearer'
        }
        Mock -ModuleName AzureDevVm Invoke-AzCommand { $script:tokenResponse | ConvertTo-Json }
    }

    AfterEach {
        & (Get-Module AzureDevVm) { $script:RuntimeSecrets.Clear() }
    }

    It 'requests a vsdrop token for the Microsoft tenant and registers it for redaction' {
        $token = InModuleScope AzureDevVm { Get-EntraAccessToken -Resource $script:VsDropResource -TenantId $script:MicrosoftTenantId }
        $token | Should -BeExactly $script:testToken
        Should -Invoke -ModuleName AzureDevVm Invoke-AzCommand -Times 1 -Exactly -ParameterFilter {
            ($Arguments -join ' ') -ceq 'account get-access-token --resource https://microsoft.onmicrosoft.com/c7d9c532-1caa-435b-b505-59ee3c539f04 --tenant 72f988bf-86f1-41af-91ab-2d7cd011db47 --output json --only-show-errors'
        }
        (& (Get-Module AzureDevVm) { $script:RuntimeSecrets.ToArray() }) | Should -Contain $script:testToken
    }

    It 'refuses resources and tenants that are not allowlisted' {
        { InModuleScope AzureDevVm { Get-EntraAccessToken -Resource 'https://management.azure.com/' -TenantId $script:MicrosoftTenantId } } |
            Should -Throw '*allowlisted*'
        { InModuleScope AzureDevVm { Get-EntraAccessToken -Resource $script:VsDropResource -TenantId '11111111-1111-4111-8111-111111111111' } } |
            Should -Throw '*allowlisted*'
        Should -Invoke -ModuleName AzureDevVm Invoke-AzCommand -Times 0 -Exactly
    }

    It 'explains when Azure CLI is not consented for vsdrop' {
        Mock -ModuleName AzureDevVm Invoke-AzCommand { throw 'AADSTS65001: The user or administrator has not consented to use the application.' }
        { InModuleScope AzureDevVm { Get-EntraAccessToken -Resource $script:VsDropResource -TenantId $script:MicrosoftTenantId } } |
            Should -Throw '*AADSTS65001*Internal Visual Studio builds*README.md*'
    }

    It 'asks for a fresh sign-in when Azure CLI needs interaction' {
        Mock -ModuleName AzureDevVm Invoke-AzCommand { throw 'AADSTS50076: Due to a configuration change you must use multi-factor authentication.' }
        { InModuleScope AzureDevVm { Get-EntraAccessToken -Resource $script:VsDropResource -TenantId $script:MicrosoftTenantId } } |
            Should -Throw '*az login --tenant 72f988bf-86f1-41af-91ab-2d7cd011db47 --scope https://microsoft.onmicrosoft.com/c7d9c532-1caa-435b-b505-59ee3c539f04/.default*'
    }

    It 'rejects malformed tokens without echoing them' {
        $script:tokenResponse.accessToken = 'not a token value'
        $message = try {
            InModuleScope AzureDevVm { Get-EntraAccessToken -Resource $script:VsDropResource -TenantId $script:MicrosoftTenantId }
        }
        catch {
            $_.Exception.Message
        }
        $message | Should -Match 'unexpected format'
        $message | Should -Not -Match 'not a token value'
    }

    It 'rejects tokens that are about to expire and forgets them' {
        $script:tokenResponse.expires_on = [DateTimeOffset]::UtcNow.AddMinutes(1).ToUnixTimeSeconds()
        { InModuleScope AzureDevVm { Get-EntraAccessToken -Resource $script:VsDropResource -TenantId $script:MicrosoftTenantId } } |
            Should -Throw '*less than five minutes*'
        (& (Get-Module AzureDevVm) { $script:RuntimeSecrets.ToArray() }) | Should -Not -Contain $script:testToken
    }
}

Describe 'Internal Visual Studio plan' {
    BeforeEach {
        $config = Assert-Config -ConfigPath $script:internalExamplePath
        $plan = New-AzureDevVmPlan -Config $config -VisualStudioBuild (New-ResolvedBuild)
    }

    It 'downloads and verifies the build before installing it' {
        $steps = @($plan.commands.step)
        $download = [Array]::IndexOf($steps, 'Download the internal Visual Studio build')
        $download | Should -BeGreaterThan 0
        $download | Should -BeLessThan ([Array]::IndexOf($steps, 'Install the approved developer toolchain'))
        $plan.artifacts.path | Should -Be @(
            'scripts/Enable-InteractiveTestSession.ps1',
            'scripts/Get-InternalVisualStudioBuild.ps1',
            'scripts/Install-DeveloperToolchain.ps1'
        )

        $arguments = $plan.commands[$download].arguments
        $arguments[[Array]::IndexOf($arguments, '--script') + 1] |
            Should -BeExactly '__AGENCY_ARTIFACT__:scripts/Get-InternalVisualStudioBuild.ps1'
        $arguments | Should -Contain 'Channel=int.main'
        $arguments | Should -Contain "DropId=$($script:testDropId)"
        $arguments | Should -Contain ('BootstrapperSha256=' + 'b' * 64)
        $arguments | Should -Contain ('PreinstallSha256=' + 'c' * 64)

        $install = $plan.commands | Where-Object step -eq 'Install the approved developer toolchain'
        $install.arguments | Should -Contain 'VisualStudioSource=internal'
        $install.arguments | Should -Contain "DropCommit=$($script:testDropCommit)"
        $install.arguments | Should -Contain ('BootstrapperSha256=' + 'b' * 64)
    }

    It 'passes the access token only as a declared protected parameter' {
        $download = $plan.commands | Where-Object step -eq 'Download the internal Visual Studio build'
        $download.arguments[[Array]::IndexOf($download.arguments, '--protected-parameters') + 1] |
            Should -BeExactly 'AccessToken=__AGENCY_SECRET__:vsdrop-token'
        $download.command | Should -Match 'AccessToken=@<runtime-secret:vsdrop-token>'
        @($plan.commands | ForEach-Object { $_.arguments } | Where-Object { $_ -like '*AccessToken*' }).Count | Should -Be 1
        $secret = $plan.secrets | Where-Object name -eq 'vsdrop-token'
        $secret.kind | Should -Be 'entraAccessToken'
        $secret.resource | Should -Be 'https://microsoft.onmicrosoft.com/c7d9c532-1caa-435b-b505-59ee3c539f04'
        $secret.tenantId | Should -Be '72f988bf-86f1-41af-91ab-2d7cd011db47'
    }

    It 'binds the resolved build, not whether it was verified, into the approval hash' {
        (New-AzureDevVmPlan -Config $config -VisualStudioBuild (New-ResolvedBuild -DropId '00000000-0000-0000-0000-000000000000')).planHash |
            Should -Not -Be $plan.planHash
        (New-AzureDevVmPlan -Config $config -VisualStudioBuild (New-ResolvedBuild -Verified $false)).planHash |
            Should -Be $plan.planHash
    }

    It 'requires a resolved build that matches the configuration' {
        { New-AzureDevVmPlan -Config $config } | Should -Throw '*Resolve-VisualStudioBuild*'
        $other = New-ResolvedBuild
        $other.channel = 'IntPreview'
        { New-AzureDevVmPlan -Config $config -VisualStudioBuild $other } | Should -Throw '*does not match*'
        $public = Assert-Config -ConfigPath $script:examplePath
        { New-AzureDevVmPlan -Config $public -VisualStudioBuild (New-ResolvedBuild) } | Should -Throw '*public*'
    }

    It 'rebuilds download locations from validated components' {
        $bad = New-ResolvedBuild
        $bad.dropCommit = '../../../Other/Product'
        { New-AzureDevVmPlan -Config $config -VisualStudioBuild $bad } | Should -Throw
        $bad = New-ResolvedBuild
        $bad.preinstallSha256 = 'C' * 64
        { New-AzureDevVmPlan -Config $config -VisualStudioBuild $bad } | Should -Throw '*preinstallSha256*'
    }

    It 'warns about unsigned builds, Preinstall.exe, the token and unsupported SDKs' {
        $warnings = $plan.warnings -join "`n"
        $warnings | Should -Match 'not Authenticode-signed'
        $warnings | Should -Match 'Preinstall\.exe build 16035525 runs on the VM as SYSTEM'
        $warnings | Should -Match 'protected parameter'
        $warnings | Should -Not -Match 'offline plan'
        (New-AzureDevVmPlan -Config $config -VisualStudioBuild (New-ResolvedBuild -Verified $false)).warnings -join "`n" |
            Should -Match 'not checked against vsdrop'

        $config.toolchain.sdkPackages = @('Microsoft.DotNet.SDK.8', 'Microsoft.DotNet.SDK.10')
        (New-AzureDevVmPlan -Config $config -VisualStudioBuild (New-ResolvedBuild)).warnings -join "`n" |
            Should -Match 'Microsoft\.DotNet\.SDK\.8 reached end of support on 2026-11-10'
    }
}

Describe 'Internal Visual Studio apply' {
    BeforeEach {
        $config = Assert-Config -ConfigPath $script:internalExamplePath
        $plan = New-AzureDevVmPlan -Config $config -VisualStudioBuild (New-ResolvedBuild)
        $script:calls = [System.Collections.Generic.List[object]]::new()
        $script:tokenPath = $null
        $script:sentToken = $null
        $script:runCommandState = 'Succeeded'
        $script:runCommandExitCode = 0
        Mock -ModuleName AzureDevVm Get-EntraAccessToken { $script:testToken }
        Mock -ModuleName AzureDevVm Invoke-AzCommand {
            $script:calls.Add([string[]] $Arguments)
            $tokenArgument = @($Arguments | Where-Object { $_ -like 'AccessToken=@*' })
            if ($tokenArgument) {
                $script:tokenPath = $tokenArgument[0].Substring('AccessToken=@'.Length)
                $script:sentToken = Get-Content -LiteralPath $script:tokenPath -Raw
            }
            if (($Arguments[0..2] -join ' ') -eq 'vm run-command show') {
                return (@{
                    instanceView = @{
                        executionState = $script:runCommandState
                        exitCode       = $script:runCommandExitCode
                        error          = "vsdrop said $script:sentToken"
                    }
                } | ConvertTo-Json -Depth 5)
            }
            return ''
        }
    }

    It 'sends a fresh token through a private file and removes it afterwards' {
        Invoke-AzureDevVmPlan -Plan $plan -ExpectedPlanHash $plan.planHash | Out-Null
        $script:sentToken | Should -BeExactly $script:testToken
        $script:tokenPath | Should -Not -Exist
        Should -Invoke -ModuleName AzureDevVm Get-EntraAccessToken -Times 1 -Exactly -ParameterFilter {
            $Resource -ceq 'https://microsoft.onmicrosoft.com/c7d9c532-1caa-435b-b505-59ee3c539f04' -and
            $TenantId -ceq '72f988bf-86f1-41af-91ab-2d7cd011db47'
        }
        @($script:calls | Where-Object { ($_ -join ' ').Contains($script:testToken) }).Count | Should -Be 0
    }

    It 'redacts the token from Run Command failures and stops before installing' {
        $script:runCommandState = 'Failed'
        $script:runCommandExitCode = 1
        $message = try {
            Invoke-AzureDevVmPlan -Plan $plan -ExpectedPlanHash $plan.planHash | Out-Null
        }
        catch {
            $_.Exception.Message
        }
        $message | Should -Match "Download the internal Visual Studio build' failed"
        $message | Should -Match 'vsdrop said \[REDACTED\]'
        $message | Should -Not -Match ([regex]::Escape($script:testToken))
        @($script:calls | Where-Object { ($_[0..2] -join ' ') -eq 'vm run-command create' }).Count | Should -Be 1
        $script:tokenPath | Should -Not -Exist
    }
}

Describe 'VM-side internal Visual Studio download' {
    BeforeAll {
        $downloader = Get-Content -LiteralPath $script:downloaderPath -Raw
    }

    It 'builds the same vsdrop locations as the host and the installer' {
        Get-ScriptFunctionText -Path $script:installerPath -Name 'Get-InternalVisualStudioUri' |
            Should -BeExactly (Get-ScriptFunctionText -Path $script:downloaderPath -Name 'Get-InternalVisualStudioUri')
        $cases = foreach ($major in 17, 18) {
            foreach ($channel in 'int.main', 'IntPreview') {
                foreach ($edition in 'Enterprise', 'Professional', 'Community') {
                    [pscustomobject]@{ Major = $major; Channel = $channel; Edition = $edition }
                }
            }
        }
        $hostUris = InModuleScope AzureDevVm -Parameters @{ Cases = $cases; Commit = $script:testDropCommit; DropId = $script:testDropId } {
            param($Cases, $Commit, $DropId)
            foreach ($case in $Cases) {
                Get-InternalVisualStudioUri -MajorVersion $case.Major -Channel $case.Channel -Edition $case.Edition -DropCommit $Commit -DropId $DropId
            }
            Get-PreinstallUri -PreinstallBuild '16035525'
        }
        . ([scriptblock]::Create((Get-ScriptFunctionText -Path $script:downloaderPath -Name @('Get-InternalVisualStudioUri', 'Get-PreinstallUri'))))
        $vmUris = foreach ($case in $cases) {
            Get-InternalVisualStudioUri -MajorVersion $case.Major -Channel $case.Channel -Edition $case.Edition -DropCommit $script:testDropCommit -DropId $script:testDropId
        }
        $vmUris += Get-PreinstallUri -PreinstallBuild '16035525'
        ($vmUris | ConvertTo-Json) | Should -BeExactly ($hostUris | ConvertTo-Json)
    }

    It 'shares directory protection and hash checks with the installer' {
        $names = @('Assert-FileSha256', 'New-ProtectedDirectorySecurity', 'Initialize-ProtectedDirectory', 'New-ProtectedWorkDirectory')
        Get-ScriptFunctionText -Path $script:downloaderPath -Name $names |
            Should -BeExactly (Get-ScriptFunctionText -Path $script:installerPath -Name $names)
    }

    It 'rejects a downloaded file whose hash differs from the approved one' {
        . ([scriptblock]::Create((Get-ScriptFunctionText -Path $script:downloaderPath -Name 'Assert-FileSha256')))
        $file = Join-Path $TestDrive 'download.bin'
        [System.IO.File]::WriteAllText($file, 'payload')
        $actual = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant()
        { Assert-FileSha256 -Path $file -ExpectedSha256 $actual } | Should -Not -Throw
        { Assert-FileSha256 -Path $file -ExpectedSha256 ('0' * 64) } | Should -Throw '*does not match the approved*'
    }

    It 'checks hashes and forgets the token before running or staging anything' {
        $downloadBootstrapper = $downloader.IndexOf('Save-VsDropFile -Uri $uris.Bootstrapper')
        $clearToken = $downloader.IndexOf('$AccessToken = $null', $downloadBootstrapper)
        $verifyPreinstall = $downloader.IndexOf('Assert-FileSha256 -Path $preinstallPath')
        $verifyBootstrapper = $downloader.IndexOf('Assert-FileSha256 -Path $bootstrapperPath')
        $runPreinstall = $downloader.IndexOf('Invoke-Preinstall -Path $preinstallPath')
        $stage = $downloader.IndexOf('Move-Item -LiteralPath $bootstrapperPath')
        $downloadBootstrapper | Should -BeGreaterThan 0
        $downloadBootstrapper | Should -BeLessThan $clearToken
        $clearToken | Should -BeLessThan $verifyPreinstall
        $verifyPreinstall | Should -BeLessThan $runPreinstall
        $verifyBootstrapper | Should -BeLessThan $runPreinstall
        $runPreinstall | Should -BeLessThan $stage
    }

    It 'only sends the token in the vsdrop Authorization header' {
        ([regex]::Matches($downloader, "Headers\.Add\('Authorization'")).Count | Should -Be 1
        $downloader | Should -Match "if \(Test-VsDropAuthorizationTarget -Uri \`$current\) \{\s+\`$request\.Headers\.Add\('Authorization', 'Bearer ' \+ \`$AccessToken\)\s+\}"
        $tokenLines = $downloader -split "`r?`n" | Where-Object { $_ -match '\$AccessToken' }
        $tokenLines | Where-Object { $_ -match 'Write-|Out-File|Set-Content|Add-Content|Export-|"[^"]*\$AccessToken' } | Should -BeNullOrEmpty
    }

    It 'stops Preinstall.exe when it does not finish in time' {
        $downloader | Should -Match '\$preinstallTimeoutMinutes = 30'
        $downloader | Should -Match '\$preinstallSuccessExitCodes = @\(0, 3010\)'
        $downloader | Should -Match 'taskkill\.exe" /PID \$process\.Id /T /F'
    }

    It 'rejects <Case> before changing the VM' -ForEach @(
        @{ Case = 'a channel in the wrong case'; Name = 'Channel'; Value = 'Int.Main'; Expected = "*Unsupported Channel 'Int.Main'*" }
        @{ Case = 'an uppercase drop id'; Name = 'DropId'; Value = 'EF1DC867-4161-A54B-E605-3B8A94809892'; Expected = '*Invalid DropId*' }
        @{ Case = 'a malformed token'; Name = 'AccessToken'; Value = 'secret token value'; Expected = '*not a well-formed access token*' }
    ) {
        $programData = Join-Path $TestDrive ('programdata-' + [Guid]::NewGuid().ToString('n'))
        New-Item -ItemType Directory -Path $programData | Out-Null
        $parameters = @{
            MajorVersion       = '18'
            Channel            = 'int.main'
            Edition            = 'Enterprise'
            DropCommit         = $script:testDropCommit
            DropId             = $script:testDropId
            BootstrapperSha256 = 'b' * 64
            PreinstallBuild    = '16035525'
            PreinstallSha256   = 'c' * 64
            AccessToken        = $script:testToken
        }
        $parameters[$Name] = $Value
        $message = Invoke-WindowsPowerShellScript -Path $script:downloaderPath -ProgramData $programData -Parameters $parameters
        $message | Should -BeLike $Expected
        $message | Should -Not -Match 'secret token value'
        $message | Should -Not -Match ([regex]::Escape($script:testToken))
        @(Get-ChildItem -LiteralPath $programData -Force).Count | Should -Be 0
    } -Skip:(-not $IsWindows)
}

Describe 'Interactive test session configuration' {
    It 'accepts an enabled or disabled session' {
        (Assert-Config -ConfigPath (New-SessionConfigFile -Name 'session.json')).interactiveTestSession.username |
            Should -BeExactly 'pwtester'
        (Assert-Config -ConfigPath (New-SessionConfigFile -Name 'session-off.json' -Enabled $false)).interactiveTestSession.enabled |
            Should -BeFalse
    }

    It 'rejects <Case>' -ForEach @(
        @{ Case = 'an upper-case user name'; Session = @{ enabled = $true; username = 'PwTester' }; Expected = '*schema*' }
        @{ Case = 'a user name that is too short'; Session = @{ enabled = $true; username = 'pw' }; Expected = '*schema*' }
        @{ Case = 'a user name longer than Windows allows'; Session = @{ enabled = $true; username = 'p' * 21 }; Expected = '*schema*' }
        @{ Case = 'a user name starting with a digit'; Session = @{ enabled = $true; username = '1tester' }; Expected = '*schema*' }
        @{ Case = 'a missing user name'; Session = @{ enabled = $true }; Expected = '*schema*' }
        @{ Case = 'unknown settings'; Session = @{ enabled = $true; username = 'pwtester'; groups = 'Administrators' }; Expected = '*schema*' }
        @{ Case = 'the bootstrap administrator'; Session = @{ enabled = $true; username = 'vmbootstrap' }; Expected = '*must differ from vm.adminUsername*' }
        @{ Case = 'a name Azure reserves'; Session = @{ enabled = $true; username = 'guest' }; Expected = "*'guest' is reserved*" }
        @{ Case = 'a built-in Windows account'; Session = @{ enabled = $true; username = 'defaultaccount' }; Expected = "*'defaultaccount' is reserved*" }
    ) {
        $path = New-TestConfigFile -Name 'invalid-session.json' -Mutate {
            param($c) $c | Add-Member -NotePropertyName interactiveTestSession -NotePropertyValue ([pscustomobject] $Session)
        }
        { Assert-Config -ConfigPath $path } | Should -Throw $Expected
    }
}

Describe 'Interactive test session plan' {
    BeforeAll {
        $config = Assert-Config -ConfigPath (New-SessionConfigFile -Name 'session.json')
        $plan = New-AzureDevVmPlan -Config $config
        $basePlan = New-AzureDevVmPlan -Config (Assert-Config -ConfigPath $script:examplePath)

        function Get-RunCommandParameter {
            param([Parameter(Mandatory)] $Command)
            $start = [Array]::IndexOf($Command.arguments, '--parameters') + 1
            $end = [Array]::IndexOf($Command.arguments, '--timeout-in-seconds')
            return $Command.arguments[$start..($end - 1)]
        }
    }

    It 'configures, restarts and verifies the session after installing the toolchain' {
        $steps = @($plan.commands.step)
        $steps[-4..-1] | Should -Be @(
            'Install the approved developer toolchain',
            'Configure the interactive test session',
            'Restart the VM to sign in the test user',
            'Verify the interactive test session'
        )
        $configure, $restart, $verify = $plan.commands[-3..-1]
        $configure.kind | Should -BeExactly 'runCommand'
        $configure.arguments | Should -Contain 'agency-config-session'
        $configure.arguments | Should -Contain '__AGENCY_ARTIFACT__:scripts/Enable-InteractiveTestSession.ps1'
        $configure.arguments | Should -Not -Contain '--protected-parameters'
        Get-RunCommandParameter $configure | Should -Be @('Mode=Configure', 'Username=pwtester')
        $restart.kind | Should -BeExactly 'az'
        $restart.arguments | Should -Be @(
            'vm', 'restart',
            '--resource-group', $config.azure.resourceGroupName,
            '--name', $config.vm.name,
            '--only-show-errors'
        )
        $verify.kind | Should -BeExactly 'runCommand'
        $verify.arguments | Should -Contain 'agency-verify-session'
        Get-RunCommandParameter $verify | Should -Be @('Mode=Verify', 'Username=pwtester')
        @($plan.artifacts | Where-Object path -eq 'scripts/Enable-InteractiveTestSession.ps1').Count | Should -Be 1
    }

    It 'adds nothing when the session is absent or disabled' {
        $disabled = New-AzureDevVmPlan -Config (Assert-Config -ConfigPath (New-SessionConfigFile -Name 'session-off.json' -Enabled $false))
        $disabled.planHash | Should -Be $basePlan.planHash
        $basePlan.commands.step | Should -Not -Contain 'Restart the VM to sign in the test user'
        $basePlan.artifacts.path | Should -Not -Contain 'scripts/Enable-InteractiveTestSession.ps1'
        $basePlan.warnings | Should -Not -Match 'LSA secret'
        $plan.planHash | Should -Not -Be $basePlan.planHash
    }

    It 'binds the test user into the approval hash' {
        $other = New-AzureDevVmPlan -Config (Assert-Config -ConfigPath (New-SessionConfigFile -Name 'session-other.json' -Username 'uitester'))
        $other.planHash | Should -Not -Be $plan.planHash
    }

    It 'warns that Windows 11 gives up the test desktop to remote sign-ins' {
        $warnings = $plan.warnings -join "`n"
        $warnings | Should -Match 'Windows 11 allows one interactive session'
        $warnings | Should -Match 'LSA secret DefaultPassword, which VM administrators can read'
        $warnings | Should -Match 'Group Policy or Intune'
        $server = New-AzureDevVmPlan -Config (Assert-Config -ConfigPath (New-SessionConfigFile -Name 'session-server.json' `
            -Image 'MicrosoftWindowsServer:WindowsServer:2025-datacenter-azure-edition:latest'))
        $serverWarnings = $server.warnings -join "`n"
        $serverWarnings | Should -Not -Match 'Windows 11'
        $serverWarnings | Should -Match 'LSA secret'
    }
}

Describe 'Interactive test session preflight' {
    BeforeEach {
        $script:requiredActions = [System.Collections.Generic.List[string]]::new()
        Mock -ModuleName AzureDevVm Select-ConfiguredSubscription { }
        Mock -ModuleName AzureDevVm Assert-AzureActionsAllowed { $RequiredActions | ForEach-Object { $script:requiredActions.Add($_) } }
        Mock -ModuleName AzureDevVm Invoke-AzCommand {
            switch (($Arguments[0..1]) -join ' ') {
                'vm list-skus' {
                    return (ConvertTo-Json -Depth 5 -InputObject @(@{
                        name         = $Arguments[[Array]::IndexOf($Arguments, '--size') + 1]
                        family       = 'standardDSv5Family'
                        restrictions = @()
                        capabilities = @(@{ name = 'vCPUs'; value = '8' })
                    }))
                }
                'vm list-usage' { return '[]' }
                'provider show' { return 'Registered' }
                default { return $null }
            }
        }
    }

    It 'requires permission to restart the VM only when the session is enabled' {
        Invoke-AzurePreflight -Config (Assert-Config -ConfigPath (New-SessionConfigFile -Name 'session.json'))
        $script:requiredActions | Should -Contain 'Microsoft.Compute/virtualMachines/restart/action'
        $script:requiredActions.Clear()
        Invoke-AzurePreflight -Config (Assert-Config -ConfigPath $script:examplePath)
        $script:requiredActions | Should -Contain 'Microsoft.Compute/virtualMachines/runCommands/write'
        $script:requiredActions | Should -Not -Contain 'Microsoft.Compute/virtualMachines/restart/action'
    }
}

Describe 'Interactive test session apply' {
    BeforeEach {
        $config = Assert-Config -ConfigPath (New-SessionConfigFile -Name 'session.json')
        $plan = New-AzureDevVmPlan -Config $config
        $script:calls = [System.Collections.Generic.List[string]]::new()
        $script:failingRunCommand = $null
        Mock -ModuleName AzureDevVm Invoke-AzCommand {
            $verb = $Arguments[0..2] -join ' '
            $name = if ($Arguments -contains '--run-command-name') {
                $Arguments[[Array]::IndexOf($Arguments, '--run-command-name') + 1]
            }
            $script:calls.Add((@($verb, $name) | Where-Object { $_ }) -join ' ')
            if ($verb -eq 'vm run-command show') {
                $failed = $name -eq $script:failingRunCommand
                return (@{
                    instanceView = @{
                        executionState = if ($failed) { 'Failed' } else { 'Succeeded' }
                        exitCode       = if ($failed) { 1 } else { 0 }
                        output         = if ($failed) { '' } else { 'AGENCY_SESSION user=pwtester state=active' }
                    }
                } | ConvertTo-Json -Depth 5)
            }
            return ''
        }
    }

    It 'restarts the VM between configuring and verifying the session' {
        Invoke-AzureDevVmPlan -Plan $plan -ExpectedPlanHash $plan.planHash | Should -Contain 'Verify the interactive test session'
        $configure = $script:calls.IndexOf('vm run-command create agency-config-session')
        $restart = $script:calls.IndexOf('vm restart --resource-group')
        $verify = $script:calls.IndexOf('vm run-command create agency-verify-session')
        $configure | Should -BeGreaterThan $script:calls.IndexOf('vm run-command create agency-install-toolchain')
        $restart | Should -BeGreaterThan $configure
        $verify | Should -BeGreaterThan $restart
    }

    It 'stops before restarting when <Step> fails' -ForEach @(
        @{ Step = 'Install the approved developer toolchain'; RunCommand = 'agency-install-toolchain' }
        @{ Step = 'Configure the interactive test session'; RunCommand = 'agency-config-session' }
    ) {
        $script:failingRunCommand = $RunCommand
        { Invoke-AzureDevVmPlan -Plan $plan -ExpectedPlanHash $plan.planHash } | Should -Throw "*Step '$Step' failed*"
        $script:calls | Should -Not -Contain 'vm restart --resource-group'
        $script:calls | Should -Not -Contain 'vm run-command create agency-verify-session'
        $script:calls | Should -Contain "vm run-command delete $RunCommand"
    }

    It 'fails apply when the test desktop does not start' {
        $script:failingRunCommand = 'agency-verify-session'
        { Invoke-AzureDevVmPlan -Plan $plan -ExpectedPlanHash $plan.planHash } |
            Should -Throw "*Step 'Verify the interactive test session' failed*"
        $script:calls | Should -Contain 'vm restart --resource-group'
    }
}

Describe 'VM-side interactive test session' {
    BeforeAll {
        $sessionScript = Get-Content -LiteralPath $script:sessionScriptPath -Raw
        $sessionAst = [System.Management.Automation.Language.Parser]::ParseFile($script:sessionScriptPath, [ref] $null, [ref] $null)

        function Get-ScriptAssignmentValue {
            param([Parameter(Mandatory)][string] $Variable)
            $assignment = $sessionAst.Find({
                param($node)
                $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
                $node.Left.Extent.Text -ceq $Variable
            }, $false)
            return $assignment.Right
        }
    }

    It 'validates the same user names as the host' {
        $vmNames = & ([scriptblock]::Create((Get-ScriptAssignmentValue '$reservedNames').Extent.Text))
        $hostNames = InModuleScope AzureDevVm { $script:ReservedAdminNames + $script:BuiltInLocalAccountNames }
        ($vmNames | Sort-Object) -join ',' | Should -BeExactly (($hostNames | Sort-Object) -join ',')
        $schema = Get-Content -LiteralPath (Join-Path $script:root '.agency\azure-dev-vm.schema.json') -Raw | ConvertFrom-Json
        $pattern = $schema.properties.interactiveTestSession.properties.username.pattern
        $sessionScript | Should -Match ([regex]::Escape("`$Username -cnotmatch '$pattern'"))
    }

    It 'never writes the password to the registry, files or output' {
        $code = $sessionScript -split "`r?`n" | Where-Object { $_ -notmatch '^\s*(#|//)' }
        $defaultPasswordLines = @($code | Where-Object { $_ -match 'DefaultPassword' } | ForEach-Object Trim)
        $defaultPasswordLines | Should -Be @(
            "[AgencyInteractiveSession.LsaSecret]::Store('DefaultPassword', `$pointer, `$password.Length)",
            "Remove-MachineRegistryValue -SubKey `$winlogon -Name 'DefaultPassword'"
        )
        $code | Where-Object { $_ -match '\$password\b' } |
            Where-Object { $_ -match 'Write-|Out-File|Set-Content|Add-Content|ConvertFrom-SecureString|PtrToString|NetworkCredential|"[^"]*\$password\b' } |
            Should -BeNullOrEmpty
        $sessionScript | Should -Match 'ZeroFreeGlobalAllocUnicode\(\$pointer\)'
    }

    It 'validates input, requires SYSTEM and checks refusals before changing the VM' {
        $systemCheck = $sessionScript.IndexOf('.IsSystem)')
        $systemCheck | Should -BeGreaterThan $sessionScript.IndexOf('$Username -cnotmatch')
        foreach ($change in @(
            'Add-Type -TypeDefinition',
            'New-LocalUser -Name',
            'Set-LocalUser -Name',
            'Add-LocalGroupMember',
            'Set-MachineRegistryValue -SubKey $winlogon',
            "Invoke-PowerCfg -Arguments @('/change'"
        )) {
            $sessionScript.IndexOf($change) | Should -BeGreaterThan $systemCheck -Because $change
        }
        $createAccount = $sessionScript.IndexOf('$password = New-RandomPassword')
        $sessionScript.LastIndexOf('Assert-TestAccount -Account $existing[0]') | Should -BeLessThan $createAccount
        $sessionScript.IndexOf("@('legalnoticecaption', 'legalnoticetext')") | Should -BeLessThan $createAccount
    }

    It 'generates long random passwords that meet Windows complexity rules' {
        . ([scriptblock]::Create((Get-ScriptFunctionText -Path $script:sessionScriptPath -Name @('Get-RandomIndex', 'Test-CharactersContain', 'New-RandomPassword'))))
        $passwordLength = 32
        $Username = 'abc'
        $passwords = foreach ($attempt in 1..40) {
            $secure = New-RandomPassword
            $secure.IsReadOnly() | Should -BeTrue
            [System.Net.NetworkCredential]::new('', $secure).Password
        }
        foreach ($password in $passwords) {
            $password.Length | Should -Be 32
            $password | Should -MatchExactly '[A-Z]'
            $password | Should -MatchExactly '[a-z]'
            $password | Should -Match '[0-9]'
            $password | Should -Match '[^A-Za-z0-9]'
            $password | Should -Not -Match 'abc'
        }
        @($passwords | Sort-Object -Unique).Count | Should -Be 40
        Test-CharactersContain -Characters 'xxABcxx'.ToCharArray() -Value 'abc' | Should -BeTrue
        Test-CharactersContain -Characters 'xxabxcx'.ToCharArray() -Value 'abc' | Should -BeFalse
    }

    It 'compiles its LSA and console session helpers in Windows PowerShell' {
        $sourcePath = Join-Path $TestDrive 'native.cs'
        Set-Content -LiteralPath $sourcePath -Value (Get-ScriptAssignmentValue '$nativeSource').Expression.Value
        $probe = @"
Add-Type -TypeDefinition ([IO.File]::ReadAllText('$sourcePath'))
`$store = [AgencyInteractiveSession.LsaSecret].GetMethod('Store')
`$session = [AgencyInteractiveSession.ConsoleSession]::WTSGetActiveConsoleSessionId()
try { [AgencyInteractiveSession.LsaSecret]::Store('DefaultPassword', [IntPtr]::Zero, 0); `$guard = 'none' }
catch { `$guard = `$_.Exception.InnerException.GetType().Name }
(@(`$store.GetParameters() | ForEach-Object { `$_.ParameterType.Name }) -join ',') + '|' + (`$session -is [uint32]) + '|' + `$guard
"@
        $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($probe))
        $result = (powershell.exe -NoProfile -NonInteractive -EncodedCommand $encoded) -join "`n"
        $result | Should -BeExactly 'String,IntPtr,Int32|True|ArgumentOutOfRangeException'
    } -Skip:(-not $IsWindows)

    It 'rejects <Case> before changing the VM' -ForEach @(
        @{ Case = 'a mode in the wrong case'; Parameters = @{ Mode = 'configure'; Username = 'pwtester' }; Expected = "*Unsupported Mode 'configure'*" }
        @{ Case = 'an upper-case user name'; Parameters = @{ Mode = 'Configure'; Username = 'PwTester' }; Expected = "*Invalid Username 'PwTester'*" }
        @{ Case = 'a reserved user name'; Parameters = @{ Mode = 'Configure'; Username = 'administrator' }; Expected = "*'administrator' is reserved*" }
        @{ Case = 'a caller other than SYSTEM'; Parameters = @{ Mode = 'Configure'; Username = 'pwtester' }; Expected = '*must run as SYSTEM*' }
    ) {
        $programData = Join-Path $TestDrive ('programdata-' + [Guid]::NewGuid().ToString('n'))
        New-Item -ItemType Directory -Path $programData | Out-Null
        Invoke-WindowsPowerShellScript -Path $script:sessionScriptPath -ProgramData $programData -Parameters $Parameters |
            Should -BeLike $Expected
    } -Skip:(-not $IsWindows)
}

Describe 'Evidence configuration' {
    It 'accepts the checked-in internal example' {
        $config = Assert-Config -ConfigPath $script:internalExamplePath
        $config.evidence.containerName | Should -BeExactly 'playwright-evidence'
    }

    It 'requires an enabled interactive test session' {
        $disabled = New-TestConfigFile -Name 'evidence-session-disabled.json' -BasePath $script:internalExamplePath -Mutate {
            param($c) $c.interactiveTestSession.enabled = $false
        }
        { Assert-Config -ConfigPath $disabled } | Should -Throw '*requires an enabled interactiveTestSession*'
        $removed = New-TestConfigFile -Name 'evidence-session-removed.json' -BasePath $script:internalExamplePath -Mutate {
            param($c) $c.PSObject.Properties.Remove('interactiveTestSession')
        }
        { Assert-Config -ConfigPath $removed } | Should -Throw '*requires an enabled interactiveTestSession*'
    }

    It 'rejects container names with consecutive hyphens' {
        $path = New-TestConfigFile -Name 'evidence-hyphens.json' -BasePath $script:internalExamplePath -Mutate {
            param($c) $c.evidence.containerName = 'play--evidence'
        }
        { Assert-Config -ConfigPath $path } | Should -Throw '*consecutive hyphens*'
    }

    It 'rejects an identity that is not a user-assigned managed identity' {
        $path = New-TestConfigFile -Name 'evidence-identity.json' -BasePath $script:internalExamplePath -Mutate {
            param($c) $c.evidence.identityResourceId = '/subscriptions/22222222-2222-4222-8222-222222222222/resourceGroups/rg-devvm-intvs-example/providers/Microsoft.Compute/virtualMachines/devvm-intvs'
        }
        { Assert-Config -ConfigPath $path } | Should -Throw
    }

    It 'assigns the evidence identity next to the system identity and warns about it' {
        $config = Assert-Config -ConfigPath $script:internalExamplePath
        $plan = New-AzureDevVmPlan -Config $config -VisualStudioBuild (New-ResolvedBuild)
        $vmCommand = $plan.commands | Where-Object step -eq 'Create private Windows VM'
        $index = [Array]::IndexOf($vmCommand.arguments, '--assign-identity')
        $vmCommand.arguments[($index + 1)..($index + 2)] | Should -Be @('[system]', $script:identityId)
        ($plan.warnings -join "`n") | Should -Match 'instance metadata service'

        $config.PSObject.Properties.Remove('evidence')
        $withoutEvidence = New-AzureDevVmPlan -Config $config -VisualStudioBuild (New-ResolvedBuild)
        $withoutEvidence.planHash | Should -Not -Be $plan.planHash
        $vmWithout = $withoutEvidence.commands | Where-Object step -eq 'Create private Windows VM'
        $vmWithout.arguments | Should -Not -Contain $script:identityId
        $vmWithout.arguments[[Array]::IndexOf($vmWithout.arguments, '--assign-identity') + 1] | Should -BeExactly '[system]'
        ($withoutEvidence.warnings -join "`n") | Should -Not -Match 'instance metadata service'
    }
}

Describe 'Evidence access checks' {
    BeforeAll {
        $script:evidenceTarget = [pscustomobject]@{
            StorageAccountId = $script:storageAccountId
            StorageAccount   = 'stdevvmevidence'
            Container        = 'playwright-evidence'
            ContainerScope   = $script:containerScope
            IdentityId       = $script:identityId
            IdentityName     = 'id-devvm-evidence'
        }
        $script:principalId = '44444444-4444-4444-8444-444444444444'
        $script:roleDefinitionBase = '/subscriptions/22222222-2222-4222-8222-222222222222/providers/Microsoft.Authorization/roleDefinitions/'

        function New-RoleAssignment {
            param(
                [Parameter(Mandatory)][string] $Scope,
                [string] $RoleId = 'ba92f5b4-2d11-453d-a403-e96b0029c9fe',
                [string] $PrincipalId = $script:principalId
            )
            @{ properties = @{ principalId = $PrincipalId; roleDefinitionId = $script:roleDefinitionBase + $RoleId; scope = $Scope } }
        }

        function Invoke-EvidenceIdentityAccessCheck {
            InModuleScope AzureDevVm -Parameters @{ Target = $script:evidenceTarget; PrincipalId = $script:principalId } {
                param($Target, $PrincipalId)
                Assert-EvidenceIdentityAccess -EvidenceTarget $Target -PrincipalId $PrincipalId
            }
        }
    }

    BeforeEach {
        $script:azResponse = @{ value = @() }
        $script:restUrls = [System.Collections.Generic.List[string]]::new()
        Mock -ModuleName AzureDevVm Invoke-AzCommand {
            $script:restUrls.Add($Arguments[[Array]::IndexOf($Arguments, '--url') + 1])
            ConvertTo-Json -Depth 6 -InputObject $script:azResponse
        }
    }

    It 'matches role assignment scopes by whole path segments' {
        $covered = @(
            '/',
            $script:evidenceGroupId,
            $script:storageAccountId,
            "$($script:storageAccountId)/",
            $script:containerScope,
            $script:containerScope.ToUpperInvariant()
        )
        $notCovered = @(
            "$($script:storageAccountId)2",
            $script:storageAccountId.Substring(0, $script:storageAccountId.Length - 3),
            "$($script:storageAccountId)/blobServices/default/containers/playwright-evidence-old",
            "$($script:containerScope)/blobs/run"
        )
        InModuleScope AzureDevVm -Parameters @{ Covered = $covered; NotCovered = $notCovered; Target = $script:containerScope } {
            param($Covered, $NotCovered, $Target)
            foreach ($scope in $Covered) {
                Test-ScopeCovers -AssignmentScope $scope -TargetScope $Target | Should -BeTrue -Because $scope
            }
            foreach ($scope in $NotCovered) {
                Test-ScopeCovers -AssignmentScope $scope -TargetScope $Target | Should -BeFalse -Because $scope
            }
        }
    }

    It 'accepts a blob data writer role of the identity at or above the container' {
        foreach ($assignment in @(
                (New-RoleAssignment -Scope $script:containerScope),
                (New-RoleAssignment -Scope $script:storageAccountId -RoleId 'b7e6dc6d-f1e8-4753-8033-0f276bb0955b'),
                (New-RoleAssignment -Scope $script:evidenceGroupId)
            )) {
            $script:azResponse = @{ value = @((New-RoleAssignment -Scope $script:containerScope -PrincipalId '55555555-5555-4555-8555-555555555555'), $assignment) }
            Invoke-EvidenceIdentityAccessCheck
        }
        $filter = [Uri]::EscapeDataString("principalId eq '$($script:principalId)'")
        $script:restUrls[0] |
            Should -BeExactly "https://management.azure.com$($script:containerScope)/providers/Microsoft.Authorization/roleAssignments?api-version=2022-04-01&`$filter=$filter"
    }

    It 'rejects assignments that do not let the identity write to the container' {
        foreach ($assignment in @(
                (New-RoleAssignment -Scope $script:containerScope -RoleId 'acdd72a7-3385-48ef-bd42-f606fba81ae7'),
                (New-RoleAssignment -Scope $script:containerScope -RoleId '2a2b9908-6ea1-4ae2-8e65-a410df84e7d1'),
                (New-RoleAssignment -Scope "$($script:storageAccountId)/blobServices/default/containers/other"),
                (New-RoleAssignment -Scope "$($script:storageAccountId)2"),
                (New-RoleAssignment -Scope $script:containerScope -PrincipalId '55555555-5555-4555-8555-555555555555')
            )) {
            $script:azResponse = @{ value = @($assignment) }
            { Invoke-EvidenceIdentityAccessCheck } |
                Should -Throw "*Managed identity 'id-devvm-evidence' has no Storage Blob Data Contributor role assignment on container 'playwright-evidence'*"
        }
    }

    It 'grants data actions only through dataActions' {
        $dataAction = 'Microsoft.Storage/storageAccounts/blobServices/containers/blobs/read'
        $check = {
            InModuleScope AzureDevVm -Parameters @{ Scope = $script:containerScope; DataAction = $dataAction } {
                param($Scope, $DataAction)
                Assert-AzureActionsAllowed -Scope $Scope -RequiredActions @() -RequiredDataActions @($DataAction)
            }
        }
        $script:azResponse = @{ value = @(@{ actions = @('*'); notActions = @(); dataActions = @(); notDataActions = @() }) }
        $check | Should -Throw "*does not have the data action '$dataAction' at scope '$($script:containerScope)'*"
        $script:azResponse = @{ value = @(@{ actions = @(); notActions = @(); dataActions = @('Microsoft.Storage/storageAccounts/blobServices/containers/blobs/*'); notDataActions = @($dataAction) }) }
        $check | Should -Throw '*does not have the data action*'
        $script:azResponse = @{ value = @(@{ actions = @(); notActions = @(); dataActions = @('Microsoft.Storage/storageAccounts/blobServices/*'); notDataActions = @() }) }
        $check | Should -Not -Throw
    }

    It 'checks the evidence identity and container during provisioning preflight' {
        $script:actionScopes = [System.Collections.Generic.List[string]]::new()
        Mock -ModuleName AzureDevVm Select-ConfiguredSubscription { }
        Mock -ModuleName AzureDevVm Assert-EvidenceTarget { }
        Mock -ModuleName AzureDevVm Assert-AzureActionsAllowed { $script:actionScopes.Add("$Scope|$($RequiredActions -join ',')") }
        Mock -ModuleName AzureDevVm Invoke-AzCommand {
            switch (($Arguments[0..1]) -join ' ') {
                'vm list-skus' {
                    return (ConvertTo-Json -Depth 5 -InputObject @(@{
                        name         = $Arguments[[Array]::IndexOf($Arguments, '--size') + 1]
                        family       = 'standardDSv5Family'
                        restrictions = @()
                        capabilities = @(@{ name = 'vCPUs'; value = '8' })
                    }))
                }
                'vm list-usage' { return '[]' }
                'provider show' { return 'Registered' }
                default { return $null }
            }
        }

        Invoke-AzurePreflight -Config (Assert-Config -ConfigPath $script:internalExamplePath)
        $script:actionScopes | Should -Contain "$($script:identityId)|Microsoft.ManagedIdentity/userAssignedIdentities/assign/action"
        Should -Invoke -ModuleName AzureDevVm Assert-EvidenceTarget -Times 1 -Exactly -ParameterFilter {
            $EvidenceTarget.ContainerScope -ceq $script:containerScope -and $EvidenceTarget.IdentityName -ceq 'id-devvm-evidence'
        }

        $script:actionScopes.Clear()
        Invoke-AzurePreflight -Config (Assert-Config -ConfigPath (New-SessionConfigFile -Name 'session-no-evidence.json'))
        $script:actionScopes | Where-Object { $_ -like '*assign/action*' } | Should -BeNullOrEmpty
        Should -Invoke -ModuleName AzureDevVm Assert-EvidenceTarget -Times 1 -Exactly
    }
}

Describe 'Azure DevOps access tokens' {
    BeforeEach {
        $script:tokenResponse = @{
            accessToken = $script:testToken
            expires_on  = [DateTimeOffset]::UtcNow.AddHours(1).ToUnixTimeSeconds()
            tokenType   = 'Bearer'
        }
        Mock -ModuleName AzureDevVm Invoke-AzCommand { $script:tokenResponse | ConvertTo-Json }
    }

    AfterEach {
        & (Get-Module AzureDevVm) { $script:RuntimeSecrets.Clear() }
    }

    It 'requests an Azure DevOps token in the tenant of the source' {
        $token = InModuleScope AzureDevVm { Get-EntraAccessToken -Resource $script:AzureDevOpsResource -TenantId '11111111-1111-4111-8111-111111111111' }
        $token | Should -BeExactly $script:testToken
        Should -Invoke -ModuleName AzureDevVm Invoke-AzCommand -Times 1 -Exactly -ParameterFilter {
            ($Arguments -join ' ') -ceq 'account get-access-token --resource 499b84ac-1321-427f-aa17-267ca6975798 --tenant 11111111-1111-4111-8111-111111111111 --output json --only-show-errors'
        }
        (& (Get-Module AzureDevVm) { $script:RuntimeSecrets.ToArray() }) | Should -Contain $script:testToken
    }

    It 'refuses tenants that are not IDs and other spellings of the resource' {
        { InModuleScope AzureDevVm { Get-EntraAccessToken -Resource $script:AzureDevOpsResource -TenantId 'contoso.onmicrosoft.com' } } |
            Should -Throw '*allowlisted*'
        { InModuleScope AzureDevVm { Get-EntraAccessToken -Resource $script:AzureDevOpsResource.ToUpperInvariant() -TenantId '11111111-1111-4111-8111-111111111111' } } |
            Should -Throw '*allowlisted*'
        { InModuleScope AzureDevVm { Get-EntraAccessToken -Resource "$($script:AzureDevOpsResource)/.default" -TenantId '11111111-1111-4111-8111-111111111111' } } |
            Should -Throw '*allowlisted*'
        Should -Invoke -ModuleName AzureDevVm Invoke-AzCommand -Times 0 -Exactly
    }

    It 'explains when Azure CLI is not consented for Azure DevOps' {
        Mock -ModuleName AzureDevVm Invoke-AzCommand { throw 'AADSTS65001: The user or administrator has not consented to use the application.' }
        { InModuleScope AzureDevVm { Get-EntraAccessToken -Resource $script:AzureDevOpsResource -TenantId '11111111-1111-4111-8111-111111111111' } } |
            Should -Throw '*AADSTS65001*Headed test runs*README.md*'
    }
}

Describe 'Test run configuration' {
    It 'accepts the checked-in example' {
        $config = Assert-TestRunConfig -ConfigPath $script:testRunExamplePath
        $config.source.ref.commit | Should -BeExactly $script:testCommit
        $config.test.browser | Should -BeExactly 'msedge'
    }

    It 'accepts the branch <Branch>' -ForEach @(
        @{ Branch = 'main' }
        @{ Branch = 'users/alice/feature-1' }
        @{ Branch = 'release/1.2' }
    ) {
        $path = New-TestConfigFile -Name 'test-run-branch.json' -BasePath $script:testRunExamplePath -Mutate {
            param($c) $c.source.ref = [pscustomobject]@{ branch = $Branch }
        }.GetNewClosure()
        (Assert-TestRunConfig -ConfigPath $path).source.ref.branch | Should -BeExactly $Branch
    }

    It 'rejects the path <Value> in <Property>' -ForEach @(
        @{ Property = 'projectPath'; Value = 'tests/../WebApp.UITests.csproj' }
        @{ Property = 'projectPath'; Value = 'tests/./WebApp.UITests.csproj' }
        @{ Property = 'settingsPath'; Value = 'tests/../headed.runsettings' }
    ) {
        $path = New-TestConfigFile -Name 'test-run-path.json' -BasePath $script:testRunExamplePath -Mutate {
            param($c) $c.test.$Property = $Value
        }.GetNewClosure()
        { Assert-TestRunConfig -ConfigPath $path } | Should -Throw "*test.$Property '$Value' may not contain '.' or '..' segments*"
    }

    It 'rejects the branch <Branch>' -ForEach @(
        @{ Branch = '/main' }
        @{ Branch = 'main/' }
        @{ Branch = 'users//alice' }
        @{ Branch = 'a..b' }
        @{ Branch = 'main.' }
        @{ Branch = 'main.lock' }
        @{ Branch = 'users/.alice' }
        @{ Branch = '.main' }
    ) {
        $path = New-TestConfigFile -Name 'test-run-bad-branch.json' -BasePath $script:testRunExamplePath -Mutate {
            param($c) $c.source.ref = [pscustomobject]@{ branch = $Branch }
        }.GetNewClosure()
        { Assert-TestRunConfig -ConfigPath $path } | Should -Throw "*source.ref.branch '$Branch' is not a valid Git branch name*"
    }

    It 'rejects <Case> through the schema' -ForEach @(
        @{ Case = 'a browser in another case'; Mutate = { param($c) $c.test.browser = 'Chromium' } }
        @{ Case = 'a browser outside the allowlist'; Mutate = { param($c) $c.test.browser = 'chrome' } }
        @{ Case = 'a timeout below five minutes'; Mutate = { param($c) $c.test.timeoutMinutes = 4 } }
        @{ Case = 'a timeout above four hours'; Mutate = { param($c) $c.test.timeoutMinutes = 241 } }
        @{ Case = 'a filter with a statement separator'; Mutate = { param($c) $c.test.filter = 'TestCategory=Smoke;calc' } }
        @{ Case = 'an organization with an underscore'; Mutate = { param($c) $c.source.organization = 'contoso_corp' } }
        @{ Case = 'a commit and a branch'; Mutate = { param($c) $c.source.ref | Add-Member -NotePropertyName branch -NotePropertyValue 'main' } }
        @{ Case = 'an upper-case commit'; Mutate = { param($c) $c.source.ref.commit = '0123456789ABCDEF0123456789ABCDEF01234567' } }
        @{ Case = 'a short commit'; Mutate = { param($c) $c.source.ref.commit = '0123456' } }
        @{ Case = 'a project file that is not a .csproj'; Mutate = { param($c) $c.test.projectPath = 'tests/run.ps1' } }
        @{ Case = 'an absolute project path'; Mutate = { param($c) $c.test.projectPath = '/tests/WebApp.UITests.csproj' } }
        @{ Case = 'an unknown property'; Mutate = { param($c) $c.test | Add-Member -NotePropertyName command -NotePropertyValue 'dotnet test' } }
    ) {
        $path = New-TestConfigFile -Name 'test-run-schema.json' -BasePath $script:testRunExamplePath -Mutate $Mutate
        { Assert-TestRunConfig -ConfigPath $path } | Should -Throw '*schema*'
    }
}

Describe 'Test run source resolution' {
    BeforeAll {
        $script:fakeAdoHandlerType = . ([scriptblock]::Create(@'
class AgencyFakeAdoHandler : System.Net.Http.HttpMessageHandler {
    [System.Collections.Generic.List[object]] $Seen = [System.Collections.Generic.List[object]]::new()
    [hashtable] $Routes

    AgencyFakeAdoHandler([hashtable] $routes) {
        $this.Routes = $routes
    }

    [System.Net.Http.HttpResponseMessage] Send([System.Net.Http.HttpRequestMessage] $request, [System.Threading.CancellationToken] $cancellationToken) {
        $authorization = ''
        if ($request.Headers.Authorization) {
            $authorization = $request.Headers.Authorization.ToString()
        }
        $this.Seen.Add([pscustomobject]@{ Uri = $request.RequestUri.AbsoluteUri; Authorization = $authorization })
        $route = $this.Routes[$request.RequestUri.AbsoluteUri]
        if (-not $route) {
            return [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::NotFound)
        }
        $response = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode] $route.Status)
        if ($route.Location) {
            $response.Headers.Location = [Uri]::new($route.Location, [UriKind]::RelativeOrAbsolute)
        }
        if ($null -ne $route.Body) {
            $response.Content = [System.Net.Http.ByteArrayContent]::new([System.Text.Encoding]::UTF8.GetBytes($route.Body))
        }
        if ($route.ContentType) {
            if (-not $response.Content) {
                $response.Content = [System.Net.Http.ByteArrayContent]::new([byte[]]::new(0))
            }
            $response.Content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse($route.ContentType)
        }
        return $response
    }

    [System.Threading.Tasks.Task[System.Net.Http.HttpResponseMessage]] SendAsync([System.Net.Http.HttpRequestMessage] $request, [System.Threading.CancellationToken] $cancellationToken) {
        return [System.Threading.Tasks.Task]::FromResult($this.Send($request, $cancellationToken))
    }
}
[AgencyFakeAdoHandler]
'@))
        $script:adoRepository = 'https://dev.azure.com/contoso/WebApp/_apis/git/repositories/WebApp.UITests'
        $script:refsUri = "$($script:adoRepository)/refs?filter=heads%2Fmain&api-version=7.1"
        $script:commitUri = "$($script:adoRepository)/commits/$($script:testCommit)?api-version=7.1"
        $script:projectItemUri = "$($script:adoRepository)/items?path=%2Ftests%2FWebApp.UITests%2FWebApp.UITests.csproj&versionDescriptor.version=$($script:testCommit)&versionDescriptor.versionType=commit&`$format=json&api-version=7.1"
        $script:settingsItemUri = "$($script:adoRepository)/items?path=%2Ftests%2FWebApp.UITests%2Fheaded.runsettings&versionDescriptor.version=$($script:testCommit)&versionDescriptor.versionType=commit&`$format=json&api-version=7.1"

        function New-JsonRoute {
            param([Parameter(Mandatory)] $Value)
            @{ Status = 200; Body = (ConvertTo-Json -Depth 5 -InputObject $Value); ContentType = 'application/json; charset=utf-8' }
        }

        function New-AdoRoutes {
            @{
                $script:refsUri         = New-JsonRoute @{ count = 2; value = @(
                        @{ name = 'refs/heads/main-old'; objectId = 'f' * 40 },
                        @{ name = 'refs/heads/main'; objectId = $script:testCommit }
                    ) }
                $script:commitUri       = New-JsonRoute @{ commitId = $script:testCommit }
                $script:projectItemUri  = New-JsonRoute @{ path = '/tests/WebApp.UITests/WebApp.UITests.csproj'; isFolder = $false }
                $script:settingsItemUri = New-JsonRoute @{ path = '/tests/WebApp.UITests/headed.runsettings' }
            }
        }

        function Get-ResolutionError {
            param([Parameter(Mandatory)][pscustomobject] $TestConfig)
            try {
                Resolve-TestRunSource -TestConfig $TestConfig | Out-Null
                return $null
            }
            catch {
                return $_.Exception.Message
            }
        }
    }

    BeforeEach {
        $testConfig = Assert-TestRunConfig -ConfigPath $script:testRunExamplePath
        $branchConfig = Assert-TestRunConfig -ConfigPath (New-TestConfigFile -Name 'test-run-main.json' -BasePath $script:testRunExamplePath -Mutate {
                param($c) $c.source.ref = [pscustomobject]@{ branch = 'main' }
            })
        $script:routes = New-AdoRoutes
        $script:fakeHandler = $script:fakeAdoHandlerType::new($script:routes)
        Mock -ModuleName AzureDevVm New-AzureDevOpsHttpClient { [System.Net.Http.HttpClient]::new($script:fakeHandler) }
        Mock -ModuleName AzureDevVm Get-EntraAccessToken {
            & (Get-Module AzureDevVm) { param($t) Register-RuntimeSecret -Secret $t } $script:testToken
            $script:testToken
        }
    }

    AfterEach {
        & (Get-Module AzureDevVm) { $script:RuntimeSecrets.Clear() }
    }

    It 'resolves a branch to the commit it points to and checks the test files at that commit' {
        $source = Resolve-TestRunSource -TestConfig $branchConfig
        $source.branch | Should -BeExactly 'main'
        $source.commit | Should -BeExactly $script:testCommit
        $source.verified | Should -BeTrue
        @($script:fakeHandler.Seen.Uri) | Should -Be @($script:refsUri, $script:commitUri, $script:projectItemUri, $script:settingsItemUri)
        @($script:fakeHandler.Seen.Authorization | Select-Object -Unique) | Should -Be @("Bearer $($script:testToken)")
        Should -Invoke -ModuleName AzureDevVm Get-EntraAccessToken -Times 1 -Exactly -ParameterFilter {
            $Resource -ceq '499b84ac-1321-427f-aa17-267ca6975798' -and $TenantId -ceq '72f988bf-86f1-41af-91ab-2d7cd011db47'
        }
        (& (Get-Module AzureDevVm) { $script:RuntimeSecrets.ToArray() }) | Should -BeNullOrEmpty
    }

    It 'verifies a pinned commit without listing branches' {
        $source = Resolve-TestRunSource -TestConfig $testConfig
        $source.branch | Should -BeNullOrEmpty
        $source.commit | Should -BeExactly $script:testCommit
        $source.verified | Should -BeTrue
        @($script:fakeHandler.Seen.Uri) | Should -Be @($script:commitUri, $script:projectItemUri, $script:settingsItemUri)
    }

    It 'never reaches Azure DevOps offline' {
        $source = Resolve-TestRunSource -TestConfig $testConfig -Offline
        $source.commit | Should -BeExactly $script:testCommit
        $source.verified | Should -BeFalse
        { Resolve-TestRunSource -TestConfig $branchConfig -Offline } | Should -Throw '*offline plan needs source.ref.commit*'
        Should -Invoke -ModuleName AzureDevVm Get-EntraAccessToken -Times 0 -Exactly
        Should -Invoke -ModuleName AzureDevVm New-AzureDevOpsHttpClient -Times 0 -Exactly
    }

    It 'requires the exact branch name, not a prefix match' {
        $script:routes[$script:refsUri] = New-JsonRoute @{ count = 1; value = @(@{ name = 'refs/heads/main-old'; objectId = $script:testCommit }) }
        Get-ResolutionError -TestConfig $branchConfig |
            Should -BeLike "Unable to verify the test source in contoso/WebApp/WebApp.UITests: Branch 'main' does not exist in contoso/WebApp/WebApp.UITests."
    }

    It 'rejects a branch that points to an unexpected commit value' {
        $script:routes[$script:refsUri] = New-JsonRoute @{ count = 1; value = @(@{ name = 'refs/heads/main'; objectId = $script:testCommit.ToUpperInvariant() }) }
        Get-ResolutionError -TestConfig $branchConfig | Should -BeLike "*unexpected commit for branch 'main'*"
    }

    It 'rejects a commit that <Case>' -ForEach @(
        @{ Case = 'does not exist'; Response = $null }
        @{ Case = 'Azure DevOps reports under another ID'; Response = @{ commitId = 'f' * 40 } }
    ) {
        if ($Response) {
            $script:routes[$script:commitUri] = New-JsonRoute $Response
        }
        else {
            $script:routes.Remove($script:commitUri)
        }
        Get-ResolutionError -TestConfig $testConfig | Should -BeLike "*Commit '$($script:testCommit)' does not exist in contoso/WebApp/WebApp.UITests."
    }

    It 'requires the test project and settings to be files at the commit' {
        $script:routes[$script:projectItemUri] = New-JsonRoute @{ path = '/tests/WebApp.UITests/WebApp.UITests.csproj'; isFolder = $true }
        Get-ResolutionError -TestConfig $testConfig |
            Should -BeLike "*'tests/WebApp.UITests/WebApp.UITests.csproj' is not a file in contoso/WebApp/WebApp.UITests at commit $($script:testCommit)."
        $script:routes = New-AdoRoutes
        $script:routes.Remove($script:settingsItemUri)
        $script:fakeHandler = $script:fakeAdoHandlerType::new($script:routes)
        Get-ResolutionError -TestConfig $testConfig | Should -BeLike "*'tests/WebApp.UITests/headed.runsettings' is not a file*"
    }

    It 'treats HTTP <Status> <ContentType> as a rejected token without following it' -ForEach @(
        @{ Status = 401; ContentType = $null; Location = $null }
        @{ Status = 203; ContentType = 'text/html; charset=utf-8'; Location = $null }
        @{ Status = 302; ContentType = $null; Location = 'https://login.microsoftonline.com/?redirect=x' }
        @{ Status = 200; ContentType = 'text/html; charset=utf-8'; Location = $null }
    ) {
        $script:routes[$script:commitUri] = @{ Status = $Status; ContentType = $ContentType; Location = $Location; Body = '<html>sign in</html>' }
        $message = Get-ResolutionError -TestConfig $testConfig
        $message | Should -BeLike "*Azure DevOps did not accept the access token for '$($script:adoRepository)/commits/$($script:testCommit)' (HTTP $Status)*"
        $message | Should -Not -Match 'api-version'
        $message | Should -Not -Match ([regex]::Escape($script:testToken))
        @($script:fakeHandler.Seen.Uri) | Should -Be @($script:commitUri)
        (& (Get-Module AzureDevVm) { $script:RuntimeSecrets.ToArray() }) | Should -BeNullOrEmpty
    }

    It 'reports HTTP <Status> without the query string' -ForEach @(
        @{ Status = 403; Expected = '*may not read*(HTTP 403).' }
        @{ Status = 404; Expected = '*was not found, or the signed-in account cannot see it (HTTP 404).' }
        @{ Status = 500; Expected = '*failed with HTTP 500.' }
    ) {
        $script:routes[$script:refsUri] = @{ Status = $Status }
        $message = Get-ResolutionError -TestConfig $branchConfig
        $message | Should -BeLike $Expected
        $message | Should -BeLike "*'$($script:adoRepository)/refs'*"
    }

    It 'sends the token only to Azure DevOps over HTTPS' {
        $handler = $script:fakeAdoHandlerType::new(@{})
        $message = InModuleScope AzureDevVm -Parameters @{ Handler = $handler; Token = $script:testToken } {
            param($Handler, $Token)
            $client = [System.Net.Http.HttpClient]::new($Handler, $false)
            try {
                Invoke-AzureDevOpsJsonRequest -Client $client -Uri 'https://dev.azure.com.contoso.example/x?y=1' -AccessToken $Token
            }
            catch {
                $_.Exception.Message
            }
            finally {
                $client.Dispose()
            }
        }
        $message | Should -BeExactly "Refusing to send the Azure DevOps access token to 'https://dev.azure.com.contoso.example/x'."
        $handler.Seen.Count | Should -Be 0

        $results = InModuleScope AzureDevVm {
            foreach ($uri in @(
                    'https://dev.azure.com/contoso/_apis',
                    'http://dev.azure.com/contoso/_apis',
                    'https://dev.azure.com:8443/contoso/_apis',
                    'https://user@dev.azure.com/contoso/_apis',
                    'https://contoso.visualstudio.com/_apis',
                    'https://contoso.example/dev.azure.com/_apis'
                )) {
                Test-AzureDevOpsAuthorizationTarget -Uri $uri
            }
        }
        $results | Should -Be @($true, $false, $false, $false, $false, $false)
    }
}

Describe 'Test run plan' {
    BeforeEach {
        $vmConfig = Assert-Config -ConfigPath $script:internalExamplePath
        $testConfig = Assert-TestRunConfig -ConfigPath $script:testRunExamplePath
        $plan = New-VmTestRunPlan -VmConfig $vmConfig -TestConfig $testConfig -Source (New-TestRunSource)
        $run = $plan.commands | Where-Object step -eq 'Run the headed Playwright tests'
    }

    It 'runs one checked and cleaned-up Run Command on the existing VM' {
        @($plan.commands.step) | Should -Be @('Select subscription', 'Run the headed Playwright tests')
        $plan.commands[0].arguments[0..3] -join ' ' | Should -BeExactly 'account set --subscription 22222222-2222-4222-8222-222222222222'
        $plan.resourceId | Should -BeExactly '/subscriptions/22222222-2222-4222-8222-222222222222/resourceGroups/rg-devvm-intvs-example/providers/Microsoft.Compute/virtualMachines/devvm-intvs'
        $plan.artifacts.path | Should -Be @('scripts/Invoke-PlaywrightTestRun.ps1')
        $plan.artifacts[0].sha256 | Should -Match '^[0-9a-f]{64}$'
        $run.kind | Should -Be 'runCommand'
        $run.arguments[0..2] -join ' ' | Should -Be 'vm run-command create'
        $run.arguments[[Array]::IndexOf($run.arguments, '--run-command-name') + 1] | Should -BeExactly 'agency-test-run'
        $run.arguments[[Array]::IndexOf($run.arguments, '--script') + 1] | Should -BeExactly '__AGENCY_ARTIFACT__:scripts/Invoke-PlaywrightTestRun.ps1'
        $run.arguments[[Array]::IndexOf($run.arguments, '--timeout-in-seconds') + 1] | Should -Be '6300'
        $run.resultArguments | Should -Contain '--instance-view'
        $run.cleanupArguments[0..2] -join ' ' | Should -Be 'vm run-command delete'
    }

    It 'passes validated values and encodes the free-text ones' {
        $start = [Array]::IndexOf($run.arguments, '--parameters') + 1
        $end = [Array]::IndexOf($run.arguments, '--protected-parameters')
        $parameters = [ordered]@{}
        foreach ($pair in $run.arguments[$start..($end - 1)]) {
            $name, $value = $pair -split '=', 2
            $parameters[$name] = $value
        }
        @($parameters.Keys) | Should -Be @(
            'Organization', 'Project', 'Repository', 'Commit', 'ProjectPath', 'SettingsPath', 'TestFilter', 'Browser',
            'TimeoutMinutes', 'Username', 'StorageAccount', 'Container', 'IdentityResourceId', 'VmName', 'RunId'
        )
        $parameters.Organization | Should -BeExactly 'contoso'
        $parameters.Commit | Should -BeExactly $script:testCommit
        $parameters.ProjectPath | Should -BeExactly 'tests/WebApp.UITests/WebApp.UITests.csproj'
        $parameters.SettingsPath | Should -BeExactly 'tests/WebApp.UITests/headed.runsettings'
        $parameters.TestFilter | Should -Match '^[A-Za-z0-9_-]+$'
        ConvertFrom-TestBase64Url $parameters.TestFilter | Should -BeExactly 'TestCategory=Smoke'
        $parameters.Browser | Should -BeExactly 'msedge'
        $parameters.TimeoutMinutes | Should -BeExactly '60'
        $parameters.Username | Should -BeExactly 'pwtester'
        $parameters.StorageAccount | Should -BeExactly 'stdevvmevidence'
        $parameters.Container | Should -BeExactly 'playwright-evidence'
        $parameters.IdentityResourceId | Should -Match '^[A-Za-z0-9_-]+$'
        ConvertFrom-TestBase64Url $parameters.IdentityResourceId | Should -BeExactly $script:identityId
        $parameters.VmName | Should -BeExactly 'devvm-intvs'
        $parameters.RunId | Should -BeExactly '__AGENCY_RUN_ID__'
    }

    It 'passes the Azure DevOps token only as a declared protected parameter' {
        $run.arguments[[Array]::IndexOf($run.arguments, '--protected-parameters') + 1] | Should -BeExactly 'AccessToken=__AGENCY_SECRET__:ado-token'
        $run.command | Should -Match 'AccessToken=@<runtime-secret:ado-token>'
        @($plan.commands | ForEach-Object { $_.arguments } | Where-Object { $_ -like '*AccessToken*' }).Count | Should -Be 1
        @($plan.secrets).Count | Should -Be 1
        $plan.secrets[0].name | Should -BeExactly 'ado-token'
        $plan.secrets[0].kind | Should -BeExactly 'entraAccessToken'
        $plan.secrets[0].resource | Should -BeExactly '499b84ac-1321-427f-aa17-267ca6975798'
        $plan.secrets[0].tenantId | Should -BeExactly '72f988bf-86f1-41af-91ab-2d7cd011db47'
    }

    It 'records what runs and where the evidence goes' {
        $plan.testRun.source.organization | Should -BeExactly 'contoso'
        $plan.testRun.source.branch | Should -BeNullOrEmpty
        $plan.testRun.source.commit | Should -BeExactly $script:testCommit
        $plan.testRun.test.filter | Should -BeExactly 'TestCategory=Smoke'
        $plan.testRun.test.timeoutMinutes | Should -Be 60
        $plan.testRun.username | Should -BeExactly 'pwtester'
        $plan.testRun.evidence.storageAccount | Should -BeExactly 'stdevvmevidence'
        $plan.testRun.evidence.container | Should -BeExactly 'playwright-evidence'
        $plan.testRun.evidence.blobPrefix | Should -BeExactly 'testruns/devvm-intvs/'
    }

    It 'omits the optional settings file and filter' {
        $testConfig.test.PSObject.Properties.Remove('settingsPath')
        $testConfig.test.PSObject.Properties.Remove('filter')
        $bare = New-VmTestRunPlan -VmConfig $vmConfig -TestConfig $testConfig -Source (New-TestRunSource)
        $bareRun = $bare.commands | Where-Object step -eq 'Run the headed Playwright tests'
        @($bareRun.arguments | Where-Object { $_ -like 'SettingsPath=*' -or $_ -like 'TestFilter=*' }) | Should -BeNullOrEmpty
        $bare.testRun.test.settingsPath | Should -BeNullOrEmpty
        $bare.testRun.test.filter | Should -BeNullOrEmpty
        $bare.planHash | Should -Not -Be $plan.planHash
    }

    It 'binds the commit, branch and test selection, but not verification, into the approval hash' {
        (New-VmTestRunPlan -VmConfig $vmConfig -TestConfig $testConfig -Source (New-TestRunSource -Commit ('f' * 40))).planHash |
            Should -Not -Be $plan.planHash
        (New-VmTestRunPlan -VmConfig $vmConfig -TestConfig $testConfig -Source (New-TestRunSource -Branch 'main')).planHash |
            Should -Not -Be $plan.planHash
        (New-VmTestRunPlan -VmConfig $vmConfig -TestConfig $testConfig -Source (New-TestRunSource -Verified $false)).planHash |
            Should -Be $plan.planHash
        $testConfig.test.filter = 'TestCategory=Full'
        (New-VmTestRunPlan -VmConfig $vmConfig -TestConfig $testConfig -Source (New-TestRunSource)).planHash |
            Should -Not -Be $plan.planHash
    }

    It 'requires a resolved commit and a VM prepared for headed runs' {
        { New-VmTestRunPlan -VmConfig $vmConfig -TestConfig $testConfig -Source (New-TestRunSource -Commit 'main') } |
            Should -Throw '*commit is not resolved*'
        { New-VmTestRunPlan -VmConfig (Assert-Config -ConfigPath $script:examplePath) -TestConfig $testConfig -Source (New-TestRunSource) } |
            Should -Throw '*need interactiveTestSession.enabled*'
        $sessionOnly = Assert-Config -ConfigPath (New-SessionConfigFile -Name 'test-run-session-only.json')
        { New-VmTestRunPlan -VmConfig $sessionOnly -TestConfig $testConfig -Source (New-TestRunSource) } |
            Should -Throw '*need the evidence section*'
    }

    It 'warns about the token, the managed identity and unverified sources' {
        $plan.warnings.Count | Should -Be 2
        $plan.warnings[0] | Should -Match 'protected parameter'
        $plan.warnings[1] | Should -Match "managed identity 'id-devvm-evidence'"
        $offline = New-VmTestRunPlan -VmConfig $vmConfig -TestConfig $testConfig -Source (New-TestRunSource -Verified $false)
        $offline.warnings.Count | Should -Be 3
        $offline.warnings[2] | Should -Match 'offline plan'
    }

    It 'plans offline from the command line with the same approval hash' {
        $output = & ([Environment]::ProcessPath) -NoProfile -NonInteractive -File (Join-Path $script:root 'scripts\Invoke-VmTestRun.ps1') `
            -VmConfigPath $script:internalExamplePath -TestConfigPath $script:testRunExamplePath -Plan -Offline -OutputFormat Json
        $LASTEXITCODE | Should -Be 0
        (($output -join "`n") | ConvertFrom-Json).planHash | Should -BeExactly $plan.planHash
    }
}

Describe 'Test run preflight' {
    BeforeEach {
        $vmConfig = Assert-Config -ConfigPath $script:internalExamplePath
        $script:instanceView = @{
            identity     = @{
                type                   = 'SystemAssigned, UserAssigned'
                userAssignedIdentities = @{ $script:identityId = @{ principalId = '44444444-4444-4444-8444-444444444444' } }
            }
            instanceView = @{ statuses = @(@{ code = 'ProvisioningState/succeeded' }, @{ code = 'PowerState/running' }) }
        }
        $script:actionChecks = [System.Collections.Generic.List[object]]::new()
        Mock -ModuleName AzureDevVm Select-ConfiguredSubscription { }
        Mock -ModuleName AzureDevVm Assert-EvidenceTarget { }
        Mock -ModuleName AzureDevVm Assert-AzureActionsAllowed {
            $script:actionChecks.Add([pscustomobject]@{ Scope = $Scope; Actions = @($RequiredActions); DataActions = @($RequiredDataActions) })
        }
        Mock -ModuleName AzureDevVm Invoke-AzCommand {
            if ($null -eq $script:instanceView) {
                return $null
            }
            ConvertTo-Json -Depth 8 -InputObject $script:instanceView
        }
    }

    It 'checks the VM, its identity, the evidence container and the caller permissions' {
        Invoke-VmTestRunPreflight -VmConfig $vmConfig
        Should -Invoke -ModuleName AzureDevVm Invoke-AzCommand -Times 1 -Exactly -ParameterFilter {
            $AllowNotFound -and ($Arguments -join ' ') -ceq 'vm get-instance-view --resource-group rg-devvm-intvs-example --name devvm-intvs --output json --only-show-errors'
        }
        Should -Invoke -ModuleName AzureDevVm Assert-EvidenceTarget -Times 1 -Exactly -ParameterFilter {
            $EvidenceTarget.ContainerScope -ceq $script:containerScope
        }
        $script:actionChecks.Count | Should -Be 2
        $script:actionChecks[0].Scope | Should -BeExactly '/subscriptions/22222222-2222-4222-8222-222222222222/resourceGroups/rg-devvm-intvs-example/providers/Microsoft.Compute/virtualMachines/devvm-intvs'
        $script:actionChecks[0].Actions | Should -Be @(
            'Microsoft.Compute/virtualMachines/runCommands/write',
            'Microsoft.Compute/virtualMachines/runCommands/read',
            'Microsoft.Compute/virtualMachines/runCommands/delete'
        )
        $script:actionChecks[1].Scope | Should -BeExactly $script:containerScope
        $script:actionChecks[1].Actions | Should -BeNullOrEmpty
        $script:actionChecks[1].DataActions | Should -Be @('Microsoft.Storage/storageAccounts/blobServices/containers/blobs/read')
    }

    It 'matches the assigned identity regardless of case' {
        $script:instanceView.identity.userAssignedIdentities = @{ $script:identityId.ToUpperInvariant() = @{} }
        { Invoke-VmTestRunPreflight -VmConfig $vmConfig } | Should -Not -Throw
    }

    It 'stops when <Case>' -ForEach @(
        @{ Case = 'the VM does not exist'; Expected = "VM 'devvm-intvs' does not exist in resource group 'rg-devvm-intvs-example'." }
        @{ Case = 'the VM is deallocated'; Expected = "VM 'devvm-intvs' is not running.*" }
        @{ Case = 'the VM has no user-assigned identity'; Expected = "Managed identity 'id-devvm-evidence' is not assigned to VM 'devvm-intvs'." }
        @{ Case = 'the VM has another identity'; Expected = "Managed identity 'id-devvm-evidence' is not assigned to VM 'devvm-intvs'." }
    ) {
        switch ($Case) {
            'the VM does not exist' { $script:instanceView = $null }
            'the VM is deallocated' { $script:instanceView.instanceView.statuses = @(@{ code = 'PowerState/deallocated' }) }
            'the VM has no user-assigned identity' { $script:instanceView.identity = @{ type = 'SystemAssigned' } }
            'the VM has another identity' {
                $script:instanceView.identity.userAssignedIdentities = @{ ($script:identityId -replace 'id-devvm-evidence$', 'id-other') = @{} }
            }
        }
        { Invoke-VmTestRunPreflight -VmConfig $vmConfig } | Should -Throw $Expected
        Should -Invoke -ModuleName AzureDevVm Assert-EvidenceTarget -Times 0 -Exactly
        $script:actionChecks.Count | Should -Be 0
    }

    It 'needs no Azure call to reject a VM without evidence' {
        $sessionOnly = Assert-Config -ConfigPath (New-SessionConfigFile -Name 'preflight-session-only.json')
        { Invoke-VmTestRunPreflight -VmConfig $sessionOnly } | Should -Throw '*need the evidence section*'
        Should -Invoke -ModuleName AzureDevVm Select-ConfiguredSubscription -Times 0 -Exactly
        Should -Invoke -ModuleName AzureDevVm Invoke-AzCommand -Times 0 -Exactly
    }
}

Describe 'Test run apply' {
    BeforeAll {
        $vmConfig = Assert-Config -ConfigPath $script:internalExamplePath
        $testConfig = Assert-TestRunConfig -ConfigPath $script:testRunExamplePath
        $plan = New-VmTestRunPlan -VmConfig $vmConfig -TestConfig $testConfig -Source (New-TestRunSource)
        $script:evidenceZip = New-TestZipBytes ([ordered]@{
            'report/index.html'     = '<html>report</html>'
            'screenshots/final.png' = 'png'
        })

        function Get-TestSha256 {
            param([Parameter(Mandatory)][byte[]] $Bytes)
            return [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant()
        }

        function New-RunReport {
            $report = [ordered]@{
                schemaVersion = 1
                runId         = $script:runId
                failedPhase   = $null
                exitCode      = 0
                timedOut      = $false
                blob          = "testruns/devvm-intvs/$($script:runId)/evidence.zip"
                sha256        = Get-TestSha256 $script:downloadBytes
                bytes         = $script:downloadBytes.Length
                total         = 3
                passed        = 3
                failed        = 0
            }
            foreach ($key in $script:reportOverrides.Keys) {
                $report[$key] = $script:reportOverrides[$key]
            }
            return 'AGENCY_TESTRUN ' + ($report | ConvertTo-Json -Compress)
        }
    }

    BeforeEach {
        $script:calls = [System.Collections.Generic.List[string]]::new()
        $script:azArguments = [System.Collections.Generic.List[object]]::new()
        $script:runId = $null
        $script:tokenFile = $null
        $script:tokenFileContent = $null
        $script:runState = 'Succeeded'
        $script:runExitCode = 0
        $script:runOutput = { "Some files of the run were left in 'C:\ProgramData\Agency\TestRuns\x'.`n$(New-RunReport)" }
        $script:reportOverrides = @{}
        $script:downloadBytes = $script:evidenceZip
        $script:precreateRunDirectory = $false
        $script:evidenceRoot = Join-Path $TestDrive ('evidence-' + [Guid]::NewGuid().ToString('n'))
        $evidenceRoot = $script:evidenceRoot
        Mock -ModuleName AzureDevVm Get-EntraAccessToken { $script:testToken }
        Mock -ModuleName AzureDevVm Invoke-AzCommand {
            $verb = $Arguments[0..2] -join ' '
            $script:calls.Add($verb)
            $script:azArguments.Add([string[]] $Arguments)
            switch ($verb) {
                'vm run-command create' {
                    $script:runId = @($Arguments | Where-Object { $_ -clike 'RunId=*' })[0].Substring('RunId='.Length)
                    $script:tokenFile = @($Arguments | Where-Object { $_ -clike 'AccessToken=@*' })[0].Substring('AccessToken=@'.Length)
                    $script:tokenFileContent = [System.IO.File]::ReadAllText($script:tokenFile)
                    if ($script:precreateRunDirectory) {
                        New-Item -ItemType Directory -Path (Join-Path $script:evidenceRoot $script:runId) -Force | Out-Null
                    }
                    return ''
                }
                'vm run-command show' {
                    return (@{
                        instanceView = @{
                            executionState = $script:runState
                            exitCode       = $script:runExitCode
                            output         = & $script:runOutput
                        }
                    } | ConvertTo-Json -Depth 5)
                }
                'storage blob download' {
                    $file = $Arguments[[Array]::IndexOf($Arguments, '--file') + 1]
                    [System.IO.File]::WriteAllBytes($file, $script:downloadBytes)
                    return ''
                }
                default {
                    return ''
                }
            }
        }
    }

    It 'runs the approved plan and returns the downloaded evidence' {
        $result = Invoke-VmTestRunPlan -Plan $plan -ExpectedPlanHash $plan.planHash -EvidenceDirectory $evidenceRoot
        $result.status | Should -BeExactly 'Passed'
        $result.runId | Should -Match '^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}$'
        $result.runId | Should -BeExactly $script:runId
        $result.planHash | Should -BeExactly $plan.planHash
        $result.commit | Should -BeExactly $script:testCommit
        $result.failedPhase | Should -BeNullOrEmpty
        $result.exitCode | Should -Be 0
        $result.timedOut | Should -BeFalse
        @($result.total, $result.passed, $result.failed) | Should -Be @(3, 3, 0)
        $result.blob | Should -BeExactly "testruns/devvm-intvs/$($script:runId)/evidence.zip"
        $result.sha256 | Should -BeExactly (Get-TestSha256 $script:evidenceZip)
        $runDirectory = Join-Path $evidenceRoot $script:runId
        $result.evidenceDirectory | Should -BeExactly (Join-Path $runDirectory 'evidence')
        Get-Content -LiteralPath (Join-Path $result.evidenceDirectory 'report\index.html') -Raw | Should -BeExactly '<html>report</html>'
        Get-Content -LiteralPath (Join-Path $result.evidenceDirectory 'screenshots\final.png') -Raw | Should -BeExactly 'png'
        @($script:calls) | Should -Be @(
            'account set --subscription', 'vm run-command create', 'vm run-command show', 'vm run-command delete', 'storage blob download'
        )
        $script:azArguments[4] | Should -Be @(
            'storage', 'blob', 'download',
            '--account-name', 'stdevvmevidence',
            '--container-name', 'playwright-evidence',
            '--name', "testruns/devvm-intvs/$($script:runId)/evidence.zip",
            '--file', (Join-Path $runDirectory 'evidence.zip'),
            '--auth-mode', 'login',
            '--no-progress', '--output', 'none', '--only-show-errors'
        )
    }

    It 'sends the Azure DevOps token only through a private file that is removed afterwards' {
        Invoke-VmTestRunPlan -Plan $plan -ExpectedPlanHash $plan.planHash -EvidenceDirectory $evidenceRoot | Out-Null
        $script:tokenFileContent | Should -BeExactly $script:testToken
        Test-Path -LiteralPath $script:tokenFile | Should -BeFalse
        Test-Path -LiteralPath (Split-Path -Parent $script:tokenFile) | Should -BeFalse
        @($script:azArguments | ForEach-Object { $_ } | Where-Object { $_.Contains($script:testToken) }) | Should -BeNullOrEmpty
        InModuleScope AzureDevVm { $script:RuntimeSecrets.Count } | Should -Be 0
        Should -Invoke -ModuleName AzureDevVm Get-EntraAccessToken -Times 1 -Exactly -ParameterFilter {
            $Resource -ceq '499b84ac-1321-427f-aa17-267ca6975798' -and $TenantId -ceq '72f988bf-86f1-41af-91ab-2d7cd011db47'
        }
    }

    It 'reports a failed run when <Case>' -ForEach @(
        @{ Case = 'the build failed'; Overrides = @{ failedPhase = 'build'; exitCode = 1; total = 0; passed = 0 } }
        @{ Case = 'the run timed out'; Overrides = @{ timedOut = $true; exitCode = 1 } }
        @{ Case = 'a test failed'; Overrides = @{ exitCode = 1; passed = 2; failed = 1 } }
        @{ Case = 'no test ran'; Overrides = @{ total = 0; passed = 0 } }
    ) {
        $script:reportOverrides = $Overrides
        $result = Invoke-VmTestRunPlan -Plan $plan -ExpectedPlanHash $plan.planHash -EvidenceDirectory $evidenceRoot
        $result.status | Should -BeExactly 'Failed'
        Test-Path -LiteralPath (Join-Path $result.evidenceDirectory 'report\index.html') | Should -BeTrue
    }

    It 'does nothing when the approved hash does not match' {
        { Invoke-VmTestRunPlan -Plan $plan -ExpectedPlanHash ('0' * 64) -EvidenceDirectory $evidenceRoot } |
            Should -Throw '*Approval hash mismatch*'
        $script:calls.Count | Should -Be 0
        Should -Invoke -ModuleName AzureDevVm Get-EntraAccessToken -Times 0 -Exactly
        Test-Path -LiteralPath $evidenceRoot | Should -BeFalse
    }

    It 'rejects downloaded evidence that <Case>' -ForEach @(
        @{ Case = 'has another size'; Kind = 'size'; Expected = '*The downloaded evidence is * bytes; the VM reported *' }
        @{ Case = 'has another hash'; Kind = 'sha'; Expected = '*does not match * reported by the VM.' }
        @{ Case = 'escapes the evidence folder'; Kind = 'zip'; Expected = "*unsafe entry name '../evil.txt'*" }
    ) {
        switch ($Kind) {
            'size' { $script:reportOverrides = @{ bytes = $script:evidenceZip.Length + 1 } }
            'sha' { $script:reportOverrides = @{ sha256 = 'f' * 64 } }
            'zip' { $script:downloadBytes = New-TestZipBytes ([ordered]@{ 'report/index.html' = 'ok'; '../evil.txt' = 'evil' }) }
        }
        $failure = { Invoke-VmTestRunPlan -Plan $plan -ExpectedPlanHash $plan.planHash -EvidenceDirectory $evidenceRoot } |
            Should -Throw -PassThru
        $failure.Exception.Message | Should -BeLike "The tests ran (run $($script:runId)) but the evidence could not be retrieved from blob 'testruns/devvm-intvs/$($script:runId)/evidence.zip': *"
        $failure.Exception.Message | Should -BeLike $Expected
        $runDirectory = Join-Path $evidenceRoot $script:runId
        Test-Path -LiteralPath (Join-Path $runDirectory 'evidence') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $runDirectory 'evil.txt') | Should -BeFalse
    }

    It 'does not download evidence when the VM reports another <Field>' -ForEach @(
        @{ Field = 'runId'; Value = '20200101T000000Z-deadbeef' }
        @{ Field = 'blob'; Value = 'testruns/other-vm/20200101T000000Z-deadbeef/evidence.zip' }
    ) {
        $script:reportOverrides = @{ $Field = $Value }
        { Invoke-VmTestRunPlan -Plan $plan -ExpectedPlanHash $plan.planHash -EvidenceDirectory $evidenceRoot } |
            Should -Throw "The test run reported an invalid result (fields: $Field)."
        $script:calls | Should -Not -Contain 'storage blob download'
        Test-Path -LiteralPath $evidenceRoot | Should -BeFalse
    }

    It 'fails without the token in the message when the Run Command fails' {
        $script:runState = 'Failed'
        $script:runExitCode = 1
        $script:runOutput = { "Azure DevOps refused the access token $($script:testToken) (HTTP 401)." }
        $failure = { Invoke-VmTestRunPlan -Plan $plan -ExpectedPlanHash $plan.planHash -EvidenceDirectory $evidenceRoot } |
            Should -Throw -PassThru
        $message = $failure.Exception.Message
        $message | Should -BeLike "Test run stopped after completed steps: Select subscription. Step 'Run the headed Playwright tests' failed. Run Command execution state 'Failed', exit code '1'.*"
        $message | Should -Not -Match ([regex]::Escape($script:testToken))
        $message | Should -Match ([regex]::Escape('[REDACTED]'))
        @($script:calls) | Should -Be @('account set --subscription', 'vm run-command create', 'vm run-command show', 'vm run-command delete')
        Test-Path -LiteralPath $script:tokenFile | Should -BeFalse
        Test-Path -LiteralPath $evidenceRoot | Should -BeFalse
    }

    It 'fails when the VM does not report a result' {
        $script:runOutput = { 'The run finished.' }
        { Invoke-VmTestRunPlan -Plan $plan -ExpectedPlanHash $plan.planHash -EvidenceDirectory $evidenceRoot } |
            Should -Throw '*finished without reporting a result*'
        $script:calls | Should -Not -Contain 'storage blob download'
    }

    It 'never writes into an existing run directory' {
        $script:precreateRunDirectory = $true
        { Invoke-VmTestRunPlan -Plan $plan -ExpectedPlanHash $plan.planHash -EvidenceDirectory $evidenceRoot } |
            Should -Throw '*already exists.'
        $script:calls | Should -Not -Contain 'storage blob download'
    }
}

Describe 'Test run results' {
    BeforeAll {
        $script:reportRunId = '20261116T120000Z-0123abcd'
        $script:reportBlob = "testruns/devvm-intvs/$($script:reportRunId)/evidence.zip"

        function New-ReportLine {
            param(
                [hashtable] $Overrides = @{},
                [string[]] $Remove = @()
            )
            $report = [ordered]@{
                schemaVersion = 1
                runId         = $script:reportRunId
                failedPhase   = $null
                exitCode      = 0
                timedOut      = $false
                blob          = $script:reportBlob
                sha256        = 'a' * 64
                bytes         = 1024
                total         = 3
                passed        = 3
                failed        = 0
            }
            foreach ($key in $Overrides.Keys) {
                $report[$key] = $Overrides[$key]
            }
            foreach ($key in $Remove) {
                $report.Remove($key)
            }
            return 'AGENCY_TESTRUN ' + ($report | ConvertTo-Json -Compress)
        }

        function Get-Report {
            param([AllowEmptyString()][string] $Output)
            InModuleScope AzureDevVm -Parameters @{ Output = $Output; RunId = $script:reportRunId; Blob = $script:reportBlob } {
                param($Output, $RunId, $Blob)
                Get-TestRunReport -Output $Output -RunId $RunId -ExpectedBlob $Blob
            }
        }

        function Test-EntryName {
            param([AllowEmptyString()][string] $Name)
            InModuleScope AzureDevVm -Parameters @{ Name = $Name } {
                param($Name)
                Test-EvidenceEntryName -Name $Name
            }
        }

        function Expand-TestEvidence {
            param(
                [Parameter(Mandatory)][System.Collections.IDictionary] $Entries,
                [Parameter(Mandatory)][string] $Name,
                [string] $Limit,
                [long] $Value
            )
            $zip = Join-Path $TestDrive "$Name.zip"
            [System.IO.File]::WriteAllBytes($zip, (New-TestZipBytes $Entries))
            $destination = Join-Path $TestDrive "$Name-out"
            InModuleScope AzureDevVm -Parameters @{ Zip = $zip; Destination = $destination; Limit = $Limit; Value = $Value } {
                param($Zip, $Destination, $Limit, $Value)
                $saved = if ($Limit) { Get-Variable -Name $Limit -Scope Script -ValueOnly }
                try {
                    if ($Limit) {
                        Set-Variable -Name $Limit -Scope Script -Value $Value
                    }
                    Expand-EvidenceArchive -Path $Zip -Destination $Destination
                }
                finally {
                    if ($Limit) {
                        Set-Variable -Name $Limit -Scope Script -Value $saved
                    }
                }
            }
            return $destination
        }
    }

    It 'uses the last report line' {
        $output = @(
            (New-ReportLine @{ total = 1; passed = 1 }),
            'Some files of the run were left in the run directory.',
            (New-ReportLine @{ total = 5; passed = 5 }),
            'trailing line'
        ) -join "`r`n"
        (Get-Report $output).total | Should -Be 5
    }

    It 'ignores report lines that do not start the line exactly' {
        { Get-Report (' ' + (New-ReportLine)) } | Should -Throw 'The test run finished without reporting a result.'
        { Get-Report ((New-ReportLine).Replace('AGENCY_TESTRUN', 'agency_testrun')) } |
            Should -Throw 'The test run finished without reporting a result.'
        { Get-Report '' } | Should -Throw 'The test run finished without reporting a result.'
    }

    It 'rejects an unreadable report' {
        { Get-Report 'AGENCY_TESTRUN {"schemaVersion": 1,' } | Should -Throw 'The test run reported an unreadable result.'
    }

    It 'rejects a report with <Case>' -ForEach @(
        @{ Case = 'schema version 2'; Field = 'schemaVersion'; Value = 2 }
        @{ Case = 'a string schema version'; Field = 'schemaVersion'; Value = '1' }
        @{ Case = 'a phase in the wrong case'; Field = 'failedPhase'; Value = 'Build' }
        @{ Case = 'an unknown phase'; Field = 'failedPhase'; Value = 'deploy' }
        @{ Case = 'a string exit code'; Field = 'exitCode'; Value = '0' }
        @{ Case = 'a fractional exit code'; Field = 'exitCode'; Value = 1.5 }
        @{ Case = 'a string timeout flag'; Field = 'timedOut'; Value = 'false' }
        @{ Case = 'an upper-case hash'; Field = 'sha256'; Value = ('A' * 64) }
        @{ Case = 'an empty archive'; Field = 'bytes'; Value = 0 }
        @{ Case = 'an archive above the size limit'; Field = 'bytes'; Value = 2147483649 }
        @{ Case = 'a negative total'; Field = 'total'; Value = -1 }
        @{ Case = 'a fractional count'; Field = 'passed'; Value = 1.5 }
        @{ Case = 'a missing count'; Field = 'failed'; Value = $null }
        @{ Case = 'no run ID'; Field = 'runId'; Value = $null }
    ) {
        { Get-Report (New-ReportLine @{ $Field = $Value }) } |
            Should -Throw "The test run reported an invalid result (fields: $Field)."
    }

    It 'rejects a report without a field' {
        { Get-Report (New-ReportLine -Remove total) } | Should -Throw 'The test run reported an invalid result (fields: total).'
    }

    It "accepts the evidence entry '<Name>'" -ForEach @(
        @{ Name = 'report/index.html' }
        @{ Name = 'screenshots/' }
        @{ Name = 'a/b/c.txt' }
        @{ Name = 'console.log' }
        @{ Name = 'COM10.txt' }
    ) {
        Test-EntryName $Name | Should -BeTrue
    }

    It "rejects the evidence entry '<Name>'" -ForEach @(
        @{ Name = '' }
        @{ Name = '/abs.txt' }
        @{ Name = 'a\b.txt' }
        @{ Name = '../evil.txt' }
        @{ Name = 'a/../b.txt' }
        @{ Name = './a.txt' }
        @{ Name = 'a//b.txt' }
        @{ Name = 'C:/x.txt' }
        @{ Name = 'a/b./c.txt' }
        @{ Name = 'a/b /c.txt' }
        @{ Name = 'NUL' }
        @{ Name = 'aux.txt' }
        @{ Name = 'lpt1/x.txt' }
        @{ Name = "a`tb.txt" }
        @{ Name = ('a' * 401) }
        @{ Name = 'a?.txt' }
    ) {
        Test-EntryName $Name | Should -BeFalse
    }

    It 'extracts nested evidence' {
        $destination = Expand-TestEvidence -Name 'nested' -Entries ([ordered]@{
            'report/'                 = ''
            'report/index.html'       = '<html/>'
            'traces/chromium/a.zip'   = 'trace'
        })
        Get-Content -LiteralPath (Join-Path $destination 'report\index.html') -Raw | Should -BeExactly '<html/>'
        Get-Content -LiteralPath (Join-Path $destination 'traces\chromium\a.zip') -Raw | Should -BeExactly 'trace'
    }

    It 'checks every entry before writing anything' {
        { Expand-TestEvidence -Name 'escape' -Entries ([ordered]@{ 'report/index.html' = 'ok'; '../evil.txt' = 'evil' }) } |
            Should -Throw "*unsafe entry name '../evil.txt'*"
        Test-Path -LiteralPath (Join-Path $TestDrive 'escape-out') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $TestDrive 'evil.txt') | Should -BeFalse
    }

    It 'refuses archives with more entries than the limit' {
        { Expand-TestEvidence -Name 'many' -Entries ([ordered]@{ 'a.txt' = 'a'; 'b.txt' = 'b' }) -Limit MaxEvidenceEntries -Value 1 } |
            Should -Throw '*more than 1 entries*'
        Test-Path -LiteralPath (Join-Path $TestDrive 'many-out') | Should -BeFalse
        InModuleScope AzureDevVm { $script:MaxEvidenceEntries } | Should -Be 20000
    }

    It 'refuses archives that expand beyond the size limit' {
        { Expand-TestEvidence -Name 'large' -Entries ([ordered]@{ 'a.txt' = 'abcd' }) -Limit MaxEvidenceExtractedBytes -Value 3 } |
            Should -Throw '*expands beyond the size limit*'
        Test-Path -LiteralPath (Join-Path $TestDrive 'large-out') | Should -BeFalse
        InModuleScope AzureDevVm { $script:MaxEvidenceExtractedBytes } | Should -Be 8GB
    }
}

Describe 'VM-side headed test run' {
    BeforeAll {
        $runScript = Get-Content -LiteralPath $script:testRunScriptPath -Raw
        $runTokens = $null
        $runErrors = $null
        $runAst = [System.Management.Automation.Language.Parser]::ParseFile($script:testRunScriptPath, [ref] $runTokens, [ref] $runErrors)

        function Get-RunScriptAssignmentValue {
            param([Parameter(Mandatory)][string] $Variable)
            $assignment = $runAst.Find({
                param($node)
                $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
                $node.Left.Extent.Text -ceq $Variable
            }, $false)
            return $assignment.Right
        }

        function Assert-RunScriptOrder {
            param([Parameter(Mandatory)][string[]] $Landmarks)
            $previous = -1
            foreach ($landmark in $Landmarks) {
                $position = $runScript.IndexOf($landmark, [StringComparison]::Ordinal)
                $position | Should -BeGreaterThan $previous -Because "'$landmark' must follow the previous step"
                $previous = $position
            }
        }

        function ConvertTo-TestBase64Url {
            param([Parameter(Mandatory)][string] $Value)
            return [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($Value)).TrimEnd('=').Replace('+', '-').Replace('/', '_')
        }

        function Invoke-WindowsPowerShellProbe {
            param([Parameter(Mandatory)][string] $Script)
            $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($Script))
            return (powershell.exe -NoProfile -NonInteractive -EncodedCommand $encoded) -join "`n"
        }

        $runnerValue = Get-RunScriptAssignmentValue '$runnerSource'
        $runnerSource = $runnerValue.Expression.Value
        $runnerExtent = $runnerValue.Extent
        $systemCode = $runScript.Remove($runnerExtent.StartOffset, $runnerExtent.EndOffset - $runnerExtent.StartOffset)
        $runnerPath = Join-Path $TestDrive 'runner.ps1'
        Set-Content -LiteralPath $runnerPath -Value $runnerSource
        $testRunSchema = Get-Content -LiteralPath (Join-Path $script:root '.agency\vm-test-run.schema.json') -Raw | ConvertFrom-Json
        $vmSchema = Get-Content -LiteralPath (Join-Path $script:root '.agency\azure-dev-vm.schema.json') -Raw | ConvertFrom-Json
        $validParameters = @{
            Organization       = 'contoso'
            Project            = 'Web'
            Repository         = 'web-tests'
            Commit             = $script:testCommit
            ProjectPath        = 'tests/Web.Tests/Web.Tests.csproj'
            SettingsPath       = 'tests/Web.Tests/headed.runsettings'
            TestFilter         = ConvertTo-TestBase64Url 'TestCategory=Smoke'
            Browser            = 'chromium'
            TimeoutMinutes     = '30'
            Username           = 'pwtester'
            StorageAccount     = 'stdevvmevidence'
            Container          = 'playwright-evidence'
            IdentityResourceId = ConvertTo-TestBase64Url $script:identityId
            VmName             = 'devvm-intvs'
            RunId              = '20261116T120000Z-0123abcd'
            AccessToken        = $script:testToken
        }
    }

    It 'parses in PowerShell 7 and Windows PowerShell and is ASCII-only' {
        $runErrors.Count | Should -Be 0
        $runScript.Substring($runnerExtent.StartOffset, $runnerExtent.EndOffset - $runnerExtent.StartOffset) |
            Should -BeExactly $runnerExtent.Text
        $runnerErrors = $null
        [System.Management.Automation.Language.Parser]::ParseInput($runnerSource, [ref] $null, [ref] $runnerErrors) | Out-Null
        $runnerErrors.Count | Should -Be 0
        [System.IO.File]::ReadAllText($script:testRunScriptPath) | Should -Not -Match '[^\x00-\x7F]'
        $probe = @'
$tokens = $null
$errors = $null
[void][System.Management.Automation.Language.Parser]::ParseFile('__SCRIPT__', [ref] $tokens, [ref] $errors)
$first = $errors.Count
[void][System.Management.Automation.Language.Parser]::ParseFile('__RUNNER__', [ref] $tokens, [ref] $errors)
'{0}|{1}' -f $first, $errors.Count
'@.Replace('__SCRIPT__', $script:testRunScriptPath).Replace('__RUNNER__', $runnerPath)
        Invoke-WindowsPowerShellProbe $probe | Should -BeExactly '0|0'
    } -Skip:(-not $IsWindows)

    It 'validates input with the same rules as the host' {
        $vmNames = & ([scriptblock]::Create((Get-RunScriptAssignmentValue '$reservedNames').Extent.Text))
        $hostNames = InModuleScope AzureDevVm { $script:ReservedAdminNames + $script:BuiltInLocalAccountNames }
        ($vmNames | Sort-Object) -join ',' | Should -BeExactly (($hostNames | Sort-Object) -join ',')
        $browsers = & ([scriptblock]::Create((Get-RunScriptAssignmentValue '$allowedBrowsers').Extent.Text))
        $browsers | Should -Be @($testRunSchema.properties.test.properties.browser.enum)
        $vmHost = & ([scriptblock]::Create((Get-RunScriptAssignmentValue '$azureDevOpsHost').Extent.Text))
        $vmHost | Should -BeExactly (InModuleScope AzureDevVm { $script:AzureDevOpsHost })
        foreach ($pattern in @(
            $testRunSchema.properties.source.properties.organization.pattern,
            $testRunSchema.'$defs'.azureDevOpsName.pattern,
            $testRunSchema.properties.source.properties.ref.oneOf[0].properties.commit.pattern,
            $testRunSchema.properties.test.properties.filter.pattern,
            $vmSchema.properties.interactiveTestSession.properties.username.pattern,
            $vmSchema.properties.evidence.properties.containerName.pattern,
            $vmSchema.properties.evidence.properties.identityResourceId.pattern,
            $vmSchema.properties.vm.properties.name.pattern
        )) {
            $runScript | Should -Match ([regex]::Escape("-cnotmatch '$pattern'")) -Because $pattern
        }
        $pathPattern = '^[A-Za-z0-9_][A-Za-z0-9_.-]*(?:/[A-Za-z0-9_.-]+)*\.'
        $runScript | Should -Match ([regex]::Escape("'$pathPattern' + `$Extension + '`$'"))
        $testRunSchema.properties.test.properties.projectPath.pattern | Should -BeExactly ($pathPattern + 'csproj$')
        $testRunSchema.properties.test.properties.settingsPath.pattern | Should -BeExactly ($pathPattern + 'runsettings$')
        $vmSchema.properties.evidence.properties.storageAccountResourceId.pattern.EndsWith('/storageAccounts/[a-z0-9]{3,24}$') |
            Should -BeTrue
        $runScript | Should -Match ([regex]::Escape("`$StorageAccount -cnotmatch '^[a-z0-9]{3,24}`$'"))
    }

    It 'declares every parameter the plan passes and nothing more' {
        $vmConfig = Assert-Config -ConfigPath $script:internalExamplePath
        $testConfig = Assert-TestRunConfig -ConfigPath $script:testRunExamplePath
        $plan = New-VmTestRunPlan -VmConfig $vmConfig -TestConfig $testConfig -Source (New-TestRunSource)
        $run = $plan.commands | Where-Object step -eq 'Run the headed Playwright tests'
        $start = [Array]::IndexOf($run.arguments, '--parameters') + 1
        $end = [Array]::IndexOf($run.arguments, '--protected-parameters')
        $planNames = @($run.arguments[$start..($end - 1)] | ForEach-Object { ($_ -split '=', 2)[0] }) +
            @(($run.arguments[$end + 1] -split '=', 2)[0])
        $parameters = $runAst.ParamBlock.Parameters
        $scriptNames = @($parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        $mandatory = @($parameters | Where-Object { $_.Attributes.Extent.Text -match 'Mandatory' } | ForEach-Object { $_.Name.VariablePath.UserPath })
        ($planNames | Sort-Object) -join ',' | Should -BeExactly (($scriptNames | Sort-Object) -join ',')
        @($mandatory | Where-Object { $planNames -cnotcontains $_ }) | Should -BeNullOrEmpty
        @($scriptNames | Where-Object { $mandatory -cnotcontains $_ }) | Should -Be @('SettingsPath', 'TestFilter')
    }

    It 'uses the access token only to download the sources and discards it' {
        $code = $runScript -split "`r?`n" | Where-Object { $_ -notmatch '^\s*#' }
        @($code | Where-Object { $_ -match '\$AccessToken\b' } | ForEach-Object Trim) | Should -Be @(
            '[Parameter(Mandatory)][string] $AccessToken',
            'if ($AccessToken.Length -gt 16384 -or $AccessToken -cnotmatch ''^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*$'') {',
            '$request.Headers.Add(''Authorization'', ''Bearer '' + $AccessToken)',
            '$AccessToken = $null',
            'if (-not [string]::IsNullOrEmpty($AccessToken)) {',
            '$message = $message.Replace($AccessToken, ''[REDACTED]'')',
            '$AccessToken = $null'
        )
        $runScript | Should -Match ([regex]::Escape('if (Test-AzureDevOpsAuthorizationTarget -Uri $current) {'))
        $runScript | Should -Match ([regex]::Escape('$request.AllowAutoRedirect = $false'))
    }

    It 'gives the runner no Azure DevOps access and uploads with the managed identity' {
        $runnerSource | Should -Not -Match 'AccessToken'
        $runnerSource | Should -Not -Match ([regex]::Escape('dev.azure.com'))
        $runnerSource | Should -Match ([regex]::Escape("'http://169.254.169.254/metadata/identity/oauth2/token?api-version="))
        $runnerSource | Should -Match ([regex]::Escape("'&msi_res_id=' + [Uri]::EscapeDataString(`$settings.identityResourceId)"))
        $runnerSource | Should -Match ([regex]::Escape("`$request.Headers.Add('If-None-Match', '*')"))
        $runnerSource | Should -Match ([regex]::Escape('$env:AGENCY_EVIDENCE_DIR = '))
    }

    It 'discards the token before extracting and locks down the results before starting the task' {
        Assert-RunScriptOrder @(
            '$AccessToken -cnotmatch',
            '.IsSystem)',
            'Add-Type -TypeDefinition $nativeSource',
            'Save-SourceArchive -Destination $archivePath',
            '$AccessToken = $null',
            'Expand-SourceArchive -Path $archivePath -Destination $sourceDirectory',
            '[System.IO.File]::Open($summaryPath, [System.IO.FileMode]::CreateNew',
            'Grant-TestUserAccess -Path $summaryPath -UserSid $userSid -Rights Write -File',
            '-LogonType Interactive -RunLevel Limited',
            'Register-ScheduledTask -TaskPath',
            'Read-RunnerSummary -Path $summaryPath -ExpectedBlob $blobName',
            'Remove-RunDirectory -RunDirectory $runDirectory',
            "Write-Output ('AGENCY_TESTRUN '"
        )
        $runScript | Should -Not -Match ([regex]::Escape('Grant-TestUserAccess -Path $resultsDirectory'))
    }

    It 'never deletes recursively as SYSTEM' {
        $systemCode | Should -Not -Match 'Remove-Item'
        $systemCode | Should -Not -Match '-Recurse'
        $systemCode | Should -Not -Match 'Delete\([^)]*\$true'
        $systemCode | Should -Not -Match 'Microsoft.VisualBasic'
    }

    It 'sends the token only to https://dev.azure.com' {
        $azureDevOpsHost = 'dev.azure.com'
        . ([scriptblock]::Create((Get-ScriptFunctionText -Path $script:testRunScriptPath -Name 'Test-AzureDevOpsAuthorizationTarget')))
        $cases = [ordered]@{
            'https://dev.azure.com/contoso/Web/_apis/git/repositories/web-tests/items?path=%2F' = $true
            'https://DEV.azure.com/contoso'                                                     = $true
            'http://dev.azure.com/contoso'                                                      = $false
            'https://dev.azure.com:8443/contoso'                                                = $false
            'https://user@dev.azure.com/contoso'                                                = $false
            'https://dev.azure.com.example.net/contoso'                                         = $false
            'https://vsblob.dev.azure.com/contoso'                                              = $false
            'https://contoso.blob.core.windows.net/archive.zip'                                 = $false
        }
        foreach ($uri in $cases.Keys) {
            Test-AzureDevOpsAuthorizationTarget -Uri ([Uri] $uri) | Should -Be $cases[$uri] -Because $uri
        }
    }

    It 'checks source archive names like evidence names' {
        . ([scriptblock]::Create((Get-ScriptFunctionText -Path $script:testRunScriptPath -Name 'Test-ArchiveEntryName')))
        foreach ($name in @(
            'repo/tests/Web.csproj', 'repo/', 'console.log', 'COM10.txt', '', '/abs.txt', 'a\b.txt', '../evil.txt',
            'a/../b.txt', './a.txt', 'a//b.txt', 'C:/x.txt', 'a/b./c.txt', 'a/b /c.txt', 'NUL', 'aux.txt',
            'lpt1/x.txt', "a`tb.txt", 'a?.txt', 'a|b.txt'
        )) {
            $expected = InModuleScope AzureDevVm -Parameters @{ Name = $name } { param($Name) Test-EvidenceEntryName -Name $Name }
            Test-ArchiveEntryName -Name $name | Should -Be $expected -Because "'$name'"
        }
    }

    It 'removes the runner tree without following links in Windows PowerShell' {
        $directory = Join-Path $TestDrive 'tree-probe'
        New-Item -ItemType Directory -Path $directory | Out-Null
        $functionsPath = Join-Path $directory 'functions.ps1'
        Set-Content -LiteralPath $functionsPath -Value (Get-ScriptFunctionText -Path $runnerPath -Name 'Remove-DirectoryTree')
        $probe = @'
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. '__DIR__\functions.ps1'
$outside = '__DIR__\outside'
$tree = '__DIR__\tree'
[void][IO.Directory]::CreateDirectory($outside)
[IO.File]::WriteAllText("$outside\keep.txt", 'keep')
[void][IO.Directory]::CreateDirectory("$tree\a\b")
[IO.File]::WriteAllText("$tree\a\b\file.txt", 'x')
[IO.File]::WriteAllText("$tree\top.txt", 'x')
New-Item -ItemType Junction -Path "$tree\a\link" -Value $outside | Out-Null
$first = Remove-DirectoryTree -Path $tree
New-Item -ItemType Junction -Path '__DIR__\rootlink' -Value $outside | Out-Null
$second = Remove-DirectoryTree -Path '__DIR__\rootlink'
$third = Remove-DirectoryTree -Path '__DIR__\missing'
'{0}|{1}|{2}|{3}|{4}|{5}' -f $first, [IO.Directory]::Exists($tree), $second, [IO.Directory]::Exists('__DIR__\rootlink'), $third, [IO.File]::Exists("$outside\keep.txt")
'@.Replace('__DIR__', $directory)
        Invoke-WindowsPowerShellProbe $probe | Should -BeExactly '0|False|0|False|0|True'
    } -Skip:(-not $IsWindows)

    It 'accepts only a well-formed summary for this run in Windows PowerShell' {
        $directory = Join-Path $TestDrive 'summary-probe'
        New-Item -ItemType Directory -Path $directory | Out-Null
        Set-Content -LiteralPath (Join-Path $directory 'functions.ps1') -Value (Get-ScriptFunctionText -Path $script:testRunScriptPath -Name 'Read-RunnerSummary')
        $runId = '20261116T120000Z-0123abcd'
        $blob = "testruns/devvm-intvs/$runId/evidence.zip"
        function New-Summary {
            param([hashtable] $Overrides = @{}, [string[]] $Remove = @())
            $summary = [ordered]@{
                schemaVersion = 1; runId = $runId; uploaded = $true; errorStage = $null; failedPhase = $null; exitCode = 0
                timedOut = $false; blob = $blob; sha256 = 'a' * 64; bytes = 1024; total = 3; passed = 3; failed = 0
            }
            foreach ($key in $Overrides.Keys) {
                $summary[$key] = $Overrides[$key]
            }
            foreach ($key in $Remove) {
                $summary.Remove($key)
            }
            return $summary | ConvertTo-Json -Compress
        }
        $cases = [ordered]@{
            valid        = New-Summary
            notUploaded  = New-Summary @{ uploaded = $false; errorStage = 'upload'; sha256 = $null; bytes = 0 }
            testFailed   = New-Summary @{ failedPhase = 'test'; exitCode = 1; passed = 2; failed = 1 }
            empty        = ''
            missing      = $null
            tooLarge     = '{"padding":"' + ('x' * 70000) + '"}'
            badJson      = '{not json'
            noFailed     = New-Summary -Remove failed
            otherRun     = New-Summary @{ runId = '20261116T120000Z-ffffffff' }
            otherBlob    = New-Summary @{ blob = 'testruns/other-vm/evidence.zip' }
            upperSha     = New-Summary @{ sha256 = 'A' * 64 }
            noBytes      = New-Summary @{ bytes = 0 }
            tooManyBytes = New-Summary @{ bytes = 2147483649 }
            stringCount  = New-Summary @{ total = '3' }
            stringFlag   = New-Summary @{ uploaded = 'true' }
            badStage     = New-Summary @{ errorStage = 'cleanup' }
            badPhase     = New-Summary @{ failedPhase = 'Test' }
        }
        $expected = @{
            valid       = 'ok:3:True'
            notUploaded = 'ok:3:False'
            testFailed  = 'ok:3:True'
            empty       = 'The runner did not write a summary.'
            missing     = 'The runner did not write a summary.'
            tooLarge    = 'The runner summary is too large.'
            badJson     = 'The runner summary is not valid JSON.'
            noFailed    = "The runner summary has no 'failed'."
        }
        foreach ($name in $cases.Keys) {
            if ($null -ne $cases[$name]) {
                [System.IO.File]::WriteAllText((Join-Path $directory "$name.json"), $cases[$name])
            }
        }
        $probe = @'
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$RunId = '__RUNID__'
$maxSummaryBytes = 65536
$maxDownloadBytes = [long] 2147483648
. '__DIR__\functions.ps1'
foreach ($name in '__NAMES__'.Split(',')) {
    try {
        $summary = Read-RunnerSummary -Path ('__DIR__\' + $name + '.json') -ExpectedBlob '__BLOB__'
        $name + '=ok:' + $summary.total + ':' + $summary.uploaded
    }
    catch {
        $name + '=' + $_.Exception.Message
    }
}
'@.Replace('__DIR__', $directory).Replace('__RUNID__', $runId).Replace('__BLOB__', $blob).Replace('__NAMES__', (@($cases.Keys) -join ','))
        $actual = @{}
        foreach ($line in (Invoke-WindowsPowerShellProbe $probe) -split "`n") {
            $name, $value = $line -split '=', 2
            $actual[$name] = $value
        }
        foreach ($name in $cases.Keys) {
            $want = if ($expected.ContainsKey($name)) { $expected[$name] } else { 'The runner summary is invalid.' }
            $actual[$name] | Should -BeExactly $want -Because $name
        }
    } -Skip:(-not $IsWindows)

    It 'extracts only safe repository archives in Windows PowerShell' {
        $directory = Join-Path $TestDrive 'archive-probe'
        New-Item -ItemType Directory -Path $directory | Out-Null
        Set-Content -LiteralPath (Join-Path $directory 'functions.ps1') -Value (
            Get-ScriptFunctionText -Path $script:testRunScriptPath -Name @('Test-ArchiveEntryName', 'Expand-SourceArchive')
        )
        $archives = [ordered]@{
            good      = [ordered]@{ 'repo/' = ''; 'repo/tests/Web.Tests.csproj' = '<Project />'; 'repo/README.md' = 'readme' }
            traversal = [ordered]@{ 'repo/README.md' = 'readme'; '../evil.txt' = 'evil' }
            colon     = [ordered]@{ 'a:b.txt' = 'x' }
            tooMany   = [ordered]@{ 'a.txt' = 'a'; 'b.txt' = 'b'; 'c.txt' = 'c' }
            tooBig    = [ordered]@{ 'a.txt' = 'abcd' }
        }
        foreach ($name in $archives.Keys) {
            [System.IO.File]::WriteAllBytes((Join-Path $directory "$name.zip"), (New-TestZipBytes $archives[$name]))
        }
        $probe = @'
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
. '__DIR__\functions.ps1'
foreach ($case in 'good|100|1000;traversal|100|1000;colon|100|1000;tooMany|2|1000;tooBig|100|3'.Split(';')) {
    $name, $entries, $bytes = $case.Split('|')
    $maxArchiveEntries = [int] $entries
    $maxExtractedBytes = [long] $bytes
    $destination = '__DIR__\out-' + $name
    [void][IO.Directory]::CreateDirectory($destination)
    try {
        Expand-SourceArchive -Path ('__DIR__\' + $name + '.zip') -Destination $destination
        $files = @(Get-ChildItem -LiteralPath $destination -Recurse -File | Sort-Object FullName | ForEach-Object {
            $_.FullName.Substring($destination.Length + 1) + ':' + [IO.File]::ReadAllText($_.FullName)
        })
        $name + '=ok:' + ($files -join ',')
    }
    catch {
        $name + '=' + $_.Exception.Message
    }
}
'@.Replace('__DIR__', $directory)
        (Invoke-WindowsPowerShellProbe $probe) -split "`n" | Should -Be @(
            'good=ok:repo\README.md:readme,repo\tests\Web.Tests.csproj:<Project />',
            "traversal=The repository archive contains a path that cannot be extracted on Windows: '../evil.txt'.",
            "colon=The repository archive contains a path that cannot be extracted on Windows: 'a:b.txt'.",
            'tooMany=The repository archive has more than 2 entries.',
            'tooBig=The repository archive expands beyond the size limit.'
        )
        Test-Path -LiteralPath (Join-Path $directory 'evil.txt') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $directory 'out-traversal\repo') | Should -BeFalse
    } -Skip:(-not $IsWindows)

    It 'rejects <Case> before touching the VM' -ForEach @(
        @{ Case = 'an organization with a leading hyphen'; Override = @{ Organization = '-contoso' }; Expected = "*Invalid Organization '-contoso'*" }
        @{ Case = 'a project name with a space'; Override = @{ Project = 'Web App' }; Expected = "*Invalid Project 'Web App'*" }
        @{ Case = 'a repository name starting with a dot'; Override = @{ Repository = '.hidden' }; Expected = "*Invalid Repository '.hidden'*" }
        @{ Case = 'an upper-case commit'; Override = @{ Commit = ('ABCDEF0123' * 4) }; Expected = '*Invalid Commit*' }
        @{ Case = 'a project path with a parent segment'; Override = @{ ProjectPath = 'tests/../Web.csproj' }; Expected = "*Invalid ProjectPath 'tests/../Web.csproj'*" }
        @{ Case = 'a project path with a backslash'; Override = @{ ProjectPath = 'tests\Web.csproj' }; Expected = '*Invalid ProjectPath*' }
        @{ Case = 'a solution instead of a project'; Override = @{ ProjectPath = 'Web.sln' }; Expected = "*Invalid ProjectPath 'Web.sln'*" }
        @{ Case = 'a settings path with a current-folder segment'; Override = @{ SettingsPath = 'tests/./headed.runsettings' }; Expected = '*Invalid SettingsPath*' }
        @{ Case = 'a filter that is not base64url'; Override = @{ TestFilter = 'a+b/' }; Expected = 'Invalid TestFilter.' }
        @{ Case = 'a filter with an impossible base64url length'; Override = @{ TestFilter = 'abcde' }; Expected = 'Invalid TestFilter.' }
        @{ Case = 'a filter with a disallowed character'; Encode = @{ TestFilter = 'TestCategory=Smoke;calc' }; Expected = 'Invalid TestFilter.' }
        @{ Case = 'a browser in the wrong case'; Override = @{ Browser = 'Chromium' }; Expected = "*Unsupported Browser 'Chromium'*" }
        @{ Case = 'a timeout below the minimum'; Override = @{ TimeoutMinutes = '4' }; Expected = "*Invalid TimeoutMinutes '4'*" }
        @{ Case = 'a timeout above the maximum'; Override = @{ TimeoutMinutes = '241' }; Expected = "*Invalid TimeoutMinutes '241'*" }
        @{ Case = 'a hexadecimal timeout'; Override = @{ TimeoutMinutes = '0x10' }; Expected = "*Invalid TimeoutMinutes '0x10'*" }
        @{ Case = 'an upper-case user name'; Override = @{ Username = 'PwTester' }; Expected = "*Invalid Username 'PwTester'*" }
        @{ Case = 'a reserved user name'; Override = @{ Username = 'admin' }; Expected = "*Username 'admin' is reserved*" }
        @{ Case = 'an upper-case storage account'; Override = @{ StorageAccount = 'StDevVm' }; Expected = "*Invalid StorageAccount 'StDevVm'*" }
        @{ Case = 'a container with a double hyphen'; Override = @{ Container = 'play--evidence' }; Expected = "*Invalid Container 'play--evidence'*" }
        @{ Case = 'an identity that is not base64url'; Override = @{ IdentityResourceId = '/subscriptions/x' }; Expected = 'Invalid IdentityResourceId.' }
        @{ Case = 'a storage account instead of an identity'; Encode = @{ IdentityResourceId = '/subscriptions/22222222-2222-4222-8222-222222222222/resourceGroups/rg/providers/Microsoft.Storage/storageAccounts/stdevvmevidence' }; Expected = 'Invalid IdentityResourceId.' }
        @{ Case = 'a VM name starting with a digit'; Override = @{ VmName = '1devvm' }; Expected = "*Invalid VmName '1devvm'*" }
        @{ Case = 'an upper-case run ID'; Override = @{ RunId = '20261116T120000Z-0123ABCD' }; Expected = "*Invalid RunId '20261116T120000Z-0123ABCD'*" }
        @{ Case = 'a token that is not a JWT'; Override = @{ AccessToken = 'not-a-jwt' }; Expected = 'Invalid AccessToken.' }
        @{ Case = 'a token with a scheme prefix'; Override = @{ AccessToken = 'Bearer eyJ0eXAiOiJKV1QifQ.eyJhdWQiOiJ0ZXN0In0.c2ln' }; Expected = 'Invalid AccessToken.' }
        @{ Case = 'a caller other than SYSTEM'; Override = @{}; Expected = 'This script must run as SYSTEM through Azure Run Command.' }
        @{ Case = 'a caller other than SYSTEM without optional values'; Override = @{ SettingsPath = ''; TestFilter = '' }; Expected = 'This script must run as SYSTEM through Azure Run Command.' }
    ) {
        $parameters = $validParameters.Clone()
        if ($Override) {
            foreach ($key in @($Override.Keys)) {
                $parameters[$key] = $Override[$key]
            }
        }
        if ($Encode) {
            foreach ($key in @($Encode.Keys)) {
                $parameters[$key] = ConvertTo-TestBase64Url $Encode[$key]
            }
        }
        $programData = Join-Path $TestDrive ('programdata-' + [Guid]::NewGuid().ToString('n'))
        New-Item -ItemType Directory -Path $programData | Out-Null
        Invoke-WindowsPowerShellScript -Path $script:testRunScriptPath -ProgramData $programData -Parameters $parameters |
            Should -BeLike $Expected
        @(Get-ChildItem -LiteralPath $programData -Force) | Should -BeNullOrEmpty
    } -Skip:(-not $IsWindows)
}
