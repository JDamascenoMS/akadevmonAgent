#Requires -Version 7.4
[CmdletBinding(DefaultParameterSetName = 'Plan')]
param(
    [Parameter(Mandatory)]
    [string] $VmConfigPath,

    [Parameter(Mandatory)]
    [string] $TestConfigPath,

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
    [string] $EvidenceDirectory = (Join-Path (Get-Location).Path 'test-evidence'),

    [ValidateSet('Text', 'Json')]
    [string] $OutputFormat = 'Text'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'AzureDevVm.psm1') -Force

$vmConfig = Assert-Config -ConfigPath $VmConfigPath
$testConfig = Assert-TestRunConfig -ConfigPath $TestConfigPath
if (-not $Offline) {
    Invoke-VmTestRunPreflight -VmConfig $vmConfig
}
# A branch is resolved to its current commit on every run, so a new commit
# changes the plan hash and requires a new approval.
$source = Resolve-TestRunSource -TestConfig $testConfig -Offline:$Offline
$generatedPlan = New-VmTestRunPlan -VmConfig $vmConfig -TestConfig $testConfig -Source $source

if ($Apply) {
    $result = Invoke-VmTestRunPlan -Plan $generatedPlan -ExpectedPlanHash $ExpectedPlanHash -EvidenceDirectory $EvidenceDirectory
    $result | ConvertTo-Json -Depth 5
    # Infrastructure failures throw; the exit code only reports the test outcome.
    if ($result.status -ceq 'Passed') {
        exit 0
    }
    exit 1
}

if ($OutputFormat -eq 'Json') {
    $generatedPlan | ConvertTo-Json -Depth 10
    exit 0
}

Write-Output "Plan hash: $($generatedPlan.planHash)"
Write-Output "Target: $($generatedPlan.resourceId)"
if ($Offline) {
    Write-Warning 'Offline plan: Azure authentication, the VM state, permissions, the managed identity and the evidence container were not checked.'
}
foreach ($warning in $generatedPlan.warnings) {
    Write-Warning $warning
}
$run = $generatedPlan.testRun
Write-Output ''
$refText = if ($run.source.branch) { "branch $($run.source.branch) at commit $($run.source.commit)" } else { "commit $($run.source.commit)" }
Write-Output "Source: $($run.source.organization)/$($run.source.project)/$($run.source.repository), $refText"
Write-Output "Tests: $($run.test.projectPath) in $($run.test.browser), headed, as $($run.username), up to $($run.test.timeoutMinutes) minutes"
if ($run.test.filter) {
    Write-Output "Filter: $($run.test.filter)"
}
Write-Output "Evidence: https://$($run.evidence.storageAccount).blob.core.windows.net/$($run.evidence.container)/$($run.evidence.blobPrefix)<run-id>/evidence.zip"
Write-Output ''
foreach ($command in $generatedPlan.commands) {
    Write-Output "[$($command.step)]"
    Write-Output $command.command
    Write-Output ''
}
Write-Output 'Nothing was run. Apply requires this exact plan hash.'
