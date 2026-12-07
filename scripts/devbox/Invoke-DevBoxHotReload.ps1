# Dev Center System task (SYSTEM, Windows PowerShell 5.1). Hot reload test: runs `dotnet watch`
# on a minimal ASP.NET Core app whose endpoint returns "<marker> pid=<pid> started=<utc>", edits
# the marker from HR_V1 to HR_V2, and records whether the change was applied in the same process.
# Stops the whole process tree afterwards. The host judges the result from hotreload.json.
param(
    [Parameter(Mandatory = $true)][string] $RunId,
    [Parameter(Mandatory = $true)][string] $Port,
    [Parameter(Mandatory = $true)][string] $NugetSha256
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$base = 'C:\ProgramData\akadevmon'
if ($RunId -cnotmatch '^\d{8}-\d{6}-[0-9a-f]{4}$') { throw 'RunId is not a run ID.' }
if ($Port -cnotmatch '^[0-9]{4,5}$' -or [int] $Port -lt 1024 -or [int] $Port -gt 65535) { throw 'Port is not allowed.' }
if ($NugetSha256 -cnotmatch '^[0-9a-f]{64}$') { throw 'NugetSha256 is not a SHA-256.' }
$run = "$base\runs\$RunId"
$verify = "$base\verify\$RunId"
$app = "$run\hotreload"
$url = "http://127.0.0.1:$Port"
$out = "$app\watch-output.txt"
if (-not (Test-Path -LiteralPath "$verify\run-info.json")) { throw "Run $RunId has not run its smoke test." }
if (Test-Path -LiteralPath $app) { throw "Run $RunId has already run the hot reload test." }
if (Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue) { throw "Port $Port is in use." }
$nuget = "$run\smoke\nuget.config"
if ((Get-FileHash -LiteralPath $nuget -Algorithm SHA256).Hash.ToLowerInvariant() -cne $NugetSha256) { throw 'smoke/nuget.config does not match the approved plan.' }
$dotnet = 'C:\Program Files\dotnet\dotnet.exe'
if (-not (Test-Path -LiteralPath $dotnet)) { throw "$dotnet is missing." }

if (-not $env:TEMP -or -not (Test-Path -LiteralPath $env:TEMP -PathType Container)) {
    New-Item -ItemType Directory -Force -Path "$run\tmp" | Out-Null
    $env:TEMP = "$run\tmp"
    $env:TMP = "$run\tmp"
}
$env:DOTNET_CLI_UI_LANGUAGE = 'en'
$env:DOTNET_NOLOGO = '1'
$env:DOTNET_CLI_TELEMETRY_OPTOUT = '1'
$env:DOTNET_WATCH_SUPPRESS_EMOJIS = '1'
$env:DOTNET_WATCH_SUPPRESS_LAUNCH_BROWSER = '1'
$env:ASPNETCORE_URLS = $url
Set-Item -Path 'env:Logging__LogLevel__Microsoft.AspNetCore' -Value 'Warning'

function Write-Utf8([string] $Path, [string] $Text) { [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding($false))) }
function Get-Page {
    try { $text = (Invoke-WebRequest -Uri "$url/" -UseBasicParsing -TimeoutSec 5).Content.Trim() } catch { return $null }
    if ($text -cmatch '^(HR_V\d) pid=(\d+) started=(\S+)$') {
        $process = Get-Process -Id ([int] $Matches[2]) -ErrorAction SilentlyContinue
        $processStart = if ($process) { $process.StartTime.ToUniversalTime().ToString('o') } else { $null }
        return [ordered]@{ marker = $Matches[1]; pid = [int] $Matches[2]; started = $Matches[3]; processStart = $processStart }
    }
    return $null
}
function Get-Tree([int] $Root) {
    $all = @(Get-CimInstance Win32_Process)
    $ids = New-Object 'Collections.Generic.List[int]'
    $ids.Add($Root)
    for ($i = 0; $i -lt $ids.Count; $i++) {
        foreach ($process in $all) { if ($process.ParentProcessId -eq $ids[$i] -and -not $ids.Contains([int] $process.ProcessId)) { $ids.Add([int] $process.ProcessId) } }
    }
    return @($all | Where-Object { $ids.Contains([int] $_.ProcessId) } | ForEach-Object { "$($_.ProcessId):$($_.Name)" })
}
function Get-BuildProcess { @(Get-CimInstance Win32_Process | Where-Object { $_.Name -match '^(dotnet|VBCSCompiler|MSBuild|hr)\.exe$' } | ForEach-Object { [int] $_.ProcessId }) }

