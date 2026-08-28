<#
.SYNOPSIS
    Installs a selected public Visual Studio Enterprise release.
.DESCRIPTION
    Resolves an evergreen or fixed Visual Studio Enterprise bootstrapper from
    Microsoft, validates its URL-embedded SHA-256 and Authenticode signature,
    installs fixed .NET workloads, and verifies the result with vswhere.
#>

[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Version = 'latest',

    [Alias('i')]
    [switch]$Interactive,

    [switch]$ListVersions,

    [ValidateSet('Text', 'Json')]
    [string]$OutputFormat = 'Text',

    [switch]$Force,

    [Parameter(DontShow = $true)]
    [string]$ResolvedTargetBase64,

    [Parameter(DontShow = $true)]
    [switch]$ReportRestartByExitCode
)

$script:EnterpriseProductId = 'Microsoft.VisualStudio.Product.Enterprise'
$script:RequiredWorkloads = @(
    'Microsoft.VisualStudio.Workload.ManagedDesktop',
    'Microsoft.VisualStudio.Workload.NetWeb'
)

function Assert-SupportedPlatform {
    if ($env:OS -ne 'Windows_NT') {
        throw 'install-vs supports Windows only.'
    }

    $architecture = $env:PROCESSOR_ARCHITEW6432
    if ([string]::IsNullOrWhiteSpace($architecture)) {
        $architecture = $env:PROCESSOR_ARCHITECTURE
    }
    if ([string]::IsNullOrWhiteSpace($architecture) -or
        $architecture.ToUpperInvariant() -notin @('AMD64', 'X64')) {
        throw "install-vs supports Windows x64 only. Detected architecture: '$architecture'."
    }
}

function Invoke-WebRequestCompatible {
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$Parameters
    )

    if ((Get-Command Invoke-WebRequest).Parameters.ContainsKey('UseBasicParsing')) {
        $Parameters.UseBasicParsing = $true
    }
    Invoke-WebRequest @Parameters
}

function Get-NormalizedVersion {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Value
    )

    $match = [regex]::Match($Value, '(?<![\d.])(?<Version>\d+\.\d+\.\d+)(?![\d.])')
    if (-not $match.Success) {
        throw "Could not identify a three-part Visual Studio version in '$Value'."
    }
    $match.Groups['Version'].Value
}

function Get-ProductConfiguration {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('latest', '2026', '2022')]
        [string]$Product
    )

    switch ($Product) {
        'latest' {
            [pscustomobject]@{
                Product              = 'latest'
                ProductYear          = '2026'
                ProductMajor         = 18
                ProductLineVersion   = '18'
                ChannelUri           = 'https://aka.ms/vs/stable/channel'
                BootstrapperUri      = 'https://aka.ms/vs/stable/vs_enterprise.exe'
                ReleaseHistoryUri    = 'https://learn.microsoft.com/en-us/visualstudio/releases/2026/release-history'
            }
        }
        '2026' {
            [pscustomobject]@{
                Product              = '2026'
                ProductYear          = '2026'
                ProductMajor         = 18
                ProductLineVersion   = '18'
                ChannelUri           = 'https://aka.ms/vs/18/stable/channel'
                BootstrapperUri      = 'https://aka.ms/vs/18/stable/vs_enterprise.exe'
                ReleaseHistoryUri    = 'https://learn.microsoft.com/en-us/visualstudio/releases/2026/release-history'
            }
        }
        '2022' {
            [pscustomobject]@{
                Product              = '2022'
                ProductYear          = '2022'
                ProductMajor         = 17
                ProductLineVersion   = '2022'
                ChannelUri           = 'https://aka.ms/vs/17/release/channel'
                BootstrapperUri      = 'https://aka.ms/vs/17/release/vs_enterprise.exe'
                ReleaseHistoryUri    = 'https://learn.microsoft.com/en-us/visualstudio/releases/2022/release-history'
            }
        }
    }
}

function Get-FinalResponseUri {
    param(
        [Parameter(Mandatory = $true)]
        [object]$Response
    )

    if ($Response.BaseResponse.PSObject.Properties['RequestMessage'] -and
        $Response.BaseResponse.RequestMessage.RequestUri) {
        return [uri]$Response.BaseResponse.RequestMessage.RequestUri
    }
    if ($Response.BaseResponse.PSObject.Properties['ResponseUri'] -and
        $Response.BaseResponse.ResponseUri) {
        return [uri]$Response.BaseResponse.ResponseUri
    }
    throw 'The HTTP client did not report the final Visual Studio download URI.'
}

