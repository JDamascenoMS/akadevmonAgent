param(
    [Parameter(Mandatory)][string] $Mode,
    [Parameter(Mandatory)][string] $Username
)

# Prepares a local, non-administrator test user whose desktop session starts
# automatically at boot, so headed UI tests can run in a real interactive
# session.
#
# Configure: creates the user (or resets the password of a user this script
# created earlier) with a random password generated here, stores the password
# as the LSA secret DefaultPassword (never in the registry), enables automatic
# sign-in and turns off idle locking, sleep and the first sign-in screens. The
# password is never written to output, files or the registry.
#
# Verify: after a restart, waits until the user's desktop (explorer.exe) is
# running unlocked in the active console session.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$allowedModes = @('Configure', 'Verify')
$reservedNames = @(
    'administrator', 'admin', 'user', 'user1', 'test', 'user2', 'test1',
    'user3', 'admin1', '123', 'a', 'actuser', 'adm', 'admin2', 'aspnet',
    'backup', 'console', 'david', 'guest', 'john', 'owner', 'root', 'server',
    'sql', 'support', 'support_388945a0', 'sys', 'test2', 'test3',
    'defaultaccount', 'wdagutilityaccount'
)
$accountMarker = 'Agency interactive test user'
$administratorsSid = 'S-1-5-32-544'
$usersSid = 'S-1-5-32-545'
$passwordLength = 32
$verifyTimeoutSeconds = 600
$verifyPollSeconds = 10

if ($allowedModes -cnotcontains $Mode) {
    throw "Unsupported Mode '$Mode'."
}
if ($Username -cnotmatch '^[a-z][a-z0-9]{2,19}$') {
    throw "Invalid Username '$Username'."
}
if ($reservedNames -ccontains $Username) {
    throw "Username '$Username' is reserved."
}
if (-not [Security.Principal.WindowsIdentity]::GetCurrent().IsSystem) {
    throw 'This script must run as SYSTEM through Azure Run Command.'
}
if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
    throw 'This script must run in 64-bit PowerShell.'
}

$nativeSource = @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

namespace AgencyInteractiveSession
{
    public static class LsaSecret
    {
        [StructLayout(LayoutKind.Sequential)]
        private struct LSA_UNICODE_STRING
        {
            public ushort Length;
            public ushort MaximumLength;
            public IntPtr Buffer;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct LSA_OBJECT_ATTRIBUTES
        {
            public int Length;
            public IntPtr RootDirectory;
            public IntPtr ObjectName;
            public uint Attributes;
            public IntPtr SecurityDescriptor;
            public IntPtr SecurityQualityOfService;
        }

        private const uint POLICY_CREATE_SECRET = 0x00000020;

        [DllImport("advapi32.dll")]
        private static extern uint LsaOpenPolicy(IntPtr systemName, ref LSA_OBJECT_ATTRIBUTES objectAttributes, uint desiredAccess, out IntPtr policyHandle);

        [DllImport("advapi32.dll")]
        private static extern uint LsaStorePrivateData(IntPtr policyHandle, ref LSA_UNICODE_STRING keyName, ref LSA_UNICODE_STRING privateData);

        [DllImport("advapi32.dll")]
        private static extern uint LsaClose(IntPtr policyHandle);

        [DllImport("advapi32.dll")]
        private static extern int LsaNtStatusToWinError(uint status);

        // value points to an unmanaged UTF-16 buffer of length characters, so
        // the secret never has to exist as a managed string.
        public static void Store(string keyName, IntPtr value, int length)
        {
            if (string.IsNullOrEmpty(keyName) || keyName.Length > 64)
            {
                throw new ArgumentException("Invalid LSA secret name.", "keyName");
            }
            if (value == IntPtr.Zero || length < 1 || length > 256)
            {
                throw new ArgumentOutOfRangeException("length");
            }

            LSA_OBJECT_ATTRIBUTES attributes = new LSA_OBJECT_ATTRIBUTES();
            attributes.Length = Marshal.SizeOf(typeof(LSA_OBJECT_ATTRIBUTES));
            IntPtr policy;
            uint status = LsaOpenPolicy(IntPtr.Zero, ref attributes, POLICY_CREATE_SECRET, out policy);
            if (status != 0)
            {
                throw new Win32Exception(LsaNtStatusToWinError(status));
            }

            IntPtr keyBuffer = Marshal.StringToHGlobalUni(keyName);
            try
            {
                LSA_UNICODE_STRING key = new LSA_UNICODE_STRING();
                key.Buffer = keyBuffer;
                key.Length = (ushort)(keyName.Length * 2);
                key.MaximumLength = (ushort)(keyName.Length * 2);

                LSA_UNICODE_STRING data = new LSA_UNICODE_STRING();
                data.Buffer = value;
                data.Length = (ushort)(length * 2);
                data.MaximumLength = (ushort)(length * 2);

                status = LsaStorePrivateData(policy, ref key, ref data);
                if (status != 0)
                {
                    throw new Win32Exception(LsaNtStatusToWinError(status));
                }
            }
            finally
            {
                Marshal.FreeHGlobal(keyBuffer);
                LsaClose(policy);
            }
        }
    }

