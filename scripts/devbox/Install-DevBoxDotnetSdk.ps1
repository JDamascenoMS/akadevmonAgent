# Dev Center System task (SYSTEM, session 0, Windows PowerShell 5.1).
# Installs one pinned .NET SDK from builds.dotnet.microsoft.com after checking the
# SHA-512 that the host took from the .NET release metadata. Safe to run again.
param(
    [Parameter(Mandatory = $true)][string] $Version,
    [Parameter(Mandatory = $true)][string] $Sha512
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$base = 'C:\ProgramData\akadevmon'
$dotnet = 'C:\Program Files\dotnet\dotnet.exe'

if ($Version -cnotmatch '^\d{1,2}\.\d\.\d{3}$') { throw 'Version is not a .NET SDK version.' }
if ($Sha512 -cnotmatch '^[0-9a-f]{128}$') { throw 'Sha512 is not a SHA-512.' }

function Get-InstalledSdk {
    if (-not (Test-Path -LiteralPath $dotnet)) { return @() }
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        return @(& $dotnet --list-sdks 2>$null | ForEach-Object { ([string] $_).Split(' ')[0] })
    }
    finally {
        $ErrorActionPreference = $previous
    }
}

if ((Get-InstalledSdk) -ccontains $Version) {
    "SDK_PRESENT=$Version"
    "SDK_OK=$Version"
    return
}

# SYSTEM's profile temp folder may not exist on a Dev Box; download under ProgramData.
$directory = "$base\sdk"
New-Item -ItemType Directory -Force -Path $directory | Out-Null
$installer = "$directory\dotnet-sdk-$Version-win-x64.exe"
$log = "$directory\install-$Version.log"
Remove-Item -LiteralPath $installer -Force -ErrorAction SilentlyContinue
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
Invoke-WebRequest -Uri "https://builds.dotnet.microsoft.com/dotnet/Sdk/$Version/dotnet-sdk-$Version-win-x64.exe" -OutFile $installer -UseBasicParsing
$actual = (Get-FileHash -LiteralPath $installer -Algorithm SHA512).Hash.ToLowerInvariant()
if ($actual -cne $Sha512) {
    Remove-Item -LiteralPath $installer -Force
    throw "The .NET SDK $Version download does not have the pinned SHA-512."
}
'HASH_OK'

$process = Start-Process -FilePath $installer -ArgumentList @('/install', '/quiet', '/norestart', '/log', "`"$log`"") -PassThru
$null = $process.Handle
if (-not $process.WaitForExit(1800000)) {
    $process.Kill()
    throw 'The .NET SDK installer did not finish within 30 minutes.'
}
$code = $process.ExitCode
Remove-Item -LiteralPath $installer -Force -ErrorAction SilentlyContinue
"INSTALL_EXIT=$code"
# 3010: installed, restart required.
if ($code -ne 0 -and $code -ne 3010) { throw "The .NET SDK $Version installer exited with $code; see $log." }
if ((Get-InstalledSdk) -cnotcontains $Version) { throw ".NET SDK $Version is not listed by dotnet --list-sdks after the install." }
"SDK_OK=$Version"
