# System task, read-only: credential providers, filters and the Windows 11 passwordless switch (autologon needs the password provider).
$ErrorActionPreference = 'Continue'
$script:n = 0
function Out-Line([string]$t) { $script:n++; 'L{0:d5}: {1}' -f $script:n, $t }
$pl = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\PasswordLess\Device' -ErrorAction SilentlyContinue
Out-Line "DevicePasswordLessBuildVersion=$(if ($pl) { $pl.DevicePasswordLessBuildVersion } else { '(key absent)' })"
foreach ($p in 'HKLM:\SOFTWARE\Microsoft\PolicyManager\current\device\Authentication', 'HKLM:\SOFTWARE\Microsoft\PolicyManager\default\Authentication\EnablePasswordlessExperience', 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\CredentialProviders', 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System') {
  $k = Get-ItemProperty $p -ErrorAction SilentlyContinue
  if ($k) { $k.PSObject.Properties | Where-Object { $_.Name -notmatch '^PS|_ProviderSet|_WinningProvider|ConfigureWebSignInAllowedUrls' } | ForEach-Object { Out-Line "$($p.Split('\')[-1]).$($_.Name)=$($_.Value)" } }
}
$auth = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Authentication'
$lu = Get-ItemProperty "$auth\LogonUI" -ErrorAction SilentlyContinue
foreach ($v in 'LastLoggedOnProvider', 'LastLoggedOnUser', 'LastLoggedOnSAMUser', 'SelectedUserSID', 'ShowTabletKeyboard') { if ($lu.$v) { Out-Line "LogonUI.$v=$($lu.$v)" } }
function Name($guid) { $n = (Get-ItemProperty "Registry::HKEY_CLASSES_ROOT\CLSID\$guid" -ErrorAction SilentlyContinue).'(default)'; if ($n) { $n } else { '?' } }
Out-Line '== credential provider filters'
Get-ChildItem "$auth\Credential Provider Filters" -ErrorAction SilentlyContinue | ForEach-Object { $d = Get-ItemProperty $_.PSPath; Out-Line "filter $($_.PSChildName) $($d.'(default)') | $(Name $_.PSChildName) disabled=$($d.Disabled)" }
Out-Line '== credential providers (non-default names or disabled)'
Get-ChildItem "$auth\Credential Providers" -ErrorAction SilentlyContinue | ForEach-Object { $d = Get-ItemProperty $_.PSPath; Out-Line "cp $($_.PSChildName) $($d.'(default)') disabled=$($d.Disabled)" }
Out-Line '== Cloud PC / AVD SSO'
foreach ($p in 'HKLM:\SOFTWARE\Microsoft\RDInfraAgent', 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server', 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services') {
  $k = Get-ItemProperty $p -ErrorAction SilentlyContinue
  if ($k) { $k.PSObject.Properties | Where-Object { $_.Name -match 'fDenyTSConnections|fSingleSessionPerUser|IsRegistered|SSO|Aad|fDisableAutoReconnect|MaxDisconnectionTime|MaxIdleTime|RemoteAppLogoffTimeLimit|fResetBroken' } | ForEach-Object { Out-Line "$($p.Split('\')[-1]).$($_.Name)=$($_.Value)" } }
}
Out-Line 'PROBE_END'
