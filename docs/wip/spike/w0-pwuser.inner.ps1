$exe = (Get-ChildItem 'C:\ProgramData\akadevmon\probe\syspw3\smoke\bin\Release' -Filter AkadevmonSmoke.exe -Recurse | Select-Object -First 1).FullName
icacls $dir /grant '*S-1-5-32-545:(OI)(CI)M' /T /Q | Out-Null
Note "exe=$exe"
function Run([string]$tag, [string]$ch, [string]$hl) {
  $env:AKADEVMON_CHANNEL = $ch; $env:AKADEVMON_HEADLESS = $hl; $env:DEBUG = 'pw:browser'
  $o = Join-Path $dir "out-$tag"
  $p = Start-Process $exe -ArgumentList "`"$o`"", '__URL__' -NoNewWindow -PassThru -RedirectStandardOutput "$o.so.txt" -RedirectStandardError "$o.se.txt"
  $null = $p.Handle; if (-not $p.WaitForExit(600000)) { $p.Kill() }
  Note ("$tag exit=$($p.ExitCode) " + ((Get-Content "$o.so.txt" | Where-Object { $_ -match '^PLAYWRIGHT' }) -join ' '))
  if (Test-Path "$o\pw-result.json") { $j = Get-Content "$o\pw-result.json" -Raw | ConvertFrom-Json; Note "$tag status=$($j.status) title=$($j.title) ver=$($j.browserVersion) err=$("$($j.error)".Substring(0, [Math]::Min(160, "$($j.error)".Length)) -replace '\s+', ' ')" }
  Get-Content "$o.se.txt" -ErrorAction SilentlyContinue | Where-Object { $_ -match '\[err\]|\[out\]|exit' } | Select-Object -First 6 | ForEach-Object { $c = $_ -replace '\s+', ' '; Note "$tag se $($c.Substring(0, [Math]::Min(220, $c.Length)))" }
  Get-ChildItem $o -File -ErrorAction SilentlyContinue | ForEach-Object { Note "$tag file $($_.Name)=$($_.Length)" }
}


$u = 'akadevmon-pw'
$pw = -join ((65..90 | Get-Random -Count 8) + (97..122 | Get-Random -Count 8) + (48..57 | Get-Random -Count 6) + (33, 35, 37, 42 | Get-Random -Count 2) | ForEach-Object { [char]$_ } | Sort-Object { Get-Random })
New-LocalUser -Name $u -Password (ConvertTo-SecureString $pw -AsPlainText -Force) -PasswordNeverExpires -AccountNeverExpires | Out-Null
Add-LocalGroupMember -Group 'Administrators' -Member $u
$us = @'
$ErrorActionPreference = 'Continue'
. '__DIR__\fn.ps1'
Run 'user-edge-headless' 'msedge' '1'
Run 'user-edge-headed-s0' 'msedge' '0'
Note "user-task identity=$([Security.Principal.WindowsIdentity]::GetCurrent().Name) session=$((Get-Process -Id $PID).SessionId)"
Note 'USERDONE'
'@.Replace('__DIR__', $dir)
Set-Content -Encoding utf8 "$dir\user.ps1" $us
Set-Content -Encoding utf8 "$dir\fn.ps1" ("function Note([string]`$m) {" + ${function:Note}.ToString() + "}`r`n" + "function Run([string]`$tag, [string]`$ch, [string]`$hl) {" + ${function:Run}.ToString() + "}`r`n`$dir='$dir'; `$exe='$exe'; `$log='$log'")
$tn = 'akadevmon-pwuser-run'
$a = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$dir\user.ps1`"" -WorkingDirectory $dir
Register-ScheduledTask -TaskName $tn -Action $a -User "$env:COMPUTERNAME\$u" -Password $pw -RunLevel Highest -Settings (New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 30)) -Force | Out-Null
$pw = $null
Start-ScheduledTask -TaskName $tn
$t0 = Get-Date
do { Start-Sleep 10; $s = (Get-ScheduledTask -TaskName $tn).State; $lr = (Get-ScheduledTaskInfo -TaskName $tn).LastTaskResult } while ((($s -in 'Running', 'Queued') -or ($lr -eq 267011)) -and ((Get-Date) - $t0).TotalMinutes -lt 20)
Note "user task state=$s lastResult=$((Get-ScheduledTaskInfo -TaskName $tn).LastTaskResult) waitedS=$([int]((Get-Date) - $t0).TotalSeconds)"; Get-WinEvent -FilterHashtable @{LogName='Microsoft-Windows-TaskScheduler/Operational';StartTime=$t0} -ErrorAction SilentlyContinue | Where-Object { $_.Message -match 'pwuser' } | Select-Object -First 6 | ForEach-Object { Note "ts $($_.Id) $(($_.Message -replace '\s+',' ').Substring(0,[Math]::Min(160,($_.Message -replace '\s+',' ').Length)))" }
Unregister-ScheduledTask -TaskName $tn -Confirm:$false
Remove-LocalUser -Name $u
Get-CimInstance Win32_UserProfile | Where-Object { $_.LocalPath -like "*\$u*" } | Remove-CimInstance
Note "cleanup user=$([bool](Get-LocalUser $u -ErrorAction SilentlyContinue)) profile=$([bool](Get-CimInstance Win32_UserProfile | Where-Object { $_.LocalPath -like "*\$u*" }))"
