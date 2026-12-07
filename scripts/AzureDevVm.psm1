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

function Assert-NotDevBoxConfig {
    param([Parameter(Mandatory)][AllowEmptyString()][string] $Raw)

    try {
        $parsed = $Raw | ConvertFrom-Json -Depth 20
    }
    catch {
        return
    }
    if ([string] (Get-PropertyValue $parsed 'target') -ceq 'devbox') {
        throw 'This is a Dev Box configuration (target devbox). Use scripts/Invoke-DevBoxRun.ps1.'
    }
}

function Assert-Config {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ConfigPath
    )

    $resolvedConfigPath = (Resolve-Path -LiteralPath $ConfigPath).Path
    $schemaPath = Join-Path $script:BundleRoot '.agency\azure-dev-vm.schema.json'
    $raw = Get-Content -LiteralPath $resolvedConfigPath -Raw
    Assert-NotDevBoxConfig -Raw $raw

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
    param([Parameter(Mandatory)][ValidatePattern('^scripts/(devbox/(smoke/)?)?[A-Za-z0-9.-]+\.(ps1|md|cs|csproj|config)$')][string] $RelativePath)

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
    Assert-NotDevBoxConfig -Raw $raw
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

#region Dev Box

$script:DevBoxBase = 'C:\ProgramData\akadevmon'
# Largest ~/powershell command proven so far is 5.9 KB; stay well below unknown service limits.
$script:DevBoxMaxCommandLength = 7500
$script:DevBoxChunkBytes = 1000000
$script:DevBoxMaxEvidenceBytes = 40MB
$script:DevBoxMaxScanBytes = 64MB
$script:DevBoxRunIdPattern = '^\d{8}-\d{6}-[0-9a-f]{4}$'
$script:DevBoxGroupPollSeconds = 15
$script:DevBoxLogAttempts = 18
# A customization group that stays NotStarted is nudged after 3 minutes, then the box is
# restarted (System-only runs) after 5 more minutes, at most twice per run.
$script:DevBoxNudgeAfterSeconds = 180
$script:DevBoxRestartAfterSeconds = 300
$script:DevBoxMaxRestarts = 2
# Install-Language took 14.6 minutes as SYSTEM in the spike.
$script:DevBoxLanguageMinutes = 60
$script:DevBoxLanguagePollSeconds = 60
$script:DevBoxLanguageMaxStarts = 3
# 'dev-box create' runs with --no-wait; apply polls the provisioning state.
$script:DevBoxCreateMinutes = 90
$script:DevBoxCreatePollSeconds = 60
$script:DevBoxProvisioningWaitStates = @('Creating', 'Provisioning', 'Updating', 'Starting', 'Stopping')
# nuget.org failed with a TLS HandshakeFailure from Dev Box on 2026-12-06; this proxy worked anonymously.
$script:DevBoxDefaultNugetSource = 'https://packagefeedproxy.microsoft.io/nuget/v3/index.json'
$script:DevBoxDotnetReleasesIndex = 'https://builds.dotnet.microsoft.com/dotnet/release-metadata/releases-index.json'
$script:DevBoxSystemScripts = [ordered]@{
    Initialize   = 'scripts/devbox/Initialize-DevBox.ps1'
    Write        = 'scripts/devbox/Write-DevBoxFile.ps1'
    Start        = 'scripts/devbox/Start-DevBoxRun.ps1'
    Status       = 'scripts/devbox/Get-DevBoxRunStatus.ps1'
    Smoke        = 'scripts/devbox/Invoke-DevBoxSmoke.ps1'
    Complete     = 'scripts/devbox/Complete-DevBoxRun.ps1'
    Read         = 'scripts/devbox/Read-DevBoxEvidence.ps1'
    Sdk          = 'scripts/devbox/Install-DevBoxDotnetSdk.ps1'
    Language     = 'scripts/devbox/Install-DevBoxLanguage.ps1'
    Locale       = 'scripts/devbox/Set-DevBoxLocale.ps1'
    VisualStudio = 'scripts/devbox/Install-DevBoxVisualStudio.ps1'
    HotReload    = 'scripts/devbox/Invoke-DevBoxHotReload.ps1'
}
$script:DevBoxBinFiles = [ordered]@{
    'Invoke-VsElevated.ps1' = 'scripts/devbox/Invoke-VsElevated.ps1'
    'Invoke-CopilotRun.ps1' = 'scripts/devbox/Invoke-CopilotRun.ps1'
}
$script:DevBoxHandoffTemplate = 'scripts/devbox/HANDOFF.template.md'
# smoke/nuget.config and global.json are generated from the plan.
$script:DevBoxSmokeFiles = [ordered]@{
    'smoke/AkadevmonSmoke.csproj' = 'scripts/devbox/smoke/AkadevmonSmoke.csproj'
    'smoke/Program.cs'            = 'scripts/devbox/smoke/Program.cs'
}
# Must match the channel map in scripts/devbox/Invoke-VsElevated.ps1.
$script:DevBoxChannels = @{
    'int.main'   = @{ ChannelId = 'VisualStudio.18.int.main'; InstallationPath = 'C:\Program Files\Microsoft Visual Studio\18\IntMain' }
    'IntPreview' = @{ ChannelId = 'VisualStudio.18.IntPreview'; InstallationPath = 'C:\Program Files\Microsoft Visual Studio\18\IntPreview' }
}
# Public Visual Studio (channel Release) is installed as SYSTEM in System-only runs; the
# 1a spike installed 18.12.1 Enterprise this way in about 4 minutes.
$script:DevBoxReleaseChannel = 'Release'
$script:DevBoxPublicVsMinutes = 120
$script:DevBoxPublicVsPollSeconds = 60
$script:DevBoxPublicVsMaxStarts = 2
$script:DevBoxHotReloadDefaultPort = 5199
# Copilot CLI receives the prompt inside double quotes, so it must not contain any.
$script:DevBoxPromptTemplate = 'You are running unattended on Dev Box {{BOX_NAME}}. runId={{RUN_ID}}. Your working directory is {{RUN_DIR}}. Read {{RUN_DIR}}\HANDOFF.md and execute it end to end without waiting for any user input, then write result.json as it describes.'
$script:DevBoxSecretPatterns = [ordered]@{
    'github-token'  = 'gh[opsur]_[A-Za-z0-9]{36,}'
    'github-pat'    = 'github_pat_[A-Za-z0-9_]{60,}'
    'jwt'           = 'eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}'
    'sas-signature' = 'sig=[A-Za-z0-9%]{20,}'
}
$script:DevBoxPlaywrightFiles = [ordered]@{
    'pw-page.png'   = '89504E47'
    'pw-video.webm' = '1A45DFA3'
    'pw-trace.zip'  = '504B0304'
}

function Assert-DevBoxModeRule {
    param([Parameter(Mandatory)][pscustomobject] $Config)

    $playwright = Get-PropertyValue $Config 'playwright'
    $browser = Get-DevBoxSetting $playwright 'browser' 'msedge'
    $visualStudio = Get-PropertyValue $Config 'visualStudio'
    $channel = [string] (Get-PropertyValue $visualStudio 'channel')
    if ($browser -eq 'chromium') {
        if ($visualStudio -and $channel -cne $script:DevBoxReleaseChannel) {
            throw "visualStudio.channel '$channel' is not allowed with playwright.browser chromium: the Visual Studio Installer must never run as SYSTEM on Dev Box for internal channels (it cannot sign in to vsdrop, fails with 1603 and leaves the instance incomplete). Use channel $($script:DevBoxReleaseChannel) (public Visual Studio), or browser msedge, which installs in the signed-in user's session."
        }
        if ($visualStudio) {
            foreach ($name in @('includeRecommended', 'minimumVersion', 'maxAttempts')) {
                if ($null -ne (Get-PropertyValue $visualStudio $name)) {
                    throw "visualStudio.$name is not supported yet with channel $($script:DevBoxReleaseChannel). Remove it."
                }
            }
        }
        if (Get-PropertyValue $Config 'copilotCli') {
            throw 'copilotCli is not used with playwright.browser chromium (System-only run). Remove it.'
        }
    }
    else {
        if ($visualStudio -and $channel -ceq $script:DevBoxReleaseChannel) {
            throw "visualStudio.channel $($script:DevBoxReleaseChannel) is only supported in System-only runs (playwright.browser chromium)."
        }
        foreach ($name in @('languagePacks', 'ifInstalled')) {
            if ($visualStudio -and $null -ne (Get-PropertyValue $visualStudio $name)) {
                throw "visualStudio.$name is only supported with channel $($script:DevBoxReleaseChannel)."
            }
        }
        if (Get-PropertyValue $Config 'hotReload') {
            throw 'hotReload is only supported with playwright.browser chromium (System-only run).'
        }
        if (-not (Get-PropertyValue $Config 'copilotCli')) {
            throw 'copilotCli is required with playwright.browser msedge (user-session run).'
        }
        if (Get-PropertyValue $Config 'windows') {
            throw 'windows is only allowed with playwright.browser chromium: the step restarts the box, which ends the user session that msedge runs need.'
        }
        if ((Get-PropertyValue $playwright 'headless') -eq $true) {
            throw 'playwright.headless is only allowed with browser chromium; msedge runs are always headed.'
        }
    }
}

function Assert-DevBoxConfig {
    [CmdletBinding(DefaultParameterSetName = 'Path')]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Path')][string] $ConfigPath,
        [Parameter(Mandatory, ParameterSetName = 'Json')][string] $ConfigJson
    )

    $schemaPath = Join-Path $script:BundleRoot '.agency\devbox.schema.json'
    $raw = if ($PSCmdlet.ParameterSetName -ceq 'Json') { $ConfigJson } else { Get-Content -LiteralPath (Resolve-Path -LiteralPath $ConfigPath).Path -Raw }

    # Explicit mode rules (the schema enforces the same) run first, so a wrong mix gets a
    # clear message instead of the schema's conditional error.
    $early = $null
    try {
        $early = $raw | ConvertFrom-Json -Depth 20 -ErrorAction Stop
    }
    catch {
        $early = $null
    }
    if ($early -is [pscustomobject]) {
        Assert-DevBoxModeRule -Config $early
    }

    try {
        $isValid = Test-Json -Json $raw -SchemaFile $schemaPath -ErrorAction Stop
    }
    catch {
        throw "Dev Box configuration schema validation failed: $($_.Exception.Message)"
    }
    if (-not $isValid) {
        throw 'Dev Box configuration does not conform to .agency/devbox.schema.json.'
    }

    $config = $raw | ConvertFrom-Json -Depth 20
    $sdkChannels = @(@(Get-PropertyValue $config 'dotnetSdks') | Where-Object { $_ } | ForEach-Object { $_.channel })
    if (@($sdkChannels | Select-Object -Unique).Count -ne $sdkChannels.Count) {
        throw 'dotnetSdks must not list the same channel twice.'
    }
    foreach ($sdk in @(Get-PropertyValue $config 'dotnetSdks')) {
        if (-not $sdk) { continue }
        if ($sdk.version -ne 'latest' -and -not $sdk.version.StartsWith("$($sdk.channel).", [StringComparison]::Ordinal)) {
            throw "dotnetSdks: version '$($sdk.version)' is not in channel '$($sdk.channel)'."
        }
        if ($sdk.version -eq 'latest' -and (Get-PropertyValue $sdk 'sha512')) {
            throw 'dotnetSdks: sha512 can only be given with a pinned version.'
        }
    }
    $tenant = ([string] $config.tenantId).ToLowerInvariant()
    if (-not ([string] $config.devCenter.endpoint).StartsWith("https://$tenant-", [StringComparison]::Ordinal)) {
        throw "devCenter.endpoint must be a Dev Center endpoint in tenant '$($config.tenantId)' (https://$tenant-...)."
    }
    $devBox = $config.devBox
    if ((Get-PropertyValue $devBox 'createIfMissing') -eq $true -and -not (Get-PropertyValue $devBox 'pool')) {
        throw 'devBox.pool is required when devBox.createIfMissing is true.'
    }
    return $config
}

function Assert-DevBoxBundleKey {
    param(
        [Parameter(Mandatory)][AllowNull()] $Object,
        [Parameter(Mandatory)][string] $Where,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]] $Allowed,
        [AllowEmptyCollection()][string[]] $NotYet = @(),
        [AllowEmptyCollection()][string[]] $Required = @()
    )

    if ($Object -isnot [pscustomobject]) {
        throw "Bundle: $Where must be a JSON object."
    }
    foreach ($name in @($Object.PSObject.Properties.Name)) {
        if ($NotYet -ccontains $name) {
            throw "Bundle: $Where.$name is not supported yet. Remove it."
        }
        if ($Allowed -cnotcontains $name) {
            throw "Bundle: unknown key '$name' in $Where."
        }
    }
    foreach ($name in $Required) {
        if ($null -eq (Get-PropertyValue $Object $name)) {
            throw "Bundle: $Where.$name is required."
        }
    }
}

function Read-DevBoxBundleBlock {
    param([Parameter(Mandatory)][string] $Path)

    $lines = [System.IO.File]::ReadAllLines($Path)
    $blocks = [System.Collections.Generic.List[object]]::new()
    $fence = $null
    $capture = $false
    $start = 0
    $buffer = $null
    for ($index = 0; $index -lt $lines.Count; $index++) {
        $line = $lines[$index]
        if ($null -eq $fence) {
            if ($line -match '^ {0,3}(`{3,}|~{3,})(.*)$') {
                $fence = $Matches[1]
                $info = $Matches[2].Trim()
                $start = $index + 1
                $capture = $info -ceq 'json akadevmon'
                if (-not $capture -and $info -match 'akadevmon') {
                    throw "Bundle line ${start}: the fenced block's info string is '$info'. Only blocks tagged exactly 'json akadevmon' are read."
                }
                $buffer = [System.Collections.Generic.List[string]]::new()
            }
            continue
        }
        $closing = $line.Trim()
        if ($line -match '^ {0,3}(`{3,}|~{3,})\s*$' -and $closing[0] -ceq $fence[0] -and $closing.Length -ge $fence.Length) {
            if ($capture) {
                $blocks.Add([pscustomobject]@{ line = $start; text = ($buffer -join "`n") })
            }
            $fence = $null
            continue
        }
        if ($capture) {
            $buffer.Add($line)
        }
    }
    if ($null -ne $fence) {
        throw "Bundle line ${start}: the fenced block is not closed."
    }
    if ($blocks.Count -eq 0) {
        throw "Bundle '$Path' has no 'json akadevmon' blocks."
    }
    return $blocks.ToArray()
}

function ConvertFrom-DevBoxBundle {
    <#
    .SYNOPSIS
    Reads a bundle .md (fenced 'json akadevmon' blocks), validates it and compiles it to a
    System-only Dev Box run configuration. Anything the product can't run yet fails clearly.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Path)

    $bundlePath = (Resolve-Path -LiteralPath $Path).Path
    $merged = [ordered]@{}
    $tests = [System.Collections.Generic.List[object]]::new()
    foreach ($block in @(Read-DevBoxBundleBlock -Path $bundlePath)) {
        try {
            $fragment = $block.text | ConvertFrom-Json -Depth 20 -NoEnumerate -ErrorAction Stop
        }
        catch {
            throw "Bundle line $($block.line): the block is not valid JSON: $($_.Exception.Message)"
        }
        if ($fragment -isnot [pscustomobject]) {
            throw "Bundle line $($block.line): the block must be a JSON object."
        }
        foreach ($property in $fragment.PSObject.Properties) {
            if ($property.Name -ceq 'test') {
                $tests.Add([pscustomobject]@{ line = $block.line; value = $property.Value })
                continue
            }
            if ($merged.Contains($property.Name)) {
                throw "Bundle line $($block.line): '$($property.Name)' is already defined in an earlier block."
            }
            $merged[$property.Name] = $property.Value
        }
    }
    $bundle = [pscustomobject] $merged
    Assert-DevBoxBundleKey -Object $bundle -Where 'the bundle' -Allowed @('schemaVersion', 'machine', 'windows', 'sdks', 'visualStudio', 'run') `
        -Required @('schemaVersion', 'machine')
    $version = $bundle.schemaVersion
    if (-not (($version -is [int] -or $version -is [long]) -and $version -eq 1)) {
        throw 'Bundle: schemaVersion must be 1.'
    }

    $machine = $bundle.machine
    Assert-DevBoxBundleKey -Object $machine -Where 'machine' -Allowed @('target', 'profile', 'devBox') -NotYet @('azureVm') -Required @('target', 'profile', 'devBox')
    if ($machine.target -cne 'devbox') {
        throw "Bundle: machine.target '$($machine.target)' is not supported yet; only devbox."
    }
    Assert-DevBoxBundleKey -Object $machine.devBox -Where 'machine.devBox' -Allowed @('name', 'pool', 'createIfMissing') -NotYet @('reset') -Required @('name')
    $createIfMissing = Get-PropertyValue $machine.devBox 'createIfMissing'
    if ($null -eq $createIfMissing) {
        $createIfMissing = $false
    }
    elseif ($createIfMissing -isnot [bool]) {
        throw 'Bundle: machine.devBox.createIfMissing must be true or false.'
    }
    $pool = Get-PropertyValue $machine.devBox 'pool'
    if ($createIfMissing -and [string]::IsNullOrWhiteSpace([string] $pool)) {
        throw 'Bundle: machine.devBox.pool is required when createIfMissing is true.'
    }

    $profilePath = [System.IO.Path]::GetFullPath([string] $machine.profile, (Split-Path -Parent $bundlePath))
    if (-not (Test-Path -LiteralPath $profilePath -PathType Leaf)) {
        throw "Bundle: machine.profile '$($machine.profile)' was not found (resolved to '$profilePath')."
    }
    try {
        $profileConfig = Get-Content -LiteralPath $profilePath -Raw | ConvertFrom-Json -Depth 20 -NoEnumerate -ErrorAction Stop
    }
    catch {
        throw "Bundle: profile '$profilePath' is not valid JSON: $($_.Exception.Message)"
    }
    Assert-DevBoxBundleKey -Object $profileConfig -Where 'the profile' -Allowed @('$schema', 'tenantId', 'devCenter') -Required @('tenantId', 'devCenter')

    $config = [ordered]@{
        schemaVersion = 1
        target        = 'devbox'
        tenantId      = $profileConfig.tenantId
        devCenter     = $profileConfig.devCenter
        devBox        = [ordered]@{ name = $machine.devBox.name; createIfMissing = $createIfMissing }
    }
    if ($null -ne $pool) {
        $config.devBox.pool = $pool
    }

    $windows = Get-PropertyValue $bundle 'windows'
    if ($null -ne $windows) {
        Assert-DevBoxBundleKey -Object $windows -Where 'windows' -Allowed @('displayLanguage', 'regionalFormat', 'systemLocale', 'timeZone') `
            -NotYet @('version', 'architecture', 'inputMethods') -Required @('displayLanguage')
    }

    $sdks = Get-PropertyValue $bundle 'sdks'
    $dotnetSdks = $null
    if ($null -ne $sdks) {
        Assert-DevBoxBundleKey -Object $sdks -Where 'sdks' -Allowed @('dotnet') -NotYet @('windowsSdk') -Required @('dotnet')
        $dotnetSdks = @($sdks.dotnet)
        foreach ($sdk in $dotnetSdks) {
            Assert-DevBoxBundleKey -Object $sdk -Where 'sdks.dotnet[]' -Allowed @('channel', 'version', 'sha512') -NotYet @('quality') -Required @('channel', 'version')
        }
    }

    $visualStudio = Get-PropertyValue $bundle 'visualStudio'
    if ($null -ne $visualStudio) {
        Assert-DevBoxBundleKey -Object $visualStudio -Where 'visualStudio' `
            -Allowed @('majorVersion', 'channel', 'version', 'edition', 'workloads', 'components', 'languagePacks', 'ifInstalled') `
            -NotYet @('includeRecommended', 'minimumVersion', 'maxAttempts') -Required @('majorVersion', 'channel', 'edition', 'workloads')
        if ($visualStudio.channel -cin @('int.main', 'IntPreview')) {
            throw "Bundle: visualStudio.channel '$($visualStudio.channel)' is not supported yet. Internal channels need a vsdrop sign-in, which fails as SYSTEM on Dev Box; use channel Release (public Visual Studio)."
        }
        $vsVersion = Get-PropertyValue $visualStudio 'version'
        if ($null -ne $vsVersion -and $vsVersion -cne 'latest') {
            throw "Bundle: visualStudio.version '$vsVersion' is not supported yet; only 'latest' (the channel's current release, pinned by the plan hash)."
        }
        $visualStudio = $visualStudio | Select-Object -Property * -ExcludeProperty version
    }

    $smoke = $null
    $hotReload = $null
    $ids = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $notYetTestKeys = @('source', 'projectPath', 'settingsPath', 'filter', 'evidence', 'timeoutMinutes', 'expect')
    foreach ($entry in $tests) {
        $test = $entry.value
        $where = "test (line $($entry.line))"
        if ($test -isnot [pscustomobject]) {
            throw "Bundle: $where must be a JSON object."
        }
        $kind = [string] (Get-PropertyValue $test 'kind')
        switch -CaseSensitive ($kind) {
            'playwright-smoke' {
                Assert-DevBoxBundleKey -Object $test -Where $where -Allowed @('id', 'kind', 'browser', 'headless', 'url', 'nugetSources') -NotYet $notYetTestKeys -Required @('id')
                if ($smoke -or $tests.IndexOf($entry) -ne 0) {
                    throw "Bundle: $where. A bundle needs exactly one playwright-smoke test, listed first."
                }
                $browser = Get-PropertyValue $test 'browser'
                if ($null -ne $browser -and $browser -cne 'chromium') {
                    throw "Bundle: $where.browser '$browser' is not supported yet; only chromium (Playwright's bundled browser, which runs as SYSTEM). Edge needs a signed-in user."
                }
                $smoke = $test
            }
            'dotnet-watch-hot-reload' {
                Assert-DevBoxBundleKey -Object $test -Where $where -Allowed @('id', 'kind', 'port') -NotYet $notYetTestKeys -Required @('id')
                if ($hotReload) {
                    throw "Bundle: $where. Only one dotnet-watch-hot-reload test is supported."
                }
                $hotReload = $test
            }
            { $_ -cin @('dotnet-test', 'agent') } {
                throw "Bundle: $where kind '$kind' is not supported yet. Supported kinds: playwright-smoke, dotnet-watch-hot-reload."
            }
            default {
                throw "Bundle: $where has unknown kind '$kind'. Supported kinds: playwright-smoke, dotnet-watch-hot-reload."
            }
        }
        $id = [string] $test.id
        if ($id -cnotmatch '^[a-z][a-z0-9-]{0,30}$') {
            throw "Bundle: $where id '$id' must match ^[a-z][a-z0-9-]{0,30}$."
        }
        if (-not $ids.Add($id)) {
            throw "Bundle: test id '$id' is used twice."
        }
    }
    if (-not $smoke) {
        throw 'Bundle: a playwright-smoke test is required (listed first): the System-only run always builds and runs it.'
    }

    $playwright = [ordered]@{ smokeUrl = [string] (Get-DevBoxSetting $smoke 'url' 'https://playwright.dev'); browser = 'chromium' }
    $headless = Get-PropertyValue $smoke 'headless'
    if ($null -ne $headless) {
        $playwright.headless = $headless
    }
    if ($null -ne (Get-PropertyValue $smoke 'nugetSources')) {
        # Indexed directly: a one-element array returned from a function would be unrolled to a string.
        $playwright.nugetSources = @($smoke.nugetSources)
    }
    $config.playwright = $playwright
    if ($dotnetSdks) {
        $config.dotnetSdks = $dotnetSdks
    }
    if ($windows) {
        $config.windows = $windows
    }
    if ($visualStudio) {
        $config.visualStudio = $visualStudio
    }
    if ($hotReload) {
        $config.hotReload = [ordered]@{ port = Get-DevBoxSetting $hotReload 'port' $script:DevBoxHotReloadDefaultPort }
    }

    $run = Get-PropertyValue $bundle 'run'
    if ($null -ne $run) {
        Assert-DevBoxBundleKey -Object $run -Where 'run' -Allowed @('afterRun', 'taskMinutes', 'secretScan') -NotYet @('timeoutMinutes', 'vsMaxAttempts', 'evidence')
        $afterRun = Get-PropertyValue $run 'afterRun'
        if ($null -ne $afterRun -and $afterRun -cne 'keep') {
            throw "Bundle: run.afterRun '$afterRun' is not supported yet; only keep (the box is left running)."
        }
        $secretScan = Get-PropertyValue $run 'secretScan'
        if ($null -ne $secretScan -and $secretScan -ne $true) {
            throw 'Bundle: run.secretScan can only be true; the evidence is always scanned for secrets.'
        }
        $taskMinutes = Get-PropertyValue $run 'taskMinutes'
        if ($null -ne $taskMinutes) {
            $config.timeouts = [ordered]@{ taskMinutes = $taskMinutes }
        }
    }

    $configJson = [pscustomobject] $config | ConvertTo-Json -Depth 20
    $compiled = Assert-DevBoxConfig -ConfigJson $configJson
    [pscustomobject]@{
        Path        = $bundlePath
        ProfilePath = $profilePath
        Config      = $compiled
        ConfigJson  = $configJson
        Tests       = @(@($smoke, $hotReload) | Where-Object { $_ } | ForEach-Object { [pscustomobject]@{ id = $_.id; kind = $_.kind } })
    }
}

