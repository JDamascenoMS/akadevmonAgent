# System task: read-only state for the public VS trial (vswhere for every instance, disk, sessions, the detached task and its log).
$ErrorActionPreference = 'Continue'
$script:n = 0
function Out-Line([string]$t) { $script:n++; 'L{0:d5}: {1}' -f $script:n, $t }
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }
$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
if (Test-Path $vswhere) {
  $all = @(& $vswhere -all -prerelease -products * -include packages -format json -utf8 | Out-String | ConvertFrom-Json | ForEach-Object { $_ })
  foreach ($i in $all) {
    $wl = @($i.packages | Where-Object { $_.type -eq 'Workload' } | ForEach-Object { $_.id }) -join ','
    $pl = @($i.packages | Where-Object { $_.language -and $_.language -ne 'neutral' } | ForEach-Object { $_.language } | Sort-Object -Unique) -join ','
    $devenv = Get-Item (Join-Path $i.installationPath 'Common7\IDE\devenv.exe') -ErrorAction SilentlyContinue
    Out-Line "vs id=$($i.instanceId) path=$($i.installationPath) channel=$($i.channelId) version=$($i.installationVersion) display=$($i.catalog.productDisplayVersion) product=$($i.productId) complete=$($i.isComplete) launchable=$($i.isLaunchable) rebootRequired=$($i.isRebootRequired) state=$($i.state) devenv=$($devenv.VersionInfo.FileVersion) installed=$($i.installDate) workloads=[$wl] langs=[$pl]"
  }
  Out-Line "installer=$((Get-Item "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\setup.exe" -ErrorAction SilentlyContinue).VersionInfo.FileVersion) instances=$($all.Count)"
}
else { Out-Line 'vswhere missing' }
$c = Get-PSDrive C
Out-Line ("disk C: free={0:N1} GB used={1:N1} GB" -f ($c.Free / 1GB), ($c.Used / 1GB))
foreach ($p in Get-Process -Name 'vs_*', 'setup', 'vs_installer*', 'vs_setup_bootstrapper' -ErrorAction SilentlyContinue) { Out-Line "process $($p.Name) id=$($p.Id) started=$($p.StartTime.ToUniversalTime().ToString('HH:mm:ss'))Z" }
foreach ($t in Get-ScheduledTask -TaskName 'akadevmon-probe-pubvs*' -ErrorAction SilentlyContinue) {
  $info = Get-ScheduledTaskInfo -TaskName $t.TaskName
  Out-Line "task $($t.TaskName) state=$($t.State) last=$($info.LastTaskResult) ran=$($info.LastRunTime.ToUniversalTime().ToString('HH:mm:ss'))Z"
}
foreach ($log in Get-ChildItem 'C:\ProgramData\akadevmon\probe\pubvs*\log.txt' -ErrorAction SilentlyContinue) {
  Out-Line "== $($log.FullName)"
  Get-Content $log.FullName | Where-Object { $_ -notmatch '^\S+ (log dd_setup_\d+_\d{3}_|  \[)' } | ForEach-Object { Out-Line $_ }
  $since = (Get-Item $log.FullName).CreationTime
  foreach ($m in Get-ChildItem 'C:\Windows\SystemTemp', 'C:\Windows\Temp' -Filter 'dd_*.log' -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -ge $since -and $_.Name -match '^dd_(bootstrapper|installer|installer_elevated|setup|client|BackgroundDownload)_\d+\.log$' } | Sort-Object LastWriteTime) {
    $cl = Select-String -Path $m.FullName -Pattern 'command ?line|Arguments:|Operation:|Exit code|Exit Code' -ErrorAction SilentlyContinue | Select-Object -First 3
    foreach ($c in $cl) { $s = $c.Line -replace '\s+', ' '; Out-Line ("cmd $($m.Name): " + $s.Substring(0, [Math]::Min(260, $s.Length))) }
  }
}
(query session 2>&1) | ForEach-Object { Out-Line "session $_" }
Out-Line 'PROBE_END'
