#Requires -Version 7.4
[CmdletBinding(DefaultParameterSetName = 'Plan')]
param(
    [Parameter(Mandatory)]
    [string] $ConfigPath,

    [Parameter(ParameterSetName = 'Plan')]
    [switch] $Plan,

    [Parameter(ParameterSetName = 'Plan')]
    [switch] $Offline,

    [Parameter(Mandatory, ParameterSetName = 'Apply')]
    [switch] $Apply,

    [Parameter(Mandatory, ParameterSetName = 'Apply')]
    [ValidatePattern('^[0-9a-f]{64}$')]
    [string] $ExpectedPlanHash,

    [Parameter(ParameterSetName = 'Apply')]
    [string] $EvidenceDirectory = (Join-Path (Get-Location).Path 'devbox-evidence'),

    [ValidateSet('Text', 'Json')]
    [string] $OutputFormat = 'Text'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'AzureDevVm.psm1') -Force

$config = Assert-DevBoxConfig -ConfigPath $ConfigPath
$boxState = $null
if (-not $Offline) {
    $boxState = Invoke-DevBoxPreflight -Config $config
}
# 'latest' is resolved to the channel's current build on every run, so a new
# build changes the plan hash and requires a new approval.
$visualStudioTarget = Resolve-DevBoxVisualStudioTarget -Config $config -Offline:$Offline
$generatedPlan = New-DevBoxPlan -Config $config -VisualStudioTarget $visualStudioTarget

if ($Apply) {
    $progress = if ($OutputFormat -eq 'Text') { 'Continue' } else { 'SilentlyContinue' }
    $result = Invoke-DevBoxRunPlan -Plan $generatedPlan -ExpectedPlanHash $ExpectedPlanHash -EvidenceDirectory $EvidenceDirectory -InformationAction $progress
    $result | ConvertTo-Json -Depth 6
    # Infrastructure failures throw; the exit code reports the verified outcome.
    switch ($result.status) {
        'Passed' { exit 0 }
        'NoUserSession' { exit 2 }
        default { exit 1 }
    }
}

if ($OutputFormat -eq 'Json') {
    $generatedPlan | ConvertTo-Json -Depth 10
    exit 0
}

Write-Output "Plan hash: $($generatedPlan.planHash)"
Write-Output "Target: $($generatedPlan.target)"
if ($Offline) {
    Write-Warning 'Offline plan: Azure authentication, the Dev Box and its state were not checked.'
}
elseif ($boxState.exists) {
    Write-Output "Dev Box state: $($boxState.powerState), provisioning $($boxState.provisioningState)"
}
else {
    Write-Output 'Dev Box state: does not exist yet'
}
foreach ($warning in $generatedPlan.warnings) {
    Write-Warning $warning
}
Write-Output ''
Write-Output "Copilot CLI: $($generatedPlan.copilotCli.version) (SHA-256 $($generatedPlan.copilotCli.sha256))"
$visualStudio = $generatedPlan.visualStudio
if ($visualStudio) {
    $resolved = if ($visualStudio.minimumVersionSource -ceq 'latest') { "latest $($visualStudio.channel) build, drop $($visualStudio.dropId)" } else { 'pinned' }
    Write-Output "Visual Studio: $($visualStudio.channelId) $($visualStudio.edition) at $($visualStudio.minimumVersion) or later ($resolved)"
    Write-Output "Components: $(@($visualStudio.components) -join ', ')"
}
else {
    Write-Output 'Visual Studio: not part of this run'
}
Write-Output "Playwright: headed Edge smoke test of $($generatedPlan.playwright.smokeUrl)"
Write-Output "Handoff SHA-256: $($generatedPlan.handoffSha256)"
Write-Output ''
$number = 0
foreach ($step in $generatedPlan.steps) {
    $number++
    Write-Output "$number. $step"
}
Write-Output ''
Write-Output 'Artifacts:'
foreach ($artifact in $generatedPlan.artifacts) {
    Write-Output "  $($artifact.sha256)  $($artifact.path)"
}
Write-Output ''
Write-Output 'Nothing was run. Apply requires this exact plan hash.'
