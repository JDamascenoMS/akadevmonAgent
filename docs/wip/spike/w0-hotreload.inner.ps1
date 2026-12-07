# Detached SYSTEM task body for New-DetachedProbe.ps1: `dotnet watch` hot reload of a minimal ASP.NET Core app.
# The endpoint returns "<marker> pid=<pid> started=<utc>". Pass = the marker changes from HR_V1 to HR_V2 after a
# source edit while the app keeps the same PID and start time (applied in place, no rebuild/restart).
# Placeholders: __SDK__ (pinned through global.json), __PORT__, __FEED__ (the only NuGet source).
$ProgressPreference = 'SilentlyContinue'
$sdk = '__SDK__'
$port = [int]'__PORT__'
$feed = '__FEED__'
$dotnet = Join-Path $env:ProgramFiles 'dotnet\dotnet.exe'
$app = Join-Path $PSScriptRoot 'app'
$url = "http://127.0.0.1:$port"
$watchOut = Join-Path $PSScriptRoot 'watch.out.txt'
$watchErr = Join-Path $PSScriptRoot 'watch.err.txt'

function Get-Page {
  try { (Invoke-WebRequest -Uri "$url/" -UseBasicParsing -TimeoutSec 5).Content.Trim() } catch { $null }
}
function Read-Page([string]$page) {
  if ($page -match '^(HR_V\d+) pid=(\d+) started=(\S+)$') { [pscustomobject]@{ Marker = $Matches[1]; Pid = [int]$Matches[2]; Started = $Matches[3] } }
}
function Get-Tree([int]$root) {
  $procs = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)
  $ids = New-Object 'System.Collections.Generic.List[int]'; $ids.Add($root)
  for ($i = 0; $i -lt $ids.Count; $i++) {
    foreach ($p in $procs) { if ($p.ParentProcessId -eq $ids[$i] -and -not $ids.Contains([int]$p.ProcessId)) { $ids.Add([int]$p.ProcessId) } }
  }
  @($procs | Where-Object { $ids.Contains([int]$_.ProcessId) })
}
function Get-BuildProcs { @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^(dotnet|VBCSCompiler|MSBuild|hr)\.exe$' }) }
function Note-Lines([string]$tag, [string[]]$lines, [int]$max) {
  @($lines | Where-Object { $_.Trim() }) | Select-Object -First $max | ForEach-Object { $s = $_.Trim() -replace '\s+', ' '; Note ("$tag " + $s.Substring(0, [Math]::Min(220, $s.Length))) }
}
function Save-Shot([string]$name) {
  $root = Join-Path $env:LOCALAPPDATA 'ms-playwright'
  # Windows PowerShell 5.1 recurses the parent when the -Recurse path doesn't exist, so check first.
  $chrome = if (Test-Path $root) { Get-ChildItem $root -Filter chrome.exe -Recurse -Depth 3 -ErrorAction SilentlyContinue | Select-Object -First 1 }
  if (-not $chrome) { Note "shot $name skipped: no bundled Chromium under $root"; return }
  $png = Join-Path $PSScriptRoot "$name.png"
  $profileDir = Join-Path $PSScriptRoot "chrome-$name"
  $chromeArgs = @('--headless', '--no-sandbox', '--disable-gpu', '--hide-scrollbars', "--user-data-dir=`"$profileDir`"", '--window-size=900,200', "--screenshot=`"$png`"", "$url/")
  $p = Start-Process -FilePath $chrome.FullName -ArgumentList $chromeArgs -PassThru -WindowStyle Hidden
  if (-not $p.WaitForExit(60000)) { & taskkill.exe /PID $p.Id /T /F 2>&1 | Out-Null; Note "shot $name timed out"; return }
  Note "shot $name chrome=$($chrome.Directory.Parent.Name) bytes=$((Get-Item $png -ErrorAction SilentlyContinue).Length)"
}

function Main {
  $total = [Diagnostics.Stopwatch]::StartNew()
  if (-not (Test-Path $dotnet)) { Note "RESULT hotreload=FAIL no $dotnet"; return }
  if (Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue) { Note "RESULT hotreload=FAIL port $port is in use"; return }

  $env:DOTNET_CLI_UI_LANGUAGE = 'en'
  $env:DOTNET_NOLOGO = '1'
  $env:DOTNET_CLI_TELEMETRY_OPTOUT = '1'
  $env:DOTNET_WATCH_SUPPRESS_EMOJIS = '1'
  $env:DOTNET_WATCH_SUPPRESS_LAUNCH_BROWSER = '1'
  $env:ASPNETCORE_URLS = $url
  Set-Item 'env:Logging__LogLevel__Microsoft.AspNetCore' 'Warning'

  $tfm = 'net' + $sdk.Split('.')[0] + '.0'
  New-Item -ItemType Directory -Force $app | Out-Null
  $utf8 = New-Object Text.UTF8Encoding($false)
  [IO.File]::WriteAllText((Join-Path $app 'global.json'), "{`n  ""sdk"": {`n    ""version"": ""$sdk"",`n    ""rollForward"": ""disable""`n  }`n}`n", $utf8)
  [IO.File]::WriteAllText((Join-Path $app 'nuget.config'), "<?xml version=""1.0"" encoding=""utf-8""?>`n<configuration>`n  <packageSources>`n    <clear />`n    <add key=""feed"" value=""$feed"" />`n  </packageSources>`n</configuration>`n", $utf8)
  [IO.File]::WriteAllText((Join-Path $app 'hr.csproj'), "<Project Sdk=""Microsoft.NET.Sdk.Web"">`n  <PropertyGroup>`n    <TargetFramework>$tfm</TargetFramework>`n    <ImplicitUsings>enable</ImplicitUsings>`n    <Nullable>enable</Nullable>`n  </PropertyGroup>`n</Project>`n", $utf8)
  [IO.File]::WriteAllText((Join-Path $app 'Program.cs'), "var app = WebApplication.CreateBuilder(args).Build();`nvar started = DateTime.UtcNow.ToString(""O"");`napp.MapGet(""/"", () => `$""{Marker.Value()} pid={Environment.ProcessId} started={started}"");`napp.Run();`n", $utf8)
  $markerFile = Join-Path $app 'Marker.cs'
  [IO.File]::WriteAllText($markerFile, "static class Marker`n{`n    public static string Value() => ""HR_V1"";`n}`n", $utf8)

  Push-Location $app
  $ver = & $dotnet --version 2>&1 | Out-String
  Pop-Location
  Note "identity=$([Security.Principal.WindowsIdentity]::GetCurrent().Name) sdk=$($ver.Trim()) tfm=$tfm culture=$((Get-Culture).Name) uiCulture=$((Get-UICulture).Name) url=$url"
  if ($ver.Trim() -ne $sdk) { Note "RESULT hotreload=FAIL global.json selected '$($ver.Trim())', not $sdk"; return }

  $baseline = @(Get-BuildProcs | ForEach-Object { [int]$_.ProcessId })
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $watch = Start-Process -FilePath $dotnet -ArgumentList @('watch', '--non-interactive', '--no-launch-profile') -WorkingDirectory $app -RedirectStandardOutput $watchOut -RedirectStandardError $watchErr -NoNewWindow -PassThru
  $null = $watch.Handle
  Note "watch started pid=$($watch.Id)"

  $v1 = $null
  while ($sw.Elapsed.TotalSeconds -lt 420) {
    if ($watch.HasExited) { break }
    $v1 = Read-Page (Get-Page)
    if ($v1) { break }
    Start-Sleep -Milliseconds 500
  }
  $readyS = [Math]::Round($sw.Elapsed.TotalSeconds, 1)
  if (-not $v1) {
    Note "RESULT hotreload=FAIL app not ready after $readyS s (watch exited=$($watch.HasExited))"
    Note-Lines 'out' (Get-Content $watchOut -ErrorAction SilentlyContinue) 40
    Note-Lines 'err' (Get-Content $watchErr -ErrorAction SilentlyContinue) 20
    & taskkill.exe /PID $watch.Id /T /F 2>&1 | Out-Null
    return
  }
  $appProc = Get-Process -Id $v1.Pid -ErrorAction SilentlyContinue
  $t1 = @(Get-Tree $watch.Id)
  Note "before marker=$($v1.Marker) pid=$($v1.Pid) started=$($v1.Started) process=$($appProc.ProcessName) processStart=$($appProc.StartTime.ToUniversalTime().ToString('o')) readyS=$readyS"
  Note "before tree=[$(@($t1 | ForEach-Object { "$($_.ProcessId):$($_.Name)" }) -join ' ')] appInTree=$(@($t1 | Where-Object { $_.ProcessId -eq $v1.Pid }).Count -eq 1)"
  Note-Lines 'out' (Get-Content $watchOut -ErrorAction SilentlyContinue) 25
  Note-Lines 'err' (Get-Content $watchErr -ErrorAction SilentlyContinue) 15
  Save-Shot 'v1'

  $mark = @(Get-Content $watchOut -ErrorAction SilentlyContinue).Count
  $markErr = @(Get-Content $watchErr -ErrorAction SilentlyContinue).Count
  $editAt = (Get-Date).ToUniversalTime()
  $sw.Restart()
  [IO.File]::WriteAllText($markerFile, "static class Marker`n{`n    public static string Value() => ""HR_V2"";`n}`n", $utf8)
  Note "edit Marker.cs HR_V1 -> HR_V2 at $($editAt.ToString('HH:mm:ss.fff'))Z"

  $v2 = $null; $last = $null
  while ($sw.Elapsed.TotalSeconds -lt 90) {
    $last = Read-Page (Get-Page)
    if ($last -and $last.Marker -eq 'HR_V2') { $v2 = $last; break }
    Start-Sleep -Milliseconds 250
  }
  $reloadS = [Math]::Round($sw.Elapsed.TotalSeconds, 1)
  Start-Sleep 2
  $newOut = @(Get-Content $watchOut -ErrorAction SilentlyContinue | Select-Object -Skip $mark)
  $newErr = @(Get-Content $watchErr -ErrorAction SilentlyContinue | Select-Object -Skip $markErr)
  $appProc2 = if ($v2) { Get-Process -Id $v2.Pid -ErrorAction SilentlyContinue }
  Note "after marker=$($last.Marker) pid=$($last.Pid) started=$($last.Started) process=$($appProc2.ProcessName) processStart=$(if ($appProc2) { $appProc2.StartTime.ToUniversalTime().ToString('o') }) reloadS=$reloadS"
  Note-Lines 'out+' $newOut 15
  Note-Lines 'err+' $newErr 15
  # dotnet watch writes its own status lines to stderr.
  $hrLine = @($newErr + $newOut | Where-Object { $_ -match 'changes applied|Hot reload.*succeeded|Hot reload of changes' }) | Select-Object -First 1
  $restartLines = @($newErr + $newOut | Where-Object { $_ -match 'Restart|Building|rude|Unable to apply|Started' })
  $samePid = $v2 -and $v2.Pid -eq $v1.Pid
  $sameStart = $v2 -and $v2.Started -eq $v1.Started -and $appProc2 -and $appProc -and $appProc2.StartTime -eq $appProc.StartTime
  Note "check marker=$([bool]$v2) samePid=$samePid sameStart=$sameStart hotReloadLine=[$(if ($hrLine) { $hrLine.Trim() })] restartOrBuildLines=$($restartLines.Count)"
  if ($v2) { Save-Shot 'v2' }

  $t2 = @(Get-Tree $watch.Id)
  & taskkill.exe /PID $watch.Id /T /F 2>&1 | ForEach-Object { Note "taskkill $_" }
  Start-Sleep 3
  $alive = @($t2 | Where-Object { Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue })
  $listen = [bool](Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue)
  Note "cleanup tree=[$(@($t2 | ForEach-Object { "$($_.ProcessId):$($_.Name)" }) -join ' ')] alive=[$(@($alive | ForEach-Object { $_.ProcessId }) -join ' ')] portListening=$listen"
  $left = @(Get-BuildProcs | Where-Object { $baseline -notcontains [int]$_.ProcessId })
  Note "leftover build processes=[$(@($left | ForEach-Object { "$($_.ProcessId):$($_.Name)" }) -join ' ')]"
  if ($left.Count) {
    Push-Location $app
    $null = & $dotnet build-server shutdown 2>&1
    Pop-Location
    Start-Sleep 2
    $left2 = @($left | Where-Object { Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue })
    Note "after build-server shutdown alive=[$(@($left2 | ForEach-Object { "$($_.ProcessId):$($_.Name)" }) -join ' ')]"
  }
  $pass = $v2 -and $samePid -and $sameStart -and -not $alive.Count -and -not $listen
  Note "times readyS=$readyS reloadS=$reloadS totalS=$([int]$total.Elapsed.TotalSeconds)"
  Note "RESULT hotreload=$(if ($pass) { 'PASS' } else { 'FAIL' }) v1=$($v1.Marker)/$($v1.Pid) v2=$($last.Marker)/$($last.Pid)"
}
Main
