# Dev Center System task (SYSTEM, session 0, Windows PowerShell 5.1).
# Installs a Windows language pack. Install-Language can take 15 minutes or more, longer
# than a customization task should run, so Action start runs it in a detached SYSTEM
# scheduled task and Action status reports its state. Safe to run again.
param(
    [Parameter(Mandatory = $true)][string] $Language,
    [Parameter(Mandatory = $true)][string] $Action
)
$ErrorActionPreference = 'Stop'
$base = 'C:\ProgramData\akadevmon'
$taskName = 'akadevmon-lang'
$directory = "$base\windows"
$log = "$directory\lang.log"
$inner = "$directory\lang-install.ps1"

if ($Language -cnotmatch '^[a-z]{2,3}-[A-Z]{2}$') { throw 'Language is not a language tag.' }
if (@('start', 'status') -cnotcontains $Action) { throw 'Action must be start or status.' }
Import-Module LanguagePackManagement

function Get-InstalledLanguageList {
    # As SYSTEM, Get-InstalledLanguage writes its whole list as one object; unroll it.
    Get-InstalledLanguage | ForEach-Object { $_ }
}

function Test-LanguageInstalled {
    foreach ($installed in @(Get-InstalledLanguageList)) {
        if ([string] $installed.LanguageId -ceq $Language -and @('', 'None') -notcontains [string] $installed.LanguagePacks) { return $true }
    }
    return $false
}

function Get-LogState {
    $state = ''
    if (-not (Test-Path -LiteralPath $log)) { return $state }
    $lines = @(Get-Content -LiteralPath $log -ErrorAction SilentlyContinue)
    foreach ($line in $lines) {
        if ($line.Contains(" START $Language")) { $state = 'started' }
        elseif ($line.Contains(' DONE')) { $state = 'done' }
        elseif ($line.Contains(' FAILED')) { $state = 'failed' }
    }
    return $state
}

$task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
$running = $task -and @('Running', 'Queued') -contains [string] $task.State
$logState = Get-LogState
if (Test-Path -LiteralPath $log) {
    Get-Content -LiteralPath $log -Tail 5 | ForEach-Object { "NOTE:$_" }
}

if ($Action -ceq 'status') {
    if ($running) {
        'LANG_STATE=running'
        return
    }
    if ($logState -ceq 'done') {
        if (Test-LanguageInstalled) { 'LANG_STATE=done' }
        else {
            $found = @(Get-InstalledLanguageList | ForEach-Object { "$($_.LanguageId) ($($_.LanguagePacks))" }) -join ', '
            "NOTE:Install-Language finished, but the $Language language pack is not installed. Installed: $found"
            'LANG_STATE=failed'
        }
    }
    elseif ($logState -ceq 'failed') { 'LANG_STATE=failed' }
    else { 'LANG_STATE=interrupted' }
    if ($task) { Unregister-ScheduledTask -TaskName $taskName -Confirm:$false }
    return
}

if (Test-LanguageInstalled) {
    'LANG_STATE=done'
    return
}
if ($running) {
    'LANG_STATE=running'
    return
}
New-Item -ItemType Directory -Force -Path $directory | Out-Null
$lines = @(
    '$ErrorActionPreference = ''Continue'''
    '$log = ''__LOG__'''
    'function Write-Note([string] $Text) { Add-Content -LiteralPath $log -Encoding UTF8 -Value ((Get-Date).ToUniversalTime().ToString(''o'') + '' '' + $Text) }'
    'Write-Note ''START __LANG__'''
    'try {'
    '    Import-Module LanguagePackManagement'
    '    Install-Language -Language ''__LANG__'' -ErrorAction Stop | Out-Null'
    '    Write-Note ''DONE'''
    '}'
    'catch {'
    '    Write-Note (''FAILED '' + $_.Exception.Message)'
    '}'
)
$text = ($lines -join "`r`n").Replace('__LOG__', $log).Replace('__LANG__', $Language)
[IO.File]::WriteAllText($inner, $text)
Remove-Item -LiteralPath $log -Force -ErrorAction SilentlyContinue
$taskAction = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$inner`""
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Hours 2) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
Register-ScheduledTask -TaskName $taskName -Action $taskAction -Principal $principal -Settings $settings -Force | Out-Null
Start-ScheduledTask -TaskName $taskName
'LANG_STATE=started'
