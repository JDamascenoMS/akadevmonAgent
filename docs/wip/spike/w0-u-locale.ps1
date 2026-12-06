param([string]$Result, [string]$Done)
# User session: test 0.4. __MODE__ = apply | revert. Settings are checked from a NEW process.
$ErrorActionPreference = 'Continue'
$mode = '__MODE__'
function W([string]$t) { Add-Content -Encoding utf8 $Result $t }
function Show([string]$label) {
  $cmd = '$o = Get-WinUILanguageOverride; "culture=$((Get-Culture).Name) ui=$((Get-UICulture).Name) override=$($o.Name) home=$((Get-WinHomeLocation).HomeLocation) tz=$((Get-TimeZone).Id) date=$((Get-Date).ToString()) langs=$((Get-WinUserLanguageList).LanguageTag -join ",") sysLocale=$((Get-WinSystemLocale).Name)"'
  $o = & powershell.exe -NoProfile -Command $cmd 2>&1
  W "$label (new process): $o"
}
try {
  W "identity=$([Security.Principal.WindowsIdentity]::GetCurrent().Name) session=$((Get-Process -Id $PID).SessionId) mode=$mode"
  Show 'before'
  $installed = @()
  try { $installed = @(Get-InstalledLanguage | ForEach-Object LanguageId) } catch { W "Get-InstalledLanguage: $($_.Exception.Message)" }
  W "installedLanguages=$($installed -join ',')"
  if ($mode -eq 'apply') {
    try { Set-Culture ja-JP -ErrorAction Stop; W 'Set-Culture ja-JP ok' } catch { W "Set-Culture: $($_.Exception.Message)" }
    try { Set-WinHomeLocation -GeoId 122 -ErrorAction Stop; W 'Set-WinHomeLocation 122 ok' } catch { W "Set-WinHomeLocation: $($_.Exception.Message)" }
    try {
      $l = Get-WinUserLanguageList; if (-not ($l.LanguageTag -contains 'ja')) { $l.Add('ja-JP') }
      Set-WinUserLanguageList $l -Force -ErrorAction Stop; W 'Set-WinUserLanguageList +ja-JP ok'
    } catch { W "Set-WinUserLanguageList: $($_.Exception.Message)" }
    try { Set-WinUILanguageOverride -Language ja-JP -ErrorAction Stop; W 'Set-WinUILanguageOverride ja-JP ok' } catch { W "Set-WinUILanguageOverride: $($_.Exception.Message)" }
  } else {
    try { Set-Culture en-US; Set-WinHomeLocation -GeoId 244; Set-WinUILanguageOverride -Language en-US; W 'reverted culture/home/override' } catch { W "revert: $($_.Exception.Message)" }
    try { Set-WinUserLanguageList (New-WinUserLanguageList en-US) -Force; W 'reverted language list' } catch { W "revert list: $($_.Exception.Message)" }
  }
  Show 'after'
  W ("same-process culture=" + [Globalization.CultureInfo]::CurrentCulture.Name + " (expected stale)")
} catch { W "error: $($_.Exception.Message)" }
finally { Set-Content $Done 'x' }
