# Dev Center System task (SYSTEM, session 0, Windows PowerShell 5.1).
# Prepares the box for an unattended on-box Copilot run: folders and ACLs, the
# pinned Copilot CLI, a fresh RSA key for the token, and the constrained
# elevated Visual Studio helper task. Safe to run again.
# Mode System (System-only runs) prepares only the folders and ACLs; it needs no
# user session and installs nothing.
param(
    [string] $Mode = 'User',
    [string] $CliVersion = '',
    [string] $CliSha256 = ''
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$base = 'C:\ProgramData\akadevmon'
$helperTask = 'akadevmon-vs-elevated'
$copilotTask = 'akadevmon-copilot'

if (@('User', 'System') -cnotcontains $Mode) { throw 'Mode must be User or System.' }
if ($Mode -ceq 'User') {
    if ($CliVersion -cnotmatch '^\d{1,4}\.\d{1,4}\.\d{1,6}$') { throw 'CliVersion is not a version number.' }
    if ($CliSha256 -cnotmatch '^[0-9a-f]{64}$') { throw 'CliSha256 is not a SHA-256.' }
}
elseif ($CliVersion -or $CliSha256) {
    throw 'System mode does not install Copilot CLI.'
}

function Invoke-NativeTool([string] $FilePath, [string[]] $ArgumentList) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = @(& $FilePath @ArgumentList 2>&1 | ForEach-Object { [string] $_ })
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previous
    }
    if ($code -ne 0) { throw "$FilePath exited with $code`: $($output -join ' ')" }
}

function Get-InteractiveUser {
    $owners = @()
    foreach ($process in @(Get-CimInstance Win32_Process -Filter "Name='explorer.exe'")) {
        $sid = (Invoke-CimMethod -InputObject $process -MethodName GetOwnerSid).Sid
        $owner = Invoke-CimMethod -InputObject $process -MethodName GetOwner
        if ($sid) { $owners += New-Object psobject -Property @{ Sid = $sid; User = "$($owner.Domain)\$($owner.User)"; Session = $process.SessionId } }
    }
    $distinct = @($owners | Sort-Object Sid -Unique)
    if ($distinct.Count -gt 1) { throw "More than one user is signed in: $(@($distinct | ForEach-Object { $_.User }) -join ', ')." }
    if ($distinct.Count -eq 0) { return $null }
    return $distinct[0]
}