function Get-DevBoxSetting {
    param(
        [AllowNull()] $InputObject,
        [Parameter(Mandatory)][string] $Name,
        [AllowNull()] $Default
    )

    $value = Get-PropertyValue $InputObject $Name
    if ($null -eq $value) {
        return $Default
    }
    return $value
}

function Get-DevBoxMode {
    param([Parameter(Mandatory)] $Config)

    # user: Copilot CLI runs the handoff in the signed-in user's session (Edge, VS).
    # system: SYSTEM-only tasks with Playwright's bundled Chromium; no user session needed.
    if ((Get-DevBoxSetting (Get-PropertyValue $Config 'playwright') 'browser' 'msedge') -eq 'chromium') {
        return 'system'
    }
    return 'user'
}

function Get-DevBoxPlaywrightSetting {
    param([Parameter(Mandatory)] $Config)

    $playwright = Get-PropertyValue $Config 'playwright'
    return [ordered]@{
        smokeUrl     = [string] (Get-DevBoxSetting $playwright 'smokeUrl' 'https://playwright.dev')
        browser      = [string] (Get-DevBoxSetting $playwright 'browser' 'msedge')
        headless     = [bool] (Get-DevBoxSetting $playwright 'headless' $false)
        nugetSources = @(Get-DevBoxSetting $playwright 'nugetSources' @($script:DevBoxDefaultNugetSource) | ForEach-Object { [string] $_ })
    }
}

function Get-DevBoxWindowsSetting {
    param([Parameter(Mandatory)] $Config)

    $windows = Get-PropertyValue $Config 'windows'
    if (-not $windows) {
        return $null
    }
    $display = [string] $windows.displayLanguage
    return [ordered]@{
        displayLanguage = $display
        regionalFormat  = [string] (Get-DevBoxSetting $windows 'regionalFormat' $display)
        systemLocale    = [string] (Get-DevBoxSetting $windows 'systemLocale' $display)
        timeZone        = [string] (Get-DevBoxSetting $windows 'timeZone' '')
    }
}

function Get-DevBoxScriptKey {
    param(
        [Parameter(Mandatory)][ValidateSet('user', 'system')][string] $Mode,
        [bool] $Sdk,
        [bool] $Windows,
        [bool] $VisualStudio,
        [bool] $HotReload
    )

    $keys = if ($Mode -ceq 'system') { @('Initialize', 'Write', 'Smoke', 'Complete', 'Read') } else { @('Initialize', 'Write', 'Start', 'Status', 'Complete', 'Read') }
    if ($Sdk) {
        $keys += 'Sdk'
    }
    if ($Windows) {
        $keys += @('Language', 'Locale')
    }
    if ($VisualStudio -and $Mode -ceq 'system') {
        $keys += 'VisualStudio'
    }
    if ($HotReload) {
        $keys += 'HotReload'
    }
    return @($script:DevBoxSystemScripts.Keys | Where-Object { $keys -ccontains $_ })
}

function Get-DevBoxPlanSdk {
    param([Parameter(Mandatory)][pscustomobject] $Plan)

    return @(@(Get-PropertyValue $Plan 'dotnetSdks') | Where-Object { $_ })
}

function Resolve-DevBoxDotnetSdk {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject] $Config,
        [switch] $Offline
    )

    $resolved = [System.Collections.Generic.List[object]]::new()
    $index = $null
    foreach ($sdk in @(Get-PropertyValue $Config 'dotnetSdks')) {
        if (-not $sdk) {
            continue
        }
        $channel = [string] $sdk.channel
        $requested = [string] $sdk.version
        $pinnedSha = ([string] (Get-DevBoxSetting $sdk 'sha512' '')).ToLowerInvariant()
        if ($Offline) {
            if ($requested -ceq 'latest' -or -not $pinnedSha) {
                throw "dotnetSdks: .NET SDK $channel '$requested' can only be resolved online. To plan offline, pin version and sha512."
            }
            $resolved.Add([pscustomobject][ordered]@{ channel = $channel; requested = $requested; version = $requested; sha512 = $pinnedSha })
            continue
        }
        if ($null -eq $index) {
            $index = Invoke-RestMethod -Uri $script:DevBoxDotnetReleasesIndex -ErrorAction Stop
        }
        $entries = @(@($index.'releases-index') | Where-Object { [string] (Get-PropertyValue $_ 'channel-version') -ceq $channel })
        if ($entries.Count -ne 1) {
            throw "The .NET release metadata has no channel $channel."
        }
        $releasesUri = [string] (Get-PropertyValue $entries[0] 'releases.json')
        if ($releasesUri -cne "https://builds.dotnet.microsoft.com/dotnet/release-metadata/$channel/releases.json") {
            throw "The .NET release metadata points channel $channel to an unexpected location: $releasesUri"
        }
        $releases = Invoke-RestMethod -Uri $releasesUri -ErrorAction Stop
        $version = if ($requested -ceq 'latest') { [string] (Get-PropertyValue $releases 'latest-sdk') } else { $requested }
        if ($version -cnotmatch '^\d{1,2}\.\d\.\d{3}$' -or -not $version.StartsWith("$channel.", [StringComparison]::Ordinal)) {
            throw "The .NET release metadata reports SDK '$version' for channel $channel."
        }
        $installer = $null
        foreach ($release in @(Get-PropertyValue $releases 'releases')) {
            $candidates = @(@(Get-PropertyValue $release 'sdks') + @(Get-PropertyValue $release 'sdk') | Where-Object { $_ })
            foreach ($candidate in $candidates) {
                if ([string] (Get-PropertyValue $candidate 'version') -cne $version) {
                    continue
                }
                $installer = @(@(Get-PropertyValue $candidate 'files') | Where-Object { [string] (Get-PropertyValue $_ 'name') -ceq 'dotnet-sdk-win-x64.exe' }) |
                    Select-Object -First 1
                if ($installer) {
                    break
                }
            }
            if ($installer) {
                break
            }
        }
        if (-not $installer) {
            throw "The .NET release metadata has no Windows x64 installer for SDK $version."
        }
        # The box rebuilds the download URL from the version; the hash is what is pinned.
        if (-not ([string] (Get-PropertyValue $installer 'url')).EndsWith("/dotnet-sdk-$version-win-x64.exe", [StringComparison]::Ordinal)) {
            throw "The .NET release metadata lists an unexpected installer for SDK $version."
        }
        $hash = ([string] (Get-PropertyValue $installer 'hash')).ToLowerInvariant()
        if ($hash -cnotmatch '^[0-9a-f]{128}$') {
            throw "The .NET release metadata has no SHA-512 for SDK $version."
        }
        if ($pinnedSha -and $pinnedSha -cne $hash) {
            throw "dotnetSdks: the sha512 for .NET SDK $version does not match the release metadata."
        }
        $resolved.Add([pscustomobject][ordered]@{ channel = $channel; requested = $requested; version = $version; sha512 = $hash })
    }
    return , $resolved.ToArray()
}

function Format-DevBoxNugetConfig {
    param([Parameter(Mandatory)][string[]] $Sources)

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('<?xml version="1.0" encoding="utf-8"?>')
    $lines.Add('<configuration>')
    $lines.Add('  <packageSources>')
    $lines.Add('    <clear />')
    for ($index = 0; $index -lt $Sources.Count; $index++) {
        if ($Sources[$index] -cnotmatch '^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[A-Za-z0-9._~%/+-]*)?$') {
            throw "'$($Sources[$index])' is not an allowed NuGet source."
        }
        $lines.Add("    <add key=""source$($index + 1)"" value=""$([System.Security.SecurityElement]::Escape($Sources[$index]))"" />")
    }
    $lines.Add('  </packageSources>')
    $lines.Add('</configuration>')
    return ($lines -join "`n") + "`n"
}

function Format-DevBoxGlobalJson {
    param([Parameter(Mandatory)][string] $Version)

    if ($Version -cnotmatch '^\d{1,2}\.\d\.\d{3}$') {
        throw "'$Version' is not a .NET SDK version."
    }
    return "{`n  ""sdk"": {`n    ""version"": ""$Version"",`n    ""rollForward"": ""disable""`n  }`n}`n"
}

function Get-DevBoxSha256 {
    param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]] $Bytes)

    return [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant()
}

function ConvertTo-DevBoxBytes {
    param([Parameter(Mandatory)][AllowEmptyString()][string] $Text)

    return (New-Object System.Text.UTF8Encoding($false)).GetBytes($Text)
}

function ConvertFrom-DevBoxBytes {
    param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]] $Bytes)

    return [System.Text.Encoding]::UTF8.GetString($Bytes).TrimStart([char] 0xFEFF)
}

function ConvertTo-DevBoxCompressedBase64 {
    param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]] $Bytes)

    $output = [System.IO.MemoryStream]::new()
    try {
        $gzip = [System.IO.Compression.GZipStream]::new($output, [System.IO.Compression.CompressionLevel]::SmallestSize, $true)
        try {
            $gzip.Write($Bytes, 0, $Bytes.Length)
        }
        finally {
            $gzip.Dispose()
        }
        return [Convert]::ToBase64String($output.ToArray())
    }
    finally {
        $output.Dispose()
    }
}

function Assert-DevBoxScriptText {
    param(
        [Parameter(Mandatory)][string] $Text,
        [Parameter(Mandatory)][string] $Name
    )

    if ($Text -match '[^\x09\x0A\x0D\x20-\x7E]') {
        throw "$Name must be plain ASCII."
    }
    # The script is embedded in a single-quoted here-string.
    if ($Text -match "(?m)^\s*'@") {
        throw "$Name must not contain a line starting with '@."
    }
    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref] $tokens, [ref] $parseErrors)
    if (@($parseErrors).Count -gt 0) {
        throw "$Name does not parse: $(@($parseErrors)[0].Message)"
    }
    # exit would end the wrapper before it reports the end of the output.
    $exits = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.ExitStatementAst] }, $true)
    if (@($exits).Count -gt 0) {
        throw "$Name must not use exit."
    }
}

function ConvertTo-DevBoxCommand {
    param(
        [Parameter(Mandatory)][string] $ScriptText,
        [Parameter(Mandatory)][System.Collections.IDictionary] $Arguments,
        [Parameter(Mandatory)][string] $Name
    )

    Assert-DevBoxScriptText -Text $ScriptText -Name $Name
    $pairs = foreach ($key in $Arguments.Keys) {
        $value = [string] $Arguments[$key]
        if ([string] $key -cnotmatch '^[A-Za-z][A-Za-z0-9]{0,40}$') {
            throw "'$key' is not a valid argument name for $Name."
        }
        if ($value -cnotmatch '^[A-Za-z0-9+/=._,;-]*$') {
            throw "Argument '$key' for $Name contains characters that are not allowed."
        }
        "'$key'='$value'"
    }
    # Every output line is numbered, because Dev Center can return long logs out of order,
    # and the last line proves that the log is complete.
    $wrapper = @(
        "`$ErrorActionPreference='Stop'; `$akLine=0; `$akFailed=`$false; `$akArgs=@{ $(@($pairs) -join '; ') }"
        "try { `$akScript=[scriptblock]::Create(@'"
        $ScriptText.Replace("`r`n", "`n").TrimEnd("`n")
        "'@); & `$akScript @akArgs *>&1 | ForEach-Object { [string]`$_ -split '\r?\n' } | ForEach-Object { 'L{0:D6}:{1}' -f `$akLine,`$_; `$akLine++ } }"
        "catch { 'L{0:D6}:AKADEVMON_ERROR={1}' -f `$akLine,(`$_.Exception.Message -replace '\s+',' '); `$akLine++; `$akFailed=`$true }"
        "'L{0:D6}:AKADEVMON_END' -f `$akLine"
        'if ($akFailed) { exit 1 }'
    ) -join "`n"
    $encoded = ConvertTo-DevBoxCompressedBase64 -Bytes (ConvertTo-DevBoxBytes -Text $wrapper)
    $command = "`$b=[Convert]::FromBase64String('$encoded');`$ms=New-Object IO.MemoryStream(,`$b);`$gz=New-Object IO.Compression.GZipStream(`$ms,[IO.Compression.CompressionMode]::Decompress);`$sr=New-Object IO.StreamReader(`$gz);Invoke-Expression `$sr.ReadToEnd()"
    if ($command.Length -gt $script:DevBoxMaxCommandLength) {
        throw "The $Name command is $($command.Length) characters; the limit is $($script:DevBoxMaxCommandLength)."
    }
    return $command
}

function ConvertFrom-DevBoxTaskLog {
    param([AllowNull()][AllowEmptyString()][string] $Raw)

    $text = if ($null -eq $Raw) { '' } else { $Raw }
    # Azure CLI prints the log as a JSON string; fall back to the raw text otherwise.
    $candidates = [System.Collections.Generic.List[string]]::new()
    $candidates.Add($text.Trim())
    $start = $text.IndexOf('"[', [StringComparison]::Ordinal)
    if ($start -gt 0) {
        $candidates.Add($text.Substring($start).Trim())
    }
    foreach ($candidate in $candidates) {
        if (-not $candidate.StartsWith('"', [StringComparison]::Ordinal)) {
            continue
        }
        try {
            $document = [System.Text.Json.JsonDocument]::Parse($candidate)
            try {
                if ($document.RootElement.ValueKind -eq [System.Text.Json.JsonValueKind]::String) {
                    $text = $document.RootElement.GetString()
                    break
                }
            }
            finally {
                $document.Dispose()
            }
        }
        catch [System.Text.Json.JsonException] {
            continue
        }
    }

    $numbered = @{}
    $other = [System.Collections.Generic.List[string]]::new()
    $exitCode = $null
    foreach ($rawLine in $text.Split("`n")) {
        $line = $rawLine.TrimEnd("`r") -replace '^\[[^\]]+\] ?', ''
        if ($line -cmatch '^L(\d{6}):(.*)$') {
            $number = [int] $Matches[1]
            if (-not $numbered.ContainsKey($number)) {
                $numbered[$number] = $Matches[2]
            }
            continue
        }
        if ($line -cmatch 'Command exited with code (-?\d+)') {
            $exitCode = [int] $Matches[1]
            continue
        }
        if ($line.Trim().Length -gt 0 -and -not $line.StartsWith('Running command', [StringComparison]::Ordinal)) {
            $other.Add($line)
        }
    }

    $keys = @($numbered.Keys | Sort-Object)
    $lines = @($keys | ForEach-Object { $numbered[$_] })
    $contiguous = $keys.Count -gt 0 -and $keys[0] -eq 0 -and $keys[-1] -eq $keys.Count - 1
    $ended = $contiguous -and $lines[-1] -ceq 'AKADEVMON_END'
    if ($ended) {
        $lines = @($lines | Select-Object -SkipLast 1)
    }
    $errorLine = @($lines | Where-Object { $_.StartsWith('AKADEVMON_ERROR=', [StringComparison]::Ordinal) } | Select-Object -First 1)
    [pscustomobject]@{
        ExitCode = $exitCode
        Ended    = [bool] $ended
        Lines    = [string[]] $lines
        Error    = if ($errorLine.Count -gt 0) { $errorLine[0].Substring('AKADEVMON_ERROR='.Length) } else { $null }
        Other    = [string[]] $other.ToArray()
    }
}

function Wait-DevBoxInterval {
    param([Parameter(Mandatory)][int] $Seconds)

    Start-Sleep -Seconds $Seconds
}

function Get-DevBoxOutputValue {
    param(
        [AllowNull()][AllowEmptyCollection()][string[]] $Lines,
        [Parameter(Mandatory)][string] $Key
    )

    $prefix = "$Key="
    foreach ($line in @($Lines)) {
        if ($null -ne $line -and $line.StartsWith($prefix, [StringComparison]::Ordinal)) {
            return $line.Substring($prefix.Length)
        }
    }
    return $null
}

function New-DevBoxContext {
    param(
        [Parameter(Mandatory)][string] $Endpoint,
        [Parameter(Mandatory)][string] $Project,
        [Parameter(Mandatory)][string] $DevBoxName,
        [Parameter(Mandatory)][int] $TaskMinutes,
        # Restarting ends the user session, so only System-only runs may do it.
        [switch] $AllowRestart
    )

    [pscustomobject]@{
        Endpoint           = $Endpoint
        Project            = $Project
        DevBoxName         = $DevBoxName
        TaskMinutes        = $TaskMinutes
        HostDirectory      = $null
        PrivateDirectory   = $null
        AllowRestart       = [bool] $AllowRestart
        NudgeAfterCreate   = $false
        EscalationRestarts = 0
    }
}

function Write-DevBoxEscalation {
    param(
        [Parameter(Mandatory)][pscustomobject] $Context,
        [Parameter(Mandatory)][string] $Message
    )

    Write-Information $Message
    if ($Context.HostDirectory) {
        $line = "$([DateTime]::UtcNow.ToString('o', [System.Globalization.CultureInfo]::InvariantCulture)) $Message`n"
        [System.IO.File]::AppendAllText((Join-Path $Context.HostDirectory 'escalations.log'), $line, (New-Object System.Text.UTF8Encoding($false)))
    }
}

