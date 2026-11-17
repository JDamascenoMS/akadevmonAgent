param(
    [Parameter(Mandatory)][string] $MajorVersion,
    [Parameter(Mandatory)][string] $Channel,
    [Parameter(Mandatory)][string] $Edition,
    [Parameter(Mandatory)][string] $DropCommit,
    [Parameter(Mandatory)][string] $DropId,
    [Parameter(Mandatory)][string] $BootstrapperSha256,
    [Parameter(Mandatory)][string] $PreinstallBuild,
    [Parameter(Mandatory)][string] $PreinstallSha256,
    [Parameter(Mandatory)][string] $AccessToken
)

# Downloads an internal (unsigned) Visual Studio bootstrapper and Preinstall.exe
# from vsdrop with the caller's short-lived Microsoft Entra access token, checks
# both against the SHA-256 hashes pinned in the approved plan, runs
# Preinstall.exe and stages the bootstrapper for Install-DeveloperToolchain.ps1.
# The access token is only held in memory and only sent to vsdrop.microsoft.com.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$allowedMajorVersions = @('17', '18')
$allowedChannels = @('int.main', 'IntPreview')
$allowedEditions = @('Enterprise', 'Professional', 'Community')
$vsDropHost = 'vsdrop.microsoft.com'
$maxDownloadBytes = 512MB
$preinstallTimeoutMinutes = 30
$preinstallSuccessExitCodes = @(0, 3010)

