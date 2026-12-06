$ErrorActionPreference = 'Continue'
$script:n = 0; function O([string]$t) { $script:n++; $t = $t -replace '\s+', ' '; 'L{0:d5}: {1}' -f $script:n, $t.Substring(0, [Math]::Min(300, $t.Length)) }
$mode = '__MODE__'
$orig = 'C:\ProgramData\akadevmon\probe\locmachine-orig.json'
Import-Module International, LanguagePackManagement -ErrorAction SilentlyContinue
function Show([string]$tag) {
  O "$tag systemLocale=$((Get-WinSystemLocale).Name) sysPreferredUI=$((Get-SystemPreferredUILanguage)) tz=$((Get-TimeZone).Id) systemCulture=$((Get-Culture).Name)"
  $n = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Nls\Language' -ErrorAction SilentlyContinue
  $m = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\MUI\Settings' -ErrorAction SilentlyContinue
  O "$tag HKLM Nls Default=$($n.Default) InstallLanguage=$($n.InstallLanguage) MUI.PreferredUILanguages=$($m.PreferredUILanguages -join ',')"
  $d = 'Registry::HKEY_USERS\.DEFAULT\Control Panel'
  O "$tag .DEFAULT LocaleName=$((Get-ItemProperty "$d\International" -EA 0).LocaleName) PreferredUILanguages=$((Get-ItemProperty "$d\Desktop" -EA 0).PreferredUILanguages -join ',') MuiCached=$((Get-ItemProperty "$d\Desktop\MuiCached" -EA 0).MachinePreferredUILanguages -join ',') Geo=$((Get-ItemProperty "$d\International\Geo" -EA 0).Nation)"
  & reg.exe load 'HKU\akdef' 'C:\Users\Default\NTUSER.DAT' *> $null
  $u = 'Registry::HKEY_USERS\akdef\Control Panel'
  O "$tag DefaultUser LocaleName=$((Get-ItemProperty "$u\International" -EA 0).LocaleName) PreferredUILanguages=$((Get-ItemProperty "$u\Desktop" -EA 0).PreferredUILanguages -join ',') Geo=$((Get-ItemProperty "$u\International\Geo" -EA 0).Nation) Keyboard=$((Get-ItemProperty 'Registry::HKEY_USERS\akdef\Keyboard Layout\Preload' -EA 0).'1')"
  [GC]::Collect(); [GC]::WaitForPendingFinalizers()
  & reg.exe unload 'HKU\akdef' *> $null; O "$tag unload exit=$LASTEXITCODE"
  O "$tag rebootPending=$(Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') users=$((query user 2>$null | Measure-Object).Count)"
}
Show 'before'
if ($mode -eq 'apply') {
  if (-not (Test-Path $orig)) { @{ sl = (Get-WinSystemLocale).Name; ui = "$(Get-SystemPreferredUILanguage)"; tz = (Get-TimeZone).Id; c = (Get-Culture).Name } | ConvertTo-Json | Set-Content $orig }
  $lang = '__LANG__'
  Set-WinSystemLocale -SystemLocale $lang; O "Set-WinSystemLocale ok=$?"
  Set-SystemPreferredUILanguage -Language $lang; O "Set-SystemPreferredUILanguage ok=$?"
  Set-TimeZone -Id '__TZ__'; O "Set-TimeZone ok=$?"
  Set-Culture $lang; Set-WinHomeLocation -GeoId __GEO__
  $l = New-WinUserLanguageList $lang; $l.Add('en-US'); Set-WinUserLanguageList $l -Force; Set-WinUILanguageOverride -Language $lang
  O "system-account culture/list/override ok=$?"
  Copy-UserInternationalSettingsToSystem -WelcomeScreen $true -NewUser $true; O "Copy-UserInternationalSettingsToSystem ok=$?"
  Show 'after-apply'
}
elseif ($mode -eq 'revert') {
  $o = Get-Content $orig -Raw | ConvertFrom-Json
  Set-WinSystemLocale -SystemLocale $o.sl; Set-SystemPreferredUILanguage -Language $o.ui; Set-TimeZone -Id $o.tz
  Set-Culture $o.c; Set-WinHomeLocation -GeoId 244; Set-WinUserLanguageList (New-WinUserLanguageList $o.c) -Force; Set-WinUILanguageOverride -Language $o.ui
  Copy-UserInternationalSettingsToSystem -WelcomeScreen $true -NewUser $true; O "revert ok=$?"
  Show 'after-revert'
}
