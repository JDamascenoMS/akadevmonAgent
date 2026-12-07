# Dev Center System task (SYSTEM, session 0, Windows PowerShell 5.1).
# System-only run: checks the staged smoke project, builds it, installs Playwright's
# bundled Chromium and runs the smoke test as SYSTEM. Needs no user session; Edge
# (channel msedge) exits with code 1002 as SYSTEM, so it is never used here.
param(
    [Parameter(Mandatory = $true)][string] $RunId,
    [Parameter(Mandatory = $true)][string] $ExpectedFiles,
    [Parameter(Mandatory = $true)][string] $UrlBase64,
    [Parameter(Mandatory = $true)][string] $Headless
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$base = 'C:\ProgramData\akadevmon'
$stepSeconds = 600

if ($RunId -cnotmatch '^\d{8}-\d{6}-[0-9a-f]{4}$') { throw 'RunId is not a run ID.' }
if (@('true', 'false') -cnotcontains $Headless) { throw 'Headless must be true or false.' }
$url = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($UrlBase64))
if ($url -cnotmatch '^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[A-Za-z0-9._~%/?=&+-]*)?$') { throw 'The smoke URL is not an allowed https URL.' }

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

# Start-Process returns a null ExitCode in Windows PowerShell 5.1 unless Handle is read first.
# Prints notes for the host; the exit code is left in $script:stepExit.
function Invoke-LoggedStep([string] $FilePath, [string[]] $Arguments, [string] $WorkingDirectory, [string] $LogName) {
    $log = Join-Path $run $LogName
    $process = Start-Process -FilePath $FilePath -ArgumentList $Arguments -WorkingDirectory $WorkingDirectory -NoNewWindow -PassThru `
        -RedirectStandardOutput $log -RedirectStandardError "$log.err"
    $null = $process.Handle
    if (-not $process.WaitForExit($stepSeconds * 1000)) {
        & taskkill.exe /PID $process.Id /T /F 2>&1 | Out-Null
        "STEP_TIMEOUT=$LogName"
        $script:stepExit = -1
        return
    }
    $script:stepExit = $process.ExitCode
    if ($script:stepExit -ne 0) {
        foreach ($file in @($log, "$log.err")) {
            Get-Content -LiteralPath $file -Tail 12 -ErrorAction SilentlyContinue | ForEach-Object { "NOTE:$_" }
        }
    }
}

$run = "$base\runs\$RunId"
$verify = "$base\verify\$RunId"
if (Test-Path -LiteralPath "$verify\run-info.json") { throw "Run $RunId has already started." }
$expected = ConvertFrom-HashList $ExpectedFiles
$present = @(Get-ChildItem -LiteralPath $run -Recurse -File | ForEach-Object { $_.FullName.Substring($run.Length + 1).Replace('\', '/') })
if ($present.Count -ne $expected.Count) { throw "Run $RunId has $($present.Count) staged files; the plan has $($expected.Count)." }
foreach ($name in $present) {
    if (-not $expected.ContainsKey($name) -or (Get-FileSha256 (Join-Path $run $name.Replace('/', '\'))) -cne $expected[$name]) { throw "Staged file '$name' does not match the approved plan." }
}
'FILES_OK'

New-Item -ItemType Directory -Force -Path "$verify\system" | Out-Null
$runInfo = New-Object psobject -Property @{
    schemaVersion = 1
    runId         = $RunId
    mode          = 'system'
    sid           = ''
    startedUtc    = (Get-Date).ToUniversalTime().ToString('o')
    channel       = 'none'
    headless      = ($Headless -ceq 'true')
}
[IO.File]::WriteAllText("$verify\run-info.json", ($runInfo | ConvertTo-Json))

# SYSTEM's profile temp folder may not exist on a Dev Box.
if (-not $env:TEMP -or -not (Test-Path -LiteralPath $env:TEMP -PathType Container)) {
    New-Item -ItemType Directory -Force -Path "$run\tmp" | Out-Null
    $env:TEMP = "$run\tmp"
    $env:TMP = "$run\tmp"
    'TEMP=run'
}
$env:DOTNET_CLI_TELEMETRY_OPTOUT = '1'
$env:DOTNET_NOLOGO = '1'
$env:AKADEVMON_CHANNEL = 'chromium'
$env:AKADEVMON_HEADLESS = if ($Headless -ceq 'true') { '1' } else { '0' }
$dotnet = 'C:\Program Files\dotnet\dotnet.exe'
if (-not (Test-Path -LiteralPath $dotnet)) { $dotnet = 'dotnet.exe' }

$smoke = "$run\smoke"
$result = [ordered]@{ schemaVersion = 1; runId = $RunId; dotnetVersion = $null; buildExit = $null; installExit = $null; smokeExit = $null; finishedUtc = $null }
# Inside the smoke folder, so a global.json pin applies.
Push-Location -LiteralPath $smoke
try {
    $result.dotnetVersion = ((& $dotnet --version 2>&1 | Select-Object -First 1) -join '').Trim()
}
finally {
    Pop-Location
}
"DOTNET_VERSION=$($result.dotnetVersion)"

Invoke-LoggedStep $dotnet @('build', '-c', 'Release', '-nologo', '-v', 'q') $smoke 'build-output.txt'
$result.buildExit = $script:stepExit
"BUILD_EXIT=$($result.buildExit)"
$exe = $null
if ($result.buildExit -eq 0) {
    $exe = Get-ChildItem -LiteralPath "$smoke\bin\Release" -Filter 'AkadevmonSmoke.exe' -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $exe) { 'NOTE:AkadevmonSmoke.exe was not built.' }
}
if ($exe) {
    Invoke-LoggedStep $exe.FullName @('install', 'chromium') $run 'install-output.txt'
    $result.installExit = $script:stepExit
    "INSTALL_EXIT=$($result.installExit)"
}
if ($result.installExit -eq 0) {
    New-Item -ItemType Directory -Force -Path "$run\pw" | Out-Null
    Invoke-LoggedStep $exe.FullName @("$run\pw", $url) $run 'smoke-output.txt'
    $result.smokeExit = $script:stepExit
}
$result.finishedUtc = (Get-Date).ToUniversalTime().ToString('o')
[IO.File]::WriteAllText("$verify\smoke.json", ([pscustomobject] $result | ConvertTo-Json))
"SMOKE_EXIT=$($result.smokeExit)"
'SMOKE_DONE'
