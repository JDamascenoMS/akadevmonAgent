$pluginRoot = Split-Path -Parent $PSScriptRoot
$scriptPath = Join-Path $pluginRoot 'skills\install-vs\scripts\install-vs.ps1'
. $scriptPath
$getFixedReleasesImplementation = ${function:Get-FixedReleases}

function Test-Throws {
    param([scriptblock]$Action)
    try {
        & $Action | Out-Null
        $false
    }
    catch {
        $true
    }
}

Describe 'install-vs package' {
    It 'declares the slash command and skill' {
        $command = Get-Content -LiteralPath (
            Join-Path $pluginRoot 'commands\install-vs.md'
        ) -Raw
        $skill = Get-Content -LiteralPath (
            Join-Path $pluginRoot 'skills\install-vs\SKILL.md'
        ) -Raw

        $command | Should Match '(?m)^name: install-vs\r?$'
        $command | Should Match '\$ARGUMENTS'
        $command | Should Match -- '--i'
        $command | Should Match 'COPILOT_PLUGIN_ROOT'
        $skill | Should Match '(?m)^name: install-vs\r?$'
    }

    It 'has valid plugin and Agency metadata' {
        $plugin = Get-Content -LiteralPath (
            Join-Path $pluginRoot '.claude-plugin\plugin.json'
        ) -Raw | ConvertFrom-Json
        $agency = Get-Content -LiteralPath (
            Join-Path $pluginRoot 'agency.json'
        ) -Raw | ConvertFrom-Json

        $plugin.name | Should Be 'install-vs'
        ($agency.engines -contains 'copilot') | Should Be $true
        ($agency.platforms -contains 'windows') | Should Be $true
        $agency.category | Should Be 'developer-tools'
    }
}

