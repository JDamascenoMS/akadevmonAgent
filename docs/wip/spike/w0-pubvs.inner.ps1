# Detached SYSTEM task body for New-DetachedProbe.ps1: installs public Visual Studio as a NEW instance.
# The host pins the bootstrapper URL and SHA-256 after checking its Authenticode signature;
# the box downloads it, checks both again, and runs it with --quiet --wait --norestart.
# Never touches existing instances: refuses a non-empty install path or one used by an instance.
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }
$url = '__URL__'
$sha = '__SHA256__'
$installPath = '__PATH__'
$workload = '__WORKLOAD__'
$langs = '__LANGS__'
$authMode = '__AUTH__'
$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"

function Snap([string]$tag) {
  if (-not (Test-Path $vswhere)) { Note "$tag vswhere missing"; return @() }
  $all = @(& $vswhere -all -prerelease -products * -include packages -format json -utf8 | Out-String | ConvertFrom-Json | ForEach-Object { $_ })
  foreach ($i in $all) {
    $wl = @($i.packages | Where-Object { $_.type -eq 'Workload' } | ForEach-Object { $_.id }) -join ','
    $pl = @($i.packages | Where-Object { $_.language -and $_.language -ne 'neutral' } | ForEach-Object { $_.language } | Sort-Object -Unique) -join ','
    Note "$tag path=$($i.installationPath) channel=$($i.channelId) version=$($i.installationVersion) complete=$($i.isComplete) launchable=$($i.isLaunchable) state=$($i.state) workloads=[$wl] langs=[$pl]"
  }
  Note "$tag installer=$((Get-Item "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\setup.exe" -ErrorAction SilentlyContinue).VersionInfo.FileVersion)"
  $all
}