function ConvertTo-TrustedBootstrapperMetadata {
    param(
        [Parameter(Mandatory = $true)]
        [uri]$Uri
    )

    if ($Uri.Scheme -ne 'https' -or
        -not $Uri.Host.Equals(
            'download.visualstudio.microsoft.com',
            [StringComparison]::OrdinalIgnoreCase
        )) {
        throw "Refusing untrusted Visual Studio bootstrapper URI '$($Uri.AbsoluteUri)'."
    }

    $pathMatch = [regex]::Match(
        $Uri.AbsolutePath,
        '(?i)/(?<Sha256>[0-9a-f]{64})/vs_Enterprise\.exe$'
    )
    if (-not $pathMatch.Success) {
        throw "The Visual Studio bootstrapper URI does not contain the expected SHA-256 path and Enterprise filename: '$($Uri.AbsoluteUri)'."
    }

    [pscustomobject]@{
        Uri    = $Uri
        Sha256 = $pathMatch.Groups['Sha256'].Value.ToLowerInvariant()
    }
}

function Resolve-TrustedBootstrapperUri {
    param(
        [Parameter(Mandatory = $true)]
        [uri]$Uri
    )

    $response = Invoke-WebRequestCompatible -Parameters @{
        Uri                = $Uri.AbsoluteUri
        Method             = 'Head'
        MaximumRedirection = 5
        ErrorAction        = 'Stop'
    }
    $finalUri = Get-FinalResponseUri -Response $response
    ConvertTo-TrustedBootstrapperMetadata -Uri $finalUri
}

function Get-ChannelTarget {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('latest', '2026', '2022')]
        [string]$Product
    )

    $configuration = Get-ProductConfiguration -Product $Product
    $channel = Invoke-RestMethod `
        -Uri $configuration.ChannelUri `
        -Method Get `
        -MaximumRedirection 5 `
        -ErrorAction Stop
    $resolvedVersion = Get-NormalizedVersion -Value ([string]$channel.info.productDisplayVersion)
    $buildVersion = [string]$channel.info.buildVersion
    if ([int]$resolvedVersion.Split('.')[0] -ne $configuration.ProductMajor) {
        throw "The Visual Studio channel returned version '$resolvedVersion' for the wrong product line."
    }
    if ($buildVersion -notmatch "^$($configuration.ProductMajor)\.\d+\.\d+\.\d+$") {
        throw "The Visual Studio channel returned an invalid build version '$buildVersion'."
    }

    $download = Resolve-TrustedBootstrapperUri -Uri ([uri]$configuration.BootstrapperUri)
    [pscustomobject]@{
        Requested          = $Product
        Version            = $resolvedVersion
        BuildVersion       = $buildVersion
        ProductYear        = $configuration.ProductYear
        ProductMajor       = $configuration.ProductMajor
        ProductLineVersion = $configuration.ProductLineVersion
        Uri                = $download.Uri
        Sha256             = $download.Sha256
        IsEvergreen        = $true
    }
}

