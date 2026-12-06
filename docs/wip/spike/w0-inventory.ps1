$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
$script:n = 0
function Out-Line([string]$t) { $script:n++; 'L{0:d5}: {1}' -f $script:n, $t }

Out-Line '== os'
$os = Get-CimInstance Win32_OperatingSystem
$cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
Out-Line "caption=$($os.Caption) version=$($os.Version) displayVersion=$($cv.DisplayVersion) ubr=$($cv.UBR) arch=$($os.OSArchitecture)"
Out-Line "osLanguage=$($os.OSLanguage) mui=$($os.MUILanguages -join ',') locale=$($os.Locale)"
Out-Line "systemLocale=$((Get-WinSystemLocale).Name) timeZone=$((Get-TimeZone).Id)"
try { Out-Line "systemPreferredUI=$((Get-SystemPreferredUILanguage) -join ',')" } catch { Out-Line "systemPreferredUI=error $($_.Exception.Message)" }
Out-Line "installLanguageCmd=$([bool](Get-Command Install-Language -ErrorAction SilentlyContinue))"
try { Get-InstalledLanguage -ErrorAction Stop | ForEach-Object { Out-Line "installedLanguage=$($_.LanguageId) features=$($_.LanguagePacks)" } } catch { Out-Line "Get-InstalledLanguage error: $($_.Exception.Message)" }

Out-Line '== sessions'
(query session 2>&1) | ForEach-Object { Out-Line "$_" }

Out-Line '== visual studio'
$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
if (Test-Path $vswhere) {
  $vs = & $vswhere -all -prerelease -products * -format json | ConvertFrom-Json
  foreach ($i in $vs) { Out-Line "vs channel=$($i.channelId) version=$($i.installationVersion) product=$($i.productId) complete=$($i.isComplete) launchable=$($i.isLaunchable) path=$($i.installationPath)" }
  if (-not $vs) { Out-Line 'vs none' }
  $inst = Get-Item "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\setup.exe" -ErrorAction SilentlyContinue
  if ($inst) { Out-Line "installer=$($inst.VersionInfo.ProductVersion)" }
} else { Out-Line 'vswhere missing' }

Out-Line '== dotnet'
$dn = 'C:\Program Files\dotnet\dotnet.exe'
if (Test-Path $dn) { & $dn --list-sdks 2>&1 | ForEach-Object { Out-Line "sdk $_" } } else { Out-Line 'dotnet missing' }

Out-Line '== tools'
foreach ($p in @("${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe", "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe", "$env:ProgramFiles\Git\cmd\git.exe", "$env:ProgramFiles\PowerShell\7\pwsh.exe", "$env:ProgramFiles\Microsoft SDKs\Azure\CLI2\wbin\az.cmd")) {
  $f = Get-Item $p -ErrorAction SilentlyContinue
  if ($f) { Out-Line "$($f.Name) $($f.VersionInfo.ProductVersion)" }
}
Out-Line "freeC_GB=$([int]((Get-PSDrive C).Free / 1GB)) cpus=$([Environment]::ProcessorCount) memGB=$([int]($os.TotalVisibleMemorySize / 1MB))"
Out-Line 'PROBE_END'
