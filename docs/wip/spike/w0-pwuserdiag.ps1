$i=0; function O($s){ $script:i++; $s=($s -replace '\s+',' '); 'L{0:D5}: {1}' -f $script:i, $s.Substring(0,[Math]::Min(300,$s.Length)) }
foreach($t in 'akadevmon-probe-pwuser','akadevmon-probe-pwuser'){ }
$st=Get-ScheduledTask -TaskName 'akadevmon-probe-pwuser' -ErrorAction SilentlyContinue
if($st){ $inf=Get-ScheduledTaskInfo -TaskName 'akadevmon-probe-pwuser'; O "pwuser-task state=$($st.State) last=$($inf.LastTaskResult) lastRun=$($inf.LastRunTime) principal=$($st.Principal.UserId) logon=$($st.Principal.LogonType)" } else { O 'pwuser-task missing' }
$m=Get-ScheduledTask -TaskName 'akadevmon-probe-pwuser' -ErrorAction SilentlyContinue
O "probe task state=$((Get-ScheduledTask -TaskName 'akadevmon-probe-pwuser' -EA 0).State)"
O "main job task=$((Get-ScheduledTask -TaskName 'akadevmon-probe-pwuser' -EA 0).State) / runner=$((Get-ScheduledTask | Where-Object TaskName -like 'akadevmon-probe-*' | ForEach-Object { "$($_.TaskName):$($_.State)" }) -join ',')"
O "user exists=$([bool](Get-LocalUser akadevmon-pw -EA 0))"
Get-Process powershell,AkadevmonSmoke,msedge -IncludeUserName -ErrorAction SilentlyContinue | ForEach-Object { O "proc $($_.Name) $($_.Id) s=$($_.SessionId) u=$($_.UserName) start=$($_.StartTime.ToString('HH:mm:ss'))" }
Get-WinEvent -FilterHashtable @{LogName='Microsoft-Windows-TaskScheduler/Operational';StartTime=(Get-Date).AddMinutes(-20)} -EA 0 | Where-Object { $_.Message -match 'pwuser' } | Select-Object -First 12 | ForEach-Object { O "ts $($_.TimeCreated.ToString('HH:mm:ss')) $($_.Id) $($_.Message)" }
Get-ChildItem C:\ProgramData\akadevmon\probe\pwuser -EA 0 | ForEach-Object { O "f $($_.Name) $($_.Length)" }
