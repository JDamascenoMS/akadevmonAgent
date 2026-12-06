$env:DOTNET_CLI_TELEMETRY_OPTOUT = '1'; $env:DOTNET_NOLOGO = '1'; $env:DOTNET_SKIP_FIRST_TIME_EXPERIENCE = '1'
$smoke = Join-Path $dir 'smoke'
Set-Content -Encoding ascii (Join-Path $smoke 'global.json') '{ "sdk": { "version": "__VER__", "rollForward": "disable" } }'
Push-Location $smoke
Note ("dotnet --version (pinned)=" + (& dotnet --version 2>&1))
Note ("userprofile=" + $env:USERPROFILE + " localappdata=" + $env:LOCALAPPDATA)
$sw = [Diagnostics.Stopwatch]::StartNew()
$b = & dotnet build -c Release -nologo -v q 2>&1
Note ("build exit=$LASTEXITCODE s=" + [int]$sw.Elapsed.TotalSeconds + " tail=" + (($b | Select-Object -Last 4) -join ' | ' -replace '\s+', ' '))
$tfm = (& dotnet msbuild -getProperty:TargetFramework -nologo 2>&1 | Out-String).Trim()
$sdkv = (& dotnet msbuild -getProperty:NETCoreSdkVersion -nologo 2>&1 | Out-String).Trim()
Note "tfm=$tfm NETCoreSdkVersion=$sdkv"
Pop-Location
$exe = Get-ChildItem (Join-Path $smoke "bin\Release\$tfm") -Filter 'AkadevmonSmoke.exe' -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $exe) { Note 'RESULT sys_build=FAIL (no exe)'; return }
Note 'RESULT sys_build=PASS'
Add-Type -AssemblyName System.Drawing
foreach ($headless in '1', '0') {
  $mode = if ($headless -eq '1') { 'headless' } else { 'headed' }
  $out = Join-Path $dir "out-$mode"
  $env:AKADEVMON_HEADLESS = $headless
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $p = Start-Process -FilePath $exe.FullName -ArgumentList "`"$out`"", '__URL__' -NoNewWindow -PassThru -RedirectStandardOutput "$dir\$mode.stdout.txt" -RedirectStandardError "$dir\$mode.stderr.txt"
  if (-not $p.WaitForExit(300000)) { $p.Kill(); Note "$mode timeout after 300 s" }
  Note ("$mode exit=$($p.ExitCode) s=" + [int]$sw.Elapsed.TotalSeconds + ' out=' + ((Get-Content "$dir\$mode.stdout.txt" -ErrorAction SilentlyContinue) -join ' ') + ' err=' + (((Get-Content "$dir\$mode.stderr.txt" -ErrorAction SilentlyContinue) | Select-Object -First 3) -join ' '))
  if (Test-Path "$out\pw-result.json") { Note ("$mode result=" + ((Get-Content "$out\pw-result.json" -Raw) -replace '\s+', ' ')) }
  Get-ChildItem $out -File -ErrorAction SilentlyContinue | ForEach-Object { Note "$mode file $($_.Name) bytes=$($_.Length)" }
  $png = Join-Path $out 'pw-page.png'
  if (Test-Path $png) {
    $bmp = [Drawing.Bitmap]::FromFile($png); $lit = 0; $tot = 0; $colors = @{}
    for ($x = 0; $x -lt $bmp.Width; $x += [Math]::Max(1, [int]($bmp.Width / 64))) { for ($y = 0; $y -lt $bmp.Height; $y += [Math]::Max(1, [int]($bmp.Height / 64))) { $c = $bmp.GetPixel($x, $y); $tot++; if (($c.R + $c.G + $c.B) -gt 48) { $lit++ }; $colors[$c.ToArgb()] = 1 } }
    Note ("$mode png $($bmp.Width)x$($bmp.Height) lit=$([Math]::Round(100.0 * $lit / $tot, 1))% colors=$($colors.Count)"); $bmp.Dispose()
  }
  $ok = (Test-Path "$out\pw-result.json") -and $p.ExitCode -eq 0
  Note ("RESULT sys_playwright_$mode=" + $(if ($ok) { 'PASS' } else { 'FAIL' }))
}
