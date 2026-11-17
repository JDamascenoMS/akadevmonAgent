#Requires -Version 7.4
[CmdletBinding(DefaultParameterSetName = 'Plan')]
param(
    [Parameter(Mandatory)]
    [string] $ConfigPath,

    [Parameter(ParameterSetName = 'Plan')]
    [switch] $Plan,

    [Parameter(Mandatory, ParameterSetName = 'Apply')]
    [switch] $Apply,

    [Parameter(Mandatory, ParameterSetName = 'Apply')]
    [ValidatePattern('^[0-9a-f]{64}$')]
    [string] $ExpectedPlanHash,

    [Parameter(ParameterSetName = 'Plan')]
    [switch] $Offline,

    [ValidateSet('Text', 'Json')]
    [string] $OutputFormat = 'Text'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'AzureDevVm.psm1') -Force

$config = Assert-Config -ConfigPath $ConfigPath
if (-not $Offline) {
    Invoke-AzurePreflight -Config $config
}
# A 'latest' internal build is resolved again on every run, so a newer build
# changes the plan hash and requires a new approval.
$visualStudioBuild = Resolve-VisualStudioBuild -Config $config -Offline:$Offline
$generatedPlan = New-AzureDevVmPlan -Config $config -VisualStudioBuild $visualStudioBuild

if ($Apply) {
    $completed = Invoke-AzureDevVmPlan -Plan $generatedPlan -ExpectedPlanHash $ExpectedPlanHash
    [pscustomobject]@{
        status         = 'Succeeded'
        resourceId     = $generatedPlan.resourceId
        planHash       = $generatedPlan.planHash
        completedSteps = $completed
    } | ConvertTo-Json -Depth 5
    exit 0
}

if ($OutputFormat -eq 'Json') {
    $generatedPlan | ConvertTo-Json -Depth 10
    exit 0
}

Write-Output "Plan hash: $($generatedPlan.planHash)"
Write-Output "Target: $($generatedPlan.resourceId)"
if ($Offline) {
    Write-Warning 'Offline plan: Azure authentication, resource availability, permissions, networking, and collisions were not checked.'
}
foreach ($warning in $generatedPlan.warnings) {
    Write-Warning $warning
}
if ($visualStudioBuild) {
    Write-Output ''
    Write-Output ("Visual Studio: internal {0} {1} {2}, drop {3}/{4}" -f
        $visualStudioBuild.majorVersion, $visualStudioBuild.channel, $visualStudioBuild.edition,
        $visualStudioBuild.dropCommit, $visualStudioBuild.dropId)
    Write-Output 'To keep this exact build, set toolchain.visualStudio.internal.build to:'
    Write-Output ([ordered]@{
        dropCommit         = $visualStudioBuild.dropCommit
        dropId             = $visualStudioBuild.dropId
        bootstrapperSha256 = $visualStudioBuild.bootstrapperSha256
        preinstallBuild    = $visualStudioBuild.preinstallBuild
        preinstallSha256   = $visualStudioBuild.preinstallSha256
    } | ConvertTo-Json)
}
Write-Output ''
foreach ($command in $generatedPlan.commands) {
    Write-Output "[$($command.step)]"
    Write-Output $command.command
    Write-Output ''
}
Write-Output 'No Azure resources were changed. Apply requires this exact plan hash.'