New-Item -ItemType Directory -Force -Path $app | Out-Null
Copy-Item -LiteralPath $nuget -Destination "$app\nuget.config"
Push-Location -LiteralPath $app
try { $sdk = ((& $dotnet --version 2>&1 | Select-Object -First 1) -join '').Trim() } finally { Pop-Location }
if ($sdk -cmatch '^(\d+)\.\d+\.\d+') { $tfm = "net$($Matches[1]).0" } else { throw "dotnet --version printed '$sdk'." }
"HR_SDK=$sdk"
Write-Utf8 "$app\hr.csproj" "<Project Sdk=""Microsoft.NET.Sdk.Web"">`n  <PropertyGroup>`n    <TargetFramework>$tfm</TargetFramework>`n    <ImplicitUsings>enable</ImplicitUsings>`n  </PropertyGroup>`n</Project>`n"
Write-Utf8 "$app\Program.cs" "var app = WebApplication.CreateBuilder(args).Build();`nvar started = DateTime.UtcNow.ToString(""O"");`napp.MapGet(""/"", () => `$""{Marker.Value()} pid={Environment.ProcessId} started={started}"");`napp.Run();`n"
Write-Utf8 "$app\Marker.cs" "static class Marker`n{`n    public static string Value() => ""HR_V1"";`n}`n"

$result = [ordered]@{ schemaVersion = 1; runId = $RunId; sdk = $sdk; port = [int] $Port; before = $null; after = $null; readySeconds = $null; reloadSeconds = $null
    hotReloadLine = $null; restartLines = @(); watchExited = $false; tree = @(); alive = @(); portListening = $null; leftover = @()
}
$baseline = Get-BuildProcess
$clock = [Diagnostics.Stopwatch]::StartNew()
$watch = Start-Process -FilePath $dotnet -ArgumentList @('watch', '--non-interactive', '--no-launch-profile') -WorkingDirectory $app -NoNewWindow -PassThru `
    -RedirectStandardOutput $out -RedirectStandardError "$out.err"
$null = $watch.Handle
try {
    while ($clock.Elapsed.TotalSeconds -lt 420 -and -not $watch.HasExited -and -not $result.before) {
        $result.before = Get-Page
        if (-not $result.before) { Start-Sleep -Milliseconds 500 }
    }
    $result.readySeconds = [Math]::Round($clock.Elapsed.TotalSeconds, 1)
    if ($result.before) {
        $mark = @(Get-Content -LiteralPath $out, "$out.err" -ErrorAction SilentlyContinue).Count
        $clock.Restart()
        Write-Utf8 "$app\Marker.cs" "static class Marker`n{`n    public static string Value() => ""HR_V2"";`n}`n"
        while ($clock.Elapsed.TotalSeconds -lt 90 -and -not $watch.HasExited) {
            $page = Get-Page
            if ($page) { $result.after = $page }
            if ($page -and $page.marker -ceq 'HR_V2') { break }
            Start-Sleep -Milliseconds 250
        }
        $result.reloadSeconds = [Math]::Round($clock.Elapsed.TotalSeconds, 1)
        Start-Sleep -Seconds 2
        $new = @(Get-Content -LiteralPath $out, "$out.err" -ErrorAction SilentlyContinue | Select-Object -Skip $mark)
        $result.hotReloadLine = @($new | Where-Object { $_ -match 'changes applied|Hot reload.*succeeded|Hot reload of changes' } | ForEach-Object { $_.Trim() }) | Select-Object -First 1
        $result.restartLines = @($new | Where-Object { $_ -match 'Restart|Building|rude|Unable to apply|Started' } | ForEach-Object { $_.Trim() })
    }
}
finally {
    $result.watchExited = $watch.HasExited
    $result.tree = Get-Tree $watch.Id
    & taskkill.exe /PID $watch.Id /T /F 2>&1 | Out-Null
    Start-Sleep -Seconds 3
    $result.alive = @($result.tree | Where-Object { Get-Process -Id ([int] $_.Split(':')[0]) -ErrorAction SilentlyContinue })
    $left = @(Get-BuildProcess | Where-Object { $baseline -notcontains $_ })
    if ($left.Count -gt 0) {
        Push-Location -LiteralPath $app
        try { $null = & $dotnet build-server shutdown 2>&1 } finally { Pop-Location }
        Start-Sleep -Seconds 2
        $result.leftover = @($left | Where-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue })
    }
    $result.portListening = [bool] (Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue)
    [IO.File]::WriteAllText("$verify\hotreload.json", ([pscustomobject] $result | ConvertTo-Json -Depth 4))
}
if (-not $result.before) { Get-Content -LiteralPath $out, "$out.err" -Tail 15 -ErrorAction SilentlyContinue | ForEach-Object { "NOTE:$_" } }
"HR_BEFORE=$($result.before.marker) pid $($result.before.pid) ready $($result.readySeconds) s"
"HR_AFTER=$($result.after.marker) pid $($result.after.pid) after $($result.reloadSeconds) s"
"HR_CLEANUP=alive $($result.alive.Count), leftover $($result.leftover.Count), port listening $($result.portListening)"
'HR_DONE'
