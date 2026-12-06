# System task: run an inner script in the signed-in user's interactive session and print its result lines.
# Placeholders: __NAME__, __INNER_B64__ (gzip+base64 UTF-8 script), __WAIT_SEC__, __TSCON__ (1 = move the session to the console first).
$ErrorActionPreference = 'Continue'
$script:n = 0
function Out-Line([string]$t) { $script:n++; 'L{0:d5}: {1}' -f $script:n, $t }
$name = '__NAME__'
$dir = 'C:\ProgramData\akadevmon\probe'
New-Item -ItemType Directory -Force $dir | Out-Null

$ex = Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" | Select-Object -First 1
if (-not $ex) { Out-Line 'NO_USER_SESSION'; Out-Line 'PROBE_END'; return }
$owner = $ex | Invoke-CimMethod -MethodName GetOwner
$sid = ($ex | Invoke-CimMethod -MethodName GetOwnerSid).Sid
$user = "$($owner.Domain)\$($owner.User)"
Out-Line "user=$user session=$($ex.SessionId)"
(query session 2>&1) | ForEach-Object { Out-Line "before: $_" }

if ('__TSCON__' -eq '1') {
  $o = (& tscon.exe $ex.SessionId /dest:console 2>&1) -join ' '
  Out-Line "tscon exit=$LASTEXITCODE $o"
  Start-Sleep 5
  (query session 2>&1) | ForEach-Object { Out-Line "after tscon: $_" }
}

$ms = New-Object IO.MemoryStream(, [Convert]::FromBase64String('__INNER_B64__'))
$gz = New-Object IO.Compression.GZipStream($ms, [IO.Compression.CompressionMode]::Decompress)
$inner = (New-Object IO.StreamReader($gz)).ReadToEnd()
$ps1 = "$dir\$name.ps1"; $res = "$dir\$name.result.txt"; $done = "$dir\$name.done"
Set-Content -Encoding utf8 $ps1 $inner
Remove-Item $res, $done -ErrorAction SilentlyContinue
icacls $dir /grant "*$($sid):(OI)(CI)M" | Out-Null

$task = "akadevmon-probe-$name"
$a = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$ps1`" -Result `"$res`" -Done `"$done`""
$pr = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
$st = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 60) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
Register-ScheduledTask -TaskName $task -Action $a -Principal $pr -Settings $st -Force | Out-Null
Start-ScheduledTask -TaskName $task
$deadline = (Get-Date).AddSeconds([int]'__WAIT_SEC__')
while (-not (Test-Path $done) -and (Get-Date) -lt $deadline) { Start-Sleep 3 }
Out-Line "done=$(Test-Path $done) taskState=$((Get-ScheduledTask -TaskName $task).State) last=$((Get-ScheduledTaskInfo -TaskName $task).LastTaskResult)"
if (Test-Path $res) { Get-Content $res -Encoding utf8 | ForEach-Object { Out-Line $_ } }
Unregister-ScheduledTask -TaskName $task -Confirm:$false -ErrorAction SilentlyContinue
(query session 2>&1) | ForEach-Object { Out-Line "end: $_" }
Out-Line 'PROBE_END'
