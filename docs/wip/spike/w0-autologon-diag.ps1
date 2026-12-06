# System task, read-only: why didn't the auto-logon happen after restart?
$ErrorActionPreference = 'Continue'
$script:n = 0
function Out-Line([string]$t) { $script:n++; 'L{0:d5}: {1}' -f $script:n, $t }
function Short([string]$s, [int]$max = 160) { $s = $s -replace '\s+', ' '; $s.Substring(0, [Math]::Min($max, $s.Length)) }
$user = 'akadevmon-run'
Add-Type @'
using System; using System.Runtime.InteropServices;
public static class LsaR {
  [StructLayout(LayoutKind.Sequential)] public struct US { public ushort Length; public ushort MaximumLength; public IntPtr Buffer; }
  [StructLayout(LayoutKind.Sequential)] public struct OA { public int Length; public IntPtr RootDirectory; public IntPtr ObjectName; public uint Attributes; public IntPtr SecurityDescriptor; public IntPtr SecurityQualityOfService; }
  [DllImport("advapi32.dll")] static extern uint LsaOpenPolicy(IntPtr sys, ref OA oa, uint access, out IntPtr h);
  [DllImport("advapi32.dll")] static extern uint LsaRetrievePrivateData(IntPtr h, ref US key, out IntPtr data);
  [DllImport("advapi32.dll")] static extern uint LsaFreeMemory(IntPtr p);
  [DllImport("advapi32.dll")] static extern uint LsaClose(IntPtr h);
  [DllImport("advapi32.dll")] static extern uint LsaNtStatusToWinError(uint s);
  public static string Len(string key) {
    var oa = new OA(); oa.Length = Marshal.SizeOf(oa); IntPtr h;
    uint st = LsaOpenPolicy(IntPtr.Zero, ref oa, 0x000F0FFF, out h);
    if (st != 0) return "open err " + LsaNtStatusToWinError(st);
    var k = new US(); k.Buffer = Marshal.StringToHGlobalUni(key); k.Length = (ushort)(key.Length * 2); k.MaximumLength = (ushort)(key.Length * 2 + 2);
    IntPtr p;
    try {
      st = LsaRetrievePrivateData(h, ref k, out p);
      if (st != 0) return "absent (err " + LsaNtStatusToWinError(st) + ")";
      var v = (US)Marshal.PtrToStructure(p, typeof(US)); int len = v.Length / 2; LsaFreeMemory(p);
      return "present chars=" + len;
    } finally { Marshal.FreeHGlobal(k.Buffer); LsaClose(h); }
  }
}
'@
$boot = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToUniversalTime()
Out-Line "boot=$($boot.ToString('HH:mm:ss'))Z now=$((Get-Date).ToUniversalTime().ToString('HH:mm:ss'))Z"
Out-Line '== winlogon'
$wl = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
foreach ($v in 'AutoAdminLogon', 'DefaultUserName', 'DefaultDomainName', 'AltDefaultUserName', 'AutoLogonCount', 'AutoLogonSID', 'ForceAutoLogon', 'AutoRestartShell', 'LastUsedUsername', 'Shell') { Out-Line "$v=$($wl.$v)" }
Out-Line "plaintext DefaultPassword present=$($null -ne $wl.DefaultPassword)"
Out-Line "lsa DefaultPassword: $([LsaR]::Len('DefaultPassword'))"
Out-Line "computername=$env:COMPUTERNAME"
$lu = Get-LocalUser -Name $user -ErrorAction SilentlyContinue
Out-Line "user: exists=$([bool]$lu) enabled=$($lu.Enabled) lastLogon=$($lu.LastLogon) pwdSet=$($lu.PasswordLastSet) pwdRequired=$($lu.PasswordRequired)"
Out-Line '== policies that matter at boot'
$sp = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' -ErrorAction SilentlyContinue
foreach ($v in 'DisableAutomaticRestartSignOn', 'DisableCAD', 'DontDisplayLastUserName', 'legalnoticecaption', 'NoConnectedUser', 'EnableFirstLogonAnimation', 'DefaultCredentialProvider') { if ($null -ne $sp.$v) { Out-Line "System.$v=$(Short "$($sp.$v)" 80)" } }
$cp = Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System' -ErrorAction SilentlyContinue
if ($cp) { $cp.PSObject.Properties | Where-Object { $_.Name -notmatch '^PS' } | ForEach-Object { Out-Line "PolSystem.$($_.Name)=$(Short "$($_.Value)" 80)" } }
Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\PolicyManager\current\device' -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -match 'Logon|Authentication|LocalPolicies|UserRights|Privacy' } | ForEach-Object {
  $a = $_.PSChildName; $_.GetValueNames() | Where-Object { $_ -notmatch '_ProviderSet|_WinningProvider' } | ForEach-Object { Out-Line "MDM.$a.$_=$(Short "$((Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\PolicyManager\current\device\$a").$_)" 90)" }
}
Out-Line '== user rights'
$inf = 'C:\ProgramData\akadevmon\probe\rights.inf'
$o = secedit /export /areas USER_RIGHTS /cfg $inf 2>&1; Out-Line "secedit exit=$LASTEXITCODE exists=$(Test-Path $inf) $(Short ($o -join ' ') 120)"
Get-Content $inf -ErrorAction SilentlyContinue | Where-Object { $_ -match 'Interactive' } | ForEach-Object { Out-Line (Short $_ 200) }
Remove-Item $inf -ErrorAction SilentlyContinue
Out-Line '== security 4624/4625/4634 since boot (non-service)'
try {
  Get-WinEvent -FilterHashtable @{ LogName = 'Security'; Id = 4624, 4625, 4648; StartTime = $boot.ToLocalTime() } -MaxEvents 400 -ErrorAction Stop |
    ForEach-Object { $x = [xml]$_.ToXml(); $d = @{}; $x.Event.EventData.Data | ForEach-Object { $d[$_.Name] = $_.'#text' }
      if ($d.TargetUserName -notmatch '^(SYSTEM|LOCAL SERVICE|NETWORK SERVICE|DWM-\d+|UMFD-\d+|ANONYMOUS LOGON|.*\$)$') {
        Out-Line ("{0} id={1} user={2}\{3} type={4} status={5} sub={6} proc={7}" -f $_.TimeCreated.ToUniversalTime().ToString('HH:mm:ss'), $_.Id, $d.TargetDomainName, $d.TargetUserName, $d.LogonType, $d.Status, $d.SubStatus, $d.ProcessName) } }
} catch { Out-Line "security log: $($_.Exception.Message)" }
Out-Line '== winlogon operational + user profile + system winlogon since boot'
foreach ($ln in 'Microsoft-Windows-Winlogon/Operational', 'Microsoft-Windows-User Profile Service/Operational') {
  try { Get-WinEvent -FilterHashtable @{ LogName = $ln; StartTime = $boot.ToLocalTime() } -MaxEvents 40 -ErrorAction Stop | Sort-Object TimeCreated | ForEach-Object { Out-Line ("{0} {1} id={2} {3}" -f $_.TimeCreated.ToUniversalTime().ToString('HH:mm:ss'), ($ln -replace 'Microsoft-Windows-|/Operational', ''), $_.Id, (Short $_.Message 140)) } } catch { Out-Line "$ln : $($_.Exception.Message)" }
}
try { Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Winlogon', 'Microsoft-Windows-User32'; StartTime = $boot.ToLocalTime().AddMinutes(-10) } -MaxEvents 20 -ErrorAction Stop | Sort-Object TimeCreated | ForEach-Object { Out-Line ("{0} System/{1} id={2} {3}" -f $_.TimeCreated.ToUniversalTime().ToString('HH:mm:ss'), $_.ProviderName, $_.Id, (Short $_.Message 140)) } } catch { Out-Line "system winlogon: $($_.Exception.Message)" }
Out-Line '== processes in session 1'
Get-Process | Where-Object SessionId -eq 1 | Sort-Object Name | ForEach-Object { $_.Name } | Select-Object -Unique | ForEach-Object -Begin { $l = @() } -Process { $l += $_ } -End { Out-Line (Short ($l -join ',') 400) }
Out-Line 'PROBE_END'