function Main {
  $before = @(Snap 'before')
  if (@($before | Where-Object { $_.installationPath -eq $installPath }).Count -or
      ((Test-Path $installPath) -and @(Get-ChildItem $installPath -Force -ErrorAction SilentlyContinue).Count)) {
    Note "RESULT pubvs=FAIL install path $installPath is in use"; return
  }
  $exe = Join-Path $PSScriptRoot 'vs_Enterprise.exe'
  $sw = [Diagnostics.Stopwatch]::StartNew()
  try { Invoke-WebRequest -Uri $url -OutFile $exe -UseBasicParsing -ErrorAction Stop }
  catch { Note "RESULT pubvs=FAIL download: $($_.Exception.Message)"; return }
  $actual = (Get-FileHash $exe -Algorithm SHA256).Hash.ToLower()
  Note "download bytes=$((Get-Item $exe).Length) s=$([int]$sw.Elapsed.TotalSeconds) sha256ok=$($actual -eq $sha)"
  if ($actual -ne $sha) { Note "RESULT pubvs=FAIL hash $actual"; return }
  $sig = Get-AuthenticodeSignature $exe
  Note "signature status=$($sig.Status) signer=$($sig.SignerCertificate.Subject)"
  if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') { Note 'RESULT pubvs=FAIL signature'; return }

  $arguments = @('--installPath', "`"$installPath`"", '--add', $workload)
  foreach ($l in $langs -split ',') { $arguments += @('--addProductLang', $l) }
  $arguments += @('--quiet', '--wait', '--norestart')
  if ($authMode -eq 'disable') { $env:VS_INSTALLER_AUTH = 'disable' }
  Note "VS_INSTALLER_AUTH=$env:VS_INSTALLER_AUTH args=$($arguments -join ' ')"
  $start = Get-Date
  $sw.Restart()
  $p = Start-Process -FilePath $exe -ArgumentList $arguments -PassThru
  $null = $p.Handle
  $tempDirs = @('C:\Windows\SystemTemp', 'C:\Windows\Temp', $env:TEMP) | Select-Object -Unique
  while (-not $p.WaitForExit(300000)) {
    $latest = Get-ChildItem $tempDirs -Filter 'dd_*.log' -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -ge $start } | Sort-Object LastWriteTime | Select-Object -Last 1
    Note "running s=$([int]$sw.Elapsed.TotalSeconds) latestLog=$($latest.Name) bytes=$($latest.Length)"
    if ($sw.Elapsed.TotalMinutes -gt 105) { Note 'RESULT pubvs=FAIL still running after 105 min; left running'; return }
  }
  $exit = $p.ExitCode
  Note "install exit=$exit s=$([int]$sw.Elapsed.TotalSeconds)"

  $patterns = [ordered]@{
    imds     = '169\.254\.169\.254|IMDS|\[Managed Identity\]'
    vsdrop   = 'vsdrop\.microsoft\.com|VSINSTALLER_MANAGED_IDENTITY'
    authFail = 'AADSTS|Unauthorized|\(401\)|\(403\)|UI is required|interaction required'
    manifest = 'Unable to download the channel manifest'
    failure  = 'vital failure|Error 0x|Exit [Cc]ode: [1-9]|failed to download|Failed checking for product updates'
  }
  # Package logs are numerous; only the main logs and logs with a hit are listed.
  $logs = @(Get-ChildItem $tempDirs -Filter 'dd_*.log' -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -ge $start } | Sort-Object FullName -Unique | Sort-Object LastWriteTime)
  Note "logs=$($logs.Count)"
  $hits = @{}
  foreach ($l in $logs) {
    $text = Get-Content $l.FullName -ErrorAction SilentlyContinue
    $found = [ordered]@{}
    foreach ($k in $patterns.Keys) { $found[$k] = @($text | Where-Object { $_ -match $patterns[$k] }); $hits[$k] += $found[$k].Count }
    $any = @($found.Values | Where-Object { $_.Count }).Count
    if (-not $any -and $l.Name -notmatch '^dd_(bootstrapper|installer|installer_elevated|setup|client|BackgroundDownload)_\d+\.log$') { continue }
    Note "log $($l.Name) bytes=$($l.Length) $(@(foreach ($k in $found.Keys) { "$k=$($found[$k].Count)" }) -join ' ')"
    foreach ($k in $found.Keys) {
      $found[$k] | Select-Object -First 2 | ForEach-Object { $s = $_ -replace '\s+', ' '; Note ("  [$k] " + $s.Substring(0, [Math]::Min(230, $s.Length))) }
    }
  }
  $zip = Join-Path $PSScriptRoot 'dd-logs.zip'
  if ($logs.Count) { Compress-Archive -Path $logs.FullName -DestinationPath $zip -Force -ErrorAction SilentlyContinue }
  Note "totals imds=$([int]$hits['imds']) vsdrop=$([int]$hits['vsdrop']) authFail=$([int]$hits['authFail']) manifest=$([int]$hits['manifest']) failure=$([int]$hits['failure']) zip=$((Get-Item $zip -ErrorAction SilentlyContinue).Length)"

  $after = @(Snap 'after')
  $new = $after | Where-Object { $_.installationPath -eq $installPath } | Select-Object -First 1
  $old = foreach ($b in $before) { $after | Where-Object { $_.instanceId -eq $b.instanceId } | Select-Object -First 1 }
  $oldOk = @($old | Where-Object { $_.isComplete -and $_.isLaunchable }).Count -eq $before.Count
  $newOk = $new -and $new.isComplete -and $new.isLaunchable -and (@($new.packages.id) -contains $workload)
  Note "new instance=$([bool]$new) complete=$($new.isComplete) launchable=$($new.isLaunchable) workload=$(@($new.packages.id) -contains $workload) existingInstancesOk=$oldOk"
  Note "RESULT pubvs=$(if ($exit -in 0, 3010 -and $newOk -and $oldOk) { 'PASS' } else { 'FAIL' }) exit=$exit"
}
Main
