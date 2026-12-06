$i=0; function O($s){ $script:i++; 'L{0:D5}: {1}' -f $script:i, $s }
Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -match 'probe\\pwuser\\run.ps1' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force; O "killed $($_.ProcessId)" }
Stop-ScheduledTask -TaskName 'akadevmon-probe-pwuser' -EA 0; Unregister-ScheduledTask -TaskName 'akadevmon-probe-pwuser' -Confirm:$false -EA 0
Remove-LocalUser -Name 'akadevmon-pw' -EA 0
Get-CimInstance Win32_UserProfile | Where-Object { $_.LocalPath -like '*\akadevmon-pw*' } | Remove-CimInstance
O "task=$([bool](Get-ScheduledTask -TaskName 'akadevmon-probe-pwuser' -EA 0)) user=$([bool](Get-LocalUser akadevmon-pw -EA 0)) profile=$([bool](Get-CimInstance Win32_UserProfile | Where-Object { $_.LocalPath -like '*\akadevmon-pw*' }))"