function Get-FixedReleases {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('2026', '2022')]
        [string]$ProductYear
    )

    $configuration = Get-ProductConfiguration -Product $ProductYear
    $page = Invoke-WebRequestCompatible -Parameters @{
        Uri                = $configuration.ReleaseHistoryUri
        Method             = 'Get'
        MaximumRedirection = 3
        ErrorAction        = 'Stop'
    }

    $releases = @()
    $rows = [regex]::Matches([string]$page.Content, '(?is)<tr\b[^>]*>(?<Row>.*?)</tr>')
    foreach ($row in $rows) {
        $rowText = [Net.WebUtility]::HtmlDecode(
            [regex]::Replace($row.Groups['Row'].Value, '<[^>]+>', ' ')
        )
        $versionMatch = [regex]::Match(
            $rowText,
            "(?<![\d.])(?<Version>$($configuration.ProductMajor)\.\d+\.\d+)(?![\d.])"
        )
        $uriMatch = [regex]::Match(
            $row.Groups['Row'].Value,
            '(?i)href="(?<Uri>https://download\.visualstudio\.microsoft\.com/[^"]+/vs_Enterprise\.exe)"'
        )
        $buildMatch = [regex]::Match(
            $rowText,
            "(?<![\d.])(?<Build>$($configuration.ProductMajor)\.\d+\.\d+\.\d+)(?![\d.])"
        )
        $buildVersion = if ($buildMatch.Success) {
            $buildMatch.Groups['Build'].Value
        }
        else {
            $tailMatch = [regex]::Match(
                $rowText,
                '(?<![\d.])(?<BuildTail>\d{4,}\.\d+)(?![\d.])'
            )
            if ($tailMatch.Success -and $versionMatch.Success) {
                $versionParts = $versionMatch.Groups['Version'].Value.Split('.')
                "$($versionParts[0]).$($versionParts[1]).$($tailMatch.Groups['BuildTail'].Value)"
            }
        }
        if (-not $versionMatch.Success -or -not $uriMatch.Success -or
            [string]::IsNullOrWhiteSpace($buildVersion)) {
            continue
        }

        $uriText = [Net.WebUtility]::HtmlDecode($uriMatch.Groups['Uri'].Value)
        $trusted = ConvertTo-TrustedBootstrapperMetadata -Uri ([uri]$uriText)
        $releases += [pscustomobject]@{
            Version            = $versionMatch.Groups['Version'].Value
            BuildVersion       = $buildVersion
            ProductYear        = $ProductYear
            ProductMajor       = $configuration.ProductMajor
            ProductLineVersion = $configuration.ProductLineVersion
            Uri                = $trusted.Uri
            Sha256             = $trusted.Sha256
        }
    }

    $seen = @{}
    @(
        $releases |
            Sort-Object -Property @{ Expression = { [version]$_.Version }; Descending = $true } |
            ForEach-Object {
                if (-not $seen.ContainsKey($_.Version)) {
                    $seen[$_.Version] = $true
                    $_
                }
            }
    )
}

function Resolve-RequestedVersion {
    param(
        [AllowNull()]
        [string]$RequestedVersion
    )

    $normalized = if ([string]::IsNullOrWhiteSpace($RequestedVersion)) {
        'latest'
    } else {
        $RequestedVersion.Trim().ToLowerInvariant()
    }

    switch ($normalized) {
        'latest' { return Get-ChannelTarget -Product latest }
        '2026' { return Get-ChannelTarget -Product 2026 }
        '18' { return Get-ChannelTarget -Product 2026 }
        '2022' { return Get-ChannelTarget -Product 2022 }
        '17' { return Get-ChannelTarget -Product 2022 }
    }

    if ($normalized -notmatch '^(?<Major>17|18)\.(?<Minor>\d+)(?:\.(?<Patch>\d+))?$') {
        throw "Unsupported Visual Studio version '$RequestedVersion'. Use latest, 2026, 2022, 18.x[.y], 17.x[.y], or interactive mode."
    }

    $major = [string]$Matches.Major
    $minor = [string]$Matches.Minor
    $patch = [string]$Matches.Patch
    $productYear = if ($major -eq '18') { '2026' } else { '2022' }
    $releases = @(
        Get-FixedReleases -ProductYear $productYear |
            Sort-Object -Property @{ Expression = { [version]$_.Version }; Descending = $true }
    )
    $selected = if ([string]::IsNullOrWhiteSpace($patch)) {
        $prefix = "$major.$minor."
        $releases |
            Where-Object { $_.Version.StartsWith($prefix, [StringComparison]::Ordinal) } |
            Select-Object -First 1
    } else {
        $releases |
            Where-Object { $_.Version -eq $normalized } |
            Select-Object -First 1
    }
    if (-not $selected) {
        throw "Microsoft's Visual Studio release history does not list an Enterprise bootstrapper for '$RequestedVersion'."
    }

    [pscustomobject]@{
        Requested          = $normalized
        Version            = $selected.Version
        BuildVersion       = $selected.BuildVersion
        ProductYear        = $selected.ProductYear
        ProductMajor       = $selected.ProductMajor
        ProductLineVersion = $selected.ProductLineVersion
        Uri                = $selected.Uri
        Sha256             = $selected.Sha256
        IsEvergreen        = $false
    }
}

