#Requires -Version 7.4
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:BundleRoot = Split-Path -Parent $PSScriptRoot
$script:SecretPrefix = '__AGENCY_SECRET__:'
$script:ArtifactPrefix = '__AGENCY_ARTIFACT__:'
$script:RunIdToken = '__AGENCY_RUN_ID__'
$script:RuntimeSecrets = [System.Collections.Generic.List[string]]::new()
$script:ReservedAdminNames = @(
    'administrator', 'admin', 'user', 'user1', 'test', 'user2', 'test1',
    'user3', 'admin1', '123', 'a', 'actuser', 'adm', 'admin2', 'aspnet',
    'backup', 'console', 'david', 'guest', 'john', 'owner', 'root', 'server',
    'sql', 'support', 'support_388945a0', 'sys', 'test2', 'test3'
)
# Built-in Windows accounts that the interactive test user must never reuse.
$script:BuiltInLocalAccountNames = @('defaultaccount', 'wdagutilityaccount')
$script:VsDropHost = 'vsdrop.microsoft.com'
# vsdrop answers 401 with this resource and tenant in WWW-Authenticate.
$script:VsDropResource = 'https://microsoft.onmicrosoft.com/c7d9c532-1caa-435b-b505-59ee3c539f04'
$script:MicrosoftTenantId = '72f988bf-86f1-41af-91ab-2d7cd011db47'
$script:AzureDevOpsResource = '499b84ac-1321-427f-aa17-267ca6975798'
$script:AzureDevOpsHost = 'dev.azure.com'
# Resource => tenant the token must come from; $null allows any tenant, because
# an Azure DevOps organization can belong to any Microsoft Entra tenant.
$script:AllowedTokenResources = @{
    'https://microsoft.onmicrosoft.com/c7d9c532-1caa-435b-b505-59ee3c539f04' = '72f988bf-86f1-41af-91ab-2d7cd011db47'
    '499b84ac-1321-427f-aa17-267ca6975798'                                   = $null
}
$script:MaxRemoteFileBytes = 512MB
$script:UnsupportedSdkPackages = [ordered]@{
    'Microsoft.DotNet.SDK.8' = '2026-11-10'
    'Microsoft.DotNet.SDK.9' = '2026-11-10'
}
$script:TestRunStep = 'Run the headed Playwright tests'
# Beyond the test time limit, the VM script may wait 5 minutes for the desktop,
# downloads the sources and gives the runner 20 minutes to archive and upload.
$script:TestRunOverheadMinutes = 45
# Storage Blob Data Contributor and Storage Blob Data Owner.
$script:EvidenceWriterRoleIds = @('ba92f5b4-2d11-453d-a403-e96b0029c9fe', 'b7e6dc6d-f1e8-4753-8033-0f276bb0955b')
$script:MaxEvidenceBytes = 2GB
$script:MaxEvidenceExtractedBytes = 8GB
$script:MaxEvidenceEntries = 20000
$script:GuidPattern = '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'

#region Configuration

function Assert-Config {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ConfigPath
    )

    $resolvedConfigPath = (Resolve-Path -LiteralPath $ConfigPath).Path
    $schemaPath = Join-Path $script:BundleRoot '.agency\azure-dev-vm.schema.json'
    $raw = Get-Content -LiteralPath $resolvedConfigPath -Raw

    try {
        $isValid = Test-Json -Json $raw -SchemaFile $schemaPath -ErrorAction Stop
    }
    catch {
        throw "Configuration schema validation failed: $($_.Exception.Message)"
    }

    if (-not $isValid) {
        throw 'Configuration does not conform to .agency/azure-dev-vm.schema.json.'
    }

    $config = $raw | ConvertFrom-Json -Depth 20
    if ($script:ReservedAdminNames -contains $config.vm.adminUsername.ToLowerInvariant()) {
        throw "vm.adminUsername '$($config.vm.adminUsername)' is reserved by Azure."
    }

    $session = Get-PropertyValue $config 'interactiveTestSession'
    if ($session) {
        $testUser = [string] $session.username
        if ($testUser -ieq $config.vm.adminUsername) {
            throw 'interactiveTestSession.username must differ from vm.adminUsername; the test user is a separate non-administrator account.'
        }
        if ($script:ReservedAdminNames -contains $testUser -or $script:BuiltInLocalAccountNames -contains $testUser) {
            throw "interactiveTestSession.username '$testUser' is reserved."
        }
    }

    $evidence = Get-PropertyValue $config 'evidence'
    if ($evidence) {
        if (-not ($session -and $session.enabled)) {
            throw 'evidence requires an enabled interactiveTestSession; only headed test runs upload evidence.'
        }
        if ($evidence.containerName.Contains('--')) {
            throw "evidence.containerName '$($evidence.containerName)' may not contain consecutive hyphens."
        }
    }

    $duplicates = $config.access |
        Group-Object -Property principalObjectId |
        Where-Object Count -gt 1
    if ($duplicates) {
        throw "Each access principal may appear only once. Duplicate: $($duplicates[0].Name)"
    }

    # Microsoft.DevTestLab schedules accept Windows time zone IDs only.
    $ianaTimeZone = $null
    if (-not [System.TimeZoneInfo]::TryConvertWindowsIdToIanaId($config.autoShutdown.timeZone, [ref] $ianaTimeZone)) {
        throw "autoShutdown.timeZone '$($config.autoShutdown.timeZone)' is not a Windows time zone ID such as 'Pacific Standard Time' or 'UTC'."
    }

    return $config
}

function Get-PropertyValue {
    param(
        [AllowNull()] $InputObject,
        [Parameter(Mandatory)][string] $Name
    )

    if ($null -eq $InputObject) {
        return $null
    }
    $property = $InputObject.psobject.Properties[$Name]
    if ($property) {
        return $property.Value
    }
    return $null
}

#endregion

#region Plan construction

function Test-AzCliFileExpansion {
    param([AllowEmptyString()][string] $Value)

    # Mirrors azure.cli.core.commands._expand_file_prefixed_files: Azure CLI
    # replaces any argument (or the text after its first '=') that starts with
    # '@' with the contents of the named file, or reads stdin for '@-'.
    $separator = $Value.IndexOf('=')
    $candidate = if ($separator -ge 0) { $Value.Substring($separator + 1) } else { $Value }
    return $candidate.Length -gt 1 -and $candidate[0] -eq '@'
}

function Test-PlanPlaceholder {
    param([AllowEmptyString()][string] $Value)

    return $Value -match '^(?:[A-Za-z][A-Za-z0-9]*=)?__AGENCY_SECRET__:[a-z0-9-]+$' -or
        $Value -match '^__AGENCY_ARTIFACT__:scripts/[A-Za-z0-9.-]+\.ps1$'
}

function Assert-PlanArgument {
    param([AllowEmptyString()][string[]] $Arguments)

    foreach ($argument in $Arguments) {
        if (Test-PlanPlaceholder $argument) {
            continue
        }
        if ($argument.Contains('__AGENCY_SECRET__') -or $argument.Contains('__AGENCY_ARTIFACT__')) {
            throw "Malformed runtime placeholder in Azure CLI argument '$argument'."
        }
        if (Test-AzCliFileExpansion $argument) {
            throw "Azure CLI would read the argument '$argument' as a file reference. Values may not start with '@'."
        }
    }
}

function ConvertTo-DisplayArgument {
    param([Parameter(Mandatory)][AllowEmptyString()][string] $Value)

    if ($Value -match '^(?:(?<name>[A-Za-z][A-Za-z0-9]*)=)?__AGENCY_SECRET__:(?<secret>[a-z0-9-]+)$') {
        $prefix = if ($Matches['name']) { "$($Matches['name'])=" } else { '' }
        return "$prefix@<runtime-secret:$($Matches['secret'])>"
    }
    if ($Value.StartsWith($script:ArtifactPrefix, [System.StringComparison]::Ordinal)) {
        return "@<verified-artifact:$($Value.Substring($script:ArtifactPrefix.Length))>"
    }
    $Value = $Value.Replace($script:RunIdToken, '<run-id>')
    if ($Value.Length -eq 0) {
        return '""'
    }
    if ($Value -match '^[A-Za-z0-9_./:@=+\[\]-]+$') {
        return $Value
    }
    return "'$($Value.Replace("'", "''"))'"
}

function Format-AzDisplayCommand {
    param([Parameter(Mandatory)][AllowEmptyString()][string[]] $Arguments)

    $displayArguments = $Arguments | ForEach-Object { ConvertTo-DisplayArgument $_ }
    return "az $($displayArguments -join ' ')"
}

function New-PlanCommand {
    param(
        [Parameter(Mandatory)][string] $Step,
        [Parameter(Mandatory)][AllowEmptyString()][string[]] $Arguments
    )

    Assert-PlanArgument $Arguments
    [pscustomobject]@{
        step             = $Step
        kind             = 'az'
        executable       = 'az'
        arguments        = [string[]] $Arguments
        resultArguments  = $null
        cleanupArguments = $null
        command          = Format-AzDisplayCommand $Arguments
    }
}

function New-RunCommandPlanEntry {
    param(
        [Parameter(Mandatory)][pscustomobject] $Config,
        [Parameter(Mandatory)][string] $Step,
        [Parameter(Mandatory)][ValidatePattern('^agency-[a-z0-9-]{1,40}$')][string] $RunCommandName,
        [Parameter(Mandatory)][ValidatePattern('^scripts/[A-Za-z0-9.-]+\.ps1$')][string] $ArtifactPath,
        [AllowEmptyCollection()][string[]] $Parameters = @(),
        [AllowEmptyCollection()][string[]] $ProtectedParameters = @(),
        [Parameter(Mandatory)][ValidateRange(60, 86400)][int] $TimeoutSeconds
    )

    $target = @(
        '--resource-group', $Config.azure.resourceGroupName,
        '--vm-name', $Config.vm.name,
        '--run-command-name', $RunCommandName
    )

    # Run Command passes parameters to the script on its command line; empty
    # values are omitted so the script's parameter defaults apply instead.
    $parameterValues = @($Parameters | Where-Object { $_ -notmatch '=$' })
    $create = @('vm', 'run-command', 'create') + $target + @(
        '--location', $Config.azure.location,
        '--script', "$($script:ArtifactPrefix)$ArtifactPath"
    )
    if ($parameterValues.Count -gt 0) {
        $create += '--parameters'
        $create += $parameterValues
    }
    if ($ProtectedParameters.Count -gt 0) {
        $create += '--protected-parameters'
        $create += $ProtectedParameters
    }
    $create += @(
        '--timeout-in-seconds', [string] $TimeoutSeconds,
        '--async-execution', 'false',
        '--output', 'none',
        '--only-show-errors'
    )
    $result = @('vm', 'run-command', 'show') + $target + @(
        '--instance-view', '--output', 'json', '--only-show-errors'
    )
    $cleanup = @('vm', 'run-command', 'delete') + $target + @('--yes', '--only-show-errors')

    Assert-PlanArgument $create
    Assert-PlanArgument $result
    Assert-PlanArgument $cleanup
    [pscustomobject]@{
        step             = $Step
        kind             = 'runCommand'
        executable       = 'az'
        arguments        = [string[]] $create
        resultArguments  = [string[]] $result
        cleanupArguments = [string[]] $cleanup
        command          = @(
            (Format-AzDisplayCommand $create),
            (Format-AzDisplayCommand $result),
            (Format-AzDisplayCommand $cleanup)
        ) -join [Environment]::NewLine
    }
}

function Get-ArtifactRecord {
    param([Parameter(Mandatory)][ValidatePattern('^scripts/[A-Za-z0-9.-]+\.ps1$')][string] $RelativePath)

    $path = Join-Path $script:BundleRoot $RelativePath
    [pscustomobject]@{
        path   = $RelativePath
        sha256 = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
    }
}

function Get-TagArgument {
    param([Parameter(Mandatory)][pscustomobject] $Config)

    if (-not $Config.azure.tags) {
        return @()
    }
    $tagValues = @($Config.azure.tags.psobject.Properties |
        Sort-Object Name |
        ForEach-Object { "$($_.Name)=$($_.Value)" })
    if ($tagValues.Count -eq 0) {
        return @()
    }
    return @('--tags') + $tagValues
}

