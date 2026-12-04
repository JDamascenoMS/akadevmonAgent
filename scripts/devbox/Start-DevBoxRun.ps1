# Dev Center System task (SYSTEM, session 0, Windows PowerShell 5.1).
# Checks the staged run inputs, hands the encrypted token to the run folder and
# starts Copilot CLI in the signed-in user's session through a scheduled task.
param(
    [Parameter(Mandatory = $true)][string] $RunId,
    [Parameter(Mandatory = $true)][string] $CliVersion,
    [Parameter(Mandatory = $true)][string] $ExpectedFiles,
    [Parameter(Mandatory = $true)][string] $BinHashes,
    [Parameter(Mandatory = $true)][string] $EncryptedToken,
    [Parameter(Mandatory = $true)][string] $VsChannel,
    [string] $VsEdition = '',
    [string] $VsComponents = '',
    [string] $VsIncludeRecommended = 'false',
    [string] $VsMaxAttempts = '0',
    [Parameter(Mandatory = $true)][string] $RunMinutes
)
$ErrorActionPreference = 'Stop'
$base = 'C:\ProgramData\akadevmon'
$copilotTask = 'akadevmon-copilot'

if ($RunId -cnotmatch '^\d{8}-\d{6}-[0-9a-f]{4}$') { throw 'RunId is not a run ID.' }
if ($CliVersion -cnotmatch '^\d{1,4}\.\d{1,4}\.\d{1,6}$') { throw 'CliVersion is not a version number.' }
if ($RunMinutes -cnotmatch '^\d{2,3}$' -or [int] $RunMinutes -lt 15 -or [int] $RunMinutes -gt 480) { throw 'RunMinutes must be 15 to 480.' }
if (@('none', 'int.main', 'IntPreview') -cnotcontains $VsChannel) { throw "VsChannel '$VsChannel' is not allowed." }
$components = @()
if ($VsChannel -cne 'none') {
    if (@('Enterprise', 'Professional', 'Community') -cnotcontains $VsEdition) { throw "VsEdition '$VsEdition' is not allowed." }
    $components = @($VsComponents.Split(',') | Where-Object { $_ })
    if ($components.Count -lt 1 -or $components.Count -gt 40) { throw 'VsComponents must list 1 to 40 IDs.' }
    foreach ($id in $components) {
        if ($id -cnotmatch '^Microsoft\.VisualStudio\.(Workload|Component|ComponentGroup)\.[A-Za-z0-9.]{1,120}$') { throw "Component ID '$id' is not allowed." }
    }
    if (@('true', 'false') -cnotcontains $VsIncludeRecommended) { throw 'VsIncludeRecommended must be true or false.' }
    if ($VsMaxAttempts -cnotmatch '^[1-5]$') { throw 'VsMaxAttempts must be 1 to 5.' }
}

function Invoke-NativeTool([string] $FilePath, [string[]] $ArgumentList) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = @(& $FilePath @ArgumentList 2>&1 | ForEach-Object { [string] $_ })
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previous
    }
    if ($code -ne 0) { throw "$FilePath exited with $code`: $($output -join ' ')" }
}

function Get-InteractiveUser {
    $owners = @()
    foreach ($process in @(Get-CimInstance Win32_Process -Filter "Name='explorer.exe'")) {
        $sid = (Invoke-CimMethod -InputObject $process -MethodName GetOwnerSid).Sid
        $owner = Invoke-CimMethod -InputObject $process -MethodName GetOwner
        if ($sid) { $owners += New-Object psobject -Property @{ Sid = $sid; User = "$($owner.Domain)\$($owner.User)"; Session = $process.SessionId } }
    }
    $distinct = @($owners | Sort-Object Sid -Unique)
    if ($distinct.Count -gt 1) { throw "More than one user is signed in: $(@($distinct | ForEach-Object { $_.User }) -join ', ')." }
    if ($distinct.Count -eq 0) { return $null }
    return $distinct[0]
}

