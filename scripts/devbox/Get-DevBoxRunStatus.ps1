# Dev Center System task (SYSTEM, session 0, Windows PowerShell 5.1).
# Reports the state of a run without changing anything.
param(
    [Parameter(Mandatory = $true)][string] $RunId
)
$ErrorActionPreference = 'Stop'
$base = 'C:\ProgramData\akadevmon'
$copilotTask = 'akadevmon-copilot'
if ($RunId -cnotmatch '^\d{8}-\d{6}-[0-9a-f]{4}$') { throw 'RunId is not a run ID.' }
$run = "$base\runs\$RunId"
$verify = "$base\verify\$RunId"

function Hide-Secret([string] $Text) {
    $Text = $Text -replace '(gh[opsu]_|github_pat_)[A-Za-z0-9_]+', '$1<redacted>'
    return $Text -replace '(?i)(bearer |sig=|access_token"?\s*[:=]\s*"?|authorization:\s*)[^\s&"]+', '$1<redacted>'
}

function Read-SmallText([string] $Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    $text = Get-Content -LiteralPath $Path -Raw -ErrorAction SilentlyContinue
    if ($null -eq $text) { return '' }
    return $text.Trim()
}

if (-not (Test-Path -LiteralPath $verify)) {
    'RUN_STATE=missing'
    return
}
$task = Get-ScheduledTask -TaskName $copilotTask -ErrorAction SilentlyContinue
$taskState = 'missing'
if ($task) {
    $taskState = [string] $task.State
    "TASK_RESULT=$((Get-ScheduledTaskInfo -TaskName $copilotTask).LastTaskResult)"
}
"TASK_STATE=$taskState"
$explorer = @(Get-CimInstance Win32_Process -Filter "Name='explorer.exe'")
if ($explorer.Count -gt 0) { 'SESSION=present' } else { 'SESSION=none' }
if (Test-Path -LiteralPath "$run\launcher.txt") {
    Get-Content -LiteralPath "$run\launcher.txt" | ForEach-Object { 'NOTE:' + (Hide-Secret $_) }
}
"VS_ATTEMPTS=$(@(Get-ChildItem -LiteralPath $verify -Filter 'vs-attempt-*.json' -ErrorAction SilentlyContinue).Count)"
if (Test-Path -LiteralPath "$run\copilot-stdout.txt") {
    Get-Content -LiteralPath "$run\copilot-stdout.txt" -Tail 15 -ErrorAction SilentlyContinue |
        ForEach-Object { $line = Hide-Secret $_; if ($line.Length -gt 300) { $line = $line.Substring(0, 300) }; 'OUT:' + $line }
}
$exit = Read-SmallText "$run\copilot.exit"
if ($exit) { "COPILOT_EXIT=$exit" }
if (Test-Path -LiteralPath "$run\result.json") { 'RESULT_JSON=present' }

if ($exit) { 'RUN_STATE=finished' }
elseif ($taskState -eq 'Running') { 'RUN_STATE=running' }
else { 'RUN_STATE=stopped' }
