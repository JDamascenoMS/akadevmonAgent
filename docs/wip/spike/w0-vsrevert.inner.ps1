$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$setup = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\setup.exe"
function St([string]$t) { $v = & $vswhere -all -prerelease -products * -format json | ConvertFrom-Json | Select-Object -First 1; Note "$t complete=$($v.isComplete) launchable=$($v.isLaunchable) state=$($v.state) ver=$($v.installationVersion)"; $v }
$v = St 'before'
$start = Get-Date; $sw = [Diagnostics.Stopwatch]::StartNew()
$p = Start-Process $setup -ArgumentList 'modify', '--installPath', "`"$($v.installationPath)`"", '--remove', '__COMP__', '--removeProductLang', '__LANG__', '--quiet', '--norestart' -PassThru
$null = $p.Handle
if (-not $p.WaitForExit(2700000)) { Note 'revert still running after 45 min'; return }
Note "revert modify exit=$($p.ExitCode) s=$([int]$sw.Elapsed.TotalSeconds)"
$v = St 'after-revert'
if (-not $v.isComplete) {
  $sw.Restart()
  $p = Start-Process $setup -ArgumentList 'resume', '--installPath', "`"$($v.installationPath)`"", '--quiet', '--norestart' -PassThru
  $null = $p.Handle
  if (-not $p.WaitForExit(2700000)) { Note 'resume still running after 45 min'; return }
  Note "resume exit=$($p.ExitCode) s=$([int]$sw.Elapsed.TotalSeconds)"
  $v = St 'after-resume'
}
Get-ChildItem C:\Windows\SystemTemp -Filter 'dd_*.log' -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -ge $start } | ForEach-Object {
  Select-String -Path $_.FullName -Pattern 'failed to download|Exit Code|vital failure|Error 0x' | Select-Object -Last 4 | ForEach-Object { $l = $_.Line -replace '\s+', ' '; Note ('  ' + $l.Substring(0, [Math]::Min(240, $l.Length))) }
}
Note "RESULT vs_restored=$(if ($v.isComplete -and $v.isLaunchable) { 'PASS' } else { 'FAIL' })"