    public static class ConsoleSession
    {
        [DllImport("kernel32.dll")]
        public static extern uint WTSGetActiveConsoleSessionId();
    }
}
'@

function Get-MachineRegistryKey {
    param(
        [Parameter(Mandatory)][string] $SubKey,
        [switch] $Create
    )

    # The 64-bit view is explicit so Winlogon settings are never redirected.
    $root = [Microsoft.Win32.RegistryKey]::OpenBaseKey(
        [Microsoft.Win32.RegistryHive]::LocalMachine,
        [Microsoft.Win32.RegistryView]::Registry64
    )
    try {
        if ($Create) {
            return $root.CreateSubKey($SubKey)
        }
        return $root.OpenSubKey($SubKey, $true)
    }
    finally {
        $root.Dispose()
    }
}

function Set-MachineRegistryValue {
    param(
        [Parameter(Mandatory)][string] $SubKey,
        [Parameter(Mandatory)][string] $Name,
        [Parameter(Mandatory)] $Value,
        [Parameter(Mandatory)][Microsoft.Win32.RegistryValueKind] $Kind
    )

    $key = Get-MachineRegistryKey -SubKey $SubKey -Create
    try {
        $key.SetValue($Name, $Value, $Kind)
    }
    finally {
        $key.Dispose()
    }
}

function Remove-MachineRegistryValue {
    param(
        [Parameter(Mandatory)][string] $SubKey,
        [Parameter(Mandatory)][string] $Name
    )

    $key = Get-MachineRegistryKey -SubKey $SubKey
    if ($key) {
        try {
            $key.DeleteValue($Name, $false)
        }
        finally {
            $key.Dispose()
        }
    }
}

function Get-MachineRegistryValue {
    param(
        [Parameter(Mandatory)][string] $SubKey,
        [Parameter(Mandatory)][string] $Name
    )

    $key = Get-MachineRegistryKey -SubKey $SubKey
    if (-not $key) {
        return $null
    }
    try {
        return $key.GetValue($Name, $null)
    }
    finally {
        $key.Dispose()
    }
}

function Test-LocalGroupMembership {
    param(
        [Parameter(Mandatory)][string] $GroupSid,
        [Parameter(Mandatory)][string] $Member
    )

    # ADSI is used because Get-LocalGroupMember fails on Microsoft Entra joined
    # machines whose groups contain cloud SIDs.
    $groupName = (New-Object System.Security.Principal.SecurityIdentifier($GroupSid)).Translate(
        [System.Security.Principal.NTAccount]
    ).Value.Split('\')[-1]
    $group = [ADSI] "WinNT://$env:COMPUTERNAME/$groupName,group"
    return [bool] $group.PSBase.Invoke('IsMember', "WinNT://$env:COMPUTERNAME/$Member")
}

function Assert-TestAccount {
    param([Parameter(Mandatory)] $Account)

    if ($Account.Description -cne $accountMarker) {
        throw "Local account '$Username' already exists and was not created by this tool. Choose another interactiveTestSession.username."
    }
    if (Test-LocalGroupMembership -GroupSid $administratorsSid -Member $Username) {
        throw "Local account '$Username' is a member of Administrators. The interactive test user must not be an administrator."
    }
}

function Get-RandomIndex {
    param(
        [Parameter(Mandatory)][System.Security.Cryptography.RandomNumberGenerator] $Generator,
        [Parameter(Mandatory)][int] $Count
    )

    # Rejection sampling keeps every index equally likely.
    $bytes = New-Object byte[] 4
    $limit = [uint64] [uint32]::MaxValue + 1
    $limit -= $limit % [uint64] $Count
    do {
        $Generator.GetBytes($bytes)
        $value = [uint64] [BitConverter]::ToUInt32($bytes, 0)
    } while ($value -ge $limit)
    return [int] ($value % [uint64] $Count)
}

function Test-CharactersContain {
    param(
        [Parameter(Mandatory)][char[]] $Characters,
        [Parameter(Mandatory)][string] $Value
    )

    for ($start = 0; $start -le $Characters.Length - $Value.Length; $start++) {
        $matched = $true
        for ($offset = 0; $offset -lt $Value.Length; $offset++) {
            if ([char]::ToLowerInvariant($Characters[$start + $offset]) -cne $Value[$offset]) {
                $matched = $false
                break
            }
        }
        if ($matched) {
            return $true
        }
    }
    return $false
}

function New-RandomPassword {
    # Returns a SecureString built character by character; the password is
    # never a managed string. It contains upper and lower case letters, digits
    # and symbols, and never the user name, to meet Windows complexity rules.
    $classes = @(
        'ABCDEFGHJKLMNPQRSTUVWXYZ',
        'abcdefghijkmnopqrstuvwxyz',
        '23456789',
        '!#%*+-=?@^_'
    )
    $all = -join $classes
    $generator = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $characters = New-Object char[] $passwordLength
    try {
        do {
            for ($index = 0; $index -lt $passwordLength; $index++) {
                $source = if ($index -lt $classes.Count) { $classes[$index] } else { $all }
                $characters[$index] = $source[(Get-RandomIndex -Generator $generator -Count $source.Length)]
            }
            for ($index = $passwordLength - 1; $index -gt 0; $index--) {
                $swap = Get-RandomIndex -Generator $generator -Count ($index + 1)
                $held = $characters[$index]
                $characters[$index] = $characters[$swap]
                $characters[$swap] = $held
            }
        } while (Test-CharactersContain -Characters $characters -Value $Username)

        $password = New-Object System.Security.SecureString
        foreach ($character in $characters) {
            $password.AppendChar($character)
        }
        $password.MakeReadOnly()
        return $password
    }
    finally {
        [Array]::Clear($characters, 0, $characters.Length)
        $generator.Dispose()
    }
}

function Invoke-PowerCfg {
    param([Parameter(Mandatory)][string[]] $Arguments)

    & (Join-Path $env:SystemRoot 'System32\powercfg.exe') @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "powercfg $($Arguments -join ' ') failed with exit code $LASTEXITCODE."
    }
}

function Get-DesktopState {
    $sessionId = [AgencyInteractiveSession.ConsoleSession]::WTSGetActiveConsoleSessionId()
    if ($sessionId -eq [uint32]::MaxValue) {
        return [pscustomobject]@{ Ready = $false; SessionId = $null; Reason = 'no session is attached to the console' }
    }

    $explorers = @(Get-CimInstance -ClassName Win32_Process -Filter "Name = 'explorer.exe' AND SessionId = $sessionId")
    $owned = $false
    foreach ($explorer in $explorers) {
        $owner = Invoke-CimMethod -InputObject $explorer -MethodName GetOwner
        if ($owner.ReturnValue -eq 0 -and $owner.User -ieq $Username -and $owner.Domain -ieq $env:COMPUTERNAME) {
            $owned = $true
            break
        }
    }
    if (-not $owned) {
        return [pscustomobject]@{ Ready = $false; SessionId = $sessionId; Reason = "the console session has no desktop owned by $env:COMPUTERNAME\$Username" }
    }

    $logonUi = @(Get-Process -Name LogonUI -ErrorAction SilentlyContinue | Where-Object SessionId -eq $sessionId)
    if ($logonUi.Count -gt 0) {
        return [pscustomobject]@{ Ready = $false; SessionId = $sessionId; Reason = 'the console session is showing the sign-in or lock screen' }
    }
    return [pscustomobject]@{ Ready = $true; SessionId = $sessionId; Reason = $null }
}

function Assert-NoScreenSaver {
    param([Parameter(Mandatory)][string] $UserSid)

    foreach ($subKey in @(
        "$UserSid\Control Panel\Desktop",
        "$UserSid\Software\Policies\Microsoft\Windows\Control Panel\Desktop"
    )) {
        $key = [Microsoft.Win32.Registry]::Users.OpenSubKey($subKey)
        if (-not $key) {
            continue
        }
        try {
            $program = [string] $key.GetValue('SCRNSAVE.EXE', '')
            $active = [string] $key.GetValue('ScreenSaveActive', '1')
        }
        finally {
            $key.Dispose()
        }
        if ($program -and $active -ne '0') {
            throw "A screen saver is configured for '$Username' ($subKey); it would cover or lock the test desktop."
        }
    }
}

$winlogon = 'SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
$systemPolicies = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'

Add-Type -TypeDefinition $nativeSource

$existing = @(Get-LocalUser -Name $Username -ErrorAction SilentlyContinue)

if ($Mode -ceq 'Verify') {
    if ($existing.Count -eq 0) {
        throw "Local account '$Username' does not exist. Run the Configure step first."
    }
    Assert-TestAccount -Account $existing[0]
    if ((Get-MachineRegistryValue -SubKey $winlogon -Name 'AutoAdminLogon') -cne '1' -or
        (Get-MachineRegistryValue -SubKey $winlogon -Name 'DefaultUserName') -cne $Username) {
        throw "Automatic sign-in is not configured for '$Username'."
    }

    $deadline = (Get-Date).AddSeconds($verifyTimeoutSeconds)
    do {
        $state = Get-DesktopState
        if ($state.Ready) {
            break
        }
        Start-Sleep -Seconds $verifyPollSeconds
    } while ((Get-Date) -lt $deadline)
    if (-not $state.Ready) {
        throw "The interactive test session did not start within $verifyTimeoutSeconds seconds: $($state.Reason). Group Policy or Intune settings such as a sign-in message can block automatic sign-in."
    }

    Assert-NoScreenSaver -UserSid $existing[0].SID.Value
    Write-Output "AGENCY_SESSION user=$Username session=$($state.SessionId) state=active"
    return
}

# Configure. Everything that can refuse runs before the first change.
if ($existing.Count -gt 0) {
    Assert-TestAccount -Account $existing[0]
}
foreach ($noticeValue in @('legalnoticecaption', 'legalnoticetext')) {
    if ([string] (Get-MachineRegistryValue -SubKey $systemPolicies -Name $noticeValue)) {
        throw "A sign-in message is configured ($noticeValue). Windows cannot sign in automatically while it is set; it is usually applied by Group Policy or Intune."
    }
}

$password = New-RandomPassword
try {
    if ($existing.Count -eq 0) {
        New-LocalUser -Name $Username -Password $password -Description $accountMarker `
            -FullName $accountMarker -PasswordNeverExpires -UserMayNotChangePassword `
            -AccountNeverExpires | Out-Null
    }
    else {
        Set-LocalUser -Name $Username -Password $password -PasswordNeverExpires $true `
            -UserMayChangePassword $false -AccountNeverExpires
        Enable-LocalUser -Name $Username
    }
    if (-not (Test-LocalGroupMembership -GroupSid $usersSid -Member $Username)) {
        Add-LocalGroupMember -SID $usersSid -Member $Username
    }

    $pointer = [Runtime.InteropServices.Marshal]::SecureStringToGlobalAllocUnicode($password)
    try {
        [AgencyInteractiveSession.LsaSecret]::Store('DefaultPassword', $pointer, $password.Length)
    }
    finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeGlobalAllocUnicode($pointer)
    }
}
finally {
    $password.Dispose()
}

# Winlogon prefers a plaintext DefaultPassword value over the LSA secret, so
# any such value is removed rather than written.
Remove-MachineRegistryValue -SubKey $winlogon -Name 'DefaultPassword'
Remove-MachineRegistryValue -SubKey $winlogon -Name 'AutoLogonCount'
Set-MachineRegistryValue -SubKey $winlogon -Name 'DefaultUserName' -Value $Username -Kind String
Set-MachineRegistryValue -SubKey $winlogon -Name 'DefaultDomainName' -Value $env:COMPUTERNAME -Kind String
Set-MachineRegistryValue -SubKey $winlogon -Name 'AutoAdminLogon' -Value '1' -Kind String

# Windows 11 hides password sign-in, which automatic sign-in needs, when
# passwordless sign-in is required.
Set-MachineRegistryValue -SubKey 'SOFTWARE\Microsoft\Windows NT\CurrentVersion\PasswordLess\Device' `
    -Name 'DevicePasswordLessBuildVersion' -Value 0 -Kind DWord
Set-MachineRegistryValue -SubKey $systemPolicies -Name 'InactivityTimeoutSecs' -Value 0 -Kind DWord
Set-MachineRegistryValue -SubKey $systemPolicies -Name 'EnableFirstLogonAnimation' -Value 0 -Kind DWord
Set-MachineRegistryValue -SubKey 'SOFTWARE\Policies\Microsoft\Windows\OOBE' `
    -Name 'DisablePrivacyExperience' -Value 1 -Kind DWord

Invoke-PowerCfg -Arguments @('/change', 'monitor-timeout-ac', '0')
Invoke-PowerCfg -Arguments @('/change', 'standby-timeout-ac', '0')
Invoke-PowerCfg -Arguments @('/setacvalueindex', 'SCHEME_CURRENT', 'SUB_NONE', 'CONSOLELOCK', '0')
Invoke-PowerCfg -Arguments @('/setactive', 'SCHEME_CURRENT')

Write-Output "AGENCY_SESSION user=$Username state=configured restart=required"