Describe 'Visual Studio version resolution' {
    It 'normalizes a decorated product display version' {
        Get-NormalizedVersion '17.14.39 (August 2026)' | Should Be '17.14.39'
    }

    It 'maps product aliases to their evergreen channels' {
        Mock Get-ChannelTarget {
            param($Product)
            [pscustomobject]@{ Requested = $Product }
        }

        (Resolve-RequestedVersion latest).Requested | Should Be 'latest'
        (Resolve-RequestedVersion 2026).Requested | Should Be '2026'
        (Resolve-RequestedVersion 18).Requested | Should Be '2026'
        (Resolve-RequestedVersion 2022).Requested | Should Be '2022'
        (Resolve-RequestedVersion 17).Requested | Should Be '2022'
    }

    It 'selects the newest matching minor release' {
        Mock Get-FixedReleases {
            @(
                [pscustomobject]@{
                    Version = '18.9.0'; ProductYear = '2026'; ProductMajor = 18
                    BuildVersion = '18.9.12000.1'
                    ProductLineVersion = '18'; Uri = [uri]'https://download.visualstudio.microsoft.com/download/pr/c/cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc/vs_Enterprise.exe'
                    Sha256 = 'c' * 64
                }
                [pscustomobject]@{
                    Version = '18.9.2'; ProductYear = '2026'; ProductMajor = 18
                    BuildVersion = '18.9.12120.119'
                    ProductLineVersion = '18'; Uri = [uri]'https://download.visualstudio.microsoft.com/download/pr/a/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/vs_Enterprise.exe'
                    Sha256 = 'a' * 64
                }
                [pscustomobject]@{
                    Version = '18.9.1'; ProductYear = '2026'; ProductMajor = 18
                    BuildVersion = '18.9.12050.1'
                    ProductLineVersion = '18'; Uri = [uri]'https://download.visualstudio.microsoft.com/download/pr/b/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/vs_Enterprise.exe'
                    Sha256 = 'b' * 64
                }
            )
        }

        $target = Resolve-RequestedVersion '18.9'
        $target.Version | Should Be '18.9.2'
        $target.IsEvergreen | Should Be $false
    }

    It 'keeps parsed fixed releases in descending version order' {
        $html = @'
<table>
<tr><td>Stable</td><td>18.9.0</td><td><a href="https://download.visualstudio.microsoft.com/download/pr/c/cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc/vs_Enterprise.exe">Enterprise</a></td><td>18.9.12000.1</td></tr>
<tr><td>Stable</td><td>18.9.2</td><td><a href="https://download.visualstudio.microsoft.com/download/pr/a/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/vs_Enterprise.exe">Enterprise</a></td><td>18.9.12120.119</td></tr>
<tr><td>Stable</td><td>18.9.1</td><td><a href="https://download.visualstudio.microsoft.com/download/pr/b/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/vs_Enterprise.exe">Enterprise</a></td><td>18.9.12050.1</td></tr>
</table>
'@
        Mock Invoke-WebRequestCompatible {
            [pscustomobject]@{ Content = $html }
        }

        $releases = @(& $getFixedReleasesImplementation -ProductYear 2026)
        $releases[0].Version | Should Be '18.9.2'
        $releases[1].Version | Should Be '18.9.1'
        $releases[2].Version | Should Be '18.9.0'
    }

    It 'rejects invalid and unpublished versions' {
        Mock Get-FixedReleases { @() }

        (Test-Throws { Resolve-RequestedVersion 'preview' }) | Should Be $true
        (Test-Throws { Resolve-RequestedVersion '19.0' }) | Should Be $true
        (Test-Throws { Resolve-RequestedVersion '18.99.99' }) | Should Be $true
    }

    It 'round-trips the exact validated target through UAC elevation' {
        $target = [pscustomobject]@{
            Requested = 'latest'; Version = '18.9.2'
            BuildVersion = '18.9.12120.119'; ProductYear = '2026'
            ProductMajor = 18; ProductLineVersion = '18'
            Uri = [uri]'https://download.visualstudio.microsoft.com/download/pr/a/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/vs_Enterprise.exe'
            Sha256 = 'a' * 64; IsEvergreen = $true
        }

        $payload = ConvertTo-ResolvedTargetBase64 -Target $target
        $restored = ConvertFrom-ResolvedTargetBase64 -Value $payload
        $restored.Version | Should Be $target.Version
        $restored.BuildVersion | Should Be $target.BuildVersion
        $restored.Uri.AbsoluteUri | Should Be $target.Uri.AbsoluteUri
        $restored.Sha256 | Should Be $target.Sha256
        $restored.IsEvergreen | Should Be $true
    }

    It 'rejects a tampered elevated target payload' {
        $target = [pscustomobject]@{
            Requested = 'latest'; Version = '18.9.2'
            BuildVersion = '18.9.12120.119'; ProductYear = '2026'
            ProductMajor = 18; ProductLineVersion = '18'
            Uri = 'https://example.com/a/vs_Enterprise.exe'
            Sha256 = 'a' * 64; IsEvergreen = $true
        }
        $payload = ConvertTo-ResolvedTargetBase64 -Target $target
        (Test-Throws { ConvertFrom-ResolvedTargetBase64 -Value $payload }) |
            Should Be $true
    }
}