function ConvertTo-ResolvedTargetBase64 {
    param(
        [Parameter(Mandatory = $true)]
        [object]$Target
    )

    $json = [ordered]@{
        Requested          = [string]$Target.Requested
        Version            = [string]$Target.Version
        BuildVersion       = [string]$Target.BuildVersion
        ProductYear        = [string]$Target.ProductYear
        ProductMajor       = [int]$Target.ProductMajor
        ProductLineVersion = [string]$Target.ProductLineVersion
        Uri                = [string]$Target.Uri.AbsoluteUri
        Sha256             = [string]$Target.Sha256
        IsEvergreen        = [bool]$Target.IsEvergreen
    } | ConvertTo-Json -Compress
    [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
}

function ConvertFrom-ResolvedTargetBase64 {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Value
    )

    try {
        $json = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Value))
        $target = $json | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw "The elevated Visual Studio target payload is invalid: $($_.Exception.Message)"
    }

    $required = @(
        'Requested', 'Version', 'BuildVersion', 'ProductYear', 'ProductMajor',
        'ProductLineVersion', 'Uri', 'Sha256', 'IsEvergreen'
    )
    foreach ($property in $required) {
        if (-not $target.PSObject.Properties[$property]) {
            throw "The elevated Visual Studio target payload is missing '$property'."
        }
    }

    $version = [string]$target.Version
    $buildVersion = [string]$target.BuildVersion
    if ($version -notmatch '^(?<Major>17|18)\.\d+\.\d+$') {
        throw "The elevated Visual Studio target version '$version' is invalid."
    }
    $major = [int]$Matches.Major
    if ($buildVersion -notmatch "^$major\.\d+\.\d+\.\d+$") {
        throw "The elevated Visual Studio target build '$buildVersion' is invalid."
    }

    $expectedYear = if ($major -eq 18) { '2026' } else { '2022' }
    $expectedLine = if ($major -eq 18) { '18' } else { '2022' }
    if ([int]$target.ProductMajor -ne $major -or
        [string]$target.ProductYear -ne $expectedYear -or
        [string]$target.ProductLineVersion -ne $expectedLine) {
        throw 'The elevated Visual Studio target product metadata is inconsistent.'
    }

    $trusted = ConvertTo-TrustedBootstrapperMetadata -Uri ([uri]$target.Uri)
    if (-not $trusted.Sha256.Equals(
        [string]$target.Sha256,
        [StringComparison]::OrdinalIgnoreCase
    )) {
        throw 'The elevated Visual Studio target hash does not match its download URI.'
    }

    [pscustomobject]@{
        Requested          = [string]$target.Requested
        Version            = $version
        BuildVersion       = $buildVersion
        ProductYear        = $expectedYear
        ProductMajor       = $major
        ProductLineVersion = $expectedLine
        Uri                = $trusted.Uri
        Sha256             = $trusted.Sha256
        IsEvergreen        = [bool]$target.IsEvergreen
    }
}

function Get-VersionChoices {
    $latest = Get-ChannelTarget -Product latest
    $latest2022 = Get-ChannelTarget -Product 2022
    $choices = @(
        [pscustomobject]@{
            value = 'latest'
            label = "Latest Visual Studio ($($latest.Version))"
        }
        [pscustomobject]@{
            value = '2022'
            label = "Latest Visual Studio 2022 ($($latest2022.Version))"
        }
    )

    foreach ($productYear in @('2026', '2022')) {
        $recent = @(Get-FixedReleases -ProductYear $productYear | Select-Object -First 4)
        foreach ($release in $recent) {
            $choices += [pscustomobject]@{
                value = $release.Version
                label = "Visual Studio $productYear $($release.Version) (fixed)"
            }
        }
    }
    @($choices | Group-Object value | ForEach-Object { $_.Group[0] })
}

function Select-InteractiveVersion {
    $choices = @(Get-VersionChoices)
    Write-Host 'Available Visual Studio Enterprise versions:'
    for ($index = 0; $index -lt $choices.Count; $index++) {
        Write-Host "  $($index + 1). $($choices[$index].label)"
    }

    for ($attempt = 0; $attempt -lt 3; $attempt++) {
        $answer = Read-Host 'Select a number, or q to cancel'
        if ($answer -match '^(?i:q|quit|cancel)$') {
            throw 'Visual Studio installation was canceled.'
        }
        $number = 0
        if ([int]::TryParse($answer, [ref]$number) -and
            $number -ge 1 -and $number -le $choices.Count) {
            return [string]$choices[$number - 1].value
        }
        Write-Warning 'Invalid selection.'
    }
    throw 'No valid Visual Studio version was selected.'
}

