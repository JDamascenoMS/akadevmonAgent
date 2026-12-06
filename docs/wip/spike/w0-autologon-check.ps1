# System task, read-only: can this box auto-logon a local account? Lists the policies that would block it.
$ErrorActionPreference = 'Continue'
$script:n = 0
function Out-Line([string]$t) { $script:n++; 'L{0:d5}: {1}' -f $script:n, $t }
function Show-Values([string]$path, [string[]]$names) {
  $k = Get-ItemProperty $path -ErrorAction SilentlyContinue
  foreach ($v in $names) { if ($null -ne $k.$v -and "$($k.$v)" -ne '') { Out-Line "$($path.Split('\')[-1]).$v=$(("$($k.$v)" -replace '\s+', ' ').Substring(0, [Math]::Min(80, "$($k.$v)".Length)))" } }
}
Out-Line '== winlogon / system policies'
Show-Values 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon' @('AutoAdminLogon', 'DefaultUserName', 'DefaultDomainName', 'AutoLogonCount', 'ForceAutoLogon', 'AutoLogonSID')
Show-Values 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' @('legalnoticecaption', 'legalnoticetext', 'scforceoption', 'DisableCAD', 'InactivityTimeoutSecs', 'DontDisplayLastUserName', 'EnableFirstLogonAnimation', 'DisableAutomaticRestartSignOn', 'EnableLUA', 'FilterAdministratorToken')
Show-Values 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System' @('ExcludedCredentialProviders', 'DisableLockScreenAppNotifications', 'AllowDomainPINLogon')
Show-Values 'HKLM:\SOFTWARE\Policies\Microsoft\PassportForWork' @('Enabled', 'RequireSecurityDevice')
Show-Values 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Personalization' @('NoLockScreen')
Out-Line '== MDM (PolicyManager current device)'
foreach ($area in 'LocalPoliciesSecurityOptions', 'DeviceLock', 'Authentication', 'UserRights', 'WindowsLogon') {
  $p = "HKLM:\SOFTWARE\Microsoft\PolicyManager\current\device\$area"
  $k = Get-ItemProperty $p -ErrorAction SilentlyContinue
  if ($k) { $k.PSObject.Properties | Where-Object { $_.Name -notmatch '^PS|_ProviderSet|_WinningProvider' } | ForEach-Object { Out-Line ("$area.$($_.Name)=" + ("$($_.Value)" -replace '\s+', ' ').Substring(0, [Math]::Min(90, "$($_.Value)".Length))) } }
}
Out-Line '== user rights'
$inf = Join-Path $env:TEMP 'akadevmon-rights.inf'
secedit /export /areas USER_RIGHTS /cfg $inf | Out-Null
Get-Content $inf -ErrorAction SilentlyContinue | Where-Object { $_ -match '^(SeInteractiveLogonRight|SeDenyInteractiveLogonRight|SeRemoteInteractiveLogonRight|SeDenyRemoteInteractiveLogonRight)' } | ForEach-Object { Out-Line $_ }
Remove-Item $inf -ErrorAction SilentlyContinue
Out-Line '== accounts'
(net accounts 2>&1) | Where-Object { $_ -match 'password|lockout' } | ForEach-Object { Out-Line ($_ -replace '\s{2,}', ' ') }
Get-LocalUser | ForEach-Object { Out-Line "localUser $($_.Name) enabled=$($_.Enabled)" }
Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction SilentlyContinue | ForEach-Object { Out-Line "admins: $($_.Name) ($($_.PrincipalSource))" }
Out-Line "dsregcmd: $(((dsregcmd /status) -match 'AzureAdJoined|DomainJoined|EnterpriseJoined' | ForEach-Object { $_.Trim() }) -join '; ')"
Out-Line "lang task: $(if (Test-Path 'C:\ProgramData\akadevmon\probe\lang.txt') { (Get-Content 'C:\ProgramData\akadevmon\probe\lang.txt' | Select-Object -Last 2) -join ' | ' } else { 'none' })"
Out-Line 'PROBE_END'