Describe 'Visual Studio bootstrapper security' {
    It 'accepts only the expected Microsoft host, hash path, and Enterprise file' {
        $trusted = ConvertTo-TrustedBootstrapperMetadata -Uri (
            [uri]'https://download.visualstudio.microsoft.com/download/pr/example/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/vs_Enterprise.exe'
        )
        $trusted.Sha256 | Should Be ('a' * 64)

        (Test-Throws {
            ConvertTo-TrustedBootstrapperMetadata -Uri (
                [uri]'https://example.com/download/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/vs_Enterprise.exe'
            )
        }) | Should Be $true
        (Test-Throws {
            ConvertTo-TrustedBootstrapperMetadata -Uri (
                [uri]'https://download.visualstudio.microsoft.com/download/pr/example/nohash/vs_Enterprise.exe'
            )
        }) | Should Be $true
    }

    It 'uses only the fixed workloads and nonrestarting silent arguments' {
        $arguments = @(Get-InstallerArguments)
        ($arguments -contains '--quiet') | Should Be $true
        ($arguments -contains '--wait') | Should Be $true
        ($arguments -contains '--norestart') | Should Be $true
        ($arguments -contains '--includeRecommended') | Should Be $true
        ($arguments -contains 'Microsoft.VisualStudio.Workload.ManagedDesktop') | Should Be $true
        ($arguments -contains 'Microsoft.VisualStudio.Workload.NetWeb') | Should Be $true
    }

    It 'targets an existing installation explicitly for update and modify' {
        $instance = [pscustomobject]@{
            installationPath = 'C:\Program Files\Microsoft Visual Studio\18\Enterprise'
        }
        $update = @(Get-UpdateArguments -Instance $instance)
        $modify = @(Get-ModifyArguments -Instance $instance)

        $update[0] | Should Be 'update'
        ($update -contains '--installPath') | Should Be $true
        ($update -contains '"C:\Program Files\Microsoft Visual Studio\18\Enterprise"') |
            Should Be $true
        $modify[0] | Should Be 'modify'
        ($modify -contains '--installPath') | Should Be $true
        ($modify -contains '--wait') | Should Be $false
        ($modify -contains 'Microsoft.VisualStudio.Workload.ManagedDesktop') |
            Should Be $true
        ($modify -contains 'Microsoft.VisualStudio.Workload.NetWeb') |
            Should Be $true
    }

    It 'rejects an unsigned bootstrapper' {
        $unsigned = Join-Path $TestDrive 'vs_Enterprise.exe'
        Set-Content -LiteralPath $unsigned -Value 'not an executable'
        (Test-Throws { Assert-MicrosoftSigned -Path $unsigned }) | Should Be $true
    }

    It 'verifies integrity and signature before execution' {
        $content = Get-Content -LiteralPath $scriptPath -Raw
        $hashCheck = $content.IndexOf('Assert-FileSha256 -Path $bootstrapperPath')
        $signatureCheck = $content.IndexOf('Assert-MicrosoftSigned -Path $bootstrapperPath')
        $versionCheck = $content.IndexOf('Assert-BootstrapperVersion -Path $bootstrapperPath')
        $execute = $content.IndexOf('Invoke-VisualStudioProcess `', $versionCheck)

        ($hashCheck -gt 0) | Should Be $true
        ($hashCheck -lt $signatureCheck) | Should Be $true
        ($signatureCheck -lt $versionCheck) | Should Be $true
        ($versionCheck -lt $execute) | Should Be $true
    }

    It 'passes the resolved target rather than re-resolving after elevation' {
        $content = Get-Content -LiteralPath $scriptPath -Raw
        $content | Should Match 'ConvertTo-ResolvedTargetBase64 -Target \$Target'
        $content | Should Match '-ResolvedTargetBase64 `"\$targetPayload`"'
        $content | Should Match '-ReportRestartByExitCode'
        $content | Should Match 'Wait-ForInstallation -Target \$target'
        $content | Should Not Match '-Version `"\$\(\$Target\.Version\)`" -Force'
    }
}

Describe 'Visual Studio installation detection' {
    It 'enumerates each vswhere JSON instance independently' {
        $json = '[{"instanceId":"vs18","installationVersion":"18.9.12120.119","catalog":{"productDisplayVersion":"18.9.2","productLineVersion":"18"}},{"instanceId":"vs17","installationVersion":"17.14.37614.0","catalog":{"productDisplayVersion":"17.14.39","productLineVersion":"2022"}}]'
        $instances = @(ConvertFrom-VsWhereJson -Json $json)
        $instances.Count | Should Be 2
        $instances[0].instanceId | Should Be 'vs18'
        $instances[1].instanceId | Should Be 'vs17'
    }
}