function Test-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-VsWherePath {
    $path = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (Test-Path -LiteralPath $path -PathType Leaf) {
        return $path
    }
    $null
}

function ConvertFrom-VsWhereJson {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Json
    )

    $parsed = $Json | ConvertFrom-Json -ErrorAction Stop
    @(
        foreach ($instance in $parsed) {
            $instance
        }
    )
}

function Get-InstalledInstances {
    param([switch]$RequireWorkloads)

    $vswhere = Get-VsWherePath
    if (-not $vswhere) {
        return @()
    }

    $arguments = @(
        '-products', $script:EnterpriseProductId,
        '-format', 'json',
        '-utf8'
    )
    if ($RequireWorkloads) {
        $arguments += '-requires'
        $arguments += $script:RequiredWorkloads
    }

    $output = & $vswhere @arguments
    if ($LASTEXITCODE -ne 0) {
        throw "vswhere failed with exit code $LASTEXITCODE."
    }
    if ([string]::IsNullOrWhiteSpace(($output -join ''))) {
        return @()
    }
    @(
        ConvertFrom-VsWhereJson -Json ($output -join [Environment]::NewLine)
    )
}

function Get-InstanceDisplayVersion {
    param(
        [Parameter(Mandatory = $true)]
        [object]$Instance
    )

    if ($Instance.catalog -and $Instance.catalog.productDisplayVersion) {
        return Get-NormalizedVersion -Value ([string]$Instance.catalog.productDisplayVersion)
    }
    Get-NormalizedVersion -Value ([string]$Instance.installationVersion)
}

function Test-InstanceProductLine {
    param(
        [Parameter(Mandatory = $true)]
        [object]$Instance,

        [Parameter(Mandatory = $true)]
        [object]$Target
    )

    $installedMajor = [int]([string]$Instance.installationVersion).Split('.')[0]
    $catalogLine = if ($Instance.catalog) {
        [string]$Instance.catalog.productLineVersion
    } else {
        ''
    }
    $installedMajor -eq $Target.ProductMajor -or
        $catalogLine -eq $Target.ProductLineVersion
}

function Get-InstallationState {
    param(
        [Parameter(Mandatory = $true)]
        [object]$Target
    )

    $instances = @(
        Get-InstalledInstances |
            Where-Object { Test-InstanceProductLine -Instance $_ -Target $Target } |
            Sort-Object -Property @{ Expression = {
                [version](Get-InstanceDisplayVersion -Instance $_)
            }; Descending = $true }
    )
    $instance = $instances | Select-Object -First 1
    $workloadInstances = @(
        Get-InstalledInstances -RequireWorkloads |
            Where-Object { Test-InstanceProductLine -Instance $_ -Target $Target }
    )

    [pscustomobject]@{
        Instance             = $instance
        InstalledVersion     = if ($instance) {
            Get-InstanceDisplayVersion -Instance $instance
        } else {
            $null
        }
        HasRequiredWorkloads = $instance -and (
            $workloadInstances.instanceId -contains $instance.instanceId
        )
    }
}

function Assert-MicrosoftSigned {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    $signature = Get-AuthenticodeSignature -LiteralPath $Path
    if ($signature.Status -ne 'Valid' -or -not $signature.SignerCertificate) {
        throw "The Visual Studio bootstrapper does not have a valid Authenticode signature (status: $($signature.Status))."
    }
    $subject = [string]$signature.SignerCertificate.Subject
    if ($subject -notmatch '(?i)(?:^|,\s*)O\s*=\s*"?Microsoft Corporation"?(?:,|$)') {
        throw "The Visual Studio bootstrapper is not signed by Microsoft Corporation. Signer: '$subject'."
    }
}

function Assert-FileSha256 {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [string]$Expected
    )

    $actual = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
    if (-not $actual.Equals($Expected, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Visual Studio bootstrapper SHA-256 verification failed. Expected '$Expected', got '$actual'."
    }
}