function Get-PlanHash {
    param([Parameter(Mandatory)][System.Collections.IDictionary] $HashInput)

    $hashSource = $HashInput | ConvertTo-Json -Depth 20 -Compress
    $hashBytes = [System.Security.Cryptography.SHA256]::HashData(
        [System.Text.Encoding]::UTF8.GetBytes($hashSource)
    )
    return [Convert]::ToHexString($hashBytes).ToLowerInvariant()
}

function New-ApprovedPlanObject {
    param(
        [Parameter(Mandatory)][string] $ResourceId,
        [Parameter(Mandatory)][System.Collections.IEnumerable] $Commands,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]] $ArtifactPaths,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Secrets,
        [AllowEmptyCollection()][string[]] $Warnings = @(),
        [System.Collections.IDictionary] $Bindings = [ordered]@{}
    )

    $commandList = @($Commands)
    $declaredSecrets = @($Secrets | ForEach-Object name)
    foreach ($command in $commandList) {
        foreach ($argument in @($command.arguments)) {
            if ($argument -match '__AGENCY_SECRET__:(?<secret>[a-z0-9-]+)$' -and
                $declaredSecrets -notcontains $Matches['secret']) {
                throw "Plan command '$($command.step)' references undeclared runtime secret '$($Matches['secret'])'."
            }
            if ($argument.StartsWith($script:ArtifactPrefix, [System.StringComparison]::Ordinal) -and
                $ArtifactPaths -notcontains $argument.Substring($script:ArtifactPrefix.Length)) {
                throw "Plan command '$($command.step)' references undeclared artifact '$argument'."
            }
        }
    }

    $artifacts = @($ArtifactPaths | Sort-Object -Unique | ForEach-Object { Get-ArtifactRecord -RelativePath $_ })
    $hashInput = [ordered]@{
        commands  = @($commandList | Select-Object step, kind, executable, arguments, resultArguments, cleanupArguments)
        artifacts = $artifacts
        secrets   = @($Secrets)
    }
    foreach ($key in $Bindings.Keys) {
        $hashInput[$key] = $Bindings[$key]
    }

    $plan = [ordered]@{
        schemaVersion = 2
        planHash      = Get-PlanHash -HashInput $hashInput
        resourceId    = $ResourceId
        warnings      = [string[]] $Warnings
        secrets       = @($Secrets)
        artifacts     = $artifacts
    }
    foreach ($key in $Bindings.Keys) {
        $plan[$key] = $Bindings[$key]
    }
    $plan['commands'] = $commandList
    return [pscustomobject] $plan
}

function Get-ResourceIds {
    param([Parameter(Mandatory)][pscustomobject] $Config)

    $subscription = $Config.azure.subscriptionId.ToLowerInvariant()
    $resourceGroup = $Config.azure.resourceGroupName
    $vmName = $Config.vm.name
    $networkResourceGroup = $Config.network.vnetResourceGroupName
    $vnetName = $Config.network.vnetName
    $subnetName = $Config.network.subnetName

    [pscustomobject]@{
        Vm = "/subscriptions/$subscription/resourceGroups/$resourceGroup/providers/Microsoft.Compute/virtualMachines/$vmName"
        Subnet = "/subscriptions/$subscription/resourceGroups/$networkResourceGroup/providers/Microsoft.Network/virtualNetworks/$vnetName/subnets/$subnetName"
        ShutdownSchedule = "/subscriptions/$subscription/resourceGroups/$resourceGroup/providers/Microsoft.DevTestLab/schedules/shutdown-computevm-$vmName"
    }
}

function Get-InteractiveTestUsername {
    param([Parameter(Mandatory)][pscustomobject] $Config)

    # Returns the test user name when the interactive session is enabled.
    $session = Get-PropertyValue $Config 'interactiveTestSession'
    if ($session -and $session.enabled) {
        return [string] $session.username
    }
    return $null
}

function Get-EvidenceTarget {
    param([Parameter(Mandatory)][pscustomobject] $Config)

    $evidence = Get-PropertyValue $Config 'evidence'
    if (-not $evidence) {
        return $null
    }
    $storageId = [string] $evidence.storageAccountResourceId
    $identityId = [string] $evidence.identityResourceId
    $container = [string] $evidence.containerName
    [pscustomobject]@{
        StorageAccountId = $storageId
        StorageAccount   = $storageId.Split('/')[-1]
        Container        = $container
        ContainerScope   = "$storageId/blobServices/default/containers/$container"
        IdentityId       = $identityId
        IdentityName     = $identityId.Split('/')[-1]
    }
}

