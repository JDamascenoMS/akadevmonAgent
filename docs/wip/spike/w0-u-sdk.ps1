param([string]$Result, [string]$Done)
# User session: test 0.3 part 2 - list SDKs and build a console app pinned by global.json.
$ErrorActionPreference = 'Continue'
function W([string]$t) { Add-Content -Encoding utf8 $Result $t }
try {
  $ver = '__VER__'
  $env:DOTNET_NOLOGO = '1'; $env:DOTNET_CLI_TELEMETRY_OPTOUT = '1'; $env:DOTNET_SKIP_FIRST_TIME_EXPERIENCE = '1'
  W "identity=$([Security.Principal.WindowsIdentity]::GetCurrent().Name)"
  & dotnet --list-sdks 2>&1 | ForEach-Object { W "sdk $_" }
  $d = Join-Path $env:TEMP "akadevmon-pin-$ver"
  Remove-Item -Recurse -Force $d -ErrorAction SilentlyContinue
  New-Item -ItemType Directory -Force $d | Out-Null
  Push-Location $d
  "{ `"sdk`": { `"version`": `"$ver`", `"rollForward`": `"disable`" } }" | Set-Content -Encoding ascii global.json
  W "pinned --version=$((& dotnet --version 2>&1) -join ' ')"
  & dotnet new console -n app -o app 2>&1 | Select-Object -Last 1 | ForEach-Object { W "new: $_" }
  $b = & dotnet build app 2>&1
  $buildExit = $LASTEXITCODE
  W "build exit=$buildExit"
  $b | Select-Object -Last 4 | ForEach-Object { W "  $_" }
  $sdkUsed = ((& dotnet msbuild app -getProperty:NETCoreSdkVersion 2>&1) -join '').Trim()
  W "sdkPathInBuildOutput=$sdkUsed"
  $run = & dotnet run --project app --no-build 2>&1
  W "run: $run"
  Pop-Location
  W ("RESULT sdk_user_build=" + $(if ($buildExit -eq 0 -and $sdkUsed -eq $ver) { 'PASS' } else { 'FAIL' }))
} catch { W "error: $($_.Exception.Message)" }
finally { Set-Content $Done 'x' }
