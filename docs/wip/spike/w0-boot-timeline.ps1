# System task, read-only: boot timeline around the restart (how many boots, servicing, who cleared autologon).
$ErrorActionPreference = 'Continue'
$script:n = 0
function Out-Line([string]$t) { $script:n++; 'L{0:d5}: {1}' -f $script:n, $t }
function Short([string]$s, [int]$max = 150) { $s = $s -replace '\s+', ' '; $s.Substring(0, [Math]::Min($max, $s.Length)) }
$from = [datetime]::Parse('__FROM__').ToLocalTime()
$ev = @()
try { $ev += Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 12, 13, 41, 109, 1074, 6005, 6006, 6008, 6009, 7001, 7002, 4, 2, 1; StartTime = $from } -MaxEvents 60 -ErrorAction Stop | Where-Object { $_.ProviderName -match 'Kernel-General|Kernel-Power|EventLog|User32|Winlogon|Servicing|Kernel-Boot|WindowsUpdate|Customer Experience|Kernel-Processor' } } catch { Out-Line "system: $($_.Exception.Message)" }
try { $ev += Get-WinEvent -FilterHashtable @{ LogName = 'Setup'; StartTime = $from } -MaxEvents 30 -ErrorAction Stop } catch { Out-Line "setup: $($_.Exception.Message)" }
try { $ev += Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-Winlogon/Operational'; StartTime = $from } -MaxEvents 80 -ErrorAction Stop | Where-Object { $_.TimeCreated -lt (Get-Date).AddMinutes(-1) } } catch { Out-Line "winlogon op: $($_.Exception.Message)" }
try { $ev += Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'Microsoft-Windows-Winlogon', 'Winlogon', 'Microsoft-Windows-User Profiles Service'; StartTime = $from } -MaxEvents 30 -ErrorAction Stop } catch { Out-Line "app winlogon: $($_.Exception.Message)" }
$ev | Sort-Object TimeCreated | Where-Object { -not ($_.LogName -match 'Winlogon' -and $_.Id -in 811, 812 -and $_.Message -notmatch 'Logon|Logoff|<Profiles>|<Sens>') } | Select-Object -First 70 | ForEach-Object {
  Out-Line ("{0} {1}/{2} id={3} {4}" -f $_.TimeCreated.ToUniversalTime().ToString('HH:mm:ss'), ($_.LogName -replace 'Microsoft-Windows-|/Operational', ''), ($_.ProviderName -replace 'Microsoft-Windows-', ''), $_.Id, (Short $_.Message))
}
Out-Line '== winlogon key (last write) and pending reboot'
$k = Get-Item 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
Out-Line "valueNames=$((($k.GetValueNames() | Where-Object { $_ -match 'Auto|Default|ARSO|Logon' }) -join ','))"
Out-Line "CBS RebootPending=$(Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') PendingFileRename=$([bool](Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager').PendingFileRenameOperations)"
Out-Line '== tasks or services that touch autologon'
Get-ScheduledTask | Where-Object { $_.TaskPath -notmatch '^\\Microsoft\\Windows\\' } | ForEach-Object { Out-Line "task $($_.TaskPath)$($_.TaskName) state=$($_.State) $(Short (($_.Actions | ForEach-Object { "$($_.Execute) $($_.Arguments)" }) -join ';') 110)" }
Out-Line 'PROBE_END'