function New-AzureDevVmPlan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [pscustomobject] $Config,

        # Output of Resolve-VisualStudioBuild; required for internal builds.
        [AllowNull()]
        [object] $VisualStudioBuild = $null
    )

    $ids = Get-ResourceIds -Config $Config
    $commands = [System.Collections.Generic.List[object]]::new()
    $artifactPaths = [System.Collections.Generic.List[string]]::new()
    $secrets = [System.Collections.Generic.List[object]]::new()
    $warnings = [System.Collections.Generic.List[string]]::new()
    $bindings = [ordered]@{}

    $visualStudio = $Config.toolchain.visualStudio
    $visualStudioSource = (Get-PropertyValue $visualStudio 'source') ?? 'public'
    $build = $null
    if ($visualStudioSource -eq 'internal') {
        if (-not $VisualStudioBuild) {
            throw 'The configuration selects an internal Visual Studio build. Resolve it with Resolve-VisualStudioBuild before planning.'
        }
        if ($VisualStudioBuild.majorVersion -ne $visualStudio.internal.majorVersion -or
            $VisualStudioBuild.channel -cne $visualStudio.internal.channel -or
            $VisualStudioBuild.edition -cne $visualStudio.edition) {
            throw 'The resolved Visual Studio build does not match the configured version, channel and edition.'
        }
        # URLs are rebuilt from validated components rather than trusted as given.
        $uris = Get-InternalVisualStudioUri -MajorVersion $VisualStudioBuild.majorVersion `
            -Channel $VisualStudioBuild.channel -Edition $VisualStudioBuild.edition `
            -DropCommit $VisualStudioBuild.dropCommit -DropId $VisualStudioBuild.dropId
        foreach ($hashName in @('bootstrapperSha256', 'preinstallSha256')) {
            if ([string] $VisualStudioBuild.$hashName -cnotmatch '^[0-9a-f]{64}$') {
                throw "The resolved Visual Studio build has an invalid $hashName."
            }
        }
        $build = [pscustomobject]@{
            majorVersion       = [int] $VisualStudioBuild.majorVersion
            channel            = [string] $VisualStudioBuild.channel
            edition            = [string] $VisualStudioBuild.edition
            dropCommit         = [string] $VisualStudioBuild.dropCommit
            dropId             = [string] $VisualStudioBuild.dropId
            bootstrapperSha256 = [string] $VisualStudioBuild.bootstrapperSha256
            preinstallBuild    = [string] $VisualStudioBuild.preinstallBuild
            preinstallSha256   = [string] $VisualStudioBuild.preinstallSha256
            bootstrapperUri    = $uris.Bootstrapper
            channelManifestUri = $uris.ChannelManifest
            preinstallUri      = Get-PreinstallUri -PreinstallBuild $VisualStudioBuild.preinstallBuild
        }
        $bindings['visualStudioBuild'] = $build
    }
    elseif ($VisualStudioBuild) {
        throw 'A resolved Visual Studio build was supplied, but the configuration uses the public Visual Studio source.'
    }

    foreach ($package in @($Config.toolchain.sdkPackages)) {
        if ($script:UnsupportedSdkPackages.Contains($package)) {
            $warnings.Add("$package reached end of support on $($script:UnsupportedSdkPackages[$package]) and no longer receives security updates. Prefer Microsoft.DotNet.SDK.10.")
        }
    }
    if ($build) {
        $warnings.Add("Internal Visual Studio $($build.majorVersion) $($build.channel) builds are not Authenticode-signed. The bootstrapper and Preinstall.exe are checked against the SHA-256 hashes in this plan; Visual Studio payloads are checked by the installer against the drop's channel manifest.")
        $warnings.Add("Preinstall.exe build $($build.preinstallBuild) runs on the VM as SYSTEM with no arguments. This tool does not know or limit what it changes.")
        $warnings.Add('Apply sends a Microsoft Entra access token for vsdrop, issued to your Azure CLI account and valid for about 60-90 minutes, to the VM as a Run Command protected parameter. It is kept in memory and the Run Command is deleted afterwards, but VM administrators could read it while the download step runs.')
        if (-not $VisualStudioBuild.verified) {
            $warnings.Add('The pinned internal Visual Studio build was not checked against vsdrop in this offline plan. Apply verifies its hashes before changing anything.')
        }
    }
    $testUsername = Get-InteractiveTestUsername -Config $Config
    if ($testUsername) {
        if ($Config.vm.image.StartsWith('MicrosoftWindowsDesktop:', [System.StringComparison]::Ordinal)) {
            $warnings.Add("Windows 11 allows one interactive session at a time. Signing in to the VM over RDP or Bastion disconnects the '$testUsername' desktop and headed tests cannot run until the VM restarts. Use the Windows Server 2025 image to keep remote sign-ins separate from the test desktop.")
        }
        $warnings.Add("The local test user '$testUsername' signs in automatically whenever the VM starts, with screen locking and sleep turned off. Its password is generated on the VM and stored as the LSA secret DefaultPassword, which VM administrators can read. Anyone who reaches the VM console gets that desktop.")
        $warnings.Add('Group Policy or Intune settings such as a sign-in message or an enforced idle lock can block or end the automatic sign-in. The verification step fails if the desktop does not start.')
    }
    $evidenceTarget = Get-EvidenceTarget -Config $Config
    if ($evidenceTarget) {
        $warnings.Add("Any process on the VM, including test code, can get tokens for the managed identity '$($evidenceTarget.IdentityName)' from the instance metadata service. Grant it only Storage Blob Data Contributor on the container '$($evidenceTarget.Container)'; with that role it can also read, overwrite and delete other runs' evidence in the container.")
    }

    $secrets.Add([pscustomobject]@{ name = 'admin-password'; kind = 'generatedPassword' })

    $commands.Add((New-PlanCommand -Step 'Select subscription' -Arguments @(
        'account', 'set', '--subscription', $Config.azure.subscriptionId
    )))

    if ($Config.azure.createResourceGroup) {
        $groupArguments = @(
            'group', 'create',
            '--name', $Config.azure.resourceGroupName,
            '--location', $Config.azure.location,
            '--only-show-errors'
        ) + @(Get-TagArgument -Config $Config)
        $commands.Add((New-PlanCommand -Step 'Create or update resource group' -Arguments $groupArguments))
    }

    $identityArguments = @('--assign-identity', '[system]')
    if ($evidenceTarget) {
        $identityArguments += $evidenceTarget.IdentityId
    }
    $vmArguments = @(
        'vm', 'create',
        '--resource-group', $Config.azure.resourceGroupName,
        '--name', $Config.vm.name,
        '--location', $Config.azure.location,
        '--image', $Config.vm.image,
        '--size', $Config.vm.size,
        '--os-disk-size-gb', [string]($Config.vm.osDiskSizeGb ?? 256),
        '--admin-username', $Config.vm.adminUsername,
        '--authentication-type', 'password',
        '--admin-password', "$($script:SecretPrefix)admin-password"
    ) + $identityArguments + @(
        '--security-type', 'TrustedLaunch',
        '--subnet', $ids.Subnet,
        '--public-ip-address', '',
        '--nsg', '',
        '--only-show-errors'
    ) + @(Get-TagArgument -Config $Config)
    $commands.Add((New-PlanCommand -Step 'Create private Windows VM' -Arguments $vmArguments))

    $commands.Add((New-PlanCommand -Step 'Enable Microsoft Entra sign-in' -Arguments @(
        'vm', 'extension', 'set',
        '--resource-group', $Config.azure.resourceGroupName,
        '--vm-name', $Config.vm.name,
        '--publisher', 'Microsoft.Azure.ActiveDirectory',
        '--name', 'AADLoginForWindows',
        '--version', '1.0',
        '--enable-auto-upgrade', 'true',
        '--only-show-errors'
    )))

    foreach ($assignment in ($Config.access | Sort-Object principalObjectId)) {
        $commands.Add((New-PlanCommand -Step "Grant $($assignment.role) to $($assignment.principalObjectId)" -Arguments @(
            'role', 'assignment', 'create',
            '--assignee-object-id', $assignment.principalObjectId,
            '--assignee-principal-type', $assignment.principalType,
            '--role', $assignment.role,
            '--scope', $ids.Vm,
            '--only-show-errors'
        )))
    }

    # az vm auto-shutdown always writes timeZoneId 'UTC', so the schedule is
    # created directly to honor the configured Windows time zone.
    $shutdownBody = [ordered]@{
        location   = $Config.azure.location
        properties = [ordered]@{
            status               = 'Enabled'
            taskType             = 'ComputeVmShutdownTask'
            dailyRecurrence      = [ordered]@{ time = $Config.autoShutdown.time }
            timeZoneId           = $Config.autoShutdown.timeZone
            notificationSettings = [ordered]@{ status = 'Disabled'; timeInMinutes = 30 }
            targetResourceId     = $ids.Vm
        }
    } | ConvertTo-Json -Depth 5 -Compress
    $commands.Add((New-PlanCommand -Step 'Configure automatic shutdown' -Arguments @(
        'rest', '--method', 'put',
        '--url', "https://management.azure.com$($ids.ShutdownSchedule)?api-version=2018-09-15",
        '--body', $shutdownBody,
        '--output', 'none',
        '--only-show-errors'
    )))

    $installParameters = @(
        "SdkPackages=$($Config.toolchain.sdkPackages -join ',')",
        "VisualStudioEdition=$($visualStudio.edition)",
        "VisualStudioWorkloads=$($visualStudio.workloads -join ',')",
        "VisualStudioComponents=$($visualStudio.components -join ',')",
        "IncludeRecommended=$([string]($visualStudio.includeRecommended ?? $true))",
        "AdminUsername=$($Config.vm.adminUsername)",
        "VisualStudioSource=$visualStudioSource"
    )

    if ($build) {
        $secrets.Add([pscustomobject]@{
            name     = 'vsdrop-token'
            kind     = 'entraAccessToken'
            resource = $script:VsDropResource
            tenantId = $script:MicrosoftTenantId
        })
        $artifactPaths.Add('scripts/Get-InternalVisualStudioBuild.ps1')
        $commands.Add((New-RunCommandPlanEntry -Config $Config `
            -Step 'Download the internal Visual Studio build' `
            -RunCommandName 'agency-get-internal-vs' `
            -ArtifactPath 'scripts/Get-InternalVisualStudioBuild.ps1' `
            -Parameters @(
                "MajorVersion=$($build.majorVersion)",
                "Channel=$($build.channel)",
                "Edition=$($build.edition)",
                "DropCommit=$($build.dropCommit)",
                "DropId=$($build.dropId)",
                "BootstrapperSha256=$($build.bootstrapperSha256)",
                "PreinstallBuild=$($build.preinstallBuild)",
                "PreinstallSha256=$($build.preinstallSha256)"
            ) `
            -ProtectedParameters @("AccessToken=$($script:SecretPrefix)vsdrop-token") `
            -TimeoutSeconds 3600))
        $installParameters += @(
            "InternalMajorVersion=$($build.majorVersion)",
            "InternalChannel=$($build.channel)",
            "DropCommit=$($build.dropCommit)",
            "DropId=$($build.dropId)",
            "BootstrapperSha256=$($build.bootstrapperSha256)"
        )
    }

    $artifactPaths.Add('scripts/Install-DeveloperToolchain.ps1')
    $commands.Add((New-RunCommandPlanEntry -Config $Config `
        -Step 'Install the approved developer toolchain' `
        -RunCommandName 'agency-install-toolchain' `
        -ArtifactPath 'scripts/Install-DeveloperToolchain.ps1' `
        -Parameters $installParameters `
        -TimeoutSeconds 14400))

    if ($testUsername) {
        $artifactPaths.Add('scripts/Enable-InteractiveTestSession.ps1')
        $commands.Add((New-RunCommandPlanEntry -Config $Config `
            -Step 'Configure the interactive test session' `
            -RunCommandName 'agency-config-session' `
            -ArtifactPath 'scripts/Enable-InteractiveTestSession.ps1' `
            -Parameters @('Mode=Configure', "Username=$testUsername") `
            -TimeoutSeconds 900))
        $commands.Add((New-PlanCommand -Step 'Restart the VM to sign in the test user' -Arguments @(
            'vm', 'restart',
            '--resource-group', $Config.azure.resourceGroupName,
            '--name', $Config.vm.name,
            '--only-show-errors'
        )))
        $commands.Add((New-RunCommandPlanEntry -Config $Config `
            -Step 'Verify the interactive test session' `
            -RunCommandName 'agency-verify-session' `
            -ArtifactPath 'scripts/Enable-InteractiveTestSession.ps1' `
            -Parameters @('Mode=Verify', "Username=$testUsername") `
            -TimeoutSeconds 1200))
    }

    New-ApprovedPlanObject `
        -ResourceId $ids.Vm `
        -Commands $commands `
        -ArtifactPaths $artifactPaths.ToArray() `
        -Secrets $secrets.ToArray() `
        -Warnings $warnings.ToArray() `
        -Bindings $bindings
}

#endregion

#region Azure CLI invocation

function Get-AzCliInvocation {
    $command = Get-Command -Name az -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if (-not $command) {
        throw 'Azure CLI (az) is required but was not found.'
    }

    $path = $command.Source
    $extension = [System.IO.Path]::GetExtension($path).ToLowerInvariant()
    if ($extension -in @('.cmd', '.bat')) {
        # Batch shims re-parse arguments through cmd.exe, which drops empty
        # values, strips quotes, expands %VAR% and executes text after '&'.
        # The Azure CLI MSI shim only runs its bundled Python, so call it directly.
        $python = Join-Path (Split-Path -Parent (Split-Path -Parent $path)) 'python.exe'
        if (-not (Test-Path -LiteralPath $python -PathType Leaf)) {
            throw "Azure CLI at '$path' is a batch shim without a bundled python.exe. Install the Azure CLI MSI; batch shims cannot pass arguments safely."
        }
        return [pscustomobject]@{
            FilePath        = $python
            PrefixArguments = @('-IBm', 'azure.cli')
            Environment     = @{ AZ_INSTALLER = 'MSI' }
        }
    }

    return [pscustomobject]@{
        FilePath        = $path
        PrefixArguments = @()
        Environment     = @{}
    }
}

function Register-RuntimeSecret {
    param([Parameter(Mandatory)][string] $Secret)

    if ($Secret.Length -lt 8) {
        throw 'Runtime secrets must be at least eight characters long.'
    }
    if (-not $script:RuntimeSecrets.Contains($Secret)) {
        $script:RuntimeSecrets.Add($Secret)
    }
}

function Unregister-RuntimeSecret {
    param([AllowNull()][AllowEmptyString()][string] $Secret)

    if (-not [string]::IsNullOrEmpty($Secret)) {
        $null = $script:RuntimeSecrets.Remove($Secret)
    }
}

function Hide-RuntimeSecret {
    param([AllowNull()][AllowEmptyString()][string] $Text)

    if ([string]::IsNullOrEmpty($Text)) {
        return $Text
    }
    foreach ($secret in $script:RuntimeSecrets) {
        $Text = $Text.Replace($secret, '[REDACTED]')
    }
    return $Text
}

function Invoke-AzCommand {
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string[]] $Arguments,
        [switch] $AllowNotFound
    )

    $invocation = Get-AzCliInvocation
    $allArguments = @($invocation.PrefixArguments) + @($Arguments)
    $PSNativeCommandArgumentPassing = 'Standard'
    $PSNativeCommandUseErrorActionPreference = $false
    $previousEnvironment = @{}
    foreach ($name in $invocation.Environment.Keys) {
        $previousEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
        [Environment]::SetEnvironmentVariable($name, $invocation.Environment[$name])
    }
    try {
        $output = & $invocation.FilePath @allArguments 2>&1
        $exitCode = $LASTEXITCODE
    }
    finally {
        foreach ($name in $previousEnvironment.Keys) {
            [Environment]::SetEnvironmentVariable($name, $previousEnvironment[$name])
        }
    }

    $standardOutput = @($output | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } |
        ForEach-Object ToString) -join [Environment]::NewLine
    if ($exitCode -ne 0) {
        if ($AllowNotFound -and $exitCode -eq 3) {
            return $null
        }
        $errorOutput = @($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } |
            ForEach-Object ToString) -join [Environment]::NewLine
        $safeCommand = Hide-RuntimeSecret "az $($Arguments -join ' ')"
        throw "Azure CLI failed (exit $exitCode): $safeCommand`n$(Hide-RuntimeSecret $errorOutput)"
    }
    return $standardOutput
}

function Test-PermissionGranted {
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Permissions,
        [Parameter(Mandatory)][string] $Action,
        [Parameter(Mandatory)][string] $AllowProperty,
        [Parameter(Mandatory)][string] $DenyProperty
    )

    foreach ($permission in $Permissions) {
        $included = @(Get-PropertyValue $permission $AllowProperty) |
            Where-Object { $_ -and $Action -like $_ } |
            Select-Object -First 1
        $excluded = @(Get-PropertyValue $permission $DenyProperty) |
            Where-Object { $_ -and $Action -like $_ } |
            Select-Object -First 1
        if ($included -and -not $excluded) {
            return $true
        }
    }
    return $false
}

function Assert-AzureActionsAllowed {
    param(
        [Parameter(Mandatory)][string] $Scope,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]] $RequiredActions,
        [string[]] $RequiredDataActions = @()
    )

    $url = "https://management.azure.com$Scope/providers/Microsoft.Authorization/permissions?api-version=2022-04-01"
    $response = Invoke-AzCommand -Arguments @(
        'rest', '--method', 'get', '--url', $url, '--output', 'json', '--only-show-errors'
    ) | ConvertFrom-Json
    $permissions = @($response.value)

    foreach ($requiredAction in $RequiredActions) {
        if (-not (Test-PermissionGranted -Permissions $permissions -Action $requiredAction -AllowProperty 'actions' -DenyProperty 'notActions')) {
            throw "The signed-in identity does not have '$requiredAction' at scope '$Scope'."
        }
    }
    foreach ($requiredDataAction in $RequiredDataActions) {
        if (-not (Test-PermissionGranted -Permissions $permissions -Action $requiredDataAction -AllowProperty 'dataActions' -DenyProperty 'notDataActions')) {
            throw "The signed-in identity does not have the data action '$requiredDataAction' at scope '$Scope'."
        }
    }
}

function Get-EvidenceIdentityPrincipalId {
    param([Parameter(Mandatory)][pscustomobject] $EvidenceTarget)

    $identity = (Invoke-AzCommand -Arguments @(
        'identity', 'show', '--ids', $EvidenceTarget.IdentityId, '--output', 'json', '--only-show-errors'
    )) | ConvertFrom-Json
    $principalId = [string] (Get-PropertyValue $identity 'principalId')
    if ($principalId -notmatch $script:GuidPattern) {
        throw "Unable to read the principal ID of managed identity '$($EvidenceTarget.IdentityId)'."
    }
    return $principalId
}

function Test-ScopeCovers {
    param(
        [Parameter(Mandatory)][string] $AssignmentScope,
        [Parameter(Mandatory)][string] $TargetScope
    )

    $assignment = $AssignmentScope.TrimEnd('/')
    if ($assignment -eq '') {
        return $true
    }
    return $TargetScope -ieq $assignment -or $TargetScope.StartsWith("$assignment/", [StringComparison]::OrdinalIgnoreCase)
}

