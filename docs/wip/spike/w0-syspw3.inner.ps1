$env:DOTNET_CLI_TELEMETRY_OPTOUT = '1'; $env:DOTNET_NOLOGO = '1'
$smoke = Join-Path $dir 'smoke'
Get-ChildItem 'C:\ProgramData\akadevmon\probe\syspw2\smoke' -File | Where-Object Name -ne 'Program.cs' | Copy-Item -Destination $smoke
Push-Location $smoke
$b = & dotnet build -c Release -nologo -v q 2>&1
Note "build exit=$LASTEXITCODE"
Pop-Location
$exe = (Get-ChildItem "$smoke\bin\Release" -Filter AkadevmonSmoke.exe -Recurse | Select-Object -First 1).FullName
if (-not $exe) { Note 'RESULT build=FAIL'; return }
icacls $dir /grant '*S-1-5-32-545:(OI)(CI)M' /T /Q | Out-Null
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
$sw = [Diagnostics.Stopwatch]::StartNew()
& $exe install chromium *> "$dir\install.txt"
Note "install chromium exit=$LASTEXITCODE s=$([int]$sw.Elapsed.TotalSeconds)"
Run 'sys-chromium-headless' 'chromium' '1'
Run 'sys-edge-headless-dbg' 'msedge' '1'
if ('__USERTEST__' -ne '1') { return }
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
$tn = 'akadevmon-probe-pwuser'
$a = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$dir\user.ps1`"" -WorkingDirectory $dir
Register-ScheduledTask -TaskName $tn -Action $a -User "$env:COMPUTERNAME\$u" -Password $pw -RunLevel Highest -Settings (New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 30)) -Force | Out-Null
$pw = $null
Start-ScheduledTask -TaskName $tn
$t0 = Get-Date
do { Start-Sleep 10; $s = (Get-ScheduledTask -TaskName $tn).State } while ($s -eq 'Running' -and ((Get-Date) - $t0).TotalMinutes -lt 25)
Note "user task state=$s lastResult=$((Get-ScheduledTaskInfo -TaskName $tn).LastTaskResult)"
Unregister-ScheduledTask -TaskName $tn -Confirm:$false
Remove-LocalUser -Name $u
Get-CimInstance Win32_UserProfile | Where-Object { $_.LocalPath -like "*\$u*" } | Remove-CimInstance
Note "cleanup user=$([bool](Get-LocalUser $u -ErrorAction SilentlyContinue)) profile=$([bool](Get-CimInstance Win32_UserProfile | Where-Object { $_.LocalPath -like "*\$u*" }))"
