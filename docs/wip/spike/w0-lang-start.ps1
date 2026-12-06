# System task: start Install-Language as a detached SYSTEM scheduled task (it can outlive the customization task).
$ErrorActionPreference = 'Continue'
$script:n = 0
function Out-Line([string]$t) { $script:n++; 'L{0:d5}: {1}' -f $script:n, $t }
$dir = 'C:\ProgramData\akadevmon\probe'
New-Item -ItemType Directory -Force $dir | Out-Null
$inner = @'
$ErrorActionPreference = 'Continue'
$log = 'C:\ProgramData\akadevmon\probe\lang.txt'
function Note([string]$m) { ((Get-Date).ToUniversalTime().ToString('HH:mm:ss') + ' ' + $m) | Add-Content -Encoding utf8 $log }
Note ("start identity=" + [Security.Principal.WindowsIdentity]::GetCurrent().Name)
$sw = [Diagnostics.Stopwatch]::StartNew()
try {
  $r = Install-Language -Language '__LANG__' -ErrorAction Stop
  Note ("install ok s=" + [int]$sw.Elapsed.TotalSeconds + " result=" + ($r | Out-String).Trim() -replace '\s+', ' ')
} catch { Note ("install failed s=" + [int]$sw.Elapsed.TotalSeconds + " " + $_.Exception.GetType().Name + ": " + $_.Exception.Message) }
try { Get-InstalledLanguage | ForEach-Object { Note ("installed " + $_.LanguageId + " " + $_.LanguagePacks) } } catch { Note ("list failed " + $_.Exception.Message) }
Note 'DONE'
'@
Remove-Item "$dir\lang.txt" -ErrorAction SilentlyContinue
Set-Content -Encoding utf8 "$dir\lang-install.ps1" $inner
$a = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$dir\lang-install.ps1`""
$pr = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$st = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Hours 2) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
Register-ScheduledTask -TaskName 'akadevmon-probe-lang' -Action $a -Principal $pr -Settings $st -Force | Out-Null
Start-ScheduledTask -TaskName 'akadevmon-probe-lang'
Start-Sleep 30
Out-Line "task state=$((Get-ScheduledTask -TaskName 'akadevmon-probe-lang').State)"
if (Test-Path "$dir\lang.txt") { Get-Content "$dir\lang.txt" | ForEach-Object { Out-Line $_ } }
Out-Line 'PROBE_END'