function Assert-EvidenceIdentityAccess {
    param(
        [Parameter(Mandatory)][pscustomobject] $EvidenceTarget,
        [Parameter(Mandatory)][string] $PrincipalId
    )

    $filter = [Uri]::EscapeDataString("principalId eq '$PrincipalId'")
    $url = "https://management.azure.com$($EvidenceTarget.ContainerScope)/providers/Microsoft.Authorization/roleAssignments?api-version=2022-04-01&`$filter=$filter"
    $response = Invoke-AzCommand -Arguments @(
        'rest', '--method', 'get', '--url', $url, '--output', 'json', '--only-show-errors'
    ) | ConvertFrom-Json
    foreach ($assignment in @($response.value)) {
        $properties = Get-PropertyValue $assignment 'properties'
        if (-not $properties -or [string] (Get-PropertyValue $properties 'principalId') -ne $PrincipalId) {
            continue
        }
        $roleId = ([string] (Get-PropertyValue $properties 'roleDefinitionId')).Split('/')[-1]
        $scope = [string] (Get-PropertyValue $properties 'scope')
        if ($script:EvidenceWriterRoleIds -contains $roleId -and
            (Test-ScopeCovers -AssignmentScope $scope -TargetScope $EvidenceTarget.ContainerScope)) {
            return
        }
    }
    throw "Managed identity '$($EvidenceTarget.IdentityName)' has no Storage Blob Data Contributor role assignment on container '$($EvidenceTarget.Container)' or the storage account. Assign the role at the container scope '$($EvidenceTarget.ContainerScope)'. Assignments made at a management group are not detected."
}

function Assert-EvidenceTarget {
    param([Parameter(Mandatory)][pscustomobject] $EvidenceTarget)

    # The container read fails fast when the account or container is missing.
    Invoke-AzCommand -Arguments @(
        'rest', '--method', 'get',
        '--url', "https://management.azure.com$($EvidenceTarget.ContainerScope)?api-version=2023-05-01",
        '--output', 'none', '--only-show-errors'
    ) | Out-Null
    $principalId = Get-EvidenceIdentityPrincipalId -EvidenceTarget $EvidenceTarget
    Assert-EvidenceIdentityAccess -EvidenceTarget $EvidenceTarget -PrincipalId $principalId
}

function Select-ConfiguredSubscription {
    param([Parameter(Mandatory)][pscustomobject] $Config)

    $null = Get-AzCliInvocation
    $account = (Invoke-AzCommand -Arguments @(
        'account', 'show', '--output', 'json', '--only-show-errors'
    )) | ConvertFrom-Json
    if ($account.state -ne 'Enabled') {
        throw "The current Azure CLI account is not enabled (state: $($account.state))."
    }

    Invoke-AzCommand -Arguments @(
        'account', 'set', '--subscription', $Config.azure.subscriptionId
    ) | Out-Null
    $selected = (Invoke-AzCommand -Arguments @(
        'account', 'show', '--output', 'json', '--only-show-errors'
    )) | ConvertFrom-Json
    if ($selected.id -ne $Config.azure.subscriptionId) {
        throw "Unable to select configured subscription '$($Config.azure.subscriptionId)'."
    }
    # Checked after selection: the tenant that matters is the one owning the
    # configured subscription, not whichever account was active beforehand.
    if ($selected.tenantId -ne $Config.azure.tenantId) {
        throw "Subscription '$($selected.id)' belongs to tenant '$($selected.tenantId)', not configured tenant '$($Config.azure.tenantId)'."
    }
    return $selected
}

function Invoke-AzurePreflight {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject] $Config)

    $null = Select-ConfiguredSubscription -Config $Config

    $group = Invoke-AzCommand -Arguments @(
        'group', 'show', '--name', $Config.azure.resourceGroupName,
        '--output', 'json', '--only-show-errors'
    ) -AllowNotFound
    if (-not $group -and -not $Config.azure.createResourceGroup) {
        throw "Resource group '$($Config.azure.resourceGroupName)' does not exist and createResourceGroup is false."
    }
    if ($group) {
        $groupObject = $group | ConvertFrom-Json
        if ($groupObject.location -ne $Config.azure.location) {
            throw "Existing resource group location '$($groupObject.location)' does not match '$($Config.azure.location)'."
        }
    }

    $ids = Get-ResourceIds -Config $Config
    Invoke-AzCommand -Arguments @(
        'network', 'vnet', 'subnet', 'show',
        '--resource-group', $Config.network.vnetResourceGroupName,
        '--vnet-name', $Config.network.vnetName,
        '--name', $Config.network.subnetName,
        '--output', 'none', '--only-show-errors'
    ) | Out-Null

    $existingVm = Invoke-AzCommand -Arguments @(
        'vm', 'show',
        '--resource-group', $Config.azure.resourceGroupName,
        '--name', $Config.vm.name,
        '--output', 'none', '--only-show-errors'
    ) -AllowNotFound
    if ($null -ne $existingVm) {
        throw "VM '$($Config.vm.name)' already exists in resource group '$($Config.azure.resourceGroupName)'."
    }

    Invoke-AzCommand -Arguments @(
        'vm', 'image', 'show',
        '--urn', $Config.vm.image,
        '--location', $Config.azure.location,
        '--output', 'none', '--only-show-errors'
    ) | Out-Null

    $skuText = Invoke-AzCommand -Arguments @(
        'vm', 'list-skus',
        '--location', $Config.azure.location,
        '--size', $Config.vm.size,
        '--resource-type', 'virtualMachines',
        '--all', '--output', 'json', '--only-show-errors'
    )
    $skus = @($skuText | ConvertFrom-Json)
    $sku = $skus | Where-Object name -eq $Config.vm.size | Select-Object -First 1
    if (-not $sku) {
        throw "VM size '$($Config.vm.size)' is unavailable in '$($Config.azure.location)'."
    }
    $locationRestriction = @($sku.restrictions) |
        Where-Object { $_.reasonCode -in @('NotAvailableForSubscription', 'QuotaId') }
    if ($locationRestriction) {
        throw "VM size '$($Config.vm.size)' is restricted for this subscription in '$($Config.azure.location)'."
    }

    $vCpuCapability = @($sku.capabilities) |
        Where-Object name -eq 'vCPUs' |
        Select-Object -First 1
    if (-not $vCpuCapability -or -not $sku.family) {
        throw "Unable to determine quota requirements for VM size '$($Config.vm.size)'."
    }
    $requestedCores = [int]$vCpuCapability.value
    $usages = @((Invoke-AzCommand -Arguments @(
        'vm', 'list-usage',
        '--location', $Config.azure.location,
        '--output', 'json', '--only-show-errors'
    )) | ConvertFrom-Json)
    foreach ($quotaName in @($sku.family, 'cores')) {
        $quota = $usages | Where-Object { $_.name.value -eq $quotaName } | Select-Object -First 1
        if ($quota -and ([int]$quota.currentValue + $requestedCores -gt [int]$quota.limit)) {
            throw "Insufficient '$($quota.name.localizedValue)' quota: $($quota.currentValue) used, $requestedCores requested, $($quota.limit) limit."
        }
    }

    foreach ($provider in @(
        'Microsoft.Compute',
        'Microsoft.Network',
        'Microsoft.Authorization',
        'Microsoft.DevTestLab'
    )) {
        $state = Invoke-AzCommand -Arguments @(
            'provider', 'show', '--namespace', $provider,
            '--query', 'registrationState', '--output', 'tsv', '--only-show-errors'
        )
        if ($state.Trim() -ne 'Registered') {
            throw "Azure resource provider '$provider' is not registered."
        }
    }

    $subscriptionScope = "/subscriptions/$($Config.azure.subscriptionId)"
    $targetScope = if ($group) {
        "$subscriptionScope/resourceGroups/$($Config.azure.resourceGroupName)"
    }
    else {
        $subscriptionScope
    }
    $targetActions = @(
        'Microsoft.Compute/virtualMachines/write',
        'Microsoft.Compute/virtualMachines/extensions/write',
        'Microsoft.Compute/virtualMachines/runCommands/write',
        'Microsoft.Compute/virtualMachines/runCommands/read',
        'Microsoft.Compute/virtualMachines/runCommands/delete',
        'Microsoft.Authorization/roleAssignments/write',
        'Microsoft.DevTestLab/schedules/write'
    )
    if ($Config.azure.createResourceGroup -and -not $group) {
        $targetActions += 'Microsoft.Resources/subscriptions/resourceGroups/write'
    }
    if (Get-InteractiveTestUsername -Config $Config) {
        $targetActions += 'Microsoft.Compute/virtualMachines/restart/action'
    }
    Assert-AzureActionsAllowed -Scope $targetScope -RequiredActions $targetActions
    Assert-AzureActionsAllowed -Scope $ids.Subnet -RequiredActions @(
        'Microsoft.Network/virtualNetworks/subnets/read',
        'Microsoft.Network/virtualNetworks/subnets/join/action'
    )

    $evidenceTarget = Get-EvidenceTarget -Config $Config
    if ($evidenceTarget) {
        Assert-AzureActionsAllowed -Scope $evidenceTarget.IdentityId -RequiredActions @(
            'Microsoft.ManagedIdentity/userAssignedIdentities/assign/action'
        )
        Assert-EvidenceTarget -EvidenceTarget $evidenceTarget
    }
}

#endregion

#region Internal Visual Studio builds

