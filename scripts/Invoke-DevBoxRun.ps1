#Requires -Version 7.4
[CmdletBinding(DefaultParameterSetName = 'Plan')]
param(
    [string] $ConfigPath,

    # A bundle .md (fenced 'json akadevmon' blocks); compiled to a System-only configuration.
    [string] $Bundle,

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

$bundleInfo = $null
if ([string]::IsNullOrEmpty($ConfigPath) -eq [string]::IsNullOrEmpty($Bundle)) {
    throw 'Give exactly one of -ConfigPath or -Bundle.'
}
if ($Bundle) {
    $bundleInfo = ConvertFrom-DevBoxBundle -Path $Bundle
    $config = $bundleInfo.Config
}
else {
    $config = Assert-DevBoxConfig -ConfigPath $ConfigPath
}
$boxState = $null
if (-not $Offline) {
    $boxState = Invoke-DevBoxPreflight -Config $config
}
# 'latest' is resolved to the channel's current build on every run, so a new
# build changes the plan hash and requires a new approval.
$visualStudioTarget = Resolve-DevBoxVisualStudioTarget -Config $config -Offline:$Offline
# The same holds for .NET SDKs given as 'latest'; offline plans need a pinned version and SHA-512.
$dotnetSdks = Resolve-DevBoxDotnetSdk -Config $config -Offline:$Offline
$generatedPlan = New-DevBoxPlan -Config $config -VisualStudioTarget $visualStudioTarget -DotnetSdks $dotnetSdks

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
if ($bundleInfo) {
    Write-Output "Bundle: $($bundleInfo.Path) (profile $($bundleInfo.ProfilePath))"
    Write-Output "Tests: $(@($bundleInfo.Tests | ForEach-Object { "$($_.id) ($($_.kind))" }) -join ', ')"
}
if ($Offline) {
    Write-Warning 'Offline plan: Azure authentication, the Dev Box and its state were not checked.'
}
elseif ($boxState.exists) {
    Write-Output "Dev Box state: $($boxState.powerState), provisioning $($boxState.provisioningState)"
}
else {
    Write-Output "Dev Box state: does not exist yet; apply creates it in pool $($boxState.pool) (image $($boxState.poolImage))"
}
foreach ($warning in $generatedPlan.warnings) {
    Write-Warning $warning
}
Write-Output ''
Write-Output "Mode: $(if ($generatedPlan.mode -ceq 'system') { 'System-only (no user session)' } else { 'user session with Copilot CLI' })"
if ($generatedPlan.copilotCli) {
    Write-Output "Copilot CLI: $($generatedPlan.copilotCli.version) (SHA-256 $($generatedPlan.copilotCli.sha256))"
}
else {
    Write-Output 'Copilot CLI: not used'
}
$visualStudio = $generatedPlan.visualStudio
if ($visualStudio -and $visualStudio.channel -ceq 'Release') {
    Write-Output "Visual Studio: $($visualStudio.channelId) $($visualStudio.edition) at $($visualStudio.installationPath), today $($visualStudio.channelDisplayVersion) (build $($visualStudio.channelBuild)); if an instance there already has everything: $($visualStudio.ifInstalled)"
    Write-Output "Bootstrapper: $($visualStudio.bootstrapperVersion), SHA-256 $($visualStudio.bootstrapperSha256), signed by $($visualStudio.bootstrapperSigner)"
    Write-Output "Components: $(@($visualStudio.components) -join ', '); languages: $(@($visualStudio.languagePacks) -join ', ')"
}
elseif ($visualStudio) {
    $resolved = if ($visualStudio.minimumVersionSource -ceq 'latest') { "latest $($visualStudio.channel) build, drop $($visualStudio.dropId)" } else { 'pinned' }
    Write-Output "Visual Studio: $($visualStudio.channelId) $($visualStudio.edition) at $($visualStudio.minimumVersion) or later ($resolved)"
    Write-Output "Components: $(@($visualStudio.components) -join ', ')"
}
else {
    Write-Output 'Visual Studio: not part of this run'
}
$playwright = $generatedPlan.playwright
$browser = if ($playwright.browser -ceq 'chromium') { "Playwright's bundled Chromium" } else { 'Edge' }
Write-Output "Playwright: $(if ($playwright.headless) { 'headless' } else { 'headed' }) $browser smoke test of $($playwright.smokeUrl)"
Write-Output "NuGet sources: $(@($playwright.nugetSources) -join ', ')"
foreach ($sdk in @($generatedPlan.dotnetSdks)) {
    Write-Output ".NET SDK: $($sdk.version) ($($sdk.requested) in channel $($sdk.channel); SHA-512 $($sdk.sha512))"
}
$windows = $generatedPlan.windows
if ($windows) {
    $zone = if ($windows.timeZone) { $windows.timeZone } else { 'unchanged' }
    Write-Output "Windows: display language $($windows.displayLanguage), formats $($windows.regionalFormat), system locale $($windows.systemLocale), time zone $zone"
}
if ($generatedPlan.hotReload) {
    Write-Output "Hot reload: dotnet watch test on port $($generatedPlan.hotReload.port) (HR_V1 -> HR_V2 in the same process)"
}
if ($generatedPlan.handoffSha256) {
    Write-Output "Handoff SHA-256: $($generatedPlan.handoffSha256)"
}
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