function Assert-BootstrapperVersion {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [string]$Expected
    )

    $reported = [string](Get-Item -LiteralPath $Path).VersionInfo.FileVersion
    if ($reported -notmatch '^\d+\.\d+\.\d+\.\d+$' -or
        [version]$reported -ne [version]$Expected) {
        throw "The Visual Studio bootstrapper reports build '$reported', expected '$Expected'."
    }
}

function New-PrivateWorkingDirectory {
    $root = Join-Path $env:ProgramData 'Agency\InstallVs'
    $path = Join-Path $root ([guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $path -Force | Out-Null

    $acl = [Security.AccessControl.DirectorySecurity]::new()
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($identity in @(
        [Security.Principal.SecurityIdentifier]::new(
            [Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid,
            $null
        ),
        [Security.Principal.SecurityIdentifier]::new(
            [Security.Principal.WellKnownSidType]::LocalSystemSid,
            $null
        )
    )) {
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            $identity,
            [Security.AccessControl.FileSystemRights]::FullControl,
            [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit',
            [Security.AccessControl.PropagationFlags]::None,
            [Security.AccessControl.AccessControlType]::Allow
        ))
    }
    Set-Acl -LiteralPath $path -AclObject $acl
    $path
}

function Get-InstallerArguments {
    $arguments = @('--quiet', '--wait', '--norestart')
    foreach ($workload in $script:RequiredWorkloads) {
        $arguments += @('--add', $workload)
    }
    $arguments += '--includeRecommended'
    $arguments
}

function Get-UpdateArguments {
    param(
        [Parameter(Mandatory = $true)]
        [object]$Instance
    )

    $installPath = [string]$Instance.installationPath
    if (-not [IO.Path]::IsPathRooted($installPath) -or $installPath.Contains('"')) {
        throw "Visual Studio reported an invalid installation path '$installPath'."
    }
    @(
        'update',
        '--installPath', "`"$installPath`"",
        '--quiet',
        '--wait',
        '--norestart'
    )
}

function Get-ModifyArguments {
    param(
        [Parameter(Mandatory = $true)]
        [object]$Instance
    )

    $installPath = [string]$Instance.installationPath
    if (-not [IO.Path]::IsPathRooted($installPath) -or $installPath.Contains('"')) {
        throw "Visual Studio reported an invalid installation path '$installPath'."
    }
    $arguments = @(
        'modify',
        '--installPath', "`"$installPath`"",
        '--quiet',
        '--norestart'
    )
    foreach ($workload in $script:RequiredWorkloads) {
        $arguments += @('--add', $workload)
    }
    $arguments += '--includeRecommended'
    $arguments
}

function Get-TrustedVisualStudioSetupPath {
    $setupPath = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\setup.exe'
    if (-not (Test-Path -LiteralPath $setupPath -PathType Leaf)) {
        throw "The installed Visual Studio setup executable was not found at '$setupPath'."
    }
    Assert-MicrosoftSigned -Path $setupPath
    $setupPath
}

function Invoke-VisualStudioProcess {
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath,

        [Parameter(Mandatory = $true)]
        [string[]]$Arguments,

        [Parameter(Mandatory = $true)]
        [string]$WorkingDirectory,

        [Parameter(Mandatory = $true)]
        [string]$Description
    )

    $process = Start-Process `
        -FilePath $FilePath `
        -ArgumentList $Arguments `
        -WorkingDirectory $WorkingDirectory `
        -Wait `
        -PassThru
    if ($process.ExitCode -notin @(0, 3010)) {
        throw "$Description failed with exit code $($process.ExitCode)."
    }
    $process.ExitCode
}

function Install-Target {
    param(
        [Parameter(Mandatory = $true)]
        [object]$Target,

        [AllowNull()]
        [object]$ExistingInstance
    )

    $workingDirectory = New-PrivateWorkingDirectory
    $bootstrapperPath = Join-Path $workingDirectory 'vs_Enterprise.exe'
    $restartRequired = $false
    try {
        $installedVersion = if ($ExistingInstance) {
            Get-InstanceDisplayVersion -Instance $ExistingInstance
        }
        else {
            $null
        }
        $requiresBootstrapper = -not $ExistingInstance -or
            [version]$installedVersion -lt [version]$Target.Version

        if ($requiresBootstrapper) {
            Write-Host "Downloading Visual Studio Enterprise $($Target.Version)..."
            Invoke-WebRequestCompatible -Parameters @{
                Uri                = $Target.Uri.AbsoluteUri
                OutFile            = $bootstrapperPath
                MaximumRedirection = 0
                ErrorAction        = 'Stop'
            } | Out-Null

            Assert-FileSha256 -Path $bootstrapperPath -Expected $Target.Sha256
            Assert-MicrosoftSigned -Path $bootstrapperPath
            Assert-BootstrapperVersion -Path $bootstrapperPath -Expected $Target.BuildVersion

            $bootstrapperArguments = if ($ExistingInstance) {
                Get-UpdateArguments -Instance $ExistingInstance
            }
            else {
                Get-InstallerArguments
            }
            $description = if ($ExistingInstance) {
                'Visual Studio update'
            }
            else {
                'Visual Studio installation'
            }
            $exitCode = Invoke-VisualStudioProcess `
                -FilePath $bootstrapperPath `
                -Arguments $bootstrapperArguments `
                -WorkingDirectory $workingDirectory `
                -Description $description
            $restartRequired = $restartRequired -or $exitCode -eq 3010
        }

        if ($ExistingInstance) {
            $setupPath = Get-TrustedVisualStudioSetupPath
            $exitCode = Invoke-VisualStudioProcess `
                -FilePath $setupPath `
                -Arguments (Get-ModifyArguments -Instance $ExistingInstance) `
                -WorkingDirectory $workingDirectory `
                -Description 'Visual Studio workload modification'
            $restartRequired = $restartRequired -or $exitCode -eq 3010
        }

        [pscustomobject]@{
            RestartRequired = $restartRequired
        }
    }
    finally {
        if (Test-Path -LiteralPath $workingDirectory) {
            Remove-Item -LiteralPath $workingDirectory -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

function Assert-Installation {
    param(
        [Parameter(Mandatory = $true)]
        [object]$Target
    )

    $state = Get-InstallationState -Target $Target
    if (-not $state.Instance) {
        throw "Visual Studio Enterprise $($Target.Version) was not found after installation."
    }
    if ($state.InstalledVersion -ne $Target.Version) {
        throw "Visual Studio verification found version '$($state.InstalledVersion)', expected '$($Target.Version)'."
    }
    if (-not $state.HasRequiredWorkloads) {
        throw 'Visual Studio verification did not find both required .NET workloads.'
    }
    if (-not [bool]$state.Instance.isComplete -or -not [bool]$state.Instance.isLaunchable) {
        throw 'Visual Studio was found but is not complete and launchable.'
    }
    $state
}

function Wait-ForInstallation {
    param(
        [Parameter(Mandatory = $true)]
        [object]$Target,

        [int]$TimeoutMinutes = 240,

        [int]$PollSeconds = 10
    )

    $deadline = [DateTime]::UtcNow.AddMinutes($TimeoutMinutes)
    do {
        $state = Get-InstallationState -Target $Target
        if ($state.Instance -and
            [version]$state.InstalledVersion -gt [version]$Target.Version) {
            throw "Visual Studio completed at version '$($state.InstalledVersion)', newer than requested '$($Target.Version)'."
        }
        if ($state.Instance -and
            $state.InstalledVersion -eq $Target.Version -and
            $state.HasRequiredWorkloads -and
            [bool]$state.Instance.isComplete -and
            [bool]$state.Instance.isLaunchable) {
            return $state
        }
        if ([DateTime]::UtcNow -lt $deadline) {
            Start-Sleep -Seconds $PollSeconds
        }
    } while ([DateTime]::UtcNow -lt $deadline)

    throw "Visual Studio did not reach the requested version and workload state within $TimeoutMinutes minutes."
}

function Start-ElevatedInstallation {
    param(
        [Parameter(Mandatory = $true)]
        [object]$Target
    )

    $hostPath = (Get-Process -Id $PID).Path
    if ([string]::IsNullOrWhiteSpace($hostPath)) {
        throw 'Could not resolve the current PowerShell executable for UAC elevation.'
    }
    $targetPayload = ConvertTo-ResolvedTargetBase64 -Target $Target
    $arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -ResolvedTargetBase64 `"$targetPayload`" -Force -ReportRestartByExitCode"
    $process = Start-Process `
        -FilePath $hostPath `
        -ArgumentList $arguments `
        -Verb RunAs `
        -Wait `
        -PassThru
    if ($process.ExitCode -notin @(0, 3010)) {
        throw "The elevated Visual Studio installer failed or UAC was declined (exit $($process.ExitCode))."
    }
    [pscustomobject]@{
        RestartRequired = $process.ExitCode -eq 3010
    }
}

function Confirm-InstallTarget {
    param(
        [Parameter(Mandatory = $true)]
        [object]$Target
    )

    Write-Host "Product: Visual Studio Enterprise $($Target.ProductYear)"
    Write-Host "Version: $($Target.Version)"
    Write-Host 'Workloads: .NET desktop development; ASP.NET and web development'
    Write-Host 'Scope: system-wide; UAC elevation required; no automatic restart'
    if (-not $Target.IsEvergreen) {
        Write-Warning 'A fixed release can be outside Microsoft support. Downgrade is not attempted.'
    }
    $answer = Read-Host 'Install this Visual Studio configuration? [y/N]'
    $answer -match '^(?i:y|yes)$'
}

function Invoke-InstallVs {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string]$RequestedVersion,

        [AllowNull()]
        [object]$ResolvedTarget,

        [switch]$UseInteractiveSelection,

        [switch]$Approved
    )

    Assert-SupportedPlatform
    if ($ResolvedTarget -and $UseInteractiveSelection) {
        throw 'Interactive selection cannot be combined with an elevated target payload.'
    }
    if ($UseInteractiveSelection) {
        $RequestedVersion = Select-InteractiveVersion
    }
    $target = if ($ResolvedTarget) {
        $ResolvedTarget
    }
    else {
        Resolve-RequestedVersion -RequestedVersion $RequestedVersion
    }
    $initialState = Get-InstallationState -Target $target

    if ($initialState.Instance -and
        [version]$initialState.InstalledVersion -gt [version]$target.Version) {
        throw "Visual Studio Enterprise $($initialState.InstalledVersion) is already installed for this product line. Automatic downgrade to '$($target.Version)' is not supported."
    }
    if ($initialState.InstalledVersion -eq $target.Version -and
        $initialState.HasRequiredWorkloads -and
        [bool]$initialState.Instance.isComplete -and
        [bool]$initialState.Instance.isLaunchable) {
        Write-Host "Visual Studio Enterprise $($target.Version) with the required workloads is already installed."
        return [pscustomobject]@{
            State           = $initialState
            Changed         = $false
            RestartRequired = [bool]$initialState.Instance.isRebootRequired
        }
    }

    if (-not $Approved -and -not (Confirm-InstallTarget -Target $target)) {
        Write-Host 'No changes were made.'
        return
    }

    $installationResult = if (Test-Administrator) {
        Install-Target -Target $target -ExistingInstance $initialState.Instance
    }
    else {
        Start-ElevatedInstallation -Target $target
    }

    $verified = Wait-ForInstallation -Target $target
    Write-Host 'Visual Studio installed and verified successfully.'
    Write-Host "Version: $($verified.InstalledVersion)"
    Write-Host "Location: $($verified.Instance.installationPath)"
    Write-Host 'Workloads: .NET desktop development; ASP.NET and web development'
    $restartRequired = [bool]$installationResult.RestartRequired -or
        [bool]$verified.Instance.isRebootRequired
    Write-Host "Restart required: $restartRequired"
    [pscustomobject]@{
        State           = $verified
        Changed         = $true
        RestartRequired = $restartRequired
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'

    if ($ListVersions) {
        $choices = @(Get-VersionChoices)
        if ($OutputFormat -eq 'Json') {
            $choices | ConvertTo-Json -Depth 4
        }
        else {
            $choices | Format-Table -Property value, label -AutoSize
        }
        exit 0
    }

    $resolvedTarget = if ([string]::IsNullOrWhiteSpace($ResolvedTargetBase64)) {
        $null
    }
    else {
        ConvertFrom-ResolvedTargetBase64 -Value $ResolvedTargetBase64
    }
    $result = Invoke-InstallVs `
        -RequestedVersion $Version `
        -ResolvedTarget $resolvedTarget `
        -UseInteractiveSelection:$Interactive `
        -Approved:$Force
    if ($ReportRestartByExitCode -and $result -and $result.RestartRequired) {
        exit 3010
    }
}
