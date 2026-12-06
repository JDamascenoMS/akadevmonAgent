$ErrorActionPreference = 'Continue'
$n = 0
function Out-L([string]$s) { $script:n++; Write-Output ('L{0:d5}: {1}' -f $script:n, $s) }

$tasks = @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -like 'akadevmon-probe-*' -or $_.TaskName -eq 'akadevmon-pwuser-run' })
foreach ($t in $tasks) {
  if ($t.State -eq 'Running') { Stop-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath -ErrorAction SilentlyContinue }
  Unregister-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath -Confirm:$false -ErrorAction SilentlyContinue
  Out-L "task removed $($t.TaskName) ok=$(-not (Get-ScheduledTask -TaskName $t.TaskName -ErrorAction SilentlyContinue))"
}

$probe = 'C:\ProgramData\akadevmon\probe'
if (Test-Path $probe) {
  foreach ($i in @(Get-ChildItem $probe -Force | Where-Object { $_.Name -ne 'locmachine-orig.json' })) {
    Remove-Item $i.FullName -Recurse -Force -ErrorAction SilentlyContinue
    Out-L "probe removed $($i.Name) ok=$(-not (Test-Path $i.FullName))"
  }
  Out-L "probe left: $((Get-ChildItem $probe -Force | ForEach-Object Name) -join ',')"
}

$pw = 'C:\Windows\System32\config\systemprofile\AppData\Local\ms-playwright'
if (Test-Path $pw) {
  Remove-Item $pw -Recurse -Force -ErrorAction SilentlyContinue
  Out-L "ms-playwright removed ok=$(-not (Test-Path $pw))"
}

$u = Get-LocalUser -Name 'akadevmon-*' -ErrorAction SilentlyContinue
Out-L "akadevmon local users: $(@($u).Count)"
Out-L "remaining akadevmon tasks: $((Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object TaskName -like 'akadevmon*' | ForEach-Object TaskName) -join ',')"
$v = & "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe" -all -prerelease -format json | ConvertFrom-Json
foreach ($x in $v) { Out-L "vs $($x.installationVersion) complete=$($x.isComplete) launchable=$($x.isLaunchable)" }
Out-L "free C GB=$([math]::Round((Get-PSDrive C).Free/1GB,1))"
Out-L 'PROBE_END'
