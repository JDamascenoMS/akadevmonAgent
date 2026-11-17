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
