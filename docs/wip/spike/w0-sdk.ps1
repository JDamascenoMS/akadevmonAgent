$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$script:n = 0
function Out-Line([string]$t) { $script:n++; 'L{0:d5}: {1}' -f $script:n, $t }

$ver = '__VER__'
$url = '__URL__'
$sha = '__SHA512__'
$dir = 'C:\ProgramData\akadevmon\sdk'
New-Item -ItemType Directory -Force $dir | Out-Null
$exe = Join-Path $dir "dotnet-sdk-$ver-win-x64.exe"
$dn = 'C:\Program Files\dotnet\dotnet.exe'

Out-Line '== before'
& $dn --list-sdks 2>&1 | ForEach-Object { Out-Line "sdk $_" }

$sw = [Diagnostics.Stopwatch]::StartNew()
try { Invoke-WebRequest -Uri $url -OutFile $exe -UseBasicParsing -ErrorAction Stop; Out-Line "download ok bytes=$((Get-Item $exe).Length) s=$([int]$sw.Elapsed.TotalSeconds)" }
catch { Out-Line "download failed: $($_.Exception.Message)"; Out-Line 'PROBE_END'; return }
$actual = (Get-FileHash $exe -Algorithm SHA512).Hash.ToLower()
if ($actual -ne $sha.ToLower()) { Out-Line "hash MISMATCH actual=$($actual.Substring(0,16))"; Remove-Item $exe -Force; Out-Line 'PROBE_END'; return }
Out-Line 'hash ok'

$log = Join-Path $dir "install-$ver.log"
$sw.Restart()
$p = Start-Process -FilePath $exe -ArgumentList '/install', '/quiet', '/norestart', '/log', "`"$log`"" -PassThru
$null = $p.Handle
$p.WaitForExit()
Out-Line "install exit=$($p.ExitCode) s=$([int]$sw.Elapsed.TotalSeconds)"
Remove-Item $exe -Force -ErrorAction SilentlyContinue

Out-Line '== after'
& $dn --list-sdks 2>&1 | ForEach-Object { Out-Line "sdk $_" }

Out-Line '== global.json pin'
$g = Join-Path $dir 'pin-test'
New-Item -ItemType Directory -Force $g | Out-Null
"{ `"sdk`": { `"version`": `"$ver`", `"rollForward`": `"disable`" } }" | Set-Content -Encoding ascii (Join-Path $g 'global.json')
Push-Location $g
$pinned = (& $dn --version 2>&1) -join ' '
Pop-Location
Out-Line "pinned dotnet --version=$pinned"
Push-Location 'C:\ProgramData'
$default = (& $dn --version 2>&1) -join ' '
Pop-Location
Out-Line "default dotnet --version=$default"
Out-Line ("RESULT sdk_pin=" + $(if ($pinned.Trim() -eq $ver) { 'PASS' } else { 'FAIL' }))
Out-Line 'PROBE_END'