function Restart-DevBox {
    param([Parameter(Mandatory)][pscustomobject] $Context)

    $null = Invoke-AzCommand -Arguments (@('devcenter', 'dev', 'dev-box', 'restart') + (Get-DevBoxArgument -Context $Context) +
        @('--output', 'none', '--only-show-errors'))
    $box = Get-DevBoxState -Context $Context
    $power = [string] (Get-PropertyValue $box 'powerState')
    if ($power -cne 'Running') {
        throw "Dev Box '$($Context.DevBoxName)' did not come back after the restart (power state '$power')."
    }
    # After every boot the first customization group waits until a second one is queued.
    $Context.NudgeAfterCreate = $true
}

function Get-DevBoxNudgeName {
    param(
        [Parameter(Mandatory)][string] $Name,
        [Parameter(Mandatory)][int] $Index
    )

    $nudge = "$Name-n$Index"
    if ($nudge.Length -le 63) {
        return $nudge
    }
    $digest = (Get-DevBoxSha256 -Bytes (ConvertTo-DevBoxBytes -Text $Name)).Substring(0, 16)
    return "akadevmon-n$Index-$digest"
}

function New-DevBoxNudgeGroup {
    param(
        [Parameter(Mandatory)][pscustomobject] $Context,
        [Parameter(Mandatory)][string] $Name,
        [Parameter(Mandatory)][int] $Index
    )

    # A trivial group that is created and never waited on; queuing it releases a stuck group.
    $nudgeName = Get-DevBoxNudgeName -Name $Name -Index $Index
    $taskList = @([ordered]@{
            name        = '~/powershell'
            displayName = 'nudge'
            runAs       = 'System'
            parameters  = [ordered]@{ command = "Write-Output 'AKADEVMON_NUDGE'" }
        })
    $tasksFile = Write-PrivateFile -Directory $Context.PrivateDirectory -Name "$nudgeName.json" -Content (ConvertTo-Json -InputObject $taskList -Depth 5)
    try {
        $null = Invoke-AzCommand -Arguments (@('devcenter', 'dev', 'customization-group', 'create') + (Get-DevBoxArgument -Context $Context -CustomizationGroup) +
            @('--name', $nudgeName, '--tasks', "@$tasksFile", '--output', 'none', '--only-show-errors'))
    }
    finally {
        Remove-Item -LiteralPath $tasksFile -Force -ErrorAction SilentlyContinue
    }
    return $nudgeName
}

function Get-DevBoxArgument {
    param(
        [Parameter(Mandatory)][pscustomobject] $Context,
        [switch] $CustomizationGroup
    )

    $nameArguments = if ($CustomizationGroup) { @('--dev-box-name', $Context.DevBoxName) } else { @('--name', $Context.DevBoxName) }
    return @('--endpoint', $Context.Endpoint, '--project', $Context.Project) + $nameArguments + @('--user-id', 'me')
}

function Invoke-DevBoxTaskGroup {
    param(
        [Parameter(Mandatory)][pscustomobject] $Context,
        [Parameter(Mandatory)][ValidatePattern('^akadevmon-[0-9a-z-]{1,53}$', Options = 'None')][string] $Name,
        [Parameter(Mandatory)][object[]] $Tasks,
        [switch] $NoLog
    )

    $taskList = @(foreach ($task in $Tasks) {
            if ([string] $task.displayName -cnotmatch '^[a-z][a-z0-9-]{0,40}$') {
                throw "'$($task.displayName)' is not a valid task name."
            }
            if ($task.command.Length -gt $script:DevBoxMaxCommandLength) {
                throw "The $($task.displayName) command is too long."
            }
            [ordered]@{
                name        = '~/powershell'
                displayName = [string] $task.displayName
                runAs       = 'System'
                parameters  = [ordered]@{ command = [string] $task.command }
            }
        })
    $groupArguments = Get-DevBoxArgument -Context $Context -CustomizationGroup
    $tasksFile = Write-PrivateFile -Directory $Context.PrivateDirectory -Name "$Name.json" -Content (ConvertTo-Json -InputObject $taskList -Depth 5)
    try {
        $null = Invoke-AzCommand -Arguments (@('devcenter', 'dev', 'customization-group', 'create') + $groupArguments +
            @('--name', $Name, '--tasks', "@$tasksFile", '--output', 'none', '--only-show-errors'))
    }
    finally {
        Remove-Item -LiteralPath $tasksFile -Force -ErrorAction SilentlyContinue
    }

    $nudges = 0
    if ($Context.NudgeAfterCreate) {
        $Context.NudgeAfterCreate = $false
        $nudges++
        $nudgeName = New-DevBoxNudgeGroup -Context $Context -Name $Name -Index $nudges
        Write-DevBoxEscalation -Context $Context -Message "The box has just booted; queued $nudgeName so that '$Name' starts."
    }

    # Time spent waiting to start does not use up the running budget. A group that stays
    # NotStarted is nudged, then (System-only runs) released by restarting the box.
    $poll = $script:DevBoxGroupPollSeconds
    $runningLimit = $Context.TaskMinutes * 60 + 900
    $runningSeconds = 0
    $stuckSeconds = 0
    $stuckTotal = 0
    $level = 0
    $status = ''
    $group = $null
    while ($runningSeconds -lt $runningLimit) {
        Wait-DevBoxInterval -Seconds $poll
        $group = Invoke-AzCommand -Arguments (@('devcenter', 'dev', 'customization-group', 'show') + $groupArguments +
            @('--name', $Name, '--output', 'json', '--only-show-errors')) | ConvertFrom-Json -Depth 20
        $status = [string] (Get-PropertyValue $group 'status')
        if ($status -in @('Succeeded', 'Failed', 'ValidationFailed')) {
            break
        }
        if ($status -like 'WaitingFor*') {
            throw "Customization group '$Name' is $status. Connect to Dev Box '$($Context.DevBoxName)' once, disconnect without signing out, then run apply again."
        }
        if ($status -cne 'NotStarted') {
            $runningSeconds += $poll
            continue
        }
        $stuckSeconds += $poll
        $stuckTotal += $poll
        $minutes = [Math]::Round($stuckTotal / 60, 1)
        if ($level -eq 0) {
            if ($stuckSeconds -ge $script:DevBoxNudgeAfterSeconds) {
                $nudges++
                $nudgeName = New-DevBoxNudgeGroup -Context $Context -Name $Name -Index $nudges
                Write-DevBoxEscalation -Context $Context -Message "Customization group '$Name' has not started after $minutes minutes; queued $nudgeName."
                $level = 1
                $stuckSeconds = 0
            }
            continue
        }
        if ($stuckSeconds -lt $script:DevBoxRestartAfterSeconds) {
            continue
        }
        $nudgeText = if ($nudges -eq 1) { '1 nudge' } else { "$nudges nudges" }
        if (-not $Context.AllowRestart) {
            Write-DevBoxEscalation -Context $Context -Message "Customization group '$Name' has not started after $minutes minutes and $nudgeText; this run needs the user session, so the box is not restarted."
            throw "Customization group '$Name' has not started after $minutes minutes, even after $nudgeText. Restart Dev Box '$($Context.DevBoxName)', connect to it once, disconnect without signing out, then run apply again."
        }
        if ($Context.EscalationRestarts -ge $script:DevBoxMaxRestarts) {
            Write-DevBoxEscalation -Context $Context -Message "Customization group '$Name' has not started after $minutes minutes; giving up after $nudgeText and $($Context.EscalationRestarts) restarts."
            throw "Customization group '$Name' has not started after $minutes minutes, even after $nudgeText and $($Context.EscalationRestarts) restarts of Dev Box '$($Context.DevBoxName)'. Check the box in the developer portal, then run apply again."
        }
        $Context.EscalationRestarts++
        Write-DevBoxEscalation -Context $Context -Message "Customization group '$Name' has not started after $minutes minutes; restarting Dev Box $($Context.DevBoxName) (restart $($Context.EscalationRestarts) of $($script:DevBoxMaxRestarts))."
        Restart-DevBox -Context $Context
        # Pending groups survive the restart, so the original group is not created again.
        $Context.NudgeAfterCreate = $false
        $nudges++
        $nudgeName = New-DevBoxNudgeGroup -Context $Context -Name $Name -Index $nudges
        Write-DevBoxEscalation -Context $Context -Message "Dev Box $($Context.DevBoxName) restarted; queued $nudgeName."
        $level++
        $stuckSeconds = 0
    }
    if ($status -notin @('Succeeded', 'Failed', 'ValidationFailed')) {
        throw "Customization group '$Name' did not finish within $($Context.TaskMinutes + 15) minutes (status '$status')."
    }
    if ($status -ceq 'ValidationFailed') {
        throw "Dev Center rejected customization group '$Name' (ValidationFailed)."
    }

    $groupTasks = @(Get-PropertyValue $group 'tasks')
    if ($groupTasks.Count -ne $taskList.Count) {
        throw "Customization group '$Name' has $($groupTasks.Count) tasks; expected $($taskList.Count)."
    }
    $results = [ordered]@{}
    $notRun = [System.Collections.Generic.List[string]]::new()
    for ($index = 0; $index -lt $taskList.Count; $index++) {
        $displayName = $taskList[$index].displayName
        $matching = @($groupTasks | Where-Object { [string] (Get-PropertyValue $_ 'displayName') -ceq $displayName })
        $groupTask = if ($matching.Count -eq 1) { $matching[0] } else { $groupTasks[$index] }
        $taskId = [string] (Get-PropertyValue $groupTask 'id')
        if ($taskId -cnotmatch '^[A-Za-z0-9._-]{1,100}$') {
            throw "Customization group '$Name' returned an unexpected task ID for $displayName."
        }
        $taskStatus = [string] (Get-PropertyValue $groupTask 'status')
        if ($taskStatus -and $taskStatus -notin @('Succeeded', 'Failed')) {
            $notRun.Add("$displayName ($taskStatus)")
            continue
        }

        $log = $null
        for ($try = 1; $try -le $script:DevBoxLogAttempts; $try++) {
            try {
                $raw = Invoke-AzCommand -Arguments (@('devcenter', 'dev', 'customization-task', 'show-logs') + $groupArguments +
                    @('--customization-group-name', $Name, '--customization-task-id', $taskId, '--only-show-errors'))
                $log = ConvertFrom-DevBoxTaskLog -Raw $raw
                if ($null -ne $log.ExitCode -and $log.Ended) {
                    break
                }
            }
            catch {
                # Dev Center answers 204 No Content until the log of a finished task is available.
                if ($_.Exception.Message -notmatch "invalid status 'No Content'") {
                    throw
                }
            }
            if ($try -lt $script:DevBoxLogAttempts) {
                Wait-DevBoxInterval -Seconds 10
            }
        }
        if ($null -eq $log) {
            throw "The log of $displayName in customization group '$Name' was not available after $script:DevBoxLogAttempts attempts."
        }
        if (-not $NoLog -and $Context.HostDirectory) {
            $logText = @("# $Name $displayName exit=$($log.ExitCode) ended=$($log.Ended)") + $log.Lines + $log.Other
            [System.IO.File]::WriteAllText((Join-Path $Context.HostDirectory "$Name-$displayName.log"),
                (Hide-RuntimeSecret ($logText -join "`n")), (New-Object System.Text.UTF8Encoding($false)))
        }
        if ($log.Error) {
            throw "$displayName failed on the Dev Box: $(Hide-RuntimeSecret $log.Error)"
        }
        if (-not $log.Ended -or $null -eq $log.ExitCode) {
            throw "The log of $displayName in customization group '$Name' is incomplete (status '$status', exit code '$($log.ExitCode)')."
        }
        if ($log.ExitCode -ne 0 -or ($taskStatus -and $taskStatus -cne 'Succeeded')) {
            throw "$displayName failed on the Dev Box (exit code $($log.ExitCode), status '$taskStatus')."
        }
        $results[$displayName] = $log.Lines
    }
    if ($notRun.Count -gt 0) {
        throw "Customization group '$Name' did not run: $($notRun -join ', ')."
    }
    if ($status -cne 'Succeeded') {
        throw "Customization group '$Name' ended with status '$status'."
    }
    return $results
}

function Get-DevBoxState {
    param([Parameter(Mandatory)][pscustomobject] $Context)

    try {
        $text = Invoke-AzCommand -AllowNotFound -Arguments (@('devcenter', 'dev', 'dev-box', 'show') + (Get-DevBoxArgument -Context $Context) +
            @('--output', 'json', '--only-show-errors'))
    }
    catch {
        if ($_.Exception.Message -match '(?i)\b(Resource|DevBox)?NotFound\b|\b404\b') {
            return $null
        }
        throw
    }
    if ([string]::IsNullOrWhiteSpace($text)) {
        return $null
    }
    return $text | ConvertFrom-Json -Depth 20
}

function Wait-DevBoxProvisioned {
    param(
        [Parameter(Mandatory)][pscustomobject] $Context,
        [AllowNull()][object] $Box,
        [switch] $JustCreated
    )

    $name = $Context.DevBoxName
    $maxPolls = [Math]::Max(1, [int] [Math]::Ceiling($script:DevBoxCreateMinutes * 60 / [Math]::Max(1, $script:DevBoxCreatePollSeconds)))
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $lastState = $null
    for ($poll = 0; ; $poll++) {
        if ($null -eq $Box) {
            # The new box can take a moment to appear after 'create --no-wait' returns.
            if (-not $JustCreated -or $poll -ge 3) {
                throw "Dev Box '$name' was not found after it was created."
            }
            $state = 'NotFound'
        }
        else {
            $state = [string] (Get-PropertyValue $Box 'provisioningState')
            if ($state -in @('Succeeded', 'ProvisionedWithWarning')) {
                if ($null -ne $lastState) {
                    Write-Information ("Dev Box {0} is provisioned ({1}) after {2:0.0} minutes." -f $name, $state, $watch.Elapsed.TotalMinutes)
                }
                return $Box
            }
            if ($state -notin $script:DevBoxProvisioningWaitStates) {
                $detail = ''
                $boxError = Get-PropertyValue $Box 'error'
                if ($boxError) {
                    $detail = ": $(Get-PropertyValue $boxError 'code') $(Get-PropertyValue $boxError 'message')".TrimEnd().TrimEnd('.')
                }
                throw "Dev Box '$name' is not ready (provisioning state '$state')$detail. Apply does not delete or repair it; check it in the developer portal."
            }
        }
        if ($state -cne $lastState) {
            Write-Information ("Dev Box {0} provisioning state: {1} (after {2:0.0} minutes)." -f $name, $state, $watch.Elapsed.TotalMinutes)
            $lastState = $state
        }
        if ($poll -ge $maxPolls) {
            throw "Dev Box '$name' was still '$state' after $($script:DevBoxCreateMinutes) minutes. Apply left it as it is; once it is ready, apply the same plan again to adopt it."
        }
        Wait-DevBoxInterval -Seconds $script:DevBoxCreatePollSeconds
        $Box = Get-DevBoxState -Context $Context
    }
}

function Start-DevBoxIfNeeded {
    param(
        [Parameter(Mandatory)][pscustomobject] $Context,
        [Parameter(Mandatory)][pscustomobject] $Plan
    )

    $created = $false
    $started = $false
    $waited = $false
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $box = Get-DevBoxState -Context $Context
    if ($null -eq $box) {
        if (-not $Plan.devBox.createIfMissing) {
            throw "Dev Box '$($Context.DevBoxName)' does not exist in project '$($Context.Project)' for the signed-in user."
        }
        Write-Information "Creating Dev Box $($Context.DevBoxName) in pool $($Plan.devBox.pool); waiting up to $($script:DevBoxCreateMinutes) minutes for it to be provisioned."
        $null = Invoke-AzCommand -Arguments (@('devcenter', 'dev', 'dev-box', 'create') + (Get-DevBoxArgument -Context $Context) +
            @('--pool', $Plan.devBox.pool, '--no-wait', '--output', 'none', '--only-show-errors'))
        $created = $true
        $box = Wait-DevBoxProvisioned -Context $Context -Box (Get-DevBoxState -Context $Context) -JustCreated
    }
    else {
        # A box adopted while it is still being created is waited for, and has just booted like a new one.
        $waited = [string] (Get-PropertyValue $box 'provisioningState') -notin @('Succeeded', 'ProvisionedWithWarning')
        $box = Wait-DevBoxProvisioned -Context $Context -Box $box
    }
    $power = [string] (Get-PropertyValue $box 'powerState')
    if ($power -cne 'Running') {
        Write-Information "Starting Dev Box $($Context.DevBoxName) (power state $power)."
        $null = Invoke-AzCommand -Arguments (@('devcenter', 'dev', 'dev-box', 'start') + (Get-DevBoxArgument -Context $Context) +
            @('--output', 'none', '--only-show-errors'))
        $started = $true
        $box = Get-DevBoxState -Context $Context
        $power = [string] (Get-PropertyValue $box 'powerState')
        if ($power -cne 'Running') {
            throw "Dev Box '$($Context.DevBoxName)' did not start (power state '$power')."
        }
    }
    if ($created -or $started -or $waited) {
        # After every boot the first customization group waits until a second one is queued.
        $Context.NudgeAfterCreate = $true
    }
    [pscustomobject]@{ Created = $created; Started = $started; Minutes = [Math]::Round($watch.Elapsed.TotalMinutes, 1) }
}

function Assert-DevBoxGitHubToken {
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string] $Token,
        [Parameter(Mandatory)][string] $Source
    )

    if ($Token.StartsWith('ghp_', [StringComparison]::Ordinal)) {
        throw "The GitHub token from $Source is a classic personal access token (ghp_), which Copilot CLI does not accept. Sign in with 'gh auth login', or use a fine-grained token (github_pat_)."
    }
    if ($Token -cnotmatch '^(gho_|ghu_|github_pat_)[A-Za-z0-9_]+$' -or $Token.Length -gt 300) {
        throw "The GitHub token from $Source is not an OAuth (gho_), GitHub App user (ghu_) or fine-grained (github_pat_) token."
    }
}

function Get-DevBoxGitHubToken {
    $token = $null
    $source = $null
    foreach ($name in @('COPILOT_GITHUB_TOKEN', 'GH_TOKEN', 'GITHUB_TOKEN')) {
        $value = [Environment]::GetEnvironmentVariable($name)
        if (-not [string]::IsNullOrWhiteSpace($value)) {
            $token = $value.Trim()
            $source = "environment variable $name"
            break
        }
    }
    if (-not $token) {
        $gh = Get-Command -Name 'gh' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $gh) {
            throw 'No GitHub token for Copilot CLI: set COPILOT_GITHUB_TOKEN, or install GitHub CLI and run gh auth login.'
        }
        $PSNativeCommandUseErrorActionPreference = $false
        $output = @(& $gh.Source auth token 2>$null)
        if ($LASTEXITCODE -ne 0 -or $output.Count -eq 0) {
            throw "'gh auth token' failed. Run gh auth login."
        }
        $token = ([string] $output[0]).Trim()
        $source = 'gh auth token'
    }
    Assert-DevBoxGitHubToken -Token $token -Source $source
    Register-RuntimeSecret -Secret $token
    [pscustomobject]@{ Token = $token; Source = $source }
}

function Protect-DevBoxToken {
    param(
        [Parameter(Mandatory)][string] $PublicKeyXml,
        [Parameter(Mandatory)][string] $Token
    )

    if ($PublicKeyXml -cnotmatch '^<RSAKeyValue><Modulus>[A-Za-z0-9+/]{512}</Modulus><Exponent>[A-Za-z0-9+/]{4}</Exponent></RSAKeyValue>$') {
        throw 'The Dev Box did not return an RSA-3072 public key.'
    }
    $rsa = [System.Security.Cryptography.RSA]::Create()
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Token)
    try {
        $rsa.FromXmlString($PublicKeyXml)
        if ($rsa.KeySize -ne 3072) {
            throw 'The Dev Box key is not an RSA-3072 key.'
        }
        return [Convert]::ToBase64String($rsa.Encrypt($bytes, [System.Security.Cryptography.RSAEncryptionPadding]::OaepSHA1))
    }
    finally {
        [Array]::Clear($bytes, 0, $bytes.Length)
        $rsa.Dispose()
    }
}

