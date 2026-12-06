# System task: arm (or revert) a one-shot auto-logon for a local standard user. __MODE__ = arm | revert.
# The password is generated here, stored only as the LSA secret DefaultPassword, and never printed.
$ErrorActionPreference = 'Stop'
$script:n = 0
function Out-Line([string]$t) { $script:n++; 'L{0:d5}: {1}' -f $script:n, $t }
$mode = '__MODE__'
$user = 'akadevmon-run'
$wl = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
Add-Type @'
using System; using System.Runtime.InteropServices;
public static class Lsa {
  [StructLayout(LayoutKind.Sequential)] public struct US { public ushort Length; public ushort MaximumLength; public IntPtr Buffer; }
  [StructLayout(LayoutKind.Sequential)] public struct OA { public int Length; public IntPtr RootDirectory; public IntPtr ObjectName; public uint Attributes; public IntPtr SecurityDescriptor; public IntPtr SecurityQualityOfService; }
  [DllImport("advapi32.dll")] static extern uint LsaOpenPolicy(IntPtr sys, ref OA oa, uint access, out IntPtr h);
  [DllImport("advapi32.dll")] static extern uint LsaStorePrivateData(IntPtr h, ref US key, IntPtr data);
  [DllImport("advapi32.dll")] static extern uint LsaClose(IntPtr h);
  [DllImport("advapi32.dll")] static extern uint LsaNtStatusToWinError(uint s);
  static US Make(string s) { var u = new US(); u.Buffer = Marshal.StringToHGlobalUni(s); u.Length = (ushort)(s.Length * 2); u.MaximumLength = (ushort)(s.Length * 2 + 2); return u; }
  public static uint Store(string key, string value) {
    var oa = new OA(); oa.Length = Marshal.SizeOf(oa); IntPtr h;
    uint st = LsaOpenPolicy(IntPtr.Zero, ref oa, 0x000F0FFF, out h);
    if (st != 0) return LsaNtStatusToWinError(st);
    var k = Make(key); IntPtr p = IntPtr.Zero; US v = new US();
    try {
      if (value != null) { v = Make(value); p = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(US))); Marshal.StructureToPtr(v, p, false); }
      st = LsaStorePrivateData(h, ref k, p);
      return LsaNtStatusToWinError(st);
    } finally {
      Marshal.FreeHGlobal(k.Buffer); if (p != IntPtr.Zero) { Marshal.ZeroFreeGlobalAllocUnicode(v.Buffer); Marshal.FreeHGlobal(p); } LsaClose(h);
    }
  }
}
'@
try {
  if ($mode -eq 'arm') {
    $chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789!#%+=?@'
    $bytes = New-Object byte[] 28; [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    $pw = 'Aa1!' + (-join ($bytes | ForEach-Object { $chars[$_ % $chars.Length] }))
    $sec = ConvertTo-SecureString $pw -AsPlainText -Force
    if (Get-LocalUser -Name $user -ErrorAction SilentlyContinue) { Set-LocalUser -Name $user -Password $sec; Out-Line 'user existed; password reset' }
    else { New-LocalUser -Name $user -Password $sec -PasswordNeverExpires -AccountNeverExpires -Description 'akadevmon auto-logon experiment' | Out-Null; Out-Line 'user created' }
    Add-LocalGroupMember -SID 'S-1-5-32-545' -Member $user -ErrorAction SilentlyContinue
    Out-Line "groups: $((Get-LocalGroup | Where-Object { (Get-LocalGroupMember $_ -ErrorAction SilentlyContinue).Name -match [regex]::Escape($user) }).Name -join ',')"
    $rc = [Lsa]::Store('DefaultPassword', $pw); $pw = $null
    Out-Line "lsa DefaultPassword store rc=$rc"
    if ($rc -ne 0) { throw "LsaStorePrivateData failed $rc" }
    Remove-ItemProperty $wl -Name DefaultPassword -ErrorAction SilentlyContinue
    Set-ItemProperty $wl -Name AutoAdminLogon -Value '1' -Type String
    Set-ItemProperty $wl -Name DefaultUserName -Value $user -Type String
    Set-ItemProperty $wl -Name DefaultDomainName -Value $env:COMPUTERNAME -Type String
    Set-ItemProperty $wl -Name AutoLogonCount -Value 1 -Type DWord
    if ('__COUNT__' -eq '0') { Remove-ItemProperty $wl -Name AutoLogonCount -ErrorAction SilentlyContinue; Out-Line 'persistent autologon (no AutoLogonCount)' }
    Set-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' -Name EnableFirstLogonAnimation -Value 0 -Type DWord
    # Windows 11 hides the password provider when this is 2, and autologon then silently does nothing.
    $pl = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\PasswordLess\Device'
    $orig = (Get-ItemProperty $pl -ErrorAction SilentlyContinue).DevicePasswordLessBuildVersion
    $save = 'C:\ProgramData\akadevmon\probe\passwordless-orig.txt'
    if (-not (Test-Path $save)) { New-Item -ItemType Directory -Force (Split-Path $save) | Out-Null; Set-Content $save "$orig" }
    if (-not (Test-Path $pl)) { New-Item $pl -Force | Out-Null }
    Set-ItemProperty $pl -Name DevicePasswordLessBuildVersion -Value 0 -Type DWord
    Out-Line "DevicePasswordLessBuildVersion $orig -> 0 (saved $(Get-Content $save))"
    Out-Line 'winlogon armed (one-shot)'
  } else {
    foreach ($v in 'AutoAdminLogon', 'AutoLogonCount', 'DefaultPassword') { Remove-ItemProperty $wl -Name $v -ErrorAction SilentlyContinue }
    Set-ItemProperty $wl -Name AutoAdminLogon -Value '0' -Type String
    if ((Get-ItemProperty $wl).DefaultUserName -eq $user) { Set-ItemProperty $wl -Name DefaultUserName -Value '' -Type String }
    Out-Line "lsa DefaultPassword delete rc=$([Lsa]::Store('DefaultPassword', $null))"
    $save = 'C:\ProgramData\akadevmon\probe\passwordless-orig.txt'
    if (Test-Path $save) {
      $orig = (Get-Content $save -Raw).Trim()
      if ($orig -ne '') { Set-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\PasswordLess\Device' -Name DevicePasswordLessBuildVersion -Value ([int]$orig) -Type DWord }
      Remove-Item $save; Out-Line "DevicePasswordLessBuildVersion restored to '$orig'"
    }
    $s = (query session 2>&1) | Where-Object { $_ -match [regex]::Escape($user) }
    if ($s -match '\s(\d+)\s') { logoff $Matches[1]; Out-Line "logged off session $($Matches[1])"; Start-Sleep 10 }
    if (Get-LocalUser -Name $user -ErrorAction SilentlyContinue) { Remove-LocalUser -Name $user; Out-Line 'user removed' }
    $prof = Get-CimInstance Win32_UserProfile | Where-Object { $_.LocalPath -like "*\$user*" }
    foreach ($p in $prof) { try { $p | Remove-CimInstance; Out-Line "profile removed $($p.LocalPath)" } catch { Out-Line "profile remove failed: $($_.Exception.Message)" } }
  }
  $k = Get-ItemProperty $wl
  Out-Line "winlogon AutoAdminLogon=$($k.AutoAdminLogon) DefaultUserName=$($k.DefaultUserName) AutoLogonCount=$($k.AutoLogonCount) plaintextPw=$([bool]$k.DefaultPassword)"
  Out-Line "RESULT autologon_$mode=OK"
} catch { Out-Line "RESULT autologon_$mode=FAIL $($_.Exception.Message)" }
Out-Line 'PROBE_END'