function Get-FileSha256([string] $Path) {
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

$existing = Get-ScheduledTask -TaskName $copilotTask -ErrorAction SilentlyContinue
if ($existing -and $existing.State -eq 'Running') { throw 'A Copilot run is still in progress on this box.' }

# Admin-owned base readable by users. /reset drops any grant left on older runs;
# the user's grants are added back below once the signed-in user is known.
foreach ($folder in @('', 'bin', 'copilot', 'keys', 'requests', 'state', 'runs', 'verify')) {
    New-Item -ItemType Directory -Force -Path (Join-Path $base $folder) | Out-Null
}
Invoke-NativeTool icacls.exe @($base, '/inheritance:r', '/grant:r', '*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F', '*S-1-5-32-545:(OI)(CI)RX')
Invoke-NativeTool icacls.exe @($base, '/setowner', '*S-1-5-32-544', '/T', '/C', '/Q')
Invoke-NativeTool icacls.exe @("$base\*", '/reset', '/T', '/C', '/Q')
foreach ($private in @('state', 'verify')) {
    Invoke-NativeTool icacls.exe @((Join-Path $base $private), '/inheritance:r', '/grant:r', '*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F')
}
Remove-Item -LiteralPath "$base\keys\run.key", "$base\keys\run.pub.xml" -Force -ErrorAction SilentlyContinue
'FOLDERS_OK'
if ($Mode -ceq 'System') {
    'SYSTEM_OK'
    return
}

$user = Get-InteractiveUser
if (-not $user) {
    'NO_USER_SESSION'
    return
}
"USER=$($user.User)"
"SID=$($user.Sid)"
"SESSION=$($user.Session)"
Invoke-NativeTool icacls.exe @("$base\keys", '/inheritance:r', '/grant:r', '*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F', "*$($user.Sid):(OI)(CI)R")
Invoke-NativeTool icacls.exe @("$base\requests", '/grant', "*$($user.Sid):(OI)(CI)M")
Remove-Item -LiteralPath "$base\requests\vs-request.json", "$base\requests\vs-result.json" -Force -ErrorAction SilentlyContinue

# Pinned Copilot CLI. install.json records what was verified at install time.
$cliDirectory = "$base\copilot\$CliVersion"
$cliExe = "$cliDirectory\copilot.exe"
$marker = "$cliDirectory\install.json"
$installed = $false
if ((Test-Path -LiteralPath $marker) -and (Test-Path -LiteralPath $cliExe)) {
    $record = Get-Content -LiteralPath $marker -Raw | ConvertFrom-Json
    $installed = $record.zipSha256 -ceq $CliSha256 -and $record.exeSha256 -ceq (Get-FileSha256 $cliExe)
}
if ($installed) {
    'CLI=present'
}
else {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $zip = "$base\copilot\download-$CliVersion.zip"
    $staging = "$base\copilot\$CliVersion.staging"
    Remove-Item -LiteralPath $zip, $staging -Recurse -Force -ErrorAction SilentlyContinue
    Invoke-WebRequest -Uri "https://github.com/github/copilot-cli/releases/download/v$CliVersion/copilot-win32-x64.zip" -OutFile $zip -UseBasicParsing
    $actual = Get-FileSha256 $zip
    if ($actual -cne $CliSha256) {
        Remove-Item -LiteralPath $zip -Force
        throw "The Copilot CLI download has SHA-256 $actual, not the pinned $CliSha256."
    }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::ExtractToDirectory($zip, $staging)
    Remove-Item -LiteralPath $zip -Force
    if (-not (Test-Path -LiteralPath "$staging\copilot.exe")) { throw 'The Copilot CLI archive has no copilot.exe at its root.' }
    Remove-Item -LiteralPath $cliDirectory -Recurse -Force -ErrorAction SilentlyContinue
    Move-Item -LiteralPath $staging -Destination $cliDirectory
    $record = New-Object psobject -Property @{ version = $CliVersion; zipSha256 = $CliSha256; exeSha256 = (Get-FileSha256 $cliExe); installedUtc = (Get-Date).ToUniversalTime().ToString('o') }
    [IO.File]::WriteAllText($marker, ($record | ConvertTo-Json))
    'CLI=installed'
}

# A new key on every bootstrap, so ciphertext from an earlier run is useless.
Add-Type -AssemblyName System.Security
$rsa = New-Object Security.Cryptography.RSACryptoServiceProvider 3072
try {
    $privateKey = [Text.Encoding]::UTF8.GetBytes($rsa.ToXmlString($true))
    [IO.File]::WriteAllBytes("$base\keys\run.key", [Security.Cryptography.ProtectedData]::Protect($privateKey, $null, [Security.Cryptography.DataProtectionScope]::LocalMachine))
    [Array]::Clear($privateKey, 0, $privateKey.Length)
    $publicKey = $rsa.ToXmlString($false)
}
finally {
    $rsa.Clear()
}
[IO.File]::WriteAllText("$base\keys\run.pub.xml", $publicKey)

# The only elevation path: this user at the highest run level, started on demand
# from the user's Medium-integrity session, running a fixed admin-owned script.
$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$base\bin\Invoke-VsElevated.ps1`""
$principal = New-ScheduledTaskPrincipal -UserId $user.User -LogonType Interactive -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Hours 2) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
Register-ScheduledTask -TaskName $helperTask -Action $action -Principal $principal -Settings $settings -Force | Out-Null
$service = New-Object -ComObject Schedule.Service
$service.Connect()
$task = $service.GetFolder('\').GetTask($helperTask)
$descriptor = $task.GetSecurityDescriptor(4)
$ace = "(A;;GRGX;;;$($user.Sid))"
if (-not $descriptor.Contains($ace)) { $task.SetSecurityDescriptor($descriptor + $ace, 0) }
'HELPER_OK'

$bootstrap = New-Object psobject -Property @{ sid = $user.Sid; user = $user.User; cliVersion = $CliVersion; bootstrappedUtc = (Get-Date).ToUniversalTime().ToString('o') }
[IO.File]::WriteAllText("$base\state\bootstrap.json", ($bootstrap | ConvertTo-Json))
'PUBKEY=' + $publicKey
'BOOTSTRAP_OK'