function Read-VsDropBytes {
    param(
        [Parameter(Mandatory)][string] $Uri,
        [Parameter(Mandatory)][string] $AccessToken,
        [Parameter(Mandatory)][long] $MaxBytes
    )

    $client = New-VsDropHttpClient
    try {
        $response = Send-VsDropRequest -Client $client -Uri $Uri -AccessToken $AccessToken
        try {
            $stream = $response.Content.ReadAsStream()
            $buffer = [System.IO.MemoryStream]::new()
            try {
                $chunk = [byte[]]::new(81920)
                while (($read = $stream.Read($chunk, 0, $chunk.Length)) -gt 0) {
                    if ($buffer.Length + $read -gt $MaxBytes) {
                        throw "'$Uri' is larger than $($MaxBytes / 1MB) MB."
                    }
                    $buffer.Write($chunk, 0, $read)
                }
                return , $buffer.ToArray()
            }
            finally {
                $buffer.Dispose()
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

function Get-ChannelManifestBuildVersion {
    param(
        [Parameter(Mandatory)][byte[]] $Bytes,
        [Parameter(Mandatory)][int] $MajorVersion
    )

    $data = $Bytes
    if ($data.Length -ge 2 -and $data[0] -eq 0x1f -and $data[1] -eq 0x8b) {
        $compressed = [System.IO.MemoryStream]::new($data)
        $gzip = [System.IO.Compression.GZipStream]::new($compressed, [System.IO.Compression.CompressionMode]::Decompress)
        $output = [System.IO.MemoryStream]::new()
        try {
            $gzip.CopyTo($output)
            $data = $output.ToArray()
        }
        finally {
            $output.Dispose()
            $gzip.Dispose()
            $compressed.Dispose()
        }
    }
    try {
        $document = [System.Text.Json.JsonDocument]::Parse((ConvertFrom-DevBoxBytes -Bytes $data))
    }
    catch {
        throw 'The Visual Studio channel manifest is not JSON.'
    }
    try {
        $version = $null
        $info = [System.Text.Json.JsonElement]::new()
        $buildVersion = [System.Text.Json.JsonElement]::new()
        if ($document.RootElement.ValueKind -eq [System.Text.Json.JsonValueKind]::Object -and
            $document.RootElement.TryGetProperty('info', [ref] $info) -and
            $info.ValueKind -eq [System.Text.Json.JsonValueKind]::Object -and
            $info.TryGetProperty('buildVersion', [ref] $buildVersion) -and
            $buildVersion.ValueKind -eq [System.Text.Json.JsonValueKind]::String) {
            $version = $buildVersion.GetString()
        }
    }
    finally {
        $document.Dispose()
    }
    if ($version -cnotmatch '^\d{1,5}\.\d{1,5}\.\d{1,6}\.\d{1,6}$' -or ([version] $version).Major -ne $MajorVersion) {
        throw "The Visual Studio channel manifest has no Visual Studio $MajorVersion info.buildVersion."
    }
    return $version
}

function Read-HttpsBytes {
    param(
        [Parameter(Mandatory)][ValidatePattern('^https://download\.visualstudio\.microsoft\.com/', Options = 'None')][string] $Uri,
        [Parameter(Mandatory)][long] $MaxBytes
    )

    $client = [System.Net.Http.HttpClient]::new()
    $client.Timeout = [TimeSpan]::FromMinutes(5)
    try {
        $response = $client.Send([System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, $Uri),
            [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead)
        try {
            if (-not $response.IsSuccessStatusCode) {
                throw "'$Uri' returned HTTP $([int] $response.StatusCode)."
            }
            $stream = $response.Content.ReadAsStream()
            $buffer = [System.IO.MemoryStream]::new()
            try {
                $chunk = [byte[]]::new(81920)
                while (($read = $stream.Read($chunk, 0, $chunk.Length)) -gt 0) {
                    if ($buffer.Length + $read -gt $MaxBytes) {
                        throw "'$Uri' is larger than $($MaxBytes / 1MB) MB."
                    }
                    $buffer.Write($chunk, 0, $read)
                }
                return , $buffer.ToArray()
            }
            finally {
                $buffer.Dispose()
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

function Get-DevBoxPublicVsBootstrapper {
    <#
    .SYNOPSIS
    Pins today's public Visual Studio bootstrapper: follows aka.ms/vs/<major>/stable, downloads
    the file, checks its SHA-256 (part of the download URL) and Microsoft Authenticode signature,
    and reads the release's build from the public channel manifest.
    #>
    param(
        [Parameter(Mandatory)][int] $MajorVersion,
        [Parameter(Mandatory)][ValidateSet('Enterprise', 'Professional', 'Community')][string] $Edition
    )

    $url = Get-HttpRedirectLocation -Uri "https://aka.ms/vs/$MajorVersion/stable/vs_$($Edition.ToLowerInvariant()).exe"
    if ($url -notmatch "^https://download\.visualstudio\.microsoft\.com/download/pr/[0-9a-f-]{36}/([0-9a-f]{64})/vs_$Edition\.exe$") {
        throw "The public Visual Studio $MajorVersion $Edition bootstrapper link points to an unexpected URL: $url"
    }
    $expected = $Matches[1].ToLowerInvariant()
    $bytes = Read-HttpsBytes -Uri $url -MaxBytes 64MB
    $sha256 = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
    if ($sha256 -cne $expected) {
        throw "The Visual Studio bootstrapper's SHA-256 $sha256 does not match its download URL ($expected)."
    }
    $file = Join-Path ([System.IO.Path]::GetTempPath()) "akadevmon-vs-$([guid]::NewGuid().ToString('N')).exe"
    try {
        [System.IO.File]::WriteAllBytes($file, $bytes)
        $signature = Get-AuthenticodeSignature -LiteralPath $file
        $signer = if ($signature.SignerCertificate) { [string] $signature.SignerCertificate.Subject } else { '' }
        if ($signature.Status -ne 'Valid' -or $signer -notmatch '(^|, )O=Microsoft Corporation(,|$)') {
            throw "The Visual Studio bootstrapper is not validly signed by Microsoft (status $($signature.Status), signer '$signer')."
        }
        $fileVersion = [string] (Get-Item -LiteralPath $file).VersionInfo.FileVersion
    }
    finally {
        Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
    }

    $manifestUrl = Get-HttpRedirectLocation -Uri "https://aka.ms/vs/$MajorVersion/stable/channel"
    $manifestBytes = Read-HttpsBytes -Uri $manifestUrl -MaxBytes 16MB
    $build = Get-ChannelManifestBuildVersion -Bytes $manifestBytes -MajorVersion $MajorVersion
    $display = $null
    try {
        $info = (ConvertFrom-DevBoxBytes -Bytes $manifestBytes | ConvertFrom-Json -Depth 100).info
        $display = [string] (Get-PropertyValue $info 'productDisplayVersion')
    }
    catch {
        $display = $null
    }
    [pscustomobject]@{
        bootstrapperUrl       = $url
        bootstrapperSha256    = $sha256
        bootstrapperSigner    = $signer
        bootstrapperVersion   = $fileVersion
        channelManifest       = $manifestUrl
        channelBuild          = $build
        channelDisplayVersion = $display
    }
}

function Resolve-DevBoxVisualStudioTarget {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject] $Config,
        [switch] $Offline
    )

    $visualStudio = Get-PropertyValue $Config 'visualStudio'
    if ($null -eq $visualStudio) {
        return $null
    }
    if ([string] $visualStudio.channel -ceq $script:DevBoxReleaseChannel) {
        if ($Offline) {
            throw "visualStudio.channel $($script:DevBoxReleaseChannel) can only be planned online: the plan pins today's public bootstrapper (URL, SHA-256 and signature)."
        }
        $public = Get-DevBoxPublicVsBootstrapper -MajorVersion ([int] $visualStudio.majorVersion) -Edition ([string] $visualStudio.edition)
        return [pscustomobject]@{
            minimumVersion        = $null
            source                = 'public'
            channelManifest       = $public.channelManifest
            dropCommit            = $null
            dropId                = $null
            bootstrapperUrl       = $public.bootstrapperUrl
            bootstrapperSha256    = $public.bootstrapperSha256
            bootstrapperSigner    = $public.bootstrapperSigner
            bootstrapperVersion   = $public.bootstrapperVersion
            channelBuild          = $public.channelBuild
            channelDisplayVersion = $public.channelDisplayVersion
        }
    }
    $minimum = [string] (Get-DevBoxSetting $visualStudio 'minimumVersion' 'latest')
    if ($minimum -cne 'latest') {
        return [pscustomobject]@{
            minimumVersion  = $minimum
            source          = 'pinned'
            channelManifest = $null
            dropCommit      = $null
            dropId          = $null
        }
    }
    if ($Offline) {
        throw "visualStudio.minimumVersion 'latest' can only be resolved online. Plan without -Offline, or pin minimumVersion (for example 18.15.12503.192)."
    }

    $majorVersion = [int] $visualStudio.majorVersion
    $channel = [string] $visualStudio.channel
    $edition = [string] $visualStudio.edition
    $aka = Get-InternalVisualStudioAkaUri -MajorVersion $majorVersion -Channel $channel
    $drop = ConvertFrom-VsDropUri -Kind ChannelManifest -Uri (Get-HttpRedirectLocation -Uri $aka.ChannelManifest) `
        -MajorVersion $majorVersion -Channel $channel -Edition $edition
    $manifestUri = (Get-InternalVisualStudioUri -MajorVersion $majorVersion -Channel $channel -Edition $edition `
            -DropCommit $drop.DropCommit -DropId $drop.DropId).ChannelManifest
    $token = $null
    try {
        $token = Get-EntraAccessToken -Resource $script:VsDropResource -TenantId $script:MicrosoftTenantId
        $bytes = Read-VsDropBytes -Uri $manifestUri -AccessToken $token -MaxBytes 16MB
    }
    catch {
        throw "Unable to read the Visual Studio $majorVersion $channel channel manifest ($($drop.DropId)): $(Hide-RuntimeSecret $_.Exception.Message)"
    }
    finally {
        Unregister-RuntimeSecret -Secret $token
        $token = $null
    }
    [pscustomobject]@{
        minimumVersion  = Get-ChannelManifestBuildVersion -Bytes $bytes -MajorVersion $majorVersion
        source          = 'latest'
        channelManifest = $manifestUri
        dropCommit      = $drop.DropCommit
        dropId          = $drop.DropId
    }
}

function Format-DevBoxTemplate {
    param(
        [Parameter(Mandatory)][string] $Text,
        [Parameter(Mandatory)][System.Collections.IDictionary] $Values,
        [string] $RunId
    )

    $result = $Text
    $allValues = [ordered]@{}
    foreach ($key in $Values.Keys) {
        $allValues[$key] = [string] $Values[$key]
    }
    if ($RunId) {
        if ($RunId -cnotmatch $script:DevBoxRunIdPattern) {
            throw "'$RunId' is not a run ID."
        }
        $allValues['RUN_ID'] = $RunId
        $allValues['RUN_DIR'] = "$($script:DevBoxBase)\runs\$RunId"
    }
    foreach ($key in $allValues.Keys) {
        $result = $result.Replace("{{$key}}", $allValues[$key])
    }
    $allowed = if ($RunId) { @() } else { @('{{RUN_ID}}', '{{RUN_DIR}}') }
    foreach ($match in [regex]::Matches($result, '\{\{[^}]*\}\}')) {
        if ($allowed -cnotcontains $match.Value) {
            throw "The template has an unknown placeholder $($match.Value)."
        }
    }
    if ($RunId -and $result.Contains('{{')) {
        throw 'The template still has a placeholder.'
    }
    return $result
}

function Format-DevBoxHandoff {
    param(
        [Parameter(Mandatory)][string] $Template,
        [Parameter(Mandatory)][pscustomobject] $Plan,
        [string] $RunId
    )

    $text = $Template.TrimStart([char] 0xFEFF).Replace("`r`n", "`n")
    $begin = "<!-- VS:BEGIN -->`n"
    $end = "<!-- VS:END -->`n"
    $beginIndex = $text.IndexOf($begin, [StringComparison]::Ordinal)
    $endIndex = $text.IndexOf($end, [StringComparison]::Ordinal)
    if ($beginIndex -lt 0 -or $endIndex -lt $beginIndex -or
        $text.IndexOf($begin, $beginIndex + 1, [StringComparison]::Ordinal) -ge 0 -or
        $text.IndexOf($end, $endIndex + 1, [StringComparison]::Ordinal) -ge 0) {
        throw 'The handoff template must have exactly one Visual Studio section.'
    }
    $visualStudio = $Plan.visualStudio
    if ($visualStudio) {
        $text = $text.Remove($endIndex, $end.Length).Remove($beginIndex, $begin.Length)
    }
    else {
        $text = $text.Substring(0, $beginIndex) + "## Steps 1 and 2: Visual Studio`n`nNot part of this run. Skip to Step 3.`n" +
            $text.Substring($endIndex + $end.Length)
    }
    $values = [ordered]@{
        BOX_NAME          = $Plan.devBox.name
        RUN_MINUTES       = $Plan.timeouts.runMinutes
        SMOKE_URL         = $Plan.playwright.smokeUrl
        VS_CHANNEL        = if ($visualStudio) { $visualStudio.channel } else { 'none' }
        VS_CHANNEL_ID     = if ($visualStudio) { $visualStudio.channelId } else { 'none' }
        VS_PRODUCT_ID     = if ($visualStudio) { $visualStudio.productId } else { 'none' }
        VS_INSTALL_PATH   = if ($visualStudio) { $visualStudio.installationPath } else { 'none' }
        VS_MIN_VERSION    = if ($visualStudio) { $visualStudio.minimumVersion } else { 'none' }
        VS_COMPONENT_LIST = if ($visualStudio) { (@($visualStudio.components) | ForEach-Object { "``$_``" }) -join ', ' } else { 'none' }
        VS_MAX_ATTEMPTS   = if ($visualStudio) { $visualStudio.maxAttempts } else { 0 }
    }
    return Format-DevBoxTemplate -Text $text -Values $values -RunId $RunId
}

function Format-DevBoxPrompt {
    param(
        [Parameter(Mandatory)][pscustomobject] $Plan,
        [string] $RunId
    )

    $prompt = Format-DevBoxTemplate -Text $script:DevBoxPromptTemplate -Values ([ordered]@{ BOX_NAME = $Plan.devBox.name }) -RunId $RunId
    if ($prompt.Contains('"')) {
        throw 'The Copilot prompt must not contain double quotes.'
    }
    return $prompt
}

function Get-DevBoxArtifactContent {
    param([Parameter(Mandatory)][pscustomobject] $Plan)

    $contents = @{}
    foreach ($artifact in $Plan.artifacts) {
        $bytes = [System.IO.File]::ReadAllBytes((Join-Path $script:BundleRoot $artifact.path))
        if ((Get-DevBoxSha256 -Bytes $bytes) -cne $artifact.sha256) {
            throw "'$($artifact.path)' changed after the plan was generated. Generate and review a new plan."
        }
        $contents[$artifact.path] = $bytes
    }
    return $contents
}

function Get-DevBoxRunFile {
    param(
        [Parameter(Mandatory)][pscustomobject] $Plan,
        [Parameter(Mandatory)][hashtable] $Contents,
        [Parameter(Mandatory)][string] $RunId
    )

    $files = [System.Collections.Generic.List[object]]::new()
    $generated = [ordered]@{}
    if ($Plan.mode -cne 'system') {
        foreach ($name in $script:DevBoxBinFiles.Keys) {
            $bytes = $Contents[$script:DevBoxBinFiles[$name]]
            $files.Add([pscustomobject]@{ Destination = 'bin'; Name = $name; Bytes = $bytes; Sha256 = Get-DevBoxSha256 -Bytes $bytes })
        }
        $template = ConvertFrom-DevBoxBytes -Bytes $Contents[$script:DevBoxHandoffTemplate]
        if ((Get-DevBoxSha256 -Bytes (ConvertTo-DevBoxBytes -Text (Format-DevBoxHandoff -Template $template -Plan $Plan))) -cne $Plan.handoffSha256) {
            throw 'The handoff does not match the plan. Generate and review a new plan.'
        }
        $generated['HANDOFF.md'] = Format-DevBoxHandoff -Template $template -Plan $Plan -RunId $RunId
        $generated['prompt.txt'] = Format-DevBoxPrompt -Plan $Plan -RunId $RunId
    }
    # global.json sits at the run root: dotnet looks for it from the working directory up.
    $sdks = @(Get-DevBoxPlanSdk -Plan $Plan)
    if ($sdks.Count -gt 0) {
        $generated['global.json'] = Format-DevBoxGlobalJson -Version $sdks[0].version
    }
    foreach ($name in $generated.Keys) {
        $bytes = ConvertTo-DevBoxBytes -Text $generated[$name]
        $files.Add([pscustomobject]@{ Destination = 'run'; Name = $name; Bytes = $bytes; Sha256 = Get-DevBoxSha256 -Bytes $bytes })
    }
    foreach ($name in $script:DevBoxSmokeFiles.Keys) {
        $bytes = $Contents[$script:DevBoxSmokeFiles[$name]]
        $files.Add([pscustomobject]@{ Destination = 'run'; Name = $name; Bytes = $bytes; Sha256 = Get-DevBoxSha256 -Bytes $bytes })
    }
    $bytes = ConvertTo-DevBoxBytes -Text (Format-DevBoxNugetConfig -Sources @($Plan.playwright.nugetSources))
    $files.Add([pscustomobject]@{ Destination = 'run'; Name = 'smoke/nuget.config'; Bytes = $bytes; Sha256 = Get-DevBoxSha256 -Bytes $bytes })
    return $files.ToArray()
}

function Get-DevBoxScriptText {
    param(
        [Parameter(Mandatory)][hashtable] $Contents,
        [Parameter(Mandatory)][string] $Key
    )

    return ConvertFrom-DevBoxBytes -Bytes $Contents[$script:DevBoxSystemScripts[$Key]]
}

function New-DevBoxStageTask {
    param(
        [Parameter(Mandatory)][hashtable] $Contents,
        [Parameter(Mandatory)][object[]] $Files,
        [Parameter(Mandatory)][string] $RunId
    )

    $writeScript = Get-DevBoxScriptText -Contents $Contents -Key 'Write'
    $index = 0
    foreach ($file in $Files) {
        $index++
        $arguments = [ordered]@{ Destination = $file.Destination }
        if ($file.Destination -ceq 'run') {
            $arguments['RunId'] = $RunId
        }
        $arguments['Name'] = $file.Name
        $arguments['Sha256'] = $file.Sha256
        $arguments['Data'] = ConvertTo-DevBoxCompressedBase64 -Bytes $file.Bytes
        [pscustomobject]@{
            displayName = "write-$index"
            file        = $file
            command     = ConvertTo-DevBoxCommand -ScriptText $writeScript -Arguments $arguments -Name "write $($file.Destination)/$($file.Name)"
        }
    }
}

function Get-DevBoxStartArgument {
    param(
        [Parameter(Mandatory)][pscustomobject] $Plan,
        [Parameter(Mandatory)][object[]] $Files,
        [Parameter(Mandatory)][string] $RunId,
        [Parameter(Mandatory)][string] $EncryptedToken
    )

    $arguments = [ordered]@{
        RunId          = $RunId
        CliVersion     = $Plan.copilotCli.version
        ExpectedFiles  = (@($Files | Where-Object Destination -ceq 'run' | ForEach-Object { "$($_.Name)=$($_.Sha256)" }) -join ';')
        BinHashes      = (@($Files | Where-Object Destination -ceq 'bin' | ForEach-Object { "$($_.Name)=$($_.Sha256)" }) -join ';')
        EncryptedToken = $EncryptedToken
        VsChannel      = 'none'
    }
    $visualStudio = $Plan.visualStudio
    if ($visualStudio) {
        $arguments['VsChannel'] = $visualStudio.channel
        $arguments['VsEdition'] = $visualStudio.edition
        $arguments['VsComponents'] = @($visualStudio.components) -join ','
        $arguments['VsIncludeRecommended'] = if ($visualStudio.includeRecommended) { 'true' } else { 'false' }
        $arguments['VsMaxAttempts'] = [string] $visualStudio.maxAttempts
    }
    $arguments['RunMinutes'] = [string] $Plan.timeouts.runMinutes
    return $arguments
}

function Get-DevBoxCompleteArgument {
    param(
        [Parameter(Mandatory)][pscustomobject] $Plan,
        [Parameter(Mandatory)][string] $RunId,
        [Parameter(Mandatory)][bool] $StopIfRunning
    )

    [ordered]@{
        RunId              = $RunId
        StopIfRunning      = if ($StopIfRunning) { 'true' } else { 'false' }
        VsChannel          = if ($Plan.visualStudio) { $Plan.visualStudio.channel } else { 'none' }
        RequiredComponents = if ($Plan.visualStudio) { @($Plan.visualStudio.components) -join ',' } else { '' }
    }
}

function Get-DevBoxInitArgument {
    param([Parameter(Mandatory)][pscustomobject] $Plan)

    if ($Plan.mode -ceq 'system') {
        return [ordered]@{ Mode = 'System' }
    }
    return [ordered]@{ Mode = 'User'; CliVersion = $Plan.copilotCli.version; CliSha256 = $Plan.copilotCli.sha256 }
}

function Get-DevBoxSmokeArgument {
    param(
        [Parameter(Mandatory)][pscustomobject] $Plan,
        [Parameter(Mandatory)][object[]] $Files,
        [Parameter(Mandatory)][string] $RunId
    )

    [ordered]@{
        RunId         = $RunId
        ExpectedFiles = (@($Files | Where-Object Destination -ceq 'run' | ForEach-Object { "$($_.Name)=$($_.Sha256)" }) -join ';')
        UrlBase64     = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes([string] $Plan.playwright.smokeUrl))
        Headless      = if ($Plan.playwright.headless) { 'true' } else { 'false' }
    }
}

function Get-DevBoxVisualStudioArgument {
    param(
        [Parameter(Mandatory)][pscustomobject] $Plan,
        [Parameter(Mandatory)][string] $RunId,
        [Parameter(Mandatory)][ValidateSet('start', 'status')][string] $Action
    )

    $visualStudio = $Plan.visualStudio
    [ordered]@{
        Action    = $Action
        RunId     = $RunId
        Edition   = [string] $visualStudio.edition
        UrlBase64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes([string] $visualStudio.bootstrapperUrl))
        Sha256    = [string] $visualStudio.bootstrapperSha256
        Add       = @($visualStudio.components) -join ','
        Languages = @($visualStudio.languagePacks) -join ','
    }
}

function Get-DevBoxHotReloadArgument {
    param(
        [Parameter(Mandatory)][pscustomobject] $Plan,
        [Parameter(Mandatory)][object[]] $Files,
        [Parameter(Mandatory)][string] $RunId
    )

    $nuget = @($Files | Where-Object { $_.Destination -ceq 'run' -and $_.Name -ceq 'smoke/nuget.config' })
    if ($nuget.Count -ne 1) {
        throw 'The run files have no smoke/nuget.config for the hot reload test.'
    }
    [ordered]@{
        RunId       = $RunId
        Port        = [string] $Plan.hotReload.port
        NugetSha256 = [string] $nuget[0].Sha256
    }
}

function Get-DevBoxLocaleArgument {
    param(
        [Parameter(Mandatory)][pscustomobject] $Plan,
        [Parameter(Mandatory)][ValidateSet('apply', 'verify')][string] $Mode
    )

    $windows = $Plan.windows
    [ordered]@{
        Mode            = $Mode
        DisplayLanguage = $windows.displayLanguage
        RegionalFormat  = $windows.regionalFormat
        SystemLocale    = $windows.systemLocale
        # Time zone IDs contain spaces, which task arguments do not allow.
        TimeZoneBase64  = if ($windows.timeZone) { [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($windows.timeZone)) } else { '' }
    }
}

function New-DevBoxSdkTask {
    param(
        [Parameter(Mandatory)][pscustomobject] $Plan,
        [Parameter(Mandatory)][hashtable] $Contents
    )

    $sdks = @(Get-DevBoxPlanSdk -Plan $Plan)
    if ($sdks.Count -eq 0) {
        return @()
    }
    $sdkScript = Get-DevBoxScriptText -Contents $Contents -Key 'Sdk'
    for ($index = 0; $index -lt $sdks.Count; $index++) {
        [pscustomobject]@{
            displayName = "sdk-$($index + 1)"
            version     = [string] $sdks[$index].version
            command     = ConvertTo-DevBoxCommand -ScriptText $sdkScript -Name "install .NET SDK $($sdks[$index].version)" `
                -Arguments ([ordered]@{ Version = [string] $sdks[$index].version; Sha512 = [string] $sdks[$index].sha512 })
        }
    }
}

function New-DevBoxPlan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject] $Config,
        [AllowNull()][pscustomobject] $VisualStudioTarget,
        # From Resolve-DevBoxDotnetSdk; required when the configuration lists dotnetSdks.
        [AllowNull()][object[]] $DotnetSdks
    )

    $mode = Get-DevBoxMode -Config $Config
    $isSystem = $mode -ceq 'system'
    $devBoxConfig = $Config.devBox
    $timeoutConfig = Get-PropertyValue $Config 'timeouts'
    $visualStudioConfig = Get-PropertyValue $Config 'visualStudio'
    $pool = Get-PropertyValue $devBoxConfig 'pool'

    $devBox = [ordered]@{
        name            = [string] $devBoxConfig.name
        pool            = if ($pool) { [string] $pool } else { $null }
        createIfMissing = [bool] (Get-DevBoxSetting $devBoxConfig 'createIfMissing' $false)
    }
    $copilotCli = $null
    if (-not $isSystem) {
        $copilotCli = [ordered]@{
            version = [string] $Config.copilotCli.version
            sha256  = [string] $Config.copilotCli.sha256
        }
    }
    $timeouts = [ordered]@{
        runMinutes  = [int] (Get-DevBoxSetting $timeoutConfig 'runMinutes' 120)
        taskMinutes = [int] (Get-DevBoxSetting $timeoutConfig 'taskMinutes' 20)
        pollSeconds = [int] (Get-DevBoxSetting $timeoutConfig 'pollSeconds' 60)
    }
    $playwright = Get-DevBoxPlaywrightSetting -Config $Config
    $windows = Get-DevBoxWindowsSetting -Config $Config
    $isPublicVs = $visualStudioConfig -and [string] $visualStudioConfig.channel -ceq $script:DevBoxReleaseChannel
    if ($isSystem -and $visualStudioConfig -and -not $isPublicVs) {
        throw "The Visual Studio Installer must never run as SYSTEM on Dev Box for internal channels; a System-only plan can only include visualStudio channel $($script:DevBoxReleaseChannel)."
    }
    if (-not $isSystem -and $isPublicVs) {
        throw "visualStudio channel $($script:DevBoxReleaseChannel) is only supported in System-only plans."
    }
    $hotReloadConfig = Get-PropertyValue $Config 'hotReload'
    if ($hotReloadConfig -and -not $isSystem) {
        throw 'hotReload is only supported in System-only plans.'
    }
    $hotReload = if ($hotReloadConfig) { [ordered]@{ port = [int] $hotReloadConfig.port } } else { $null }

    $sdkConfig = @(@(Get-PropertyValue $Config 'dotnetSdks') | Where-Object { $_ })
    $sdks = [System.Collections.Generic.List[object]]::new()
    if ($sdkConfig.Count -gt 0) {
        $resolvedSdks = @($DotnetSdks | Where-Object { $_ })
        if ($resolvedSdks.Count -ne $sdkConfig.Count) {
            throw 'Resolve the .NET SDKs before creating the plan.'
        }
        for ($index = 0; $index -lt $sdkConfig.Count; $index++) {
            $sdk = $resolvedSdks[$index]
            if ([string] $sdk.channel -cne [string] $sdkConfig[$index].channel -or
                [string] $sdk.version -cnotmatch '^\d{1,2}\.\d\.\d{3}$' -or [string] $sdk.sha512 -cnotmatch '^[0-9a-f]{128}$') {
                throw 'The resolved .NET SDKs do not match the configuration.'
            }
            $sdks.Add([ordered]@{ channel = [string] $sdk.channel; requested = [string] $sdk.requested; version = [string] $sdk.version; sha512 = [string] $sdk.sha512 })
        }
    }
    $dotnetSdks = $sdks.ToArray()

    $visualStudio = $null
    if ($visualStudioConfig) {
        if ($null -eq $VisualStudioTarget) {
            throw 'Resolve the Visual Studio target before creating the plan.'
        }
        $channel = [string] $visualStudioConfig.channel
        $edition = [string] $visualStudioConfig.edition
        $components = [string[]] @(@($visualStudioConfig.workloads) + @(Get-DevBoxSetting $visualStudioConfig 'components' @()) |
                ForEach-Object { [string] $_ })
        if ($isPublicVs) {
            $majorVersion = [int] $visualStudioConfig.majorVersion
            if ([string] $VisualStudioTarget.source -cne 'public' -or
                [string] $VisualStudioTarget.bootstrapperUrl -cnotmatch "^https://download\.visualstudio\.microsoft\.com/download/pr/[0-9a-f-]{36}/([0-9a-f]{64})/vs_$edition\.exe$" -or
                [string] $VisualStudioTarget.bootstrapperSha256 -cne $Matches[1] -or
                [string] $VisualStudioTarget.channelBuild -cnotmatch "^$majorVersion\.\d{1,5}\.\d{1,6}\.\d{1,6}$") {
                throw 'The resolved public Visual Studio bootstrapper does not match the configuration.'
            }
            $visualStudio = [ordered]@{
                majorVersion          = $majorVersion
                channel               = $channel
                channelId             = "VisualStudio.$majorVersion.$channel"
                edition               = $edition
                productId             = "Microsoft.VisualStudio.Product.$edition"
                installationPath      = "C:\Program Files\Microsoft Visual Studio\$majorVersion\$edition"
                components            = $components
                languagePacks         = [string[]] @(Get-DevBoxSetting $visualStudioConfig 'languagePacks' @('en-US') | ForEach-Object { [string] $_ })
                ifInstalled           = [string] (Get-DevBoxSetting $visualStudioConfig 'ifInstalled' 'keep')
                bootstrapperUrl       = [string] $VisualStudioTarget.bootstrapperUrl
                bootstrapperSha256    = [string] $VisualStudioTarget.bootstrapperSha256
                bootstrapperSigner    = [string] $VisualStudioTarget.bootstrapperSigner
                bootstrapperVersion   = [string] $VisualStudioTarget.bootstrapperVersion
                channelManifest       = [string] $VisualStudioTarget.channelManifest
                channelBuild          = [string] $VisualStudioTarget.channelBuild
                channelDisplayVersion = [string] $VisualStudioTarget.channelDisplayVersion
            }
        }
        else {
            $visualStudio = [ordered]@{
                majorVersion         = [int] $visualStudioConfig.majorVersion
                channel              = $channel
                channelId            = $script:DevBoxChannels[$channel].ChannelId
                edition              = $edition
                productId            = "Microsoft.VisualStudio.Product.$edition"
                installationPath     = $script:DevBoxChannels[$channel].InstallationPath
                components           = $components
                includeRecommended   = [bool] (Get-DevBoxSetting $visualStudioConfig 'includeRecommended' $false)
                maxAttempts          = [int] (Get-DevBoxSetting $visualStudioConfig 'maxAttempts' 2)
                minimumVersion       = [string] $VisualStudioTarget.minimumVersion
                minimumVersionSource = [string] $VisualStudioTarget.source
                channelManifest      = $VisualStudioTarget.channelManifest
                dropCommit           = $VisualStudioTarget.dropCommit
                dropId               = $VisualStudioTarget.dropId
            }
        }
    }

    $artifacts = [System.Collections.Generic.List[object]]::new()
    foreach ($key in (Get-DevBoxScriptKey -Mode $mode -Sdk ($dotnetSdks.Count -gt 0) -Windows ($null -ne $windows) `
                -VisualStudio ($null -ne $visualStudio) -HotReload ($null -ne $hotReload))) {
        $record = Get-ArtifactRecord -RelativePath $script:DevBoxSystemScripts[$key]
        Assert-DevBoxScriptText -Text (Get-Content -LiteralPath (Join-Path $script:BundleRoot $record.path) -Raw) -Name $record.path
        $artifacts.Add([pscustomobject][ordered]@{ role = 'system'; name = $key; path = $record.path; sha256 = $record.sha256 })
    }
    if (-not $isSystem) {
        foreach ($name in $script:DevBoxBinFiles.Keys) {
            $record = Get-ArtifactRecord -RelativePath $script:DevBoxBinFiles[$name]
            $artifacts.Add([pscustomobject][ordered]@{ role = 'bin'; name = $name; path = $record.path; sha256 = $record.sha256 })
        }
        $record = Get-ArtifactRecord -RelativePath $script:DevBoxHandoffTemplate
        $artifacts.Add([pscustomobject][ordered]@{ role = 'template'; name = 'HANDOFF.md'; path = $record.path; sha256 = $record.sha256 })
    }
    foreach ($name in $script:DevBoxSmokeFiles.Keys) {
        $record = Get-ArtifactRecord -RelativePath $script:DevBoxSmokeFiles[$name]
        $artifacts.Add([pscustomobject][ordered]@{ role = 'run'; name = $name; path = $record.path; sha256 = $record.sha256 })
    }

    $plan = [pscustomobject]@{
        kind          = 'devbox-run'
        planHash      = $null
        mode          = $mode
        target        = "Dev Box $($devBox.name) in project $($Config.devCenter.project)"
        tenantId      = [string] $Config.tenantId
        devCenter     = [pscustomobject]@{ endpoint = [string] $Config.devCenter.endpoint; project = [string] $Config.devCenter.project }
        devBox        = [pscustomobject] $devBox
        copilotCli    = if ($copilotCli) { [pscustomobject] $copilotCli } else { $null }
        visualStudio  = if ($visualStudio) { [pscustomobject] $visualStudio } else { $null }
        playwright    = [pscustomobject] $playwright
        dotnetSdks    = @($dotnetSdks | ForEach-Object { [pscustomobject] $_ })
        windows       = if ($windows) { [pscustomobject] $windows } else { $null }
        hotReload     = if ($hotReload) { [pscustomobject] $hotReload } else { $null }
        timeouts      = [pscustomobject] $timeouts
        artifacts     = $artifacts.ToArray()
        handoffSha256 = $null
        promptSha256  = $null
        steps         = @()
        warnings      = @()
    }

    # Build every command once with a sample run ID so that size problems show up in the plan.
    $contents = Get-DevBoxArtifactContent -Plan $plan
    if (-not $isSystem) {
        $template = ConvertFrom-DevBoxBytes -Bytes $contents[$script:DevBoxHandoffTemplate]
        $plan.handoffSha256 = Get-DevBoxSha256 -Bytes (ConvertTo-DevBoxBytes -Text (Format-DevBoxHandoff -Template $template -Plan $plan))
        $plan.promptSha256 = Get-DevBoxSha256 -Bytes (ConvertTo-DevBoxBytes -Text (Format-DevBoxPrompt -Plan $plan))
    }
    $sampleRunId = '20000101-000000-0000'
    $sampleFiles = Get-DevBoxRunFile -Plan $plan -Contents $contents -RunId $sampleRunId
    $null = @(New-DevBoxStageTask -Contents $contents -Files $sampleFiles -RunId $sampleRunId)
    $null = ConvertTo-DevBoxCommand -ScriptText (Get-DevBoxScriptText -Contents $contents -Key 'Initialize') -Name 'initialize' -Arguments (Get-DevBoxInitArgument -Plan $plan)
    $null = @(New-DevBoxSdkTask -Plan $plan -Contents $contents)
    if ($isSystem) {
        $null = ConvertTo-DevBoxCommand -ScriptText (Get-DevBoxScriptText -Contents $contents -Key 'Smoke') -Name 'smoke' `
            -Arguments (Get-DevBoxSmokeArgument -Plan $plan -Files $sampleFiles -RunId $sampleRunId)
        if ($visualStudio) {
            foreach ($action in @('start', 'status')) {
                $null = ConvertTo-DevBoxCommand -ScriptText (Get-DevBoxScriptText -Contents $contents -Key 'VisualStudio') -Name "visual studio $action" `
                    -Arguments (Get-DevBoxVisualStudioArgument -Plan $plan -RunId $sampleRunId -Action $action)
            }
        }
        if ($hotReload) {
            $null = ConvertTo-DevBoxCommand -ScriptText (Get-DevBoxScriptText -Contents $contents -Key 'HotReload') -Name 'hot reload' `
                -Arguments (Get-DevBoxHotReloadArgument -Plan $plan -Files $sampleFiles -RunId $sampleRunId)
        }
    }
    else {
        $null = ConvertTo-DevBoxCommand -ScriptText (Get-DevBoxScriptText -Contents $contents -Key 'Start') -Name 'start' `
            -Arguments (Get-DevBoxStartArgument -Plan $plan -Files $sampleFiles -RunId $sampleRunId -EncryptedToken ('A' * 512))
    }
    $null = ConvertTo-DevBoxCommand -ScriptText (Get-DevBoxScriptText -Contents $contents -Key 'Complete') -Name 'complete' `
        -Arguments (Get-DevBoxCompleteArgument -Plan $plan -RunId $sampleRunId -StopIfRunning (-not $isSystem))
    if ($windows) {
        foreach ($action in @('start', 'status')) {
            $null = ConvertTo-DevBoxCommand -ScriptText (Get-DevBoxScriptText -Contents $contents -Key 'Language') -Name "language $action" `
                -Arguments ([ordered]@{ Language = $windows.displayLanguage; Action = $action })
        }
        foreach ($localeMode in @('apply', 'verify')) {
            $null = ConvertTo-DevBoxCommand -ScriptText (Get-DevBoxScriptText -Contents $contents -Key 'Locale') -Name "locale $localeMode" `
                -Arguments (Get-DevBoxLocaleArgument -Plan $plan -Mode $localeMode)
        }
    }

    $steps = [System.Collections.Generic.List[string]]::new()
    $steps.Add($(if ($devBox.createIfMissing) {
                "Create Dev Box $($devBox.name) in pool $($devBox.pool) if it does not exist and wait up to $($script:DevBoxCreateMinutes) minutes for it to be provisioned; start it if it is not running"
            }
            else {
                "Start Dev Box $($devBox.name) if it is not running"
            }))
    if ($windows) {
        $zone = if ($windows.timeZone) { ", time zone $($windows.timeZone)" } else { '' }
        $steps.Add("System tasks: install the $($windows.displayLanguage) language pack in a detached SYSTEM scheduled task (about 15 minutes) and wait for it")
        $steps.Add("System task: set system locale $($windows.systemLocale), display language $($windows.displayLanguage), formats $($windows.regionalFormat)$zone for the machine, the welcome screen and new users; then restart the box and read the settings back")
    }
    if ($isSystem) {
        $steps.Add("System task: prepare $($script:DevBoxBase) (no user session, Copilot CLI or token is used)")
    }
    else {
        $steps.Add("System task: prepare $($script:DevBoxBase), install Copilot CLI $($copilotCli.version) (SHA-256 $($copilotCli.sha256)), register the Visual Studio helper and create a one-run RSA key")
    }
    foreach ($sdk in $dotnetSdks) {
        $steps.Add("System task: install .NET SDK $($sdk.version) from builds.dotnet.microsoft.com if it is missing, checked against SHA-512 $($sdk.sha512)")
    }
    if ($isSystem -and $visualStudio) {
        $steps.Add("System tasks: in a detached SYSTEM scheduled task, download the public Visual Studio bootstrapper $($visualStudio.bootstrapperVersion) from $($visualStudio.bootstrapperUrl), check its SHA-256 $($visualStudio.bootstrapperSha256) and Microsoft signature again, and install $($visualStudio.channelId) $($visualStudio.edition) (today $($visualStudio.channelDisplayVersion), build $($visualStudio.channelBuild)) with $(@($visualStudio.components) -join ', ') and languages $(@($visualStudio.languagePacks) -join ', ') as a new instance in $($visualStudio.installationPath); poll every $($script:DevBoxPublicVsPollSeconds) seconds. An instance there that already has all of it is kept; other instances are never touched")
    }
    $pin = if ($dotnetSdks.Count -gt 0) { ", global.json pinning .NET SDK $($dotnetSdks[0].version)" } else { '' }
    $sources = "nuget.config with only $(@($playwright.nugetSources) -join ', ')"
    $view = if ($playwright.headless) { 'headless' } else { 'headed' }
    if ($isSystem) {
        $steps.Add("System task: stage the smoke project ($sources$pin), each file checked against its SHA-256")
        $steps.Add("System task: build the smoke project, install Playwright's bundled Chromium and run a $view smoke test of $($playwright.smokeUrl) as SYSTEM")
        if ($hotReload) {
            $steps.Add("System task: create a minimal ASP.NET Core app, run it under dotnet watch as SYSTEM on 127.0.0.1:$($hotReload.port), change its source and check that the response changes while the process stays the same; then stop it and free the port")
        }
        $steps.Add('System task: record the facts and zip the evidence')
    }
    else {
        $agentWork = if ($visualStudio) {
            "Visual Studio 18 $($visualStudio.channel) $($visualStudio.edition) at $($visualStudio.minimumVersion) or later with $(@($visualStudio.components) -join ', '), then a headed Playwright smoke test of $($playwright.smokeUrl)"
        }
        else {
            "a headed Playwright smoke test of $($playwright.smokeUrl)"
        }
        $steps.Add("System task: stage the launcher, the Visual Studio helper, HANDOFF.md, the prompt and the smoke project ($sources$pin), each checked against its SHA-256")
        $steps.Add("System task: encrypt your GitHub token to the box key and start Copilot CLI as the signed-in user (--allow-all, up to $($timeouts.runMinutes) minutes)")
        $steps.Add("On the box, Copilot CLI follows HANDOFF.md: $agentWork")
        $steps.Add("System task every $($timeouts.pollSeconds) seconds: report the run state")
        $steps.Add('System task: stop the run if it is still going, delete the token material, record vswhere and installer facts, and zip the evidence')
    }
    $steps.Add("System tasks: download the evidence in $($script:DevBoxChunkBytes / 1000000) MB chunks and check its SHA-256")
    $verified = @(if ($isSystem) { 'the facts'; 'the smoke build' } else { 'the facts' })
    if ($visualStudio) { $verified += 'Visual Studio' }
    if ($dotnetSdks.Count -gt 0) { $verified += 'the .NET SDK' }
    if ($windows) { $verified += 'the Windows language settings' }
    if ($hotReload) { $verified += 'hot reload' }
    $steps.Add("Host: verify $($verified -join ', '), the Playwright artifacts and scan the evidence for tokens")
    $plan.steps = $steps.ToArray()

    $warnings = [System.Collections.Generic.List[string]]::new()
    if ($isSystem) {
        $warnings.Add("System-only run: everything runs as SYSTEM, without a user session, Copilot CLI or GitHub token. Playwright uses its bundled Chromium from cdn.playwright.dev; Edge cannot start as SYSTEM.")
        $warnings.Add("If a customization group stays NotStarted, apply queues a trivial nudge group and then restarts the box (up to $($script:DevBoxMaxRestarts) times). A restart ends any session that is signed in to the box.")
        if ($devBox.createIfMissing) {
            $warnings.Add("If Dev Box $($devBox.name) does not exist, apply creates it in pool $($devBox.pool), which is billed. Apply never deletes it, also when creation or a later step fails.")
        }
        if ($windows) {
            $warnings.Add("The Windows step changes machine-wide language settings and restarts the box. Profiles that already exist on the box keep their own settings. That the first sign-in shows a $($windows.displayLanguage) UI is not verified yet.")
        }
        if ($visualStudio) {
            $warnings.Add("Public Visual Studio as SYSTEM is proven for a new instance only (18.12.1 Enterprise in about 4 minutes). An instance at $($visualStudio.installationPath) that already has the requested workloads, components and languages is kept as it is and never updated; one that lacks any of them fails the run, because modifying is not supported yet. Other instances, such as the image's IntPreview, are never touched.")
            $warnings.Add("The plan pins today's public bootstrapper, not a Visual Studio build: the bootstrapper installs the channel's current release when it runs. A new public release changes the bootstrapper's URL and SHA-256, so a new plan gets a new hash that needs a new approval.")
        }
        if ($hotReload) {
            $warnings.Add('Hot reload is dotnet watch as SYSTEM. Visual Studio IDE hot reload needs devenv in a signed-in session and is not tested.')
        }
    }
    else {
        $warnings.Add("The box needs a signed-in user session; it may be disconnected. After the box restarts, or on a new box, connect once and disconnect without signing out.")
        if ($devBox.createIfMissing) {
            $warnings.Add("If Dev Box $($devBox.name) does not exist, apply creates it in pool $($devBox.pool), which is billed, and then stops because a new box has no user session.")
        }
        if ($visualStudio) {
            $warnings.Add('Installing or updating internal Visual Studio builds unattended is unproven: in the spike the elevated installer could not sign in to vsdrop. If the box is below the minimum version, expect a failed Visual Studio check.')
        }
        $warnings.Add('Copilot CLI runs on the box as you with --allow-all and uses AI credits. You are a local administrator there, so the Visual Studio helper limits the agent but is not a security boundary.')
    }
    $plan.warnings = $warnings.ToArray()

    $hashInput = [ordered]@{
        kind          = 'devbox-run'
        mode          = $mode
        tenantId      = $plan.tenantId
        devCenter     = [ordered]@{ endpoint = $plan.devCenter.endpoint; project = $plan.devCenter.project }
        devBox        = $devBox
        copilotCli    = $copilotCli
        visualStudio  = $visualStudio
        playwright    = $playwright
        dotnetSdks    = $dotnetSdks
        windows       = $windows
        hotReload     = $hotReload
        timeouts      = $timeouts
        artifacts     = @($plan.artifacts | ForEach-Object { [ordered]@{ role = $_.role; name = $_.name; path = $_.path; sha256 = $_.sha256 } })
        handoffSha256 = $plan.handoffSha256
        promptSha256  = $plan.promptSha256
        steps         = $plan.steps
    }
    $plan.planHash = Get-PlanHash -HashInput $hashInput
    return $plan
}

function Invoke-DevBoxPreflight {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject] $Config)

    $account = Invoke-AzCommand -Arguments @('account', 'show', '--output', 'json', '--only-show-errors') | ConvertFrom-Json -Depth 20
    if ([string] $account.tenantId -ne [string] $Config.tenantId) {
        throw "Azure CLI is signed in to tenant '$($account.tenantId)', but the configuration uses tenant '$($Config.tenantId)'. Run: az login --tenant $($Config.tenantId)"
    }
    $context = New-DevBoxContext -Endpoint $Config.devCenter.endpoint -Project $Config.devCenter.project -DevBoxName $Config.devBox.name -TaskMinutes 20
    $box = Get-DevBoxState -Context $context
    if ($null -eq $box -and (Get-PropertyValue $Config.devBox 'createIfMissing') -ne $true) {
        throw "Dev Box '$($Config.devBox.name)' does not exist in project '$($Config.devCenter.project)' for the signed-in user."
    }
    $pool = $null
    $poolImage = $null
    if ($null -eq $box) {
        # Read-only checks so that a plan for a new box fails early on a missing pool or a full quota.
        $projectArguments = @('--endpoint', $context.Endpoint, '--project', $context.Project)
        $poolText = Invoke-AzCommand -AllowNotFound -Arguments (@('devcenter', 'dev', 'pool', 'show') + $projectArguments +
            @('--name', $Config.devBox.pool, '--output', 'json', '--only-show-errors'))
        if ([string]::IsNullOrWhiteSpace($poolText)) {
            throw "Dev Box pool '$($Config.devBox.pool)' was not found in project '$($Config.devCenter.project)'."
        }
        $pool = $poolText | ConvertFrom-Json -Depth 20
        $image = Get-PropertyValue $pool 'imageReference'
        if ($image) {
            $poolImage = "$(Get-PropertyValue $image 'name') $(Get-PropertyValue $image 'version') ($(Get-PropertyValue $image 'operatingSystem') $(Get-PropertyValue $image 'osBuildNumber'))"
        }
        $project = Invoke-AzCommand -Arguments @('devcenter', 'dev', 'project', 'show', '--endpoint', $context.Endpoint, '--name', $context.Project,
            '--output', 'json', '--only-show-errors') | ConvertFrom-Json -Depth 20
        $limit = Get-PropertyValue $project 'maxDevBoxesPerUser'
        if ($limit -and [int] $limit -gt 0) {
            $boxes = @(Invoke-AzCommand -Arguments (@('devcenter', 'dev', 'dev-box', 'list') + $projectArguments + @('--user-id', 'me', '--output', 'json', '--only-show-errors')) |
                ConvertFrom-Json -Depth 20 | ForEach-Object { $_ })
            if ($boxes.Count -ge [int] $limit) {
                throw "You already have $($boxes.Count) of $limit Dev Boxes in project '$($Config.devCenter.project)' ($(@($boxes | ForEach-Object name) -join ', ')), so '$($Config.devBox.name)' cannot be created. Delete a box first."
            }
        }
    }
    [pscustomobject]@{
        exists            = $null -ne $box
        powerState        = if ($box) { [string] (Get-PropertyValue $box 'powerState') } else { $null }
        provisioningState = if ($box) { [string] (Get-PropertyValue $box 'provisioningState') } else { $null }
        pool              = if ($pool) { [string] (Get-PropertyValue $pool 'name') } else { $null }
        poolImage         = $poolImage
    }
}

function Read-DevBoxJsonFile {
    param([Parameter(Mandatory)][string] $Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $null
    }
    try {
        return , (ConvertFrom-DevBoxBytes -Bytes ([System.IO.File]::ReadAllBytes($Path)) | ConvertFrom-Json -Depth 20 -NoEnumerate)
    }
    catch {
        return $null
    }
}

function Find-DevBoxSecretInBytes {
    param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]] $Bytes)

    $texts = @([System.Text.Encoding]::Latin1.GetString($Bytes))
    if ($Bytes.Length -ge 2 -and (($Bytes[0] -eq 0xFF -and $Bytes[1] -eq 0xFE) -or $Bytes[1] -eq 0)) {
        $texts += [System.Text.Encoding]::Unicode.GetString($Bytes)
    }
    foreach ($kind in $script:DevBoxSecretPatterns.Keys) {
        foreach ($text in $texts) {
            if ($text -cmatch $script:DevBoxSecretPatterns[$kind]) {
                $kind
                break
            }
        }
    }
}

function Find-DevBoxSecretPattern {
    param([Parameter(Mandatory)][string] $Directory)

    $root = [System.IO.Path]::GetFullPath($Directory)
    $findings = [System.Collections.Generic.List[object]]::new()
    foreach ($file in @(Get-ChildItem -LiteralPath $root -Recurse -File -Force)) {
        $relative = [System.IO.Path]::GetRelativePath($root, $file.FullName).Replace('\', '/')
        if ($file.Length -gt $script:DevBoxMaxScanBytes) {
            $findings.Add([pscustomobject]@{ file = $relative; kind = 'not-scanned' })
            continue
        }
        $bytes = [System.IO.File]::ReadAllBytes($file.FullName)
        foreach ($kind in @(Find-DevBoxSecretInBytes -Bytes $bytes)) {
            $findings.Add([pscustomobject]@{ file = $relative; kind = $kind })
        }
        if ($bytes.Length -lt 4 -or $bytes[0] -ne 0x50 -or $bytes[1] -ne 0x4B -or $bytes[2] -ne 3 -or $bytes[3] -ne 4) {
            continue
        }
        # Playwright traces are zips; look one level inside.
        $stream = [System.IO.MemoryStream]::new($bytes, $false)
        try {
            $archive = [System.IO.Compression.ZipArchive]::new($stream, [System.IO.Compression.ZipArchiveMode]::Read)
            try {
                foreach ($entry in $archive.Entries) {
                    if ($entry.FullName.EndsWith('/')) {
                        continue
                    }
                    if ($entry.Length -gt $script:DevBoxMaxScanBytes) {
                        $findings.Add([pscustomobject]@{ file = "$relative!$($entry.FullName)"; kind = 'not-scanned' })
                        continue
                    }
                    $entryStream = $entry.Open()
                    $buffer = [System.IO.MemoryStream]::new()
                    try {
                        $entryStream.CopyTo($buffer)
                        foreach ($kind in @(Find-DevBoxSecretInBytes -Bytes $buffer.ToArray())) {
                            $findings.Add([pscustomobject]@{ file = "$relative!$($entry.FullName)"; kind = $kind })
                        }
                    }
                    finally {
                        $buffer.Dispose()
                        $entryStream.Dispose()
                    }
                }
            }
            finally {
                $archive.Dispose()
            }
        }
        catch [System.IO.InvalidDataException] {
            $findings.Add([pscustomobject]@{ file = $relative; kind = 'unreadable-archive' })
        }
        finally {
            $stream.Dispose()
        }
    }
    return $findings.ToArray()
}

function New-DevBoxCheck {
    param(
        [Parameter(Mandatory)][string] $Name,
        [Parameter(Mandatory)][bool] $Passed,
        [Parameter(Mandatory)][AllowEmptyString()][string] $Detail
    )

    [pscustomobject]@{ name = $Name; passed = $Passed; detail = $Detail }
}

function Test-UiLanguageMatch {
    param(
        [AllowNull()][AllowEmptyCollection()][string[]] $Languages,
        [Parameter(Mandatory)][string] $Expected
    )

    # After the restart Get-SystemPreferredUILanguage can report the neutral language (ja for ja-JP).
    $first = @($Languages | Where-Object { $_ }) | Select-Object -First 1
    return [bool] $first -and ($first -ceq $Expected -or $first -ceq $Expected.Split('-')[0])
}

function Test-DevBoxPublicVsEvidence {
    param(
        [Parameter(Mandatory)][pscustomobject] $Plan,
        [Parameter(Mandatory)][string] $EvidenceDirectory,
        [Parameter(Mandatory)][string] $RunId,
        [AllowNull()][pscustomobject] $HostFacts
    )

    # vswhere-all.json and vswhere-requires.json come from the Complete task; vs-install.json
    # from the Visual Studio task. Both run as SYSTEM.
    $visualStudio = $Plan.visualStudio
    $instances = @(Read-DevBoxJsonFile -Path (Join-Path $EvidenceDirectory 'system\vswhere-all.json') | ForEach-Object { $_ } | Where-Object { $_ })
    $target = @($instances | Where-Object {
            [string] (Get-PropertyValue $_ 'installationPath') -ieq $visualStudio.installationPath -and
            [string] (Get-PropertyValue $_ 'channelId') -ceq $visualStudio.channelId -and
            [string] (Get-PropertyValue $_ 'productId') -ceq $visualStudio.productId
        }) | Select-Object -First 1
    $installed = [string] (Get-PropertyValue $target 'installationVersion')
    $usable = $null -ne $target -and (Get-PropertyValue $target 'isComplete') -eq $true -and (Get-PropertyValue $target 'isLaunchable') -eq $true
    $detail = if ($target) {
        "$($visualStudio.channelId) $($visualStudio.edition) $installed at $($visualStudio.installationPath): complete $(Get-PropertyValue $target 'isComplete'), launchable $(Get-PropertyValue $target 'isLaunchable'). The channel was at $($visualStudio.channelBuild) ($($visualStudio.channelDisplayVersion)) when the plan was made."
    }
    else {
        "No $($visualStudio.channelId) $($visualStudio.productId) instance at $($visualStudio.installationPath)."
    }
    New-DevBoxCheck -Name 'visual-studio' -Passed $usable -Detail $detail

    $required = @(Read-DevBoxJsonFile -Path (Join-Path $EvidenceDirectory 'system\vswhere-requires.json') | ForEach-Object { $_ } | Where-Object { $_ })
    $hasComponents = @($required | Where-Object {
            [string] (Get-PropertyValue $_ 'channelId') -ceq $visualStudio.channelId -and
            [string] (Get-PropertyValue $_ 'installationPath') -ieq $visualStudio.installationPath
        }).Count -gt 0
    New-DevBoxCheck -Name 'visual-studio-components' -Passed $hasComponents `
        -Detail "vswhere -requires $(@($visualStudio.components) -join ' ') $(if ($hasComponents) { 'matches' } else { 'does not match' }) the instance."

    $install = Read-DevBoxJsonFile -Path (Join-Path $EvidenceDirectory 'system\vs-install.json')
    if ($null -eq $install -or (Get-PropertyValue $install 'schemaVersion') -ne 1 -or [string] (Get-PropertyValue $install 'runId') -cne $RunId -or
        [string] (Get-PropertyValue $install 'bootstrapperSha256') -cne $visualStudio.bootstrapperSha256) {
        $install = $null
    }
    $state = [string] (Get-PropertyValue $install 'state')
    $exitCode = Get-PropertyValue $install 'exitCode'
    $seenState = [string] (Get-PropertyValue (Get-PropertyValue $HostFacts 'visualStudio') 'state')
    $hits = Get-PropertyValue $install 'logHits'
    $installPassed = $false
    if ($null -eq $install) {
        $installDetail = 'system/vs-install.json is missing, invalid, for another run or for another bootstrapper.'
    }
    elseif ($state -ceq 'present') {
        $installPassed = $seenState -ceq 'present'
        $installDetail = "An instance with every requested workload, component and language was already at the path; it was kept and not updated (ifInstalled keep). The host saw '$seenState'."
    }
    elseif ($state -ceq 'done') {
        $parsed = $null
        $current = [version]::TryParse($installed, [ref] $parsed) -and $parsed -ge [version] $visualStudio.channelBuild
        $installPassed = (Test-JsonInteger $exitCode) -and @(0, 3010) -contains $exitCode -and $seenState -ceq 'done' -and $current
        $installDetail = "Installed by the pinned bootstrapper: exit code $exitCode in $(Get-PropertyValue $install 'seconds') s; version $installed, the plan's channel build $($visualStudio.channelBuild). The host saw '$seenState'."
        if ($hits) {
            $installDetail += " Installer log matches (informational): IMDS $(Get-PropertyValue $hits 'imds'), vsdrop $(Get-PropertyValue $hits 'vsdrop'), auth failures $(Get-PropertyValue $hits 'authFail'), channel manifest $(Get-PropertyValue $hits 'manifest')."
        }
    }
    else {
        $installDetail = "The Visual Studio task reported state '$state'."
    }
    New-DevBoxCheck -Name 'visual-studio-install' -Passed $installPassed -Detail $installDetail

    $languages = @(Get-PropertyValue (Get-PropertyValue $install 'target') 'languages' | Where-Object { $_ } | ForEach-Object { [string] $_ })
    $missingLanguages = @(@($visualStudio.languagePacks) | Where-Object { $languages -notcontains $_ })
    New-DevBoxCheck -Name 'visual-studio-languages' -Passed ($null -ne $install -and $missingLanguages.Count -eq 0) `
        -Detail "Requested $(@($visualStudio.languagePacks) -join ', '); the instance has $(if ($languages.Count) { $languages -join ', ' } else { 'none recorded' })."

    # Every other instance seen before the step must still be there, unchanged.
    $others = @(Get-PropertyValue $install 'othersBefore' | Where-Object { $_ })
    $changed = [System.Collections.Generic.List[string]]::new()
    foreach ($other in $others) {
        $id = [string] (Get-PropertyValue $other 'instanceId')
        $now = @($instances | Where-Object { [string] (Get-PropertyValue $_ 'instanceId') -ceq $id }) | Select-Object -First 1
        if (-not $now) {
            $changed.Add("$id is gone")
            continue
        }
        foreach ($pair in @(@('version', 'installationVersion'), @('complete', 'isComplete'), @('launchable', 'isLaunchable'))) {
            $before = [string] (Get-PropertyValue $other $pair[0])
            $after = [string] (Get-PropertyValue $now $pair[1])
            if ($before -cne $after) {
                $changed.Add("$id $($pair[0]) $before -> $after")
            }
        }
    }
    $othersDetail = if ($changed.Count -gt 0) { "Changed: $($changed -join '; ')." }
    elseif ($others.Count -gt 0) { "Unchanged: $(@($others | ForEach-Object { "$(Get-PropertyValue $_ 'version') at $(Get-PropertyValue $_ 'path')" }) -join '; ')." }
    else { 'There were no other instances.' }
    New-DevBoxCheck -Name 'visual-studio-others' -Passed ($null -ne $install -and $changed.Count -eq 0) -Detail $othersDetail
}

function Test-DevBoxHotReloadEvidence {
    param(
        [Parameter(Mandatory)][pscustomobject] $Plan,
        [Parameter(Mandatory)][string] $EvidenceDirectory,
        [Parameter(Mandatory)][string] $RunId,
        [AllowNull()][pscustomobject] $HostFacts
    )

    $result = Read-DevBoxJsonFile -Path (Join-Path $EvidenceDirectory 'system\hotreload.json')
    if ($null -eq $result -or (Get-PropertyValue $result 'schemaVersion') -ne 1 -or [string] (Get-PropertyValue $result 'runId') -cne $RunId) {
        New-DevBoxCheck -Name 'hot-reload' -Passed $false -Detail 'system/hotreload.json is missing, invalid or for another run.'
        New-DevBoxCheck -Name 'hot-reload-cleanup' -Passed $false -Detail 'system/hotreload.json is missing, invalid or for another run.'
        return
    }
    $before = Get-PropertyValue $result 'before'
    $after = Get-PropertyValue $result 'after'
    $sdk = [string] (Get-PropertyValue $result 'sdk')
    $problems = [System.Collections.Generic.List[string]]::new()
    if ([string] (Get-PropertyValue $before 'marker') -cne 'HR_V1') { $problems.Add('the app never answered HR_V1') }
    if ([string] (Get-PropertyValue $after 'marker') -cne 'HR_V2') { $problems.Add("after the edit the app answered '$(Get-PropertyValue $after 'marker')', not HR_V2") }
    foreach ($name in @('pid', 'started', 'processStart')) {
        $old = Get-PropertyValue $before $name
        $new = Get-PropertyValue $after $name
        if ($null -eq $old -or $null -eq $new -or $old -ne $new) { $problems.Add("$name changed from '$old' to '$new'") }
    }
    $planSdks = @(Get-DevBoxPlanSdk -Plan $Plan)
    if ($planSdks.Count -gt 0 -and $sdk -cne [string] $planSdks[0].version) { $problems.Add("it used .NET SDK '$sdk', not $($planSdks[0].version)") }
    if ([string] (Get-PropertyValue (Get-PropertyValue $HostFacts 'hotReload') 'sdk') -cne $sdk) { $problems.Add('the host did not see the same SDK') }
    $line = [string] (Get-PropertyValue $result 'hotReloadLine')
    $detail = if ($problems.Count -eq 0) {
        "HR_V1 -> HR_V2 $(Get-PropertyValue $result 'reloadSeconds') s after the edit, in the same process $(Get-PropertyValue $before 'pid') (no restart); ready $(Get-PropertyValue $result 'readySeconds') s after dotnet watch started; .NET SDK $sdk. dotnet watch: '$line'."
    }
    else {
        "Not a hot reload: $($problems -join '; '). dotnet watch: '$line'; restart or build lines: $(@(Get-PropertyValue $result 'restartLines').Count)."
    }
    New-DevBoxCheck -Name 'hot-reload' -Passed ($problems.Count -eq 0) -Detail $detail

    $alive = @(Get-PropertyValue $result 'alive' | Where-Object { $_ })
    $leftover = @(Get-PropertyValue $result 'leftover' | Where-Object { $_ })
    $listening = Get-PropertyValue $result 'portListening'
    $cleanPassed = $alive.Count -eq 0 -and $leftover.Count -eq 0 -and $listening -is [bool] -and -not $listening
    New-DevBoxCheck -Name 'hot-reload-cleanup' -Passed $cleanPassed `
        -Detail "Process tree $(@(Get-PropertyValue $result 'tree') -join ' '); still alive: $(if ($alive.Count) { $alive -join ' ' } else { 'none' }); leftover build processes: $(if ($leftover.Count) { $leftover -join ' ' } else { 'none' }); port $(Get-PropertyValue $result 'port') listening: $listening."
}

function Test-DevBoxEvidence {
    param(
        [Parameter(Mandatory)][pscustomobject] $Plan,
        [Parameter(Mandatory)][string] $EvidenceDirectory,
        [Parameter(Mandatory)][string] $RunId,
        # What the host saw from SYSTEM task output during the run.
        [AllowNull()][pscustomobject] $HostFacts
    )

    # Only facts recorded by the SYSTEM tasks and files checked here count; result.json
    # is written by the on-box agent and is informational.
    $isSystem = $Plan.mode -ceq 'system'
    $checks = [System.Collections.Generic.List[object]]::new()
    $facts = Read-DevBoxJsonFile -Path (Join-Path $EvidenceDirectory 'system\facts.json')
    $factsValid = $null -ne $facts -and (Get-PropertyValue $facts 'schemaVersion') -eq 1 -and [string] (Get-PropertyValue $facts 'runId') -ceq $RunId
    $checks.Add((New-DevBoxCheck -Name 'facts' -Passed $factsValid -Detail $(if ($factsValid) { 'system/facts.json is for this run.' } else { 'system/facts.json is missing, invalid or for another run.' })))
    if (-not $factsValid) {
        $facts = $null
    }

    $smoke = $null
    if ($isSystem) {
        $smoke = Read-DevBoxJsonFile -Path (Join-Path $EvidenceDirectory 'system\smoke.json')
        if ($null -eq $smoke -or (Get-PropertyValue $smoke 'schemaVersion') -ne 1 -or [string] (Get-PropertyValue $smoke 'runId') -cne $RunId) {
            $smoke = $null
        }
        $exits = foreach ($name in @('buildExit', 'installExit', 'smokeExit')) {
            $value = Get-PropertyValue $smoke $name
            [pscustomobject]@{ name = $name; value = $value; passed = (Test-JsonInteger $value) -and $value -eq 0 }
        }
        $smokePassed = $null -ne $smoke -and @($exits | Where-Object { -not $_.passed }).Count -eq 0
        $smokeDetail = if ($null -eq $smoke) { 'system/smoke.json is missing, invalid or for another run.' } else { 'Exit codes: ' + (@($exits | ForEach-Object { "$($_.name) '$($_.value)'" }) -join ', ') + '.' }
        $checks.Add((New-DevBoxCheck -Name 'smoke' -Passed $smokePassed -Detail $smokeDetail))
    }
    else {
        $copilotExit = [string] (Get-PropertyValue $facts 'copilotExit')
        $checks.Add((New-DevBoxCheck -Name 'copilot-exit' -Passed ($copilotExit -ceq '0') -Detail "Copilot CLI exit code: '$copilotExit'."))
        $taskFound = (Get-PropertyValue $facts 'taskFound') -eq $true
        $taskResult = Get-PropertyValue $facts 'taskLastResult'
        $checks.Add((New-DevBoxCheck -Name 'copilot-task' -Passed ($taskFound -and (Test-JsonInteger $taskResult) -and $taskResult -eq 0) `
                    -Detail "Scheduled task found: $taskFound; last result: '$taskResult'."))
        $stopped = Get-PropertyValue $facts 'stoppedByHost'
        $checks.Add((New-DevBoxCheck -Name 'finished-in-time' -Passed ($stopped -is [bool] -and -not $stopped) `
                    -Detail $(if ($stopped -eq $true) { 'The host stopped the run.' } else { 'The run ended on its own.' })))
    }

    $visualStudio = $Plan.visualStudio
    if ($visualStudio -and $visualStudio.channel -ceq $script:DevBoxReleaseChannel) {
        foreach ($check in @(Test-DevBoxPublicVsEvidence -Plan $Plan -EvidenceDirectory $EvidenceDirectory -RunId $RunId -HostFacts $HostFacts)) {
            $checks.Add($check)
        }
    }
    elseif ($visualStudio) {
        $minimum = [version] $visualStudio.minimumVersion
        $instances = @(Read-DevBoxJsonFile -Path (Join-Path $EvidenceDirectory 'system\vswhere-all.json') | ForEach-Object { $_ })
        $found = [System.Collections.Generic.List[string]]::new()
        $verified = $false
        foreach ($instance in $instances) {
            if ([string] (Get-PropertyValue $instance 'channelId') -cne $visualStudio.channelId -or
                [string] (Get-PropertyValue $instance 'installationPath') -ine $visualStudio.installationPath -or
                [string] (Get-PropertyValue $instance 'productId') -cne $visualStudio.productId) {
                continue
            }
            $installed = [string] (Get-PropertyValue $instance 'installationVersion')
            $complete = (Get-PropertyValue $instance 'isComplete') -eq $true
            $launchable = (Get-PropertyValue $instance 'isLaunchable') -eq $true
            $found.Add("$installed complete=$complete launchable=$launchable")
            $parsed = $null
            if ([version]::TryParse($installed, [ref] $parsed) -and $parsed -ge $minimum -and $complete -and $launchable) {
                $verified = $true
            }
        }
        $detail = if ($found.Count -gt 0) { "Found $($visualStudio.channelId) $($found -join '; '); need $minimum or later, complete and launchable." } else { "No $($visualStudio.channelId) $($visualStudio.productId) instance at $($visualStudio.installationPath)." }
        $checks.Add((New-DevBoxCheck -Name 'visual-studio' -Passed $verified -Detail $detail))

        $required = @(Read-DevBoxJsonFile -Path (Join-Path $EvidenceDirectory 'system\vswhere-requires.json') | ForEach-Object { $_ })
        $hasComponents = @($required | Where-Object {
                [string] (Get-PropertyValue $_ 'channelId') -ceq $visualStudio.channelId -and
                [string] (Get-PropertyValue $_ 'installationPath') -ieq $visualStudio.installationPath
            }).Count -gt 0
        $checks.Add((New-DevBoxCheck -Name 'visual-studio-components' -Passed $hasComponents `
                    -Detail "vswhere -requires $(@($visualStudio.components) -join ' ') $(if ($hasComponents) { 'matches' } else { 'does not match' }) the instance."))

        $manifestFailure = Get-PropertyValue $facts 'manifestFailure'
        $logCount = @(Get-PropertyValue $facts 'ddLogs').Count
        $checks.Add((New-DevBoxCheck -Name 'visual-studio-manifest' -Passed ($manifestFailure -is [bool] -and -not $manifestFailure) `
                    -Detail $(if ($manifestFailure -eq $true) { "An installer log says 'Unable to download the channel manifest'." } else { "$logCount installer logs checked." })))
    }

    $planSdks = @(Get-DevBoxPlanSdk -Plan $Plan)
    if ($planSdks.Count -gt 0) {
        $reported = @(@(Get-PropertyValue $HostFacts 'dotnetSdks') | Where-Object { $_ } | ForEach-Object { [string] (Get-PropertyValue $_ 'version') })
        $missing = @($planSdks | Where-Object { $reported -cnotcontains [string] $_.version } | ForEach-Object { [string] $_.version })
        $sdkPassed = $missing.Count -eq 0
        $sdkDetail = if ($sdkPassed) { ".NET SDK $(@($planSdks | ForEach-Object version) -join ', ') reported installed by the SYSTEM task." } else { ".NET SDK $($missing -join ', ') was not reported installed." }
        if ($isSystem) {
            $used = [string] (Get-PropertyValue $smoke 'dotnetVersion')
            $sdkPassed = $sdkPassed -and $used -ceq [string] $planSdks[0].version
            $sdkDetail += " The smoke build used .NET SDK '$used'; global.json pins $($planSdks[0].version)."
        }
        $checks.Add((New-DevBoxCheck -Name 'dotnet-sdk' -Passed $sdkPassed -Detail $sdkDetail))
    }

    $windows = $Plan.windows
    if ($windows) {
        $seen = Get-PropertyValue $HostFacts 'windows'
        $languages = @(Get-PropertyValue $seen 'uiLanguages')
        $problems = [System.Collections.Generic.List[string]]::new()
        if ($null -eq $seen) {
            $problems.Add('the settings were not read back')
        }
        else {
            if ([string] (Get-PropertyValue $seen 'systemLocale') -cne $windows.systemLocale) { $problems.Add("system locale '$(Get-PropertyValue $seen 'systemLocale')'") }
            if (-not (Test-UiLanguageMatch -Languages $languages -Expected $windows.displayLanguage)) { $problems.Add("UI language '$($languages -join ',')'") }
            if ([string] (Get-PropertyValue $seen 'culture') -cne $windows.regionalFormat) { $problems.Add("formats '$(Get-PropertyValue $seen 'culture')'") }
            if ($windows.timeZone -and [string] (Get-PropertyValue $seen 'timeZone') -cne $windows.timeZone) { $problems.Add("time zone '$(Get-PropertyValue $seen 'timeZone')'") }
            if ([string] (Get-PropertyValue $seen 'defaultLocale') -cne $windows.regionalFormat) { $problems.Add("welcome screen formats '$(Get-PropertyValue $seen 'defaultLocale')'") }
            if ([string] (Get-PropertyValue $seen 'defaultUserLocale') -cne $windows.regionalFormat) { $problems.Add("new-user formats '$(Get-PropertyValue $seen 'defaultUserLocale')'") }
        }
        $windowsDetail = if ($problems.Count -eq 0) {
            "After the restart: system locale $($windows.systemLocale), UI $($languages -join ','), formats $($windows.regionalFormat) for SYSTEM, the welcome screen and new users. The first sign-in is not checked."
        }
        else {
            "Expected display language $($windows.displayLanguage), formats $($windows.regionalFormat), system locale $($windows.systemLocale); found $($problems -join ', ')."
        }
        $checks.Add((New-DevBoxCheck -Name 'windows-locale' -Passed ($problems.Count -eq 0) -Detail $windowsDetail))
    }

    if ($Plan.hotReload) {
        foreach ($check in @(Test-DevBoxHotReloadEvidence -Plan $Plan -EvidenceDirectory $EvidenceDirectory -RunId $RunId -HostFacts $HostFacts)) {
            $checks.Add($check)
        }
    }

    $pwDirectory = Join-Path $EvidenceDirectory 'run\pw'
    foreach ($name in $script:DevBoxPlaywrightFiles.Keys) {
        $path = Join-Path $pwDirectory $name
        $passed = $false
        $detail = "run/pw/$name is missing."
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            $head = [byte[]]::new(4)
            $stream = [System.IO.File]::OpenRead($path)
            try {
                $read = $stream.Read($head, 0, 4)
            }
            finally {
                $stream.Dispose()
            }
            $passed = $read -eq 4 -and [Convert]::ToHexString($head) -ceq $script:DevBoxPlaywrightFiles[$name]
            $detail = if ($passed) { "run/pw/$name is present ($((Get-Item -LiteralPath $path).Length) bytes)." } else { "run/pw/$name is not a valid file of its type." }
        }
        $checks.Add((New-DevBoxCheck -Name "playwright-$([System.IO.Path]::GetExtension($name).TrimStart('.'))" -Passed $passed -Detail $detail))
    }
    $pwResult = Read-DevBoxJsonFile -Path (Join-Path $pwDirectory 'pw-result.json')
    $pwExit = Get-PropertyValue $pwResult 'exitCode'
    $pwHeaded = Get-PropertyValue $pwResult 'headed'
    $pwBrowser = [string] (Get-PropertyValue $pwResult 'browser')
    $wantHeaded = -not [bool] (Get-PropertyValue $Plan.playwright 'headless')
    $wantBrowser = [string] (Get-PropertyValue $Plan.playwright 'browser')
    if (-not $wantBrowser) {
        $wantBrowser = 'msedge'
    }
    $pwPassed = (Test-JsonInteger $pwExit) -and $pwExit -eq 0 -and $pwHeaded -is [bool] -and $pwHeaded -eq $wantHeaded -and $pwBrowser -ceq $wantBrowser
    $checks.Add((New-DevBoxCheck -Name 'playwright-result' -Passed $pwPassed `
                -Detail "pw-result.json exit code: '$pwExit', headed: '$pwHeaded', browser: '$pwBrowser'; the plan needs headed $wantHeaded, browser $wantBrowser."))

    $findings = @(Find-DevBoxSecretPattern -Directory $EvidenceDirectory)
    $secretDetail = if ($findings.Count -eq 0) { 'No token patterns found.' } else { 'Possible secrets: ' + (@($findings | ForEach-Object { "$($_.file) ($($_.kind))" }) -join ', ') + '. Review and delete the evidence.' }
    $checks.Add((New-DevBoxCheck -Name 'secret-scan' -Passed ($findings.Count -eq 0) -Detail $secretDetail))
    return $checks.ToArray()
}

function New-DevBoxRunId {
    $suffix = [Convert]::ToHexString([System.Security.Cryptography.RandomNumberGenerator]::GetBytes(2)).ToLowerInvariant()
    return [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss', [System.Globalization.CultureInfo]::InvariantCulture) + "-$suffix"
}

function Get-DevBoxEvidence {
    param(
        [Parameter(Mandatory)][pscustomobject] $Context,
        [Parameter(Mandatory)][hashtable] $Contents,
        [Parameter(Mandatory)][string] $RunId,
        [Parameter(Mandatory)][long] $Length,
        [Parameter(Mandatory)][string] $Sha256,
        [Parameter(Mandatory)][string] $Path
    )

    if ($Length -le 0 -or $Length -gt $script:DevBoxMaxEvidenceBytes) {
        throw "The evidence zip is $Length bytes; the limit is $($script:DevBoxMaxEvidenceBytes / 1MB) MB."
    }
    $readScript = Get-DevBoxScriptText -Contents $Contents -Key 'Read'
    $chunks = [int] [Math]::Ceiling($Length / $script:DevBoxChunkBytes)
    $buffer = [System.IO.MemoryStream]::new()
    try {
        for ($index = 0; $index -lt $chunks; $index++) {
            $offset = [long] $index * $script:DevBoxChunkBytes
            $count = [long] [Math]::Min($script:DevBoxChunkBytes, $Length - $offset)
            Write-Information "Downloading evidence chunk $($index + 1) of $chunks."
            $displayName = "fetch-$($index + 1)"
            $command = ConvertTo-DevBoxCommand -ScriptText $readScript -Name 'read evidence' `
                -Arguments ([ordered]@{ RunId = $RunId; Offset = [string] $offset; Length = [string] $count })
            $lines = (Invoke-DevBoxTaskGroup -Context $Context -Name "akadevmon-$RunId-$displayName" -NoLog `
                    -Tasks @([pscustomobject]@{ displayName = $displayName; command = $command }))[$displayName]
            if ((Get-DevBoxOutputValue -Lines $lines -Key 'ZIP_LEN') -cne [string] $Length -or
                (Get-DevBoxOutputValue -Lines $lines -Key 'ZIP_SHA') -cne $Sha256) {
                throw 'The evidence zip changed on the box while it was being downloaded.'
            }
            if ((Get-DevBoxOutputValue -Lines $lines -Key 'CHUNK_OFFSET') -cne [string] $offset -or
                (Get-DevBoxOutputValue -Lines $lines -Key 'CHUNK_LEN') -cne [string] $count -or
                @($lines) -cnotcontains 'CHUNK_END') {
                throw "Evidence chunk $($index + 1) is incomplete."
            }
            $data = -join @($lines | Where-Object { $_.StartsWith('D:', [StringComparison]::Ordinal) } | ForEach-Object { $_.Substring(2) })
            $bytes = [Convert]::FromBase64String($data)
            if ($bytes.Length -ne $count) {
                throw "Evidence chunk $($index + 1) has $($bytes.Length) bytes; expected $count."
            }
            $buffer.Write($bytes, 0, $bytes.Length)
        }
        $zipBytes = $buffer.ToArray()
    }
    finally {
        $buffer.Dispose()
    }
    $actual = Get-DevBoxSha256 -Bytes $zipBytes
    if ($actual -cne $Sha256) {
        throw "The downloaded evidence zip has SHA-256 $actual; the box reported $Sha256."
    }
    [System.IO.File]::WriteAllBytes($Path, $zipBytes)
}

function Invoke-DevBoxSdkStep {
    param(
        [Parameter(Mandatory)][pscustomobject] $Context,
        [Parameter(Mandatory)][pscustomobject] $Plan,
        [Parameter(Mandatory)][hashtable] $Contents,
        [Parameter(Mandatory)][string] $RunId
    )

    $tasks = @(New-DevBoxSdkTask -Plan $Plan -Contents $Contents)
    if ($tasks.Count -eq 0) {
        return , @()
    }
    Write-Information "Installing .NET SDK $(@($tasks | ForEach-Object version) -join ', ')."
    $output = Invoke-DevBoxTaskGroup -Context $Context -Name "akadevmon-$RunId-sdk" -Tasks $tasks
    $results = foreach ($task in $tasks) {
        $lines = $output[$task.displayName]
        if ((Get-DevBoxOutputValue -Lines $lines -Key 'SDK_OK') -cne $task.version) {
            throw ".NET SDK $($task.version) was not installed."
        }
        $state = if ((Get-DevBoxOutputValue -Lines $lines -Key 'SDK_PRESENT') -ceq $task.version) { 'present' } else { 'installed' }
        Write-Information ".NET SDK $($task.version): $state."
        [pscustomobject][ordered]@{ version = $task.version; state = $state }
    }
    return , @($results)
}

function Invoke-DevBoxWindowsStep {
    param(
        [Parameter(Mandatory)][pscustomobject] $Context,
        [Parameter(Mandatory)][pscustomobject] $Plan,
        [Parameter(Mandatory)][hashtable] $Contents,
        [Parameter(Mandatory)][string] $RunId
    )

    $windows = $Plan.windows
    $language = $windows.displayLanguage
    $languageScript = Get-DevBoxScriptText -Contents $Contents -Key 'Language'
    $startTask = [pscustomobject]@{
        displayName = 'lang-start'
        command     = ConvertTo-DevBoxCommand -ScriptText $languageScript -Name 'language start' -Arguments ([ordered]@{ Language = $language; Action = 'start' })
    }
    $statusTask = [pscustomobject]@{
        displayName = 'lang-status'
        command     = ConvertTo-DevBoxCommand -ScriptText $languageScript -Name 'language status' -Arguments ([ordered]@{ Language = $language; Action = 'status' })
    }
    $maxPolls = [int] [Math]::Ceiling($script:DevBoxLanguageMinutes * 60 / $script:DevBoxLanguagePollSeconds)

    # Install-Language outlives a customization task, so it runs in a detached SYSTEM
    # scheduled task and later groups only read its state.
    Write-Information "Installing the $language language pack; this takes about 15 minutes."
    $starts = 1
    $polls = 0
    $lines = (Invoke-DevBoxTaskGroup -Context $Context -Name "akadevmon-$RunId-lang-start" -Tasks @($startTask))['lang-start']
    while ($true) {
        $state = [string] (Get-DevBoxOutputValue -Lines $lines -Key 'LANG_STATE')
        if ($state -ceq 'done') {
            break
        }
        if ($state -ceq 'failed') {
            $notes = @($lines | Where-Object { $_ -and $_.StartsWith('NOTE:', [StringComparison]::Ordinal) } | ForEach-Object { $_.Substring(5) })
            throw "Installing the $language language pack failed: $($notes -join ' | ')"
        }
        if ($state -ceq 'interrupted') {
            if ($starts -ge $script:DevBoxLanguageMaxStarts) {
                throw "The $language language pack install stopped before it finished $starts times."
            }
            $starts++
            Write-Information "The $language language pack install stopped before it finished; starting it again ($starts of $($script:DevBoxLanguageMaxStarts))."
            $lines = (Invoke-DevBoxTaskGroup -Context $Context -Name "akadevmon-$RunId-lang-start-$starts" -Tasks @($startTask))['lang-start']
            continue
        }
        if ($state -cnotin @('started', 'running')) {
            throw "The language pack step reported '$state'."
        }
        $polls++
        if ($polls -gt $maxPolls) {
            throw "The $language language pack was not installed within $($script:DevBoxLanguageMinutes) minutes."
        }
        Wait-DevBoxInterval -Seconds $script:DevBoxLanguagePollSeconds
        $lines = (Invoke-DevBoxTaskGroup -Context $Context -Name "akadevmon-$RunId-lang-status-$polls" -Tasks @($statusTask))['lang-status']
        Write-Information "Language pack: $(Get-DevBoxOutputValue -Lines $lines -Key 'LANG_STATE') (check $polls)."
    }

    $localeScript = Get-DevBoxScriptText -Contents $Contents -Key 'Locale'
    Write-Information "Setting the machine language settings to $language."
    $applyCommand = ConvertTo-DevBoxCommand -ScriptText $localeScript -Name 'locale apply' -Arguments (Get-DevBoxLocaleArgument -Plan $Plan -Mode 'apply')
    $lines = (Invoke-DevBoxTaskGroup -Context $Context -Name "akadevmon-$RunId-locale" `
            -Tasks @([pscustomobject]@{ displayName = 'locale-apply'; command = $applyCommand }))['locale-apply']
    if (@($lines) -cnotcontains 'LOCALE_APPLIED') {
        throw 'The Windows language settings were not applied.'
    }

    Write-Information 'Restarting the box so that the language settings take effect.'
    Restart-DevBox -Context $Context
    $verifyCommand = ConvertTo-DevBoxCommand -ScriptText $localeScript -Name 'locale verify' -Arguments (Get-DevBoxLocaleArgument -Plan $Plan -Mode 'verify')
    $lines = (Invoke-DevBoxTaskGroup -Context $Context -Name "akadevmon-$RunId-locale-verify" `
            -Tasks @([pscustomobject]@{ displayName = 'locale-verify'; command = $verifyCommand }))['locale-verify']
    if (@($lines) -cnotcontains 'LOCALE_VERIFIED') {
        throw 'The Windows language settings were not read back after the restart.'
    }
    [pscustomobject][ordered]@{
        languagePackStarts = $starts
        systemLocale       = [string] (Get-DevBoxOutputValue -Lines $lines -Key 'SYSTEM_LOCALE')
        uiLanguages        = @(([string] (Get-DevBoxOutputValue -Lines $lines -Key 'UI_LANGUAGE')).Split(',') | Where-Object { $_ })
        timeZone           = [string] (Get-DevBoxOutputValue -Lines $lines -Key 'TIME_ZONE')
        culture            = [string] (Get-DevBoxOutputValue -Lines $lines -Key 'CULTURE')
        defaultLocale      = [string] (Get-DevBoxOutputValue -Lines $lines -Key 'DEFAULT_LOCALE')
        defaultUserLocale  = [string] (Get-DevBoxOutputValue -Lines $lines -Key 'DEFAULTUSER_LOCALE')
        rebootPending      = (Get-DevBoxOutputValue -Lines $lines -Key 'REBOOT_PENDING') -ceq 'True'
    }
}

function Invoke-DevBoxVisualStudioStep {
    param(
        [Parameter(Mandatory)][pscustomobject] $Context,
        [Parameter(Mandatory)][pscustomobject] $Plan,
        [Parameter(Mandatory)][hashtable] $Contents,
        [Parameter(Mandatory)][string] $RunId
    )

    $visualStudio = $Plan.visualStudio
    $vsScript = Get-DevBoxScriptText -Contents $Contents -Key 'VisualStudio'
    $startTask = [pscustomobject]@{
        displayName = 'vs-start'
        command     = ConvertTo-DevBoxCommand -ScriptText $vsScript -Name 'Visual Studio start' -Arguments (Get-DevBoxVisualStudioArgument -Plan $Plan -RunId $RunId -Action 'start')
    }
    $statusTask = [pscustomobject]@{
        displayName = 'vs-status'
        command     = ConvertTo-DevBoxCommand -ScriptText $vsScript -Name 'Visual Studio status' -Arguments (Get-DevBoxVisualStudioArgument -Plan $Plan -RunId $RunId -Action 'status')
    }
    $maxPolls = [int] [Math]::Ceiling($script:DevBoxPublicVsMinutes * 60 / $script:DevBoxPublicVsPollSeconds)
    $label = "Visual Studio $($visualStudio.channelId) $($visualStudio.edition)"

    # The installer outlives a customization task, so it runs in a detached SYSTEM scheduled
    # task and later groups only read its state.
    Write-Information "Installing $label at $($visualStudio.installationPath) as SYSTEM, unless it is already there."
    $starts = 1
    $polls = 0
    $lines = (Invoke-DevBoxTaskGroup -Context $Context -Name "akadevmon-$RunId-vs-start" -Tasks @($startTask))['vs-start']
    while ($true) {
        $state = [string] (Get-DevBoxOutputValue -Lines $lines -Key 'VS_STATE')
        if ($state -cin @('present', 'done')) {
            break
        }
        if ($state -ceq 'failed') {
            $notes = @($lines | Where-Object { $_ -and $_.StartsWith('NOTE:', [StringComparison]::Ordinal) } | ForEach-Object { $_.Substring(5) })
            throw "Installing $label failed: $($notes -join ' | ')"
        }
        if ($state -ceq 'interrupted') {
            if ($starts -ge $script:DevBoxPublicVsMaxStarts) {
                throw "The $label install stopped before it finished $starts times."
            }
            $starts++
            Write-Information "The $label install stopped before it finished; starting it again ($starts of $($script:DevBoxPublicVsMaxStarts))."
            $lines = (Invoke-DevBoxTaskGroup -Context $Context -Name "akadevmon-$RunId-vs-start-$starts" -Tasks @($startTask))['vs-start']
            continue
        }
        if ($state -cnotin @('started', 'running')) {
            throw "The Visual Studio step reported '$state'."
        }
        $polls++
        if ($polls -gt $maxPolls) {
            throw "$label was not installed within $($script:DevBoxPublicVsMinutes) minutes."
        }
        Wait-DevBoxInterval -Seconds $script:DevBoxPublicVsPollSeconds
        $lines = (Invoke-DevBoxTaskGroup -Context $Context -Name "akadevmon-$RunId-vs-status-$polls" -Tasks @($statusTask))['vs-status']
        Write-Information "Visual Studio: $(Get-DevBoxOutputValue -Lines $lines -Key 'VS_STATE') (check $polls)."
    }

    $exitText = [string] (Get-DevBoxOutputValue -Lines $lines -Key 'VS_EXIT')
    $facts = [pscustomobject][ordered]@{
        state    = $state
        starts   = $starts
        exitCode = if ($exitText) { [int] $exitText } else { $null }
        version  = [string] (Get-DevBoxOutputValue -Lines $lines -Key 'VS_VERSION')
        logHits  = [string] (Get-DevBoxOutputValue -Lines $lines -Key 'VS_LOG_HITS')
    }
    $how = if ($state -ceq 'present') { 'already installed; kept as it is' } else { "installed (exit $($facts.exitCode))" }
    Write-Information "$label $($facts.version): $how."
    return $facts
}

function Invoke-DevBoxHotReloadStep {
    param(
        [Parameter(Mandatory)][pscustomobject] $Context,
        [Parameter(Mandatory)][pscustomobject] $Plan,
        [Parameter(Mandatory)][hashtable] $Contents,
        [Parameter(Mandatory)][object[]] $Files,
        [Parameter(Mandatory)][string] $RunId
    )

    $command = ConvertTo-DevBoxCommand -ScriptText (Get-DevBoxScriptText -Contents $Contents -Key 'HotReload') -Name 'hot reload' `
        -Arguments (Get-DevBoxHotReloadArgument -Plan $Plan -Files $Files -RunId $RunId)
    Write-Information "Running the dotnet watch hot reload test on port $($Plan.hotReload.port) as SYSTEM."
    $lines = (Invoke-DevBoxTaskGroup -Context $Context -Name "akadevmon-$RunId-hotreload" `
            -Tasks @([pscustomobject]@{ displayName = 'hotreload'; command = $command }))['hotreload']
    if (@($lines) -cnotcontains 'HR_DONE') {
        throw 'The hot reload test did not finish.'
    }
    $facts = [pscustomobject][ordered]@{
        sdk     = [string] (Get-DevBoxOutputValue -Lines $lines -Key 'HR_SDK')
        before  = [string] (Get-DevBoxOutputValue -Lines $lines -Key 'HR_BEFORE')
        after   = [string] (Get-DevBoxOutputValue -Lines $lines -Key 'HR_AFTER')
        cleanup = [string] (Get-DevBoxOutputValue -Lines $lines -Key 'HR_CLEANUP')
    }
    Write-Information "Hot reload: before $($facts.before); after $($facts.after); cleanup $($facts.cleanup)."
    return $facts
}

function Invoke-DevBoxRunPlan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject] $Plan,
        [Parameter(Mandatory)][string] $ExpectedPlanHash,
        [Parameter(Mandatory)][string] $EvidenceDirectory
    )

    if ($ExpectedPlanHash -cne $Plan.planHash) {
        throw "Approval hash mismatch. Expected '$ExpectedPlanHash'; current plan is '$($Plan.planHash)'. Review the new plan before applying."
    }
    $contents = Get-DevBoxArtifactContent -Plan $Plan
    $isSystem = $Plan.mode -ceq 'system'
    $runId = New-DevBoxRunId
    $files = Get-DevBoxRunFile -Plan $Plan -Contents $contents -RunId $runId
    $stageTasks = @(New-DevBoxStageTask -Contents $contents -Files $files -RunId $runId)
    $initCommand = ConvertTo-DevBoxCommand -ScriptText (Get-DevBoxScriptText -Contents $contents -Key 'Initialize') -Name 'initialize' `
        -Arguments (Get-DevBoxInitArgument -Plan $Plan)

    $runDirectory = Join-Path ([System.IO.Path]::GetFullPath($EvidenceDirectory)) $runId
    if (Test-Path -LiteralPath $runDirectory) {
        throw "'$runDirectory' already exists."
    }
    $context = New-DevBoxContext -Endpoint $Plan.devCenter.endpoint -Project $Plan.devCenter.project -DevBoxName $Plan.devBox.name `
        -TaskMinutes $Plan.timeouts.taskMinutes -AllowRestart:$isSystem
    $context.HostDirectory = Join-Path $runDirectory 'host'
    New-Item -ItemType Directory -Path $context.HostDirectory -Force | Out-Null
    $boxEvidence = "$($script:DevBoxBase)\verify\$runId\evidence.zip"

    $result = [ordered]@{
        status            = $null
        runId             = $runId
        planHash          = $Plan.planHash
        mode              = $Plan.mode
        devBox            = $Plan.devBox.name
        message           = $null
        timedOut          = $false
        evidenceDirectory = $null
        evidenceZip       = $null
        evidenceSha256    = $null
        skipped           = @()
        checks            = @()
    }
    # What the host saw from SYSTEM task output, kept next to the evidence and checked with it.
    $hostFacts = [ordered]@{ schemaVersion = 1; runId = $runId; mode = $Plan.mode; devBox = $null; dotnetSdks = @(); windows = $null; visualStudio = $null; hotReload = $null }
    $github = $null
    $launched = $false
    $completed = $false
    try {
        $context.PrivateDirectory = New-PrivateDirectory
        if ($isSystem) {
            Write-Information "Run $runId on Dev Box $($Plan.devBox.name), System-only."
        }
        else {
            $github = Get-DevBoxGitHubToken
            Write-Information "Run $runId on Dev Box $($Plan.devBox.name); GitHub token from $($github.Source)."
        }
        $hostFacts.devBox = Start-DevBoxIfNeeded -Context $context -Plan $Plan

        if ($Plan.windows) {
            $hostFacts.windows = Invoke-DevBoxWindowsStep -Context $context -Plan $Plan -Contents $contents -RunId $runId
        }

        Write-Information 'Preparing the box.'
        $init = (Invoke-DevBoxTaskGroup -Context $context -Name "akadevmon-$runId-init" `
                -Tasks @([pscustomobject]@{ displayName = 'initialize'; command = $initCommand }))['initialize']
        if ($isSystem) {
            if (@($init) -cnotcontains 'SYSTEM_OK') {
                throw 'The box was not prepared.'
            }
        }
        else {
            if (@($init) -ccontains 'NO_USER_SESSION') {
                $result.status = 'NoUserSession'
                $result.message = "Dev Box $($Plan.devBox.name) has no signed-in user session. Connect to it once, disconnect without signing out, then run the same apply command again."
                return [pscustomobject] $result
            }
            $publicKey = Get-DevBoxOutputValue -Lines $init -Key 'PUBKEY'
            if (@($init) -cnotcontains 'BOOTSTRAP_OK' -or -not $publicKey) {
                throw 'The box was not prepared.'
            }
            Write-Information "Box prepared for $(Get-DevBoxOutputValue -Lines $init -Key 'USER') (Copilot CLI $(Get-DevBoxOutputValue -Lines $init -Key 'CLI'))."
        }

        $hostFacts.dotnetSdks = Invoke-DevBoxSdkStep -Context $context -Plan $Plan -Contents $contents -RunId $runId
        if ($isSystem -and $Plan.visualStudio) {
            $hostFacts.visualStudio = Invoke-DevBoxVisualStudioStep -Context $context -Plan $Plan -Contents $contents -RunId $runId
        }

        Write-Information "Staging $($stageTasks.Count) files."
        $staged = Invoke-DevBoxTaskGroup -Context $context -Name "akadevmon-$runId-stage" -Tasks $stageTasks
        foreach ($task in $stageTasks) {
            $expected = "FILE_OK=$($task.file.Destination)/$($task.file.Name) $($task.file.Sha256)"
            if (@($staged[$task.displayName]) -cnotcontains $expected) {
                throw "The box did not confirm $($task.file.Destination)/$($task.file.Name)."
            }
        }

        if ($isSystem) {
            $smokeCommand = ConvertTo-DevBoxCommand -ScriptText (Get-DevBoxScriptText -Contents $contents -Key 'Smoke') -Name 'smoke' `
                -Arguments (Get-DevBoxSmokeArgument -Plan $Plan -Files $files -RunId $runId)
            Write-Information 'Building and running the smoke test as SYSTEM.'
            $launched = $true
            $smoke = (Invoke-DevBoxTaskGroup -Context $context -Name "akadevmon-$runId-smoke" `
                    -Tasks @([pscustomobject]@{ displayName = 'smoke'; command = $smokeCommand }))['smoke']
            if (@($smoke) -cnotcontains 'SMOKE_DONE') {
                throw 'The smoke test did not finish.'
            }
            Write-Information ".NET $(Get-DevBoxOutputValue -Lines $smoke -Key 'DOTNET_VERSION'); build exit $(Get-DevBoxOutputValue -Lines $smoke -Key 'BUILD_EXIT'), Chromium install exit $(Get-DevBoxOutputValue -Lines $smoke -Key 'INSTALL_EXIT'), smoke exit $(Get-DevBoxOutputValue -Lines $smoke -Key 'SMOKE_EXIT')."
            if ($Plan.hotReload) {
                $hostFacts.hotReload = Invoke-DevBoxHotReloadStep -Context $context -Plan $Plan -Contents $contents -Files $files -RunId $runId
            }
        }
        else {
            $encrypted = Protect-DevBoxToken -PublicKeyXml $publicKey -Token $github.Token
            $startCommand = ConvertTo-DevBoxCommand -ScriptText (Get-DevBoxScriptText -Contents $contents -Key 'Start') -Name 'start' `
                -Arguments (Get-DevBoxStartArgument -Plan $Plan -Files $files -RunId $runId -EncryptedToken $encrypted)
            Write-Information 'Starting Copilot CLI on the box.'
            $launched = $true
            $start = (Invoke-DevBoxTaskGroup -Context $context -Name "akadevmon-$runId-start" `
                    -Tasks @([pscustomobject]@{ displayName = 'start'; command = $startCommand }))['start']
            if (@($start) -ccontains 'NO_USER_SESSION') {
                $launched = $false
                $result.status = 'NoUserSession'
                $result.message = "Dev Box $($Plan.devBox.name) has no signed-in user session. Connect to it once, disconnect without signing out, then run the same apply command again."
                return [pscustomobject] $result
            }
            if (@($start) -cnotcontains 'LAUNCH_OK') {
                throw 'Copilot CLI was not started.'
            }

            $statusScript = Get-DevBoxScriptText -Contents $contents -Key 'Status'
            $statusCommand = ConvertTo-DevBoxCommand -ScriptText $statusScript -Name 'status' -Arguments ([ordered]@{ RunId = $runId })
            $maxPolls = [int] [Math]::Ceiling(($Plan.timeouts.runMinutes + 15) * 60 / $Plan.timeouts.pollSeconds)
            $state = 'running'
            $failures = 0
            for ($poll = 1; $poll -le $maxPolls; $poll++) {
                Wait-DevBoxInterval -Seconds $Plan.timeouts.pollSeconds
                try {
                    $lines = (Invoke-DevBoxTaskGroup -Context $context -Name "akadevmon-$runId-status-$poll" `
                            -Tasks @([pscustomobject]@{ displayName = 'status'; command = $statusCommand }))['status']
                    $failures = 0
                }
                catch {
                    $failures++
                    if ($failures -ge 3) {
                        throw
                    }
                    Write-Information "Status check $poll failed: $(Hide-RuntimeSecret $_.Exception.Message)"
                    continue
                }
                $state = [string] (Get-DevBoxOutputValue -Lines $lines -Key 'RUN_STATE')
                Write-Information "Run state: $state (task $(Get-DevBoxOutputValue -Lines $lines -Key 'TASK_STATE'), Visual Studio attempts $(Get-DevBoxOutputValue -Lines $lines -Key 'VS_ATTEMPTS'))."
                if ($state -in @('finished', 'stopped', 'missing')) {
                    break
                }
            }
            $result.timedOut = $state -notin @('finished', 'stopped', 'missing')
        }

        Write-Information 'Collecting the evidence on the box.'
        $completeCommand = ConvertTo-DevBoxCommand -ScriptText (Get-DevBoxScriptText -Contents $contents -Key 'Complete') -Name 'complete' `
            -Arguments (Get-DevBoxCompleteArgument -Plan $Plan -RunId $runId -StopIfRunning $result.timedOut)
        $complete = (Invoke-DevBoxTaskGroup -Context $context -Name "akadevmon-$runId-complete" `
                -Tasks @([pscustomobject]@{ displayName = 'complete'; command = $completeCommand }))['complete']
        $completed = $true
        if (@($complete) -cnotcontains 'COMPLETE_OK') {
            throw 'The evidence was not collected.'
        }
        $result.skipped = @($complete | Where-Object { $_.StartsWith('SKIPPED=', [StringComparison]::Ordinal) } | ForEach-Object { $_.Substring(8) })
        $zipLength = [long] 0
        $zipSha = [string] (Get-DevBoxOutputValue -Lines $complete -Key 'ZIP_SHA')
        if (-not [long]::TryParse([string] (Get-DevBoxOutputValue -Lines $complete -Key 'ZIP_LEN'), [ref] $zipLength) -or $zipSha -cnotmatch '^[0-9a-f]{64}$') {
            throw 'The box did not report the evidence zip.'
        }

        $zipPath = Join-Path $runDirectory 'evidence.zip'
        Get-DevBoxEvidence -Context $context -Contents $contents -RunId $runId -Length $zipLength -Sha256 $zipSha -Path $zipPath
        $extracted = Join-Path $runDirectory 'evidence'
        Expand-EvidenceArchive -Path $zipPath -Destination $extracted
        $result.evidenceZip = $zipPath
        $result.evidenceSha256 = $zipSha
        $result.evidenceDirectory = $extracted
        [System.IO.File]::WriteAllText((Join-Path $runDirectory 'host-facts.json'), ([pscustomobject] $hostFacts | ConvertTo-Json -Depth 6),
            (New-Object System.Text.UTF8Encoding($false)))

        Write-Information 'Verifying the evidence.'
        $result.checks = @(Test-DevBoxEvidence -Plan $Plan -EvidenceDirectory $extracted -RunId $runId -HostFacts ([pscustomobject] $hostFacts))
        $failed = @($result.checks | Where-Object { -not $_.passed })
        $result.status = if ($failed.Count -eq 0) { 'Passed' } else { 'Failed' }
        $result.message = if ($failed.Count -eq 0) { 'All checks passed.' } else { "Failed checks: $(@($failed | ForEach-Object name) -join ', ')." }
        [System.IO.File]::WriteAllText((Join-Path $runDirectory 'verification.json'), ([pscustomobject] $result | ConvertTo-Json -Depth 6),
            (New-Object System.Text.UTF8Encoding($false)))
        return [pscustomobject] $result
    }
    catch {
        $message = Hide-RuntimeSecret $_.Exception.Message
        $note = ''
        if ($launched -and -not $completed) {
            try {
                $stopCommand = ConvertTo-DevBoxCommand -ScriptText (Get-DevBoxScriptText -Contents $contents -Key 'Complete') -Name 'complete' `
                    -Arguments (Get-DevBoxCompleteArgument -Plan $Plan -RunId $runId -StopIfRunning $true)
                $null = Invoke-DevBoxTaskGroup -Context $context -Name "akadevmon-$runId-stop" `
                    -Tasks @([pscustomobject]@{ displayName = 'complete'; command = $stopCommand })
                $note = " The run was stopped and its evidence is on the box at $boxEvidence."
            }
            catch {
                $note = " Stopping the run also failed: $(Hide-RuntimeSecret $_.Exception.Message)"
            }
        }
        elseif ($completed) {
            $note = " The evidence is on the box at $boxEvidence."
        }
        throw "Dev Box run $runId failed: $message$note Host logs: $($context.HostDirectory)"
    }
    finally {
        if ($github) {
            Unregister-RuntimeSecret -Secret $github.Token
        }
        $github = $null
        Remove-PrivateDirectory -Path $context.PrivateDirectory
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
    'Invoke-VmTestRunPlan',
    'Assert-DevBoxConfig',
    'ConvertFrom-DevBoxBundle',
    'Resolve-DevBoxVisualStudioTarget',
    'Resolve-DevBoxDotnetSdk',
    'New-DevBoxPlan',
    'Invoke-DevBoxPreflight',
    'Invoke-DevBoxRunPlan'
)