function Get-InternalVisualStudioUri {
    param(
        [Parameter(Mandatory)][ValidateSet(17, 18)][int] $MajorVersion,
        [Parameter(Mandatory)][ValidateSet('int.main', 'IntPreview', IgnoreCase = $false)][string] $Channel,
        [Parameter(Mandatory)][ValidateSet('Enterprise', 'Professional', 'Community', IgnoreCase = $false)][string] $Edition,
        [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{40}$', Options = 'None')][string] $DropCommit,
        [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$', Options = 'None')][string] $DropId
    )

    $drop = "https://$($script:VsDropHost)/file/v1/Products/DevDiv/VS/$DropCommit/$DropId;x86ret/enu"
    $product = "VisualStudio.$MajorVersion.$Channel"
    [pscustomobject]@{
        Bootstrapper    = "$drop/$product.Bootstrappers.$Edition/vs_$Edition.exe"
        ChannelManifest = "$drop/$product.Manifest/$product.chman"
    }
}

function Get-PreinstallUri {
    param([Parameter(Mandatory)][ValidatePattern('^[1-9][0-9]{0,11}$', Options = 'None')][string] $PreinstallBuild)

    return "https://$($script:VsDropHost)/file/v1/Products/DevDiv/Preinstall/main/$PreinstallBuild;Preinstall.exe"
}

function Get-InternalVisualStudioAkaUri {
    param(
        [Parameter(Mandatory)][int] $MajorVersion,
        [Parameter(Mandatory)][string] $Channel
    )

    [pscustomobject]@{
        ChannelManifest = "https://aka.ms/vs/$MajorVersion/$($Channel.ToLowerInvariant())/channel"
        Preinstall      = 'https://aka.ms/vspreinstall'
    }
}

function ConvertFrom-VsDropUri {
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string] $Uri,
        [Parameter(Mandatory)][ValidateSet('ChannelManifest', 'Preinstall')][string] $Kind,
        [int] $MajorVersion,
        [string] $Channel,
        [string] $Edition
    )

    if ($Kind -eq 'Preinstall') {
        if (-not ($Uri -cmatch '^https://vsdrop\.microsoft\.com/file/v1/Products/DevDiv/Preinstall/main/(?<build>[1-9][0-9]{0,11});Preinstall\.exe$')) {
            throw "aka.ms/vspreinstall redirected to unexpected location '$Uri'."
        }
        return [pscustomobject]@{ PreinstallBuild = $Matches['build'] }
    }

    if (-not ($Uri -cmatch '^https://vsdrop\.microsoft\.com/file/v1/Products/DevDiv/VS/(?<commit>[0-9a-f]{40})/(?<drop>[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12});x86ret/enu/')) {
        throw "aka.ms redirected the Visual Studio $Kind to unexpected location '$Uri'."
    }
    $drop = [pscustomobject]@{ DropCommit = $Matches['commit']; DropId = $Matches['drop'] }
    # Rebuilding the expected URL rejects any other product, channel, edition or file.
    $expected = Get-InternalVisualStudioUri -MajorVersion $MajorVersion -Channel $Channel -Edition $Edition `
        -DropCommit $drop.DropCommit -DropId $drop.DropId
    if ($Uri -cne $expected.$Kind) {
        throw "aka.ms redirected the Visual Studio $Kind to '$Uri', which is not Visual Studio $MajorVersion $Channel $Edition."
    }
    return $drop
}

function Get-HttpRedirectLocation {
    param([Parameter(Mandatory)][ValidatePattern('^https://aka\.ms/', Options = 'None')][string] $Uri)

    $handler = [System.Net.Http.SocketsHttpHandler]::new()
    $handler.AllowAutoRedirect = $false
    $client = [System.Net.Http.HttpClient]::new($handler)
    $client.Timeout = [TimeSpan]::FromSeconds(60)
    try {
        $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Head, $Uri)
        $response = $client.Send($request)
        try {
            $status = [int] $response.StatusCode
            if ($status -notin @(301, 302, 303, 307, 308) -or -not $response.Headers.Location) {
                throw "Expected '$Uri' to redirect, but it returned HTTP $status."
            }
            return ([Uri]::new([Uri] $Uri, $response.Headers.Location)).AbsoluteUri
        }
        finally {
            $response.Dispose()
        }
    }
    finally {
        $client.Dispose()
    }
}

function Resolve-RedirectUri {
    param(
        [Parameter(Mandatory)][Uri] $Current,
        [Parameter(Mandatory)][string] $Location
    )

    $next = [Uri]::new($Current, $Location)
    if ($next.Scheme -cne 'https') {
        throw "Refusing to follow a redirect from '$($Current.GetLeftPart([UriPartial]::Path))' to a non-HTTPS location."
    }
    return $next
}

function Test-VsDropAuthorizationTarget {
    param([Parameter(Mandatory)][Uri] $Uri)

    # The bearer token is only ever attached to vsdrop itself, never to the
    # storage or CDN hosts that vsdrop may redirect to.
    return $Uri.IsAbsoluteUri -and
        $Uri.Scheme -ceq 'https' -and
        $Uri.Host -ceq $script:VsDropHost -and
        $Uri.IsDefaultPort -and
        [string]::IsNullOrEmpty($Uri.UserInfo)
}

function New-VsDropHttpClient {
    $handler = [System.Net.Http.SocketsHttpHandler]::new()
    $handler.AllowAutoRedirect = $false
    $client = [System.Net.Http.HttpClient]::new($handler)
    $client.Timeout = [TimeSpan]::FromMinutes(10)
    return $client
}

function Send-VsDropRequest {
    param(
        [Parameter(Mandatory)][System.Net.Http.HttpClient] $Client,
        [Parameter(Mandatory)][Uri] $Uri,
        [Parameter(Mandatory)][string] $AccessToken
    )

    $current = $Uri
    for ($hop = 0; $hop -le 5; $hop++) {
        if ($current.Scheme -cne 'https') {
            throw 'Refusing to send a request to a non-HTTPS location.'
        }
        $target = $current.GetLeftPart([UriPartial]::Path)
        $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, $current)
        if (Test-VsDropAuthorizationTarget -Uri $current) {
            $request.Headers.Authorization = [System.Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $AccessToken)
        }
        $response = $Client.Send($request, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead)
        $status = [int] $response.StatusCode
        if ($status -in @(301, 302, 303, 307, 308)) {
            $location = $response.Headers.Location
            $response.Dispose()
            if (-not $location) {
                throw "'$target' returned HTTP $status without a Location header."
            }
            $current = Resolve-RedirectUri -Current $current -Location $location.OriginalString
            continue
        }
        if ($response.IsSuccessStatusCode) {
            return $response
        }
        $response.Dispose()
        switch ($status) {
            401 {
                throw "vsdrop rejected the access token for '$target' (HTTP 401). Sign in to Azure CLI with your Microsoft corporate account: az login --tenant $($script:MicrosoftTenantId)"
            }
            403 {
                throw "The signed-in account may not read '$target' (HTTP 403). It needs access to internal Visual Studio drops."
            }
            default {
                throw "Request for '$target' failed with HTTP $status."
            }
        }
    }
    throw "Too many redirects for '$($Uri.GetLeftPart([UriPartial]::Path))'."
}

function Get-RemoteFileSha256 {
    param(
        [Parameter(Mandatory)][string] $Uri,
        [Parameter(Mandatory)][string] $AccessToken
    )

    $client = New-VsDropHttpClient
    try {
        $response = Send-VsDropRequest -Client $client -Uri $Uri -AccessToken $AccessToken
        try {
            $length = $response.Content.Headers.ContentLength
            if ($null -ne $length -and $length -gt $script:MaxRemoteFileBytes) {
                throw "'$Uri' is larger than the $($script:MaxRemoteFileBytes / 1MB) MB limit."
            }
            $stream = $response.Content.ReadAsStream()
            $hash = [System.Security.Cryptography.IncrementalHash]::CreateHash(
                [System.Security.Cryptography.HashAlgorithmName]::SHA256
            )
            try {
                $buffer = [byte[]]::new(81920)
                $total = 0L
                while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                    $total += $read
                    if ($total -gt $script:MaxRemoteFileBytes) {
                        throw "'$Uri' is larger than the $($script:MaxRemoteFileBytes / 1MB) MB limit."
                    }
                    $hash.AppendData($buffer, 0, $read)
                }
                return [Convert]::ToHexString($hash.GetHashAndReset()).ToLowerInvariant()
            }
            finally {
                $hash.Dispose()
                $stream.Dispose()
            }
        }
        finally {
            $response.Dispose()
        }
    }
    finally {
        $client.Dispose()
    }
}

function Test-RemoteFileAvailable {
    param(
        [Parameter(Mandatory)][string] $Uri,
        [Parameter(Mandatory)][string] $AccessToken
    )

    $client = New-VsDropHttpClient
    try {
        (Send-VsDropRequest -Client $client -Uri $Uri -AccessToken $AccessToken).Dispose()
    }
    finally {
        $client.Dispose()
    }
}

function Get-EntraAccessToken {
    param(
        [Parameter(Mandatory)][string] $Resource,
        [Parameter(Mandatory)][string] $TenantId
    )

    # Keys are matched case-sensitively; a $null value allows any tenant.
    $allowed = @($script:AllowedTokenResources.Keys) -ccontains $Resource
    if ($allowed -and $TenantId -cnotmatch $script:GuidPattern) {
        $allowed = $false
    }
    if ($allowed) {
        $requiredTenant = $script:AllowedTokenResources[$Resource]
        $allowed = $null -eq $requiredTenant -or $requiredTenant -ceq $TenantId
    }
    if (-not $allowed) {
        throw "Access tokens may only be requested for allowlisted resources; '$Resource' in tenant '$TenantId' is not allowed."
    }

    try {
        $text = Invoke-AzCommand -Arguments @(
            'account', 'get-access-token',
            '--resource', $Resource,
            '--tenant', $TenantId,
            '--output', 'json', '--only-show-errors'
        )
    }
    catch {
        $message = $_.Exception.Message
        if ($message -match 'AADSTS65001') {
            $consequence = if ($Resource -ceq $script:AzureDevOpsResource) {
                "Azure DevOps sources cannot be read with Azure CLI credentials in this tenant; see 'Headed test runs' in README.md."
            }
            else {
                "Internal Visual Studio builds cannot be downloaded with Azure CLI credentials; see 'Internal Visual Studio builds' in README.md."
            }
            throw "Microsoft Entra ID will not issue an Azure CLI token for '$Resource' because Azure CLI is not consented for that resource (AADSTS65001). $consequence"
        }
        if ($message -match 'AADSTS(50076|50078|50079|53003|70043|700082)|interaction_required|az login') {
            throw "Azure CLI needs a fresh sign-in for tenant '$TenantId'. Run: az login --tenant $TenantId --scope $Resource/.default`n$message"
        }
        throw
    }

    try {
        $response = $text | ConvertFrom-Json
    }
    catch {
        throw 'Azure CLI returned an unreadable access token response.'
    }
    $accessToken = [string](Get-PropertyValue $response 'accessToken')
    if ($accessToken.Length -gt 16384 -or $accessToken -cnotmatch '^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*$') {
        throw 'Azure CLI returned an access token in an unexpected format.'
    }
    Register-RuntimeSecret -Secret $accessToken

    $expiresOn = Get-PropertyValue $response 'expires_on'
    if ($null -ne $expiresOn) {
        $remaining = [DateTimeOffset]::FromUnixTimeSeconds([long] $expiresOn) - [DateTimeOffset]::UtcNow
        if ($remaining -lt [TimeSpan]::FromMinutes(5)) {
            Unregister-RuntimeSecret -Secret $accessToken
            throw "The Azure CLI access token for '$Resource' expires in less than five minutes. Retry in a few minutes."
        }
    }
    return $accessToken
}

function Resolve-VisualStudioBuild {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject] $Config,
        [switch] $Offline
    )

    $visualStudio = $Config.toolchain.visualStudio
    if ((Get-PropertyValue $visualStudio 'source') -ne 'internal') {
        return $null
    }
    $internal = $visualStudio.internal
    $majorVersion = [int] $internal.majorVersion
    $channel = [string] $internal.channel
    $edition = [string] $visualStudio.edition
    $pinned = if ($internal.build -is [string]) { $null } else { $internal.build }

    if ($pinned) {
        $dropCommit = $pinned.dropCommit
        $dropId = $pinned.dropId
        $preinstallBuild = $pinned.preinstallBuild
    }
    elseif ($Offline) {
        throw "toolchain.visualStudio.internal.build is 'latest', which can only be resolved online. Plan without -Offline, or pin a build."
    }
    else {
        # The channel link is what existing installs of this channel update to.
        # The bootstrapper link can move to a newer drop first, so the
        # bootstrapper is taken from the channel manifest's drop instead.
        $aka = Get-InternalVisualStudioAkaUri -MajorVersion $majorVersion -Channel $channel
        $channelDrop = ConvertFrom-VsDropUri -Kind ChannelManifest -Uri (Get-HttpRedirectLocation -Uri $aka.ChannelManifest) `
            -MajorVersion $majorVersion -Channel $channel -Edition $edition
        $dropCommit = $channelDrop.DropCommit
        $dropId = $channelDrop.DropId
        $preinstallBuild = (ConvertFrom-VsDropUri -Kind Preinstall -Uri (Get-HttpRedirectLocation -Uri $aka.Preinstall)).PreinstallBuild
    }

    $uris = Get-InternalVisualStudioUri -MajorVersion $majorVersion -Channel $channel -Edition $edition `
        -DropCommit $dropCommit -DropId $dropId
    $preinstallUri = Get-PreinstallUri -PreinstallBuild $preinstallBuild

    if ($Offline) {
        $bootstrapperSha256 = $pinned.bootstrapperSha256
        $preinstallSha256 = $pinned.preinstallSha256
        $verified = $false
    }
    else {
        $token = $null
        try {
            $token = Get-EntraAccessToken -Resource $script:VsDropResource -TenantId $script:MicrosoftTenantId
            $bootstrapperSha256 = Get-RemoteFileSha256 -Uri $uris.Bootstrapper -AccessToken $token
            $preinstallSha256 = Get-RemoteFileSha256 -Uri $preinstallUri -AccessToken $token
            Test-RemoteFileAvailable -Uri $uris.ChannelManifest -AccessToken $token
        }
        catch {
            throw "Unable to verify internal Visual Studio build $majorVersion $channel ($dropId): $(Hide-RuntimeSecret $_.Exception.Message)"
        }
        finally {
            Unregister-RuntimeSecret -Secret $token
            $token = $null
        }
        if ($pinned -and $bootstrapperSha256 -cne $pinned.bootstrapperSha256) {
            throw "The pinned bootstrapperSha256 does not match the bootstrapper in drop $dropId ($bootstrapperSha256)."
        }
        if ($pinned -and $preinstallSha256 -cne $pinned.preinstallSha256) {
            throw "The pinned preinstallSha256 does not match Preinstall.exe build $preinstallBuild ($preinstallSha256)."
        }
        $verified = $true
    }

    [pscustomobject]@{
        majorVersion       = $majorVersion
        channel            = $channel
        edition            = $edition
        dropCommit         = $dropCommit
        dropId             = $dropId
        bootstrapperSha256 = $bootstrapperSha256
        preinstallBuild    = $preinstallBuild
        preinstallSha256   = $preinstallSha256
        bootstrapperUri    = $uris.Bootstrapper
        channelManifestUri = $uris.ChannelManifest
        preinstallUri      = $preinstallUri
        verified           = $verified
    }
}

