# System task: registry auditing on the autologon keys. __MODE__ = on | read | off.
$ErrorActionPreference = 'Continue'
$script:n = 0
function Out-Line([string]$t) { $script:n++; 'L{0:d5}: {1}' -f $script:n, $t }
$mode = '__MODE__'
$sub = '{0CCE921E-69AE-11D9-BED3-505054503030}'  # Audit Registry (locale-independent GUID)
$keys = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon', 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\PasswordLess\Device'
$everyone = New-Object Security.Principal.SecurityIdentifier('S-1-1-0')
$rule = New-Object Security.AccessControl.RegistryAuditRule($everyone, 'SetValue,Delete', 'None', 'None', 'Success')
if ($mode -eq 'on') {
  $o = auditpol /set /subcategory:$sub /success:enable 2>&1; Out-Line "auditpol on exit=$LASTEXITCODE $($o -join ' ')"
  foreach ($k in $keys) { $a = Get-Acl $k -Audit; $a.AddAuditRule($rule); Set-Acl $k $a; Out-Line "sacl added $($k.Split('\')[-1]) rules=$((Get-Acl $k -Audit).Audit.Count)" }
} elseif ($mode -eq 'read') {
  $boot = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
  Out-Line "boot=$($boot.ToUniversalTime().ToString('HH:mm:ss'))Z"
  try {
    Get-WinEvent -FilterHashtable @{ LogName = 'Security'; Id = 4657; StartTime = $boot.AddMinutes(-15) } -MaxEvents 200 -ErrorAction Stop | Sort-Object TimeCreated | ForEach-Object {
      $x = [xml]$_.ToXml(); $d = @{}; $x.Event.EventData.Data | ForEach-Object { $d[$_.Name] = $_.'#text' }
      if ($d.ObjectName -match 'Winlogon|PasswordLess') { Out-Line ("{0} {1} {2}\{3} op={4} old=[{5}] new=[{6}] by={7} pid={8}" -f $_.TimeCreated.ToUniversalTime().ToString('HH:mm:ss'), $d.SubjectUserName, ($d.ObjectName -split '\\')[-1], $d.ObjectValueName, $d.OperationType, $d.OldValue, $d.NewValue, $d.ProcessName, $d.ProcessId) }
    }
  } catch { Out-Line "4657: $($_.Exception.Message)" }
  $wl = Get-ItemProperty $keys[0]; Out-Line "now AutoAdminLogon=$($wl.AutoAdminLogon) AutoLogonCount=$($wl.AutoLogonCount) DefaultUserName=$($wl.DefaultUserName)"
  Out-Line "now DevicePasswordLessBuildVersion=$((Get-ItemProperty $keys[1] -ErrorAction SilentlyContinue).DevicePasswordLessBuildVersion)"
} else {
  foreach ($k in $keys) { $a = Get-Acl $k -Audit; [void]$a.RemoveAuditRule($rule); Set-Acl $k $a; Out-Line "sacl removed $($k.Split('\')[-1]) rules=$((Get-Acl $k -Audit).Audit.Count)" }
  $o = auditpol /set /subcategory:$sub /success:disable 2>&1; Out-Line "auditpol off exit=$LASTEXITCODE $($o -join ' ')"
}
Out-Line 'PROBE_END'
