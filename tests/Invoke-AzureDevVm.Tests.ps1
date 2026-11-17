#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    $script:root = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:root 'scripts\AzureDevVm.psm1') -Force
    $script:examplePath = Join-Path $script:root '.agency\azure-dev-vm.example.json'
    $script:installerPath = Join-Path $script:root 'scripts\Install-DeveloperToolchain.ps1'

    function New-TestConfigFile {
        param(
            [Parameter(Mandatory)][string] $Name,
            [Parameter(Mandatory)][scriptblock] $Mutate
        )
        $config = Get-Content -LiteralPath $script:examplePath -Raw | ConvertFrom-Json
        & $Mutate $config
        $path = Join-Path $TestDrive $Name
        $config | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $path
        return $path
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
}
