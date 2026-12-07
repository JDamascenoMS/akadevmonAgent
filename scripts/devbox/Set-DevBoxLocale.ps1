# Dev Center System task (SYSTEM, session 0, Windows PowerShell 5.1).
# Mode apply sets the machine's language for non-Unicode programs, preferred UI
# language and time zone, sets SYSTEM's formats, location and languages, and copies them
# to the welcome screen and to new user profiles. It takes effect after a restart and
# does not change existing user profiles. Mode verify reports the settings.
param(
    [Parameter(Mandatory = $true)][string] $Mode,
    [Parameter(Mandatory = $true)][string] $DisplayLanguage,
    [Parameter(Mandatory = $true)][string] $RegionalFormat,
    [Parameter(Mandatory = $true)][string] $SystemLocale,
    [string] $TimeZoneBase64 = ''
)
$ErrorActionPreference = 'Stop'
$hive = 'HKU\akadevmon-default'

if (@('apply', 'verify') -cnotcontains $Mode) { throw 'Mode must be apply or verify.' }
foreach ($tag in @($DisplayLanguage, $RegionalFormat, $SystemLocale)) {
    if ($tag -cnotmatch '^[a-z]{2,3}-[A-Z]{2}$') { throw "'$tag' is not a language tag." }
}
$timeZone = ''
if ($TimeZoneBase64) {
    $timeZone = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($TimeZoneBase64))
    if ($timeZone -cnotmatch '^[A-Za-z0-9 .+-]{1,64}$') { throw 'The time zone ID is not allowed.' }
}
Import-Module International, LanguagePackManagement

function Invoke-RegTool([string[]] $ArgumentList) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $null = & reg.exe @ArgumentList 2>&1
        return $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previous
    }
}

function Get-LocaleName([string] $KeyPath) {
    $item = Get-ItemProperty -LiteralPath "Registry::$KeyPath\Control Panel\International" -ErrorAction SilentlyContinue
    if ($item) { return [string] $item.LocaleName }
    return ''
}

function Get-InstalledLanguageId {
    # As SYSTEM, Get-InstalledLanguage writes its whole list as one object; unroll it.
    Get-InstalledLanguage | ForEach-Object { $_ } | ForEach-Object { [string] $_.LanguageId }
}

if ($Mode -ceq 'apply') {
    $installed = @(Get-InstalledLanguageId)
    if ($installed -cnotcontains $DisplayLanguage) { throw "Language $DisplayLanguage is not installed. Installed: $($installed -join ', ')" }
    Set-WinSystemLocale -SystemLocale $SystemLocale
    Set-SystemPreferredUILanguage -Language $DisplayLanguage
    if ($timeZone) { Set-TimeZone -Id $timeZone }
    Set-Culture -CultureInfo $RegionalFormat
    Set-WinHomeLocation -GeoId (New-Object Globalization.RegionInfo $RegionalFormat).GeoId
    $languages = New-WinUserLanguageList $DisplayLanguage
    if ($DisplayLanguage -cne 'en-US') { $languages.Add('en-US') }
    Set-WinUserLanguageList -LanguageList $languages -Force
    Set-WinUILanguageOverride -Language $DisplayLanguage
    Copy-UserInternationalSettingsToSystem -WelcomeScreen $true -NewUser $true
    'LOCALE_APPLIED'
    return
}

"SYSTEM_LOCALE=$((Get-WinSystemLocale).Name)"
"UI_LANGUAGE=$(@(Get-SystemPreferredUILanguage) -join ',')"
"TIME_ZONE=$((Get-TimeZone).Id)"
"CULTURE=$((Get-Culture).Name)"
"DEFAULT_LOCALE=$(Get-LocaleName 'HKEY_USERS\.DEFAULT')"
$defaultUser = ''
if ((Invoke-RegTool @('load', $hive, "$env:SystemDrive\Users\Default\NTUSER.DAT")) -eq 0) {
    try {
        $defaultUser = Get-LocaleName 'HKEY_USERS\akadevmon-default'
    }
    finally {
        [GC]::Collect()
        [GC]::WaitForPendingFinalizers()
        $null = Invoke-RegTool @('unload', $hive)
    }
}
"DEFAULTUSER_LOCALE=$defaultUser"
"REBOOT_PENDING=$(Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending')"
'LOCALE_VERIFIED'