#endregion

#region Runtime secrets and private files

function New-RuntimePassword {
    $bytes = [byte[]]::new(24)
    [System.Security.Cryptography.RandomNumberGenerator]::Fill($bytes)
    $base = [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('/', 'x').Replace('+', 'Y')
    return "A9!$base"
}

function New-PrivateDirectory {
    $directory = Join-Path ([System.IO.Path]::GetTempPath()) ('agency-vm-' + [Guid]::NewGuid().ToString('n'))
    if ($IsWindows) {
        New-Item -ItemType Directory -Path $directory | Out-Null
        $acl = Get-Acl -LiteralPath $directory
        $acl.SetAccessRuleProtection($true, $false)
        foreach ($rule in @($acl.Access)) {
            $null = $acl.RemoveAccessRule($rule)
        }
        $currentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
            $currentUser, 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow'
        )))
        Set-Acl -LiteralPath $directory -AclObject $acl
    }
    else {
        [System.IO.Directory]::CreateDirectory(
            $directory,
            [System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute'
        ) | Out-Null
    }
    return $directory
}

function Write-PrivateFile {
    param(
        [Parameter(Mandatory)][string] $Directory,
        [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9.-]+$')][string] $Name,
        [Parameter(Mandatory)][string] $Content
    )

    $path = Join-Path $Directory $Name
    [System.IO.File]::WriteAllText($path, $Content, (New-Object System.Text.UTF8Encoding($false)))
    return $path
}

function Remove-PrivateDirectory {
    param([AllowNull()][string] $Path)

    if ([string]::IsNullOrEmpty($Path) -or -not (Test-Path -LiteralPath $Path)) {
        return
    }
    if ((Split-Path -Leaf $Path) -notlike 'agency-vm-*') {
        throw "Refusing to remove '$Path': not an Agency runtime directory."
    }
    foreach ($file in @(Get-ChildItem -LiteralPath $Path -File -Recurse -Force)) {
        $length = [Math]::Max([int]$file.Length, 512)
        [System.IO.File]::WriteAllBytes($file.FullName, [byte[]]::new($length))
    }
    Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
}

function Get-RuntimeSecretValue {
    param([Parameter(Mandatory)][pscustomobject] $Descriptor)

    switch ($Descriptor.kind) {
        'generatedPassword' {
            $value = New-RuntimePassword
        }
        'entraAccessToken' {
            $value = Get-EntraAccessToken -Resource $Descriptor.resource -TenantId $Descriptor.tenantId
        }
        default {
            throw "Unsupported runtime secret kind '$($Descriptor.kind)'."
        }
    }
    Register-RuntimeSecret -Secret $value
    return $value
}

#endregion

#region Plan execution

function Copy-VerifiedArtifact {
    param(
        [Parameter(Mandatory)][pscustomobject] $Artifact,
        [Parameter(Mandatory)][string] $Directory
    )

    $source = Join-Path $script:BundleRoot $Artifact.path
    $destination = Join-Path $Directory ('artifact-' + (Split-Path -Leaf $Artifact.path))
    Copy-Item -LiteralPath $source -Destination $destination -Force
    # The private copy is hashed after copying, so the file Azure CLI uploads
    # is exactly the reviewed one even if the bundle changes afterwards.
    $copyHash = (Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($copyHash -cne $Artifact.sha256) {
        throw "$($Artifact.path) changed after planning. Generate and approve a new plan."
    }
    return $destination
}

function New-ApplyContext {
    param([Parameter(Mandatory)][pscustomobject] $Plan)

    $directory = New-PrivateDirectory
    $context = [pscustomobject]@{
        Directory     = $directory
        RunId         = '{0}-{1}' -f [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssZ'), [Guid]::NewGuid().ToString('n').Substring(0, 8)
        Secrets       = @{}
        SecretFiles   = @{}
        ArtifactFiles = @{}
    }
    try {
        foreach ($secret in @($Plan.secrets)) {
            $context.Secrets[$secret.name] = $secret
        }
        foreach ($artifact in @($Plan.artifacts)) {
            $context.ArtifactFiles[$artifact.path] = Copy-VerifiedArtifact -Artifact $artifact -Directory $directory
        }
    }
    catch {
        Remove-PrivateDirectory -Path $directory
        throw
    }
    return $context
}

function Get-RuntimeSecretFile {
    param(
        [Parameter(Mandatory)][pscustomobject] $Context,
        [Parameter(Mandatory)][string] $Name
    )

    if ($Context.SecretFiles.ContainsKey($Name)) {
        return $Context.SecretFiles[$Name]
    }
    if (-not $Context.Secrets.ContainsKey($Name)) {
        throw "The plan references undeclared runtime secret '$Name'."
    }
    # Secrets are produced lazily, immediately before first use, so that
    # short-lived tokens keep as much of their lifetime as possible.
    $value = Get-RuntimeSecretValue -Descriptor $Context.Secrets[$Name]
    $path = Write-PrivateFile -Directory $Context.Directory -Name "secret-$Name" -Content $value
    $Context.SecretFiles[$Name] = $path
    return $path
}

function Resolve-PlanArgument {
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string[]] $Arguments,
        [Parameter(Mandatory)][pscustomobject] $Context
    )

    $resolved = foreach ($argument in $Arguments) {
        if ($argument -match '^(?:(?<name>[A-Za-z][A-Za-z0-9]*)=)?__AGENCY_SECRET__:(?<secret>[a-z0-9-]+)$') {
            $prefix = if ($Matches['name']) { "$($Matches['name'])=" } else { '' }
            $secretName = $Matches['secret']
            "$prefix@$(Get-RuntimeSecretFile -Context $Context -Name $secretName)"
        }
        elseif ($argument.StartsWith($script:ArtifactPrefix, [System.StringComparison]::Ordinal)) {
            $artifactPath = $argument.Substring($script:ArtifactPrefix.Length)
            if (-not $Context.ArtifactFiles.ContainsKey($artifactPath)) {
                throw "The plan references undeclared artifact '$artifactPath'."
            }
            "@$($Context.ArtifactFiles[$artifactPath])"
        }
        else {
            $argument.Replace($script:RunIdToken, $Context.RunId)
        }
    }
    return [string[]] @($resolved)
}

function Get-TextTail {
    param(
        [AllowNull()][AllowEmptyString()][string] $Text,
        [int] $Length = 4000
    )

    if ([string]::IsNullOrEmpty($Text) -or $Text.Length -le $Length) {
        return $Text
    }
    return '...' + $Text.Substring($Text.Length - $Length)
}

function Get-RunCommandOutcome {
    param([AllowNull()] $InstanceView)

    $state = [string](Get-PropertyValue $InstanceView 'executionState')
    $exitCode = Get-PropertyValue $InstanceView 'exitCode'
    $output = Hide-RuntimeSecret ([string](Get-PropertyValue $InstanceView 'output'))
    $errorText = Hide-RuntimeSecret ([string](Get-PropertyValue $InstanceView 'error'))
    $succeeded = $state -eq 'Succeeded' -and $null -ne $exitCode -and [int]$exitCode -eq 0
    $message = "Run Command execution state '$state', exit code '$exitCode'."
    if ($output) {
        $message += "`nOutput:`n$(Get-TextTail $output)"
    }
    if ($errorText) {
        $message += "`nError:`n$(Get-TextTail $errorText)"
    }
    [pscustomobject]@{
        Succeeded = $succeeded
        Output    = $output
        Message   = $message
    }
}

function Invoke-RunCommandStep {
    param(
        [Parameter(Mandatory)][pscustomobject] $Command,
        [Parameter(Mandatory)][pscustomobject] $Context
    )

    # Azure CLI exits 0 even when the script fails, so the instance view is
    # always read. The Run Command resource is always deleted afterwards
    # because it may carry protected parameters such as access tokens.
    $failure = $null
    $output = $null
    try {
        Invoke-AzCommand -Arguments (Resolve-PlanArgument -Arguments $Command.arguments -Context $Context) | Out-Null
    }
    catch {
        $failure = $_.Exception.Message
    }

    try {
        $shown = Invoke-AzCommand -Arguments $Command.resultArguments -AllowNotFound
        if ($shown) {
            $outcome = Get-RunCommandOutcome -InstanceView (
                Get-PropertyValue ($shown | ConvertFrom-Json -Depth 20) 'instanceView'
            )
            $output = $outcome.Output
            if (-not $outcome.Succeeded -or $failure) {
                $failure = (@($failure, $outcome.Message) | Where-Object { $_ }) -join "`n"
            }
        }
        elseif (-not $failure) {
            $failure = 'The Run Command result was not found.'
        }
    }
    catch {
        $failure = (@($failure, $_.Exception.Message) | Where-Object { $_ }) -join "`n"
    }

    try {
        Invoke-AzCommand -Arguments $Command.cleanupArguments | Out-Null
    }
    catch {
        $cleanupFailure = "The Run Command resource could not be deleted: $($_.Exception.Message)"
        $failure = (@($failure, $cleanupFailure) | Where-Object { $_ }) -join "`n"
    }

    if ($failure) {
        throw "Step '$($Command.step)' failed. $failure"
    }
    return $output
}

function Invoke-ApprovedPlan {
    param(
        [Parameter(Mandatory)][pscustomobject] $Plan,
        [Parameter(Mandatory)][string] $FailureDescription
    )

    $context = $null
    $completedSteps = [System.Collections.Generic.List[string]]::new()
    $outputs = [ordered]@{}
    $runId = $null
    try {
        $context = New-ApplyContext -Plan $Plan
        $runId = $context.RunId
        foreach ($command in $Plan.commands) {
            switch ($command.kind) {
                'az' {
                    Invoke-AzCommand -Arguments (Resolve-PlanArgument -Arguments $command.arguments -Context $context) | Out-Null
                }
                'runCommand' {
                    $outputs[$command.step] = Invoke-RunCommandStep -Command $command -Context $context
                }
                default {
                    throw "Unsupported plan command kind '$($command.kind)'."
                }
            }
            $completedSteps.Add($command.step)
        }
    }
    catch {
        $completed = if ($completedSteps.Count) { $completedSteps -join ', ' } else { 'none' }
        throw "$FailureDescription after completed steps: $completed. $(Hide-RuntimeSecret $_.Exception.Message)"
    }
    finally {
        if ($context) {
            Remove-PrivateDirectory -Path $context.Directory
        }
        $script:RuntimeSecrets.Clear()
    }

    [pscustomobject]@{
        RunId          = $runId
        CompletedSteps = $completedSteps.ToArray()
        Outputs        = $outputs
    }
}

function Invoke-AzureDevVmPlan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject] $Plan,
        [Parameter(Mandatory)][string] $ExpectedPlanHash
    )

    if ($ExpectedPlanHash -cne $Plan.planHash) {
        throw "Approval hash mismatch. Expected '$ExpectedPlanHash'; current plan is '$($Plan.planHash)'. Review the new plan before applying."
    }

    $result = Invoke-ApprovedPlan -Plan $Plan -FailureDescription 'Provisioning stopped (Azure resources may require manual cleanup)'
    return $result.CompletedSteps
}

#endregion

#region Headed test runs