if ($allowedMajorVersions -cnotcontains $MajorVersion) {
    throw "Unsupported MajorVersion '$MajorVersion'."
}
if ($allowedChannels -cnotcontains $Channel) {
    throw "Unsupported Channel '$Channel'."
}
if ($allowedEditions -cnotcontains $Edition) {
    throw "Unsupported Edition '$Edition'."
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
if ($PreinstallBuild -cnotmatch '^[1-9][0-9]{0,11}$') {
    throw "Invalid PreinstallBuild '$PreinstallBuild'."
}
if ($PreinstallSha256 -cnotmatch '^[0-9a-f]{64}$') {
    throw "Invalid PreinstallSha256 '$PreinstallSha256'."
}
if ($AccessToken.Length -gt 16384 -or $AccessToken -cnotmatch '^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*$') {
    throw 'AccessToken is not a well-formed access token.'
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

function Get-PreinstallUri {
    param([Parameter(Mandatory)][string] $PreinstallBuild)

    return "https://vsdrop.microsoft.com/file/v1/Products/DevDiv/Preinstall/main/$PreinstallBuild;Preinstall.exe"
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

function Test-VsDropAuthorizationTarget {
    param([Parameter(Mandatory)][System.Uri] $Uri)

    return $Uri.IsAbsoluteUri -and
        $Uri.Scheme -ceq 'https' -and
        $Uri.Host -ceq $vsDropHost -and
        $Uri.IsDefaultPort -and
        [string]::IsNullOrEmpty($Uri.UserInfo)
}

function Save-VsDropFile {
    param(
        [Parameter(Mandatory)][string] $Uri,
        [Parameter(Mandatory)][string] $Destination
    )

    # Redirects are followed manually so the bearer token is never forwarded to
    # the storage or CDN hosts that vsdrop may redirect to.
    $current = New-Object System.Uri($Uri)
    for ($hop = 0; $hop -le 5; $hop++) {
        if ($current.Scheme -cne 'https') {
            throw 'Refusing to download from a non-HTTPS location.'
        }
        $target = $current.GetLeftPart([System.UriPartial]::Path)
        $request = [System.Net.HttpWebRequest]::Create($current)
        $request.Method = 'GET'
        $request.AllowAutoRedirect = $false
        $request.Timeout = 600000
        $request.ReadWriteTimeout = 600000
        if (Test-VsDropAuthorizationTarget -Uri $current) {
            $request.Headers.Add('Authorization', 'Bearer ' + $AccessToken)
        }
        try {
            $response = $request.GetResponse()
        }
        catch [System.Net.WebException] {
            $errorResponse = $_.Exception.Response
            $status = 0
            if ($errorResponse) {
                $status = [int] $errorResponse.StatusCode
                $errorResponse.Close()
            }
            if ($status -eq 401 -or $status -eq 403) {
                throw "vsdrop refused the access token for '$target' (HTTP $status)."
            }
            if ($status -eq 0) {
                throw "Download of '$target' failed: $($_.Exception.Status)."
            }
            throw "Download of '$target' failed with HTTP $status."
        }
        try {
            $status = [int] $response.StatusCode
            if ($status -ge 300 -and $status -lt 400) {
                $location = $response.Headers['Location']
                if (-not $location) {
                    throw "'$target' returned HTTP $status without a Location header."
                }
                $current = New-Object System.Uri($current, $location)
                continue
            }
            if ($response.ContentLength -gt $maxDownloadBytes) {
                throw "'$target' is larger than the download limit."
            }
            $source = $response.GetResponseStream()
            $file = [System.IO.File]::Open($Destination, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
            try {
                $buffer = New-Object byte[] 81920
                $total = 0L
                while (($read = $source.Read($buffer, 0, $buffer.Length)) -gt 0) {
                    $total += $read
                    if ($total -gt $maxDownloadBytes) {
                        throw "'$target' is larger than the download limit."
                    }
                    $file.Write($buffer, 0, $read)
                }
            }
            finally {
                $file.Dispose()
                $source.Dispose()
            }
            return
        }
        finally {
            $response.Close()
        }
    }
    throw "Too many redirects for '$Uri'."
}

function Invoke-Preinstall {
    param([Parameter(Mandatory)][string] $Path)

    # No silent switches are documented for Preinstall.exe, so it runs without
    # arguments. A run that waits for input is stopped when the timeout expires.
    $process = Start-Process -FilePath $Path -WorkingDirectory (Split-Path -Parent $Path) -PassThru
    $null = $process.Handle
    if (-not $process.WaitForExit($preinstallTimeoutMinutes * 60 * 1000)) {
        & "$env:SystemRoot\System32\taskkill.exe" /PID $process.Id /T /F | Out-Null
        throw "Preinstall.exe did not finish within $preinstallTimeoutMinutes minutes and was stopped. It may be waiting for input, which is not available in a Run Command session."
    }
    $exitCode = $process.ExitCode
    if ($preinstallSuccessExitCodes -notcontains $exitCode) {
        throw "Preinstall.exe failed (exit $exitCode)."
    }
    return $exitCode
}

$workDirectory = $null
try {
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12

    $agencyRoot = Join-Path $env:ProgramData 'Agency'
    $stateRoot = Join-Path $agencyRoot 'AzureDevVm'
    $internalRoot = Join-Path $stateRoot 'internal-vs'
    $dropDirectory = Join-Path $internalRoot $DropId
    foreach ($directory in @($agencyRoot, $stateRoot, $internalRoot, $dropDirectory)) {
        Initialize-ProtectedDirectory -Path $directory
    }
    $workDirectory = New-ProtectedWorkDirectory -Parent $internalRoot

    $uris = Get-InternalVisualStudioUri -MajorVersion $MajorVersion -Channel $Channel -Edition $Edition `
        -DropCommit $DropCommit -DropId $DropId
    $preinstallPath = Join-Path $workDirectory 'Preinstall.exe'
    $bootstrapperPath = Join-Path $workDirectory "vs_$Edition.exe"
    Save-VsDropFile -Uri (Get-PreinstallUri -PreinstallBuild $PreinstallBuild) -Destination $preinstallPath
    Save-VsDropFile -Uri $uris.Bootstrapper -Destination $bootstrapperPath
    $AccessToken = $null
    Assert-FileSha256 -Path $preinstallPath -ExpectedSha256 $PreinstallSha256
    Assert-FileSha256 -Path $bootstrapperPath -ExpectedSha256 $BootstrapperSha256

    $preinstallExitCode = Invoke-Preinstall -Path $preinstallPath

    $stagedBootstrapper = Join-Path $dropDirectory "vs_$Edition.exe"
    if (Test-Path -LiteralPath $stagedBootstrapper) {
        Remove-Item -LiteralPath $stagedBootstrapper -Force
    }
    Move-Item -LiteralPath $bootstrapperPath -Destination $stagedBootstrapper
    Assert-FileSha256 -Path $stagedBootstrapper -ExpectedSha256 $BootstrapperSha256

    Write-Output "Internal Visual Studio $MajorVersion $Channel drop $DropCommit/$DropId was downloaded and verified."
    if ($preinstallExitCode -eq 3010) {
        Write-Output 'Preinstall.exe succeeded and requested a restart (exit 3010).'
    }
    else {
        Write-Output 'Preinstall.exe succeeded.'
    }
}
catch {
    $message = $_.Exception.Message
    if (-not [string]::IsNullOrEmpty($AccessToken)) {
        $message = $message.Replace($AccessToken, '[REDACTED]')
    }
    throw $message
}
finally {
    $AccessToken = $null
    if ($workDirectory) {
        Remove-Item -LiteralPath $workDirectory -Recurse -Force -ErrorAction SilentlyContinue
    }
}