function Get-FileSha256([string] $Path) {
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function ConvertFrom-HashList([string] $Text) {
    $map = @{}
    foreach ($pair in @($Text.Split(';') | Where-Object { $_ })) {
        $parts = $pair.Split('=')
        if ($parts.Count -ne 2 -or $parts[1] -cnotmatch '^[0-9a-f]{64}$') { throw "'$pair' is not name=sha256." }
        $map[$parts[0]] = $parts[1]
    }
    return $map
}

function Remove-RunKey {
    Remove-Item -LiteralPath "$base\keys\run.key", "$base\keys\run.pub.xml" -Force -ErrorAction SilentlyContinue
}

$user = Get-InteractiveUser
if (-not $user) {
    Remove-RunKey
    'NO_USER_SESSION'
    return
}
$bootstrap = Get-Content -LiteralPath "$base\state\bootstrap.json" -Raw | ConvertFrom-Json
if ($bootstrap.sid -cne $user.Sid) { throw "The signed-in user $($user.User) is not the user the box was bootstrapped for." }
if (-not (Test-Path -LiteralPath "$base\keys\run.key")) { throw 'The run key is missing; bootstrap the box again.' }
"USER=$($user.User)"
"SESSION=$($user.Session)"

$cliDirectory = "$base\copilot\$CliVersion"
$record = Get-Content -LiteralPath "$cliDirectory\install.json" -Raw | ConvertFrom-Json
if ($record.exeSha256 -cne (Get-FileSha256 "$cliDirectory\copilot.exe")) { throw 'copilot.exe does not match the hash recorded when it was installed.' }
$bin = ConvertFrom-HashList $BinHashes
foreach ($name in @('Invoke-VsElevated.ps1', 'Invoke-CopilotRun.ps1')) {
    if (-not $bin.ContainsKey($name) -or (Get-FileSha256 "$base\bin\$name") -cne $bin[$name]) { throw "bin\$name does not match the approved plan." }
}

$existing = Get-ScheduledTask -TaskName $copilotTask -ErrorAction SilentlyContinue
if ($existing -and $existing.State -eq 'Running') { throw 'A Copilot run is still in progress on this box.' }

$run = "$base\runs\$RunId"
$verify = "$base\verify\$RunId"
if (Test-Path -LiteralPath $verify) { throw "Run $RunId has already started." }
$expected = ConvertFrom-HashList $ExpectedFiles
$present = @(Get-ChildItem -LiteralPath $run -Recurse -File | ForEach-Object { $_.FullName.Substring($run.Length + 1).Replace('\', '/') })
if ($present.Count -ne $expected.Count) { throw "Run $RunId has $($present.Count) staged files; the plan has $($expected.Count)." }
foreach ($name in $present) {
    if (-not $expected.ContainsKey($name) -or (Get-FileSha256 (Join-Path $run $name.Replace('/', '\'))) -cne $expected[$name]) { throw "Staged file '$name' does not match the approved plan." }
}
'FILES_OK'

$cipher = [Convert]::FromBase64String($EncryptedToken)
if ($cipher.Length -ne 384) { throw 'The encrypted token is not an RSA-3072 block.' }
New-Item -ItemType Directory -Force -Path "$verify\system" | Out-Null
$runInfo = New-Object psobject -Property @{
    schemaVersion      = 1
    runId              = $RunId
    sid                = $user.Sid
    user               = $user.User
    cliVersion         = $CliVersion
    startedUtc         = (Get-Date).ToUniversalTime().ToString('o')
    channel            = $VsChannel
    edition            = $VsEdition
    components         = $components
    includeRecommended = ($VsIncludeRecommended -ceq 'true')
    maxAttempts        = [int] $VsMaxAttempts
    runMinutes         = [int] $RunMinutes
}
$runInfoJson = $runInfo | ConvertTo-Json -Depth 4
[IO.File]::WriteAllText("$verify\run-info.json", $runInfoJson)
[IO.File]::WriteAllText("$base\state\current-run.json", $runInfoJson)
Remove-Item -LiteralPath "$base\requests\vs-request.json", "$base\requests\vs-result.json" -Force -ErrorAction SilentlyContinue
[IO.File]::WriteAllText("$run\token.enc", $EncryptedToken)
Invoke-NativeTool icacls.exe @($run, '/grant', "*$($user.Sid):(OI)(CI)M")

$timeout = [int] $RunMinutes
$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$base\bin\Invoke-CopilotRun.ps1`" -RunId $RunId -CliVersion $CliVersion -TimeoutMinutes $timeout"
$principal = New-ScheduledTaskPrincipal -UserId $user.User -LogonType Interactive -RunLevel Limited
$settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes ($timeout + 10)) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
Register-ScheduledTask -TaskName $copilotTask -Action $action -Principal $principal -Settings $settings -Force | Out-Null
Start-ScheduledTask -TaskName $copilotTask

# The launcher deletes token.enc once it has decrypted the token.
$consumed = $false
for ($second = 0; $second -lt 120 -and -not $consumed; $second += 5) {
    Start-Sleep -Seconds 5
    $consumed = -not (Test-Path -LiteralPath "$run\token.enc")
}
Remove-RunKey
if (-not $consumed) {
    Remove-Item -LiteralPath "$run\token.enc" -Force -ErrorAction SilentlyContinue
    $info = Get-ScheduledTaskInfo -TaskName $copilotTask
    throw "The Copilot task did not pick up the token within 2 minutes (state $((Get-ScheduledTask -TaskName $copilotTask).State), last result $($info.LastTaskResult))."
}
if (Test-Path -LiteralPath "$run\launcher.txt") {
    Get-Content -LiteralPath "$run\launcher.txt" | ForEach-Object { "NOTE:$_" }
}
'LAUNCH_OK'