function Assert-TestRunConfig {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $ConfigPath)

    $resolvedConfigPath = (Resolve-Path -LiteralPath $ConfigPath).Path
    $schemaPath = Join-Path $script:BundleRoot '.agency\vm-test-run.schema.json'
    $raw = Get-Content -LiteralPath $resolvedConfigPath -Raw
    try {
        $isValid = Test-Json -Json $raw -SchemaFile $schemaPath -ErrorAction Stop
    }
    catch {
        throw "Test run configuration schema validation failed: $($_.Exception.Message)"
    }
    if (-not $isValid) {
        throw 'Test run configuration does not conform to .agency/vm-test-run.schema.json.'
    }

    $config = $raw | ConvertFrom-Json -Depth 20
    foreach ($name in @('projectPath', 'settingsPath')) {
        $path = [string] (Get-PropertyValue $config.test $name)
        if ($path -and @($path.Split('/') | Where-Object { $_ -ceq '.' -or $_ -ceq '..' }).Count -gt 0) {
            throw "test.$name '$path' may not contain '.' or '..' segments."
        }
    }
    $branch = [string] (Get-PropertyValue $config.source.ref 'branch')
    if ($branch -and (
            $branch.StartsWith('/') -or $branch.EndsWith('/') -or $branch.Contains('//') -or
            $branch.Contains('..') -or $branch.EndsWith('.') -or $branch.EndsWith('.lock') -or
            @($branch.Split('/') | Where-Object { $_.StartsWith('.') }).Count -gt 0)) {
        throw "source.ref.branch '$branch' is not a valid Git branch name."
    }
    return $config
}

function ConvertTo-Base64Url {
    param([Parameter(Mandatory)][string] $Value)

    return [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($Value)).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

function Test-AzureDevOpsAuthorizationTarget {
    param([Parameter(Mandatory)][Uri] $Uri)

    return $Uri.IsAbsoluteUri -and
        $Uri.Scheme -ceq 'https' -and
        $Uri.Host -ceq $script:AzureDevOpsHost -and
        $Uri.IsDefaultPort -and
        [string]::IsNullOrEmpty($Uri.UserInfo)
}

function New-AzureDevOpsHttpClient {
    $handler = [System.Net.Http.SocketsHttpHandler]::new()
    $handler.AllowAutoRedirect = $false
    $client = [System.Net.Http.HttpClient]::new($handler)
    $client.Timeout = [TimeSpan]::FromMinutes(2)
    return $client
}

function Get-AzureDevOpsRepositoryUri {
    param(
        [Parameter(Mandatory)][pscustomobject] $Source,
        [Parameter(Mandatory)][string] $Path,
        [System.Collections.IDictionary] $Query = [ordered]@{}
    )

    $segments = @($Source.organization, $Source.project, '_apis', 'git', 'repositories', $Source.repository) |
        ForEach-Object { [Uri]::EscapeDataString([string] $_) }
    $pairs = @(foreach ($key in $Query.Keys) {
        $key + '=' + [Uri]::EscapeDataString([string] $Query[$key])
    }) + 'api-version=7.1'
    return [Uri] ('https://' + $script:AzureDevOpsHost + '/' + ($segments -join '/') + '/' + $Path + '?' + ($pairs -join '&'))
}

function Invoke-AzureDevOpsJsonRequest {
    param(
        [Parameter(Mandatory)][System.Net.Http.HttpClient] $Client,
        [Parameter(Mandatory)][Uri] $Uri,
        [Parameter(Mandatory)][string] $AccessToken,
        [switch] $AllowNotFound
    )

    $target = $Uri.GetLeftPart([UriPartial]::Path)
    if (-not (Test-AzureDevOpsAuthorizationTarget -Uri $Uri)) {
        throw "Refusing to send the Azure DevOps access token to '$target'."
    }
    # Redirects are never followed: Azure DevOps answers a rejected token with
    # a redirect or an HTML sign-in page (HTTP 203), and following it could
    # send the request elsewhere.
    $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, $Uri)
    $request.Headers.Authorization = [System.Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $AccessToken)
    $request.Headers.Accept.Add([System.Net.Http.Headers.MediaTypeWithQualityHeaderValue]::new('application/json'))
    $response = $Client.Send($request)
    try {
        $status = [int] $response.StatusCode
        $contentType = $response.Content.Headers.ContentType
        $mediaType = if ($contentType) { $contentType.MediaType } else { $null }
        if ($status -eq 200 -and $mediaType -ceq 'application/json') {
            $text = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            return $text | ConvertFrom-Json -Depth 20
        }
        if ($status -eq 404 -and $AllowNotFound) {
            return $null
        }
        if ($status -in @(200, 203, 401) -or ($status -ge 300 -and $status -lt 400)) {
            throw "Azure DevOps did not accept the access token for '$target' (HTTP $status). Sign in to Azure CLI with an account that can read the repository: az login --tenant <source.tenantId>"
        }
        if ($status -eq 403) {
            throw "The signed-in account may not read '$target' (HTTP 403)."
        }
        if ($status -eq 404) {
            throw "'$target' was not found, or the signed-in account cannot see it (HTTP 404)."
        }
        throw "Request for '$target' failed with HTTP $status."
    }
    finally {
        $response.Dispose()
    }
}

function Resolve-TestRunSource {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject] $TestConfig,
        [switch] $Offline
    )

    $source = $TestConfig.source
    $branch = [string] (Get-PropertyValue $source.ref 'branch')
    $commit = [string] (Get-PropertyValue $source.ref 'commit')
    $repositoryName = "$($source.organization)/$($source.project)/$($source.repository)"
    if ($Offline) {
        if (-not $commit) {
            throw 'An offline plan needs source.ref.commit; a branch can only be resolved online.'
        }
        return [pscustomobject]@{
            organization = $source.organization
            project      = $source.project
            repository   = $source.repository
            branch       = $null
            commit       = $commit
            verified     = $false
        }
    }

    $token = Get-EntraAccessToken -Resource $script:AzureDevOpsResource -TenantId $source.tenantId
    $client = New-AzureDevOpsHttpClient
    try {
        if ($branch) {
            $refs = Invoke-AzureDevOpsJsonRequest -Client $client -AccessToken $token -Uri (
                Get-AzureDevOpsRepositoryUri -Source $source -Path 'refs' -Query ([ordered]@{ filter = "heads/$branch" })
            )
            # The filter is a prefix match, so the exact name is required.
            $match = @(Get-PropertyValue $refs 'value') |
                Where-Object { [string] (Get-PropertyValue $_ 'name') -ceq "refs/heads/$branch" } |
                Select-Object -First 1
            if (-not $match) {
                throw "Branch '$branch' does not exist in $repositoryName."
            }
            $commit = [string] (Get-PropertyValue $match 'objectId')
            if ($commit -cnotmatch '^[0-9a-f]{40}$') {
                throw "Azure DevOps returned an unexpected commit for branch '$branch'."
            }
        }

        $commitInfo = Invoke-AzureDevOpsJsonRequest -Client $client -AccessToken $token -AllowNotFound -Uri (
            Get-AzureDevOpsRepositoryUri -Source $source -Path "commits/$commit"
        )
        if (-not $commitInfo -or [string] (Get-PropertyValue $commitInfo 'commitId') -cne $commit) {
            throw "Commit '$commit' does not exist in $repositoryName."
        }

        $paths = @($TestConfig.test.projectPath, (Get-PropertyValue $TestConfig.test 'settingsPath')) | Where-Object { $_ }
        foreach ($path in $paths) {
            $item = Invoke-AzureDevOpsJsonRequest -Client $client -AccessToken $token -AllowNotFound -Uri (
                Get-AzureDevOpsRepositoryUri -Source $source -Path 'items' -Query ([ordered]@{
                    path                            = "/$path"
                    'versionDescriptor.version'     = $commit
                    'versionDescriptor.versionType' = 'commit'
                    '$format'                       = 'json'
                })
            )
            if (-not $item -or (Get-PropertyValue $item 'isFolder')) {
                throw "'$path' is not a file in $repositoryName at commit $commit."
            }
        }
    }
    catch {
        throw "Unable to verify the test source in $($repositoryName): $(Hide-RuntimeSecret $_.Exception.Message)"
    }
    finally {
        $client.Dispose()
        Unregister-RuntimeSecret -Secret $token
        $token = $null
    }

    [pscustomobject]@{
        organization = $source.organization
        project      = $source.project
        repository   = $source.repository
        branch       = if ($branch) { $branch } else { $null }
        commit       = $commit
        verified     = $true
    }
}

function Assert-TestRunVmConfig {
    param([Parameter(Mandatory)][pscustomobject] $VmConfig)

    if (-not (Get-InteractiveTestUsername -Config $VmConfig)) {
        throw 'Headed test runs need interactiveTestSession.enabled in the VM configuration.'
    }
    if (-not (Get-EvidenceTarget -Config $VmConfig)) {
        throw 'Headed test runs need the evidence section in the VM configuration.'
    }
}

