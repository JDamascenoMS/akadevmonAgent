$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$setup = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\setup.exe"
function Snap([string]$tag) {
  $i = (& $vswhere -all -prerelease -products * -include packages -format json | ConvertFrom-Json) | Select-Object -First 1
  $sdk = @($i.packages | Where-Object { $_.id -match '^Microsoft\.VisualStudio\.Component\.Windows1[01]SDK' } | ForEach-Object { $_.id }) -join ','
  $langs = @($i.packages | Where-Object { $_.language -and $_.language -ne 'neutral' } | ForEach-Object { $_.language } | Sort-Object -Unique) -join ','
  Note "$tag version=$($i.installationVersion) channel=$($i.channelId) complete=$($i.isComplete) sdkComponents=[$sdk] packageLanguages=[$langs]"
  $i
}
$i = Snap 'before'
$cat = Get-ChildItem "C:\ProgramData\Microsoft\VisualStudio\Packages\_Instances\$($i.instanceId)" -Filter catalog.json -ErrorAction SilentlyContinue | Select-Object -First 1
$avail = @()
if ($cat) { $avail = @(((Get-Content $cat.FullName -Raw | ConvertFrom-Json).packages | Where-Object { $_.id -match '^Microsoft\.VisualStudio\.Component\.Windows11SDK\.\d+$' -and $_.type -eq 'Component' }).id | Sort-Object { [int]($_ -replace '\D', '') }) }
Note "catalog=$([bool]$cat) available Windows11SDK components=[$($avail -join ',')]"
$installed = @($i.packages.id)
$add = $avail | Where-Object { $_ -notin $installed } | Select-Object -Last 1
if (-not $add) { $add = '__FALLBACK__' }
Note "will add component=$add lang=__LANG__"
$start = Get-Date
$sw = [Diagnostics.Stopwatch]::StartNew()
$p = Start-Process -FilePath $setup -ArgumentList 'modify', '--installPath', "`"$($i.installationPath)`"", '--add', $add, '--addProductLang', '__LANG__', '--quiet', '--norestart' -PassThru
if (-not $p.WaitForExit(2700000)) { Note 'setup still running after 45 min, leaving it'; return }
Note "setup modify exit=$($p.ExitCode) s=$([int]$sw.Elapsed.TotalSeconds)"
$logs = Get-ChildItem $env:TEMP, 'C:\Windows\Temp' -Filter 'dd_*.log' -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -ge $start } | Sort-Object LastWriteTime
foreach ($l in $logs) {
  Note "log $($l.Name) bytes=$($l.Length)"
  Get-Content $l.FullName -ErrorAction SilentlyContinue | Where-Object { $_ -match 'UI is required|AADSTS|401|403|Unauthorized|interaction|sign.?in|Error|Exception|exit code|ExitCode' } | Select-Object -Last 6 | ForEach-Object { Note ('  ' + ($_ -replace '\s+', ' ').Substring(0, [Math]::Min(220, ($_ -replace '\s+', ' ').Length))) }
}
$j = Snap 'after'
$hasAdd = @($j.packages.id) -contains $add
$hasLang = @($j.packages | Where-Object { $_.language -eq '__LANG__' }).Count -gt 0
Note "RESULT sys_vs_modify=$(if ($p.ExitCode -in 0, 3010 -and $hasAdd -and $hasLang) { 'PASS' } else { 'FAIL' }) component=$hasAdd lang=$hasLang"
