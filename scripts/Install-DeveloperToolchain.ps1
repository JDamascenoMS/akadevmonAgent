param(
    [string] $SdkPackages,
    [Parameter(Mandatory)][string] $VisualStudioEdition,
    [Parameter(Mandatory)][string] $VisualStudioWorkloads,
    [string] $VisualStudioComponents,
    [Parameter(Mandatory)][string] $IncludeRecommended,
    [Parameter(Mandatory)][string] $AdminUsername,
    [string] $VisualStudioSource = 'public',
    [string] $InternalMajorVersion,
    [string] $InternalChannel,
    [string] $DropCommit,
    [string] $DropId,
    [string] $BootstrapperSha256
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$allowedSdkPackages = @(
    'Microsoft.DotNet.SDK.8',
    'Microsoft.DotNet.SDK.9',
    'Microsoft.DotNet.SDK.10'
)
$allowedEditions = @('Enterprise', 'Professional', 'Community')
$allowedVisualStudioSources = @('public', 'internal')
$allowedInternalMajorVersions = @('17', '18')
$allowedInternalChannels = @('int.main', 'IntPreview')
$allowedWorkloads = @(
    'Microsoft.VisualStudio.Workload.ManagedDesktop',
    'Microsoft.VisualStudio.Workload.NetWeb',
    'Microsoft.VisualStudio.Workload.Azure',
    'Microsoft.VisualStudio.Workload.NativeDesktop',
    'Microsoft.VisualStudio.Workload.Universal',
    'Microsoft.VisualStudio.Workload.Data'
)
$allowedComponents = @(
    'Microsoft.VisualStudio.Component.Git',
    'Microsoft.VisualStudio.Component.VC.Tools.x86.x64',
    'Microsoft.VisualStudio.Component.Windows11SDK.26100',
    'Microsoft.VisualStudio.ComponentGroup.Azure.Prerequisites'
)

function ConvertFrom-List {
    param([string] $Value)
    if ([string]::IsNullOrWhiteSpace($Value)) {
        return @()
    }
    # Run Command may flatten comma-separated values into space-separated
    # arrays before binding, so both separators are accepted.
    return @($Value -split '[\s,]+' | Where-Object { $_ })
}

function Assert-Allowlisted {
    param(
        [string[]] $Values,
        [string[]] $Allowlist,
        [string] $Setting
    )
    foreach ($value in $Values) {
        if ($value -notin $Allowlist) {
            throw "Unsupported $Setting value '$value'."
        }
    }
}

# @() keeps one-item lists as arrays; Windows PowerShell strict mode rejects
# .Count on the scalar a function returns for a single item.
$sdkList = @(ConvertFrom-List $SdkPackages)
$workloadList = @(ConvertFrom-List $VisualStudioWorkloads)
$componentList = @(ConvertFrom-List $VisualStudioComponents)
$includeRecommendedValue = $false
if (-not [bool]::TryParse($IncludeRecommended, [ref]$includeRecommendedValue)) {
    throw "IncludeRecommended must be 'True' or 'False', not '$IncludeRecommended'."
}

Assert-Allowlisted -Values $sdkList -Allowlist $allowedSdkPackages -Setting 'SDK package'
Assert-Allowlisted -Values $workloadList -Allowlist $allowedWorkloads -Setting 'Visual Studio workload'
Assert-Allowlisted -Values $componentList -Allowlist $allowedComponents -Setting 'Visual Studio component'
if ($VisualStudioEdition -notin $allowedEditions) {
    throw "Unsupported Visual Studio edition '$VisualStudioEdition'."
}
if ($workloadList.Count -eq 0) {
    throw 'At least one Visual Studio workload is required.'
}
if ($allowedVisualStudioSources -cnotcontains $VisualStudioSource) {
    throw "Unsupported Visual Studio source '$VisualStudioSource'."
}
if ($VisualStudioSource -ceq 'internal') {
    if ($allowedEditions -cnotcontains $VisualStudioEdition) {
        throw "Unsupported Visual Studio edition '$VisualStudioEdition'."
    }
    if ($allowedInternalMajorVersions -cnotcontains $InternalMajorVersion) {
        throw "Unsupported InternalMajorVersion '$InternalMajorVersion'."
    }
    if ($allowedInternalChannels -cnotcontains $InternalChannel) {
        throw "Unsupported InternalChannel '$InternalChannel'."
    }
    if ($DropCommit -cnotmatch '^[0-9a-f]{40}$') {
        throw "Invalid DropCommit '$DropCommit'."
    }
    if ($DropId -cnotmatch '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') {
        throw "Invalid DropId '$DropId'."
    }
    if ($BootstrapperSha256 -cnotmatch '^[0-9a-f]{64}$') {
        throw "Invalid BootstrapperSha256 '$BootstrapperSha256'."
    }
}
elseif ($InternalMajorVersion -or $InternalChannel -or $DropCommit -or $DropId -or $BootstrapperSha256) {
    throw 'Internal Visual Studio build parameters require VisualStudioSource internal.'
}

function Get-InternalVisualStudioUri {
    param(
        [Parameter(Mandatory)][string] $MajorVersion,
        [Parameter(Mandatory)][string] $Channel,
        [Parameter(Mandatory)][string] $Edition,
        [Parameter(Mandatory)][string] $DropCommit,
        [Parameter(Mandatory)][string] $DropId
    )

    $drop = "https://vsdrop.microsoft.com/file/v1/Products/DevDiv/VS/$DropCommit/$DropId;x86ret/enu"
    $product = "VisualStudio.$MajorVersion.$Channel"
    [pscustomobject]@{
        Bootstrapper    = "$drop/$product.Bootstrappers.$Edition/vs_$Edition.exe"
        ChannelManifest = "$drop/$product.Manifest/$product.chman"
    }
}

function Assert-FileSha256 {
    param(
        [Parameter(Mandatory)][string] $Path,
        [Parameter(Mandatory)][string] $ExpectedSha256
    )

    $actual = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -cne $ExpectedSha256) {
        throw "Refusing to use '$Path': SHA-256 '$actual' does not match the approved '$ExpectedSha256'."
    }
}