function New-VmTestRunPlan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject] $VmConfig,
        [Parameter(Mandatory)][pscustomobject] $TestConfig,
        [Parameter(Mandatory)][pscustomobject] $Source
    )

    Assert-TestRunVmConfig -VmConfig $VmConfig
    if ($Source.commit -cnotmatch '^[0-9a-f]{40}$') {
        throw 'The test source commit is not resolved.'
    }
    $username = Get-InteractiveTestUsername -Config $VmConfig
    $evidence = Get-EvidenceTarget -Config $VmConfig
    $ids = Get-ResourceIds -Config $VmConfig
    $test = $TestConfig.test
    $settingsPath = [string] (Get-PropertyValue $test 'settingsPath')
    $filter = [string] (Get-PropertyValue $test 'filter')
    $timeoutMinutes = [int] $test.timeoutMinutes

    $commands = [System.Collections.Generic.List[object]]::new()
    $commands.Add((New-PlanCommand -Step 'Select subscription' -Arguments @(
        'account', 'set', '--subscription', $VmConfig.azure.subscriptionId
    )))
    # Run Command passes parameters on the script's command line, so values
    # that may contain spaces, quotes or parentheses are base64url encoded.
    $commands.Add((New-RunCommandPlanEntry -Config $VmConfig -Step $script:TestRunStep `
        -RunCommandName 'agency-test-run' `
        -ArtifactPath 'scripts/Invoke-PlaywrightTestRun.ps1' `
        -Parameters @(
            "Organization=$($Source.organization)",
            "Project=$($Source.project)",
            "Repository=$($Source.repository)",
            "Commit=$($Source.commit)",
            "ProjectPath=$($test.projectPath)",
            "SettingsPath=$settingsPath",
            "TestFilter=$(if ($filter) { ConvertTo-Base64Url $filter })",
            "Browser=$($test.browser)",
            "TimeoutMinutes=$timeoutMinutes",
            "Username=$username",
            "StorageAccount=$($evidence.StorageAccount)",
            "Container=$($evidence.Container)",
            "IdentityResourceId=$(ConvertTo-Base64Url $evidence.IdentityId)",
            "VmName=$($VmConfig.vm.name)",
            "RunId=$($script:RunIdToken)"
        ) `
        -ProtectedParameters @("AccessToken=$($script:SecretPrefix)ado-token") `
        -TimeoutSeconds (($timeoutMinutes + $script:TestRunOverheadMinutes) * 60)))

    $secrets = @([pscustomobject]@{
        name     = 'ado-token'
        kind     = 'entraAccessToken'
        resource = $script:AzureDevOpsResource
        tenantId = $TestConfig.source.tenantId
    })

    $warnings = [System.Collections.Generic.List[string]]::new()
    $warnings.Add('The Azure DevOps access token of the signed-in Azure CLI user is requested when the run starts, sent only as a Run Command protected parameter, held in memory on the VM and discarded before the tests start. Test code never receives it.')
    $warnings.Add("Test code runs as '$username' and can get tokens for the managed identity '$($evidence.IdentityName)' from the instance metadata service, so it can read, overwrite and delete any evidence in container '$($evidence.Container)'. Run only test code you trust.")
    if (-not $Source.verified) {
        $warnings.Add("Commit $($Source.commit) and the test project were not verified against Azure DevOps (offline plan).")
    }

    $bindings = [ordered]@{
        testRun = [ordered]@{
            source   = [ordered]@{
                organization = $Source.organization
                project      = $Source.project
                repository   = $Source.repository
                branch       = $Source.branch
                commit       = $Source.commit
            }
            test     = [ordered]@{
                projectPath    = $test.projectPath
                settingsPath   = if ($settingsPath) { $settingsPath } else { $null }
                filter         = if ($filter) { $filter } else { $null }
                browser        = $test.browser
                timeoutMinutes = $timeoutMinutes
            }
            username = $username
            evidence = [ordered]@{
                storageAccount = $evidence.StorageAccount
                container      = $evidence.Container
                blobPrefix     = "testruns/$($VmConfig.vm.name)/"
            }
        }
    }

    New-ApprovedPlanObject `
        -ResourceId $ids.Vm `
        -Commands $commands `
        -ArtifactPaths @('scripts/Invoke-PlaywrightTestRun.ps1') `
        -Secrets $secrets `
        -Warnings $warnings.ToArray() `
        -Bindings $bindings
}

function Invoke-VmTestRunPreflight {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject] $VmConfig)

    Assert-TestRunVmConfig -VmConfig $VmConfig
    $evidence = Get-EvidenceTarget -Config $VmConfig
    $ids = Get-ResourceIds -Config $VmConfig
    $null = Select-ConfiguredSubscription -Config $VmConfig

    $vmText = Invoke-AzCommand -Arguments @(
        'vm', 'get-instance-view',
        '--resource-group', $VmConfig.azure.resourceGroupName,
        '--name', $VmConfig.vm.name,
        '--output', 'json', '--only-show-errors'
    ) -AllowNotFound
    if (-not $vmText) {
        throw "VM '$($VmConfig.vm.name)' does not exist in resource group '$($VmConfig.azure.resourceGroupName)'."
    }
    $vm = $vmText | ConvertFrom-Json -Depth 20
    $statuses = @(Get-PropertyValue (Get-PropertyValue $vm 'instanceView') 'statuses')
    if (-not ($statuses | Where-Object { [string] (Get-PropertyValue $_ 'code') -ceq 'PowerState/running' })) {
        throw "VM '$($VmConfig.vm.name)' is not running. Start it and wait for the test user's desktop before running tests."
    }
    $assigned = Get-PropertyValue (Get-PropertyValue $vm 'identity') 'userAssignedIdentities'
    $assignedIds = if ($assigned) { @($assigned.psobject.Properties.Name) } else { @() }
    if (-not ($assignedIds | Where-Object { $_ -ieq $evidence.IdentityId })) {
        throw "Managed identity '$($evidence.IdentityName)' is not assigned to VM '$($VmConfig.vm.name)'."
    }

    Assert-EvidenceTarget -EvidenceTarget $evidence
    Assert-AzureActionsAllowed -Scope $ids.Vm -RequiredActions @(
        'Microsoft.Compute/virtualMachines/runCommands/write',
        'Microsoft.Compute/virtualMachines/runCommands/read',
        'Microsoft.Compute/virtualMachines/runCommands/delete'
    )
    # The evidence is downloaded with the signed-in user's own credentials.
    Assert-AzureActionsAllowed -Scope $evidence.ContainerScope -RequiredActions @() -RequiredDataActions @(
        'Microsoft.Storage/storageAccounts/blobServices/containers/blobs/read'
    )
}

function Test-JsonInteger {
    param([AllowNull()] $Value)

    return $Value -is [int] -or $Value -is [long]
}

function Get-TestRunReport {
    param(
        [AllowNull()][AllowEmptyString()][string] $Output,
        [Parameter(Mandatory)][string] $RunId,
        [Parameter(Mandatory)][string] $ExpectedBlob
    )

    $line = @(([string] $Output) -split '\r?\n' | Where-Object { $_ -cmatch '^AGENCY_TESTRUN \{' }) |
        Select-Object -Last 1
    if (-not $line) {
        throw 'The test run finished without reporting a result.'
    }
    try {
        $report = $line.Substring('AGENCY_TESTRUN '.Length) | ConvertFrom-Json -Depth 5
    }
    catch {
        throw 'The test run reported an unreadable result.'
    }

    $failedPhase = Get-PropertyValue $report 'failedPhase'
    $checks = [ordered]@{
        schemaVersion = (Test-JsonInteger (Get-PropertyValue $report 'schemaVersion')) -and $report.schemaVersion -eq 1
        runId         = [string] (Get-PropertyValue $report 'runId') -ceq $RunId
        failedPhase   = $null -eq $failedPhase -or ($failedPhase -is [string] -and @('restore', 'build', 'install', 'test') -ccontains $failedPhase)
        exitCode      = Test-JsonInteger (Get-PropertyValue $report 'exitCode')
        timedOut      = (Get-PropertyValue $report 'timedOut') -is [bool]
        blob          = [string] (Get-PropertyValue $report 'blob') -ceq $ExpectedBlob
        sha256        = [string] (Get-PropertyValue $report 'sha256') -cmatch '^[0-9a-f]{64}$'
        bytes         = (Test-JsonInteger (Get-PropertyValue $report 'bytes')) -and $report.bytes -ge 1 -and $report.bytes -le $script:MaxEvidenceBytes
    }
    foreach ($counter in @('total', 'passed', 'failed')) {
        $checks[$counter] = (Test-JsonInteger (Get-PropertyValue $report $counter)) -and $report.$counter -ge 0
    }
    $invalid = @($checks.Keys | Where-Object { -not $checks[$_] })
    if ($invalid.Count -gt 0) {
        throw "The test run reported an invalid result (fields: $($invalid -join ', '))."
    }
    return $report
}

function Test-EvidenceEntryName {
    param([Parameter(Mandatory)][AllowEmptyString()][string] $Name)

    if ($Name.Length -eq 0 -or $Name.Length -gt 400 -or $Name.StartsWith('/') -or $Name -match '[\x00-\x1f:*?"<>|\\]') {
        return $false
    }
    $segments = $Name.TrimEnd('/').Split('/')
    foreach ($segment in $segments) {
        if ($segment.Length -eq 0 -or $segment -in @('.', '..') -or $segment.EndsWith('.') -or $segment.EndsWith(' ') -or
            $segment -imatch '^(CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(\..*)?$') {
            return $false
        }
    }
    return $true
}

function Expand-EvidenceArchive {
    param(
        [Parameter(Mandatory)][string] $Path,
        [Parameter(Mandatory)][string] $Destination
    )

    # The archive is produced by the test user's session, which also runs the
    # untrusted test code, so every entry is checked before anything is written.
    $root = [System.IO.Path]::GetFullPath($Destination)
    $rootPrefix = $root.TrimEnd([System.IO.Path]::DirectorySeparatorChar) + [System.IO.Path]::DirectorySeparatorChar
    Add-Type -AssemblyName System.IO.Compression.ZipFile
    $archive = [System.IO.Compression.ZipFile]::OpenRead($Path)
    try {
        $entries = @($archive.Entries)
        if ($entries.Count -gt $script:MaxEvidenceEntries) {
            throw "The evidence archive has more than $($script:MaxEvidenceEntries) entries."
        }
        $declared = 0L
        foreach ($entry in $entries) {
            $declared += $entry.Length
            if (-not (Test-EvidenceEntryName -Name $entry.FullName)) {
                throw "The evidence archive contains an unsafe entry name '$($entry.FullName)'."
            }
            $target = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($root, $entry.FullName.TrimEnd('/')))
            if (-not $target.StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase)) {
                throw "The evidence archive entry '$($entry.FullName)' points outside the evidence folder."
            }
        }
        if ($declared -gt $script:MaxEvidenceExtractedBytes) {
            throw 'The evidence archive expands beyond the size limit.'
        }

        [System.IO.Directory]::CreateDirectory($root) | Out-Null
        $written = 0L
        $buffer = [byte[]]::new(81920)
        foreach ($entry in $entries) {
            $target = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($root, $entry.FullName.TrimEnd('/')))
            if ($entry.FullName.EndsWith('/')) {
                [System.IO.Directory]::CreateDirectory($target) | Out-Null
                continue
            }
            [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($target)) | Out-Null
            $entryStream = $entry.Open()
            try {
                $output = [System.IO.File]::Open($target, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
                try {
                    while (($read = $entryStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                        $written += $read
                        if ($written -gt $script:MaxEvidenceExtractedBytes) {
                            throw 'The evidence archive expands beyond the size limit.'
                        }
                        $output.Write($buffer, 0, $read)
                    }
                }
                finally {
                    $output.Dispose()
                }
            }
            finally {
                $entryStream.Dispose()
            }
        }
    }
    finally {
        $archive.Dispose()
    }
}

function Save-TestRunEvidence {
    param(
        [Parameter(Mandatory)][pscustomobject] $Plan,
        [Parameter(Mandatory)][pscustomobject] $Report,
        [Parameter(Mandatory)][string] $RunDirectory
    )

    $zipPath = Join-Path $RunDirectory 'evidence.zip'
    Invoke-AzCommand -Arguments @(
        'storage', 'blob', 'download',
        '--account-name', $Plan.testRun.evidence.storageAccount,
        '--container-name', $Plan.testRun.evidence.container,
        '--name', $Report.blob,
        '--file', $zipPath,
        '--auth-mode', 'login',
        '--no-progress', '--output', 'none', '--only-show-errors'
    ) | Out-Null
    $file = Get-Item -LiteralPath $zipPath
    if ($file.Length -ne $Report.bytes) {
        throw "The downloaded evidence is $($file.Length) bytes; the VM reported $($Report.bytes)."
    }
    $actual = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -cne $Report.sha256) {
        throw "The downloaded evidence SHA-256 '$actual' does not match '$($Report.sha256)' reported by the VM."
    }
    $evidenceDirectory = Join-Path $RunDirectory 'evidence'
    Expand-EvidenceArchive -Path $zipPath -Destination $evidenceDirectory
    return $evidenceDirectory
}

function Invoke-VmTestRunPlan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject] $Plan,
        [Parameter(Mandatory)][string] $ExpectedPlanHash,
        [Parameter(Mandatory)][string] $EvidenceDirectory
    )

    if ($ExpectedPlanHash -cne $Plan.planHash) {
        throw "Approval hash mismatch. Expected '$ExpectedPlanHash'; current plan is '$($Plan.planHash)'. Review the new plan before applying."
    }
    $evidenceRoot = [System.IO.Path]::GetFullPath($EvidenceDirectory)

    $result = Invoke-ApprovedPlan -Plan $Plan -FailureDescription 'Test run stopped'
    $blob = "$($Plan.testRun.evidence.blobPrefix)$($result.RunId)/evidence.zip"
    $report = Get-TestRunReport -Output $result.Outputs[$script:TestRunStep] -RunId $result.RunId -ExpectedBlob $blob

    $runDirectory = Join-Path $evidenceRoot $result.RunId
    if (Test-Path -LiteralPath $runDirectory) {
        throw "'$runDirectory' already exists."
    }
    New-Item -ItemType Directory -Path $runDirectory -Force | Out-Null
    try {
        $extracted = Save-TestRunEvidence -Plan $Plan -Report $report -RunDirectory $runDirectory
    }
    catch {
        throw "The tests ran (run $($result.RunId)) but the evidence could not be retrieved from blob '$blob': $($_.Exception.Message)"
    }

    $passed = $null -eq $report.failedPhase -and -not $report.timedOut -and $report.failed -eq 0 -and $report.total -gt 0
    [pscustomobject]@{
        status            = if ($passed) { 'Passed' } else { 'Failed' }
        runId             = $result.RunId
        planHash          = $Plan.planHash
        commit            = $Plan.testRun.source.commit
        failedPhase       = $report.failedPhase
        exitCode          = $report.exitCode
        timedOut          = $report.timedOut
        total             = $report.total
        passed            = $report.passed
        failed            = $report.failed
        evidenceDirectory = $extracted
        blob              = $blob
        sha256            = $report.sha256
    }
}

#endregion

Export-ModuleMember -Function @(
    'Assert-Config',
    'Resolve-VisualStudioBuild',
    'New-AzureDevVmPlan',
    'Invoke-AzurePreflight',
    'Invoke-AzureDevVmPlan',
    'Assert-TestRunConfig',
    'Resolve-TestRunSource',
    'New-VmTestRunPlan',
    'Invoke-VmTestRunPreflight',
    'Invoke-VmTestRunPlan'
)