function Assert-MicrosoftSigned {
    param([Parameter(Mandatory)][string] $Path)

    $signature = Get-AuthenticodeSignature -LiteralPath $Path
    if ($signature.Status -ne 'Valid') {
        throw "Refusing to run '$Path': Authenticode status is '$($signature.Status)', expected 'Valid'."
    }
    $subject = $signature.SignerCertificate.Subject
    if ($subject -notmatch 'O=Microsoft Corporation') {
        throw "Refusing to run '$Path': signer '$subject' is not Microsoft Corporation."
    }
}

function New-ProtectedDirectorySecurity {
    $security = New-Object System.Security.AccessControl.DirectorySecurity
    $security.SetAccessRuleProtection($true, $false)
    foreach ($sid in @('S-1-5-18', 'S-1-5-32-544')) {
        $security.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
            (New-Object System.Security.Principal.SecurityIdentifier($sid)),
            'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow'
        )))
    }
    return $security
}

function Initialize-ProtectedDirectory {
    param([Parameter(Mandatory)][string] $Path)

    # ProgramData lets standard users create folders they own. Executables are
    # only staged under directories that only SYSTEM and Administrators control.
    $trustedOwners = @(
        'S-1-5-18',
        'S-1-5-32-544',
        'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
    )
    $security = New-ProtectedDirectorySecurity
    if (Test-Path -LiteralPath $Path) {
        $item = Get-Item -LiteralPath $Path -Force
        if (-not $item.PSIsContainer -or ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
            throw "Refusing to use '$Path': it is not a plain directory."
        }
        $owner = (Get-Acl -LiteralPath $Path).GetOwner([System.Security.Principal.SecurityIdentifier]).Value
        if ($owner -notin $trustedOwners) {
            throw "Refusing to use '$Path': it is owned by '$owner', not SYSTEM or Administrators."
        }
        [System.IO.Directory]::SetAccessControl($Path, $security)
    }
    else {
        [System.IO.Directory]::CreateDirectory($Path, $security) | Out-Null
    }
}

function New-ProtectedWorkDirectory {
    param([Parameter(Mandatory)][string] $Parent)

    $path = Join-Path $Parent ([Guid]::NewGuid().ToString('n'))
    [System.IO.Directory]::CreateDirectory($path, (New-ProtectedDirectorySecurity)) | Out-Null
    return $path
}

function Write-VisualStudioLogTail {
    param([Parameter(Mandatory)][datetime] $Since)

    $logs = @(Get-ChildItem -LiteralPath ([System.IO.Path]::GetTempPath()) -Filter 'dd_*.log' -File -ErrorAction SilentlyContinue |
        Where-Object LastWriteTime -ge $Since |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 2)
    foreach ($log in $logs) {
        Write-Output "--- Last lines of $($log.Name) ---"
        Get-Content -LiteralPath $log.FullName -Tail 60 -ErrorAction SilentlyContinue | Write-Output
    }
}

$agencyRoot = Join-Path $env:ProgramData 'Agency'
$stateRoot = Join-Path $agencyRoot 'AzureDevVm'
$toolchainRoot = Join-Path $stateRoot 'toolchain'
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
foreach ($directory in @($agencyRoot, $stateRoot, $toolchainRoot)) {
    Initialize-ProtectedDirectory -Path $directory
}
$workDirectory = New-ProtectedWorkDirectory -Parent $toolchainRoot

$dotnetInstallPath = Join-Path $workDirectory 'dotnet-install.ps1'
Invoke-WebRequest -UseBasicParsing -Uri 'https://dot.net/v1/dotnet-install.ps1' -OutFile $dotnetInstallPath
Assert-MicrosoftSigned -Path $dotnetInstallPath
$sdkChannels = @{
    'Microsoft.DotNet.SDK.8' = '8.0'
    'Microsoft.DotNet.SDK.9' = '9.0'
    'Microsoft.DotNet.SDK.10' = '10.0'
}
foreach ($package in $sdkList) {
    & $dotnetInstallPath -Channel $sdkChannels[$package] -InstallDir "$env:ProgramFiles\dotnet" -NoPath
    if (-not $?) {
        throw "dotnet-install failed for '$package'."
    }
}
[Environment]::SetEnvironmentVariable(
    'Path',
    "$env:ProgramFiles\dotnet;" + [Environment]::GetEnvironmentVariable('Path', 'Machine'),
    'Machine'
)

$installerArguments = @()
$stagedDropDirectory = $null
if ($VisualStudioSource -ceq 'internal') {
    # Internal builds are unsigned. The bootstrapper staged by
    # Get-InternalVisualStudioBuild.ps1 is checked against the approved hash.
    $internalRoot = Join-Path $stateRoot 'internal-vs'
    $stagedDropDirectory = Join-Path $internalRoot $DropId
    foreach ($directory in @($internalRoot, $stagedDropDirectory)) {
        Initialize-ProtectedDirectory -Path $directory
    }
    $stagedBootstrapper = Join-Path $stagedDropDirectory "vs_$VisualStudioEdition.exe"
    if (-not (Test-Path -LiteralPath $stagedBootstrapper -PathType Leaf)) {
        throw "The internal Visual Studio bootstrapper for drop '$DropId' has not been downloaded."
    }
    $bootstrapperPath = Join-Path $workDirectory "vs_$VisualStudioEdition.exe"
    Copy-Item -LiteralPath $stagedBootstrapper -Destination $bootstrapperPath
    Assert-FileSha256 -Path $bootstrapperPath -ExpectedSha256 $BootstrapperSha256
    $channelManifest = (Get-InternalVisualStudioUri -MajorVersion $InternalMajorVersion -Channel $InternalChannel `
        -Edition $VisualStudioEdition -DropCommit $DropCommit -DropId $DropId).ChannelManifest
    # Install exactly the approved drop, but keep receiving updates from the channel.
    $updateChannel = "https://aka.ms/vs/$InternalMajorVersion/$($InternalChannel.ToLowerInvariant())/channel"
    $installerArguments += @('--channelUri', $updateChannel, '--installChannelUri', $channelManifest)
}
else {
    $editionSlug = $VisualStudioEdition.ToLowerInvariant()
    $bootstrapperPath = Join-Path $workDirectory "vs_$editionSlug.exe"
    Invoke-WebRequest -UseBasicParsing -Uri "https://aka.ms/vs/17/release/vs_$editionSlug.exe" -OutFile $bootstrapperPath
    Assert-MicrosoftSigned -Path $bootstrapperPath
}
$installerArguments += @('--wait', '--quiet', '--norestart')
foreach ($workload in $workloadList) {
    $installerArguments += @('--add', $workload)
}
foreach ($component in $componentList) {
    $installerArguments += @('--add', $component)
}
if ($includeRecommendedValue) {
    $installerArguments += '--includeRecommended'
}
$installStarted = Get-Date
$installation = Start-Process -FilePath $bootstrapperPath -ArgumentList $installerArguments -Wait -PassThru
if ($installation.ExitCode -notin @(0, 3010)) {
    Write-VisualStudioLogTail -Since $installStarted
    throw "Visual Studio bootstrapper failed for edition '$VisualStudioEdition' (exit $($installation.ExitCode))."
}
Remove-Item -LiteralPath $workDirectory -Recurse -Force -ErrorAction SilentlyContinue
if ($stagedDropDirectory) {
    Remove-Item -LiteralPath $stagedDropDirectory -Recurse -Force -ErrorAction SilentlyContinue
}

$localUser = Get-LocalUser -Name $AdminUsername -ErrorAction Stop
if ($localUser.Enabled) {
    Disable-LocalUser -Name $AdminUsername
}

Write-Output 'Developer toolchain installation succeeded and the bootstrap local account was disabled.'
