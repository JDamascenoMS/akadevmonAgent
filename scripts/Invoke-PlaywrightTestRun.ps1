param(
    [Parameter(Mandatory)][string] $Organization,
    [Parameter(Mandatory)][string] $Project,
    [Parameter(Mandatory)][string] $Repository,
    [Parameter(Mandatory)][string] $Commit,
    [Parameter(Mandatory)][string] $ProjectPath,
    [string] $SettingsPath = '',
    [string] $TestFilter = '',
    [Parameter(Mandatory)][string] $Browser,
    [Parameter(Mandatory)][string] $TimeoutMinutes,
    [Parameter(Mandatory)][string] $Username,
    [Parameter(Mandatory)][string] $StorageAccount,
    [Parameter(Mandatory)][string] $Container,
    [Parameter(Mandatory)][string] $IdentityResourceId,
    [Parameter(Mandatory)][string] $VmName,
    [Parameter(Mandatory)][string] $RunId,
    [Parameter(Mandatory)][string] $AccessToken
)

# Runs a Microsoft.Playwright for .NET test project headed, in the desktop of
# the automatic sign-in test user.
#
# As SYSTEM, this script downloads the approved commit from Azure DevOps with
# the short-lived access token (sent only to dev.azure.com and discarded right
# after the download), extracts it into a run directory that only SYSTEM and
# Administrators control, and starts a scheduled task in the test user's
# session. The task (the runner below) builds and runs the tests, records the
# desktop, uploads the evidence archive with the VM's user-assigned managed
# identity and removes the sources. SYSTEM only reads the runner's small,
# strictly validated summary and never recursively deletes anything the test
# user can write to. The test user cannot change the results folder itself,
# only the content and upload folders in it and the data of the summary file
# that SYSTEM creates, so it cannot redirect SYSTEM through a link.
#
# TestFilter and IdentityResourceId are base64url encoded because Run Command
# passes parameters on the command line.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$allowedBrowsers = @('chromium', 'msedge', 'firefox', 'webkit')
$reservedNames = @(
    'administrator', 'admin', 'user', 'user1', 'test', 'user2', 'test1',
    'user3', 'admin1', '123', 'a', 'actuser', 'adm', 'admin2', 'aspnet',
    'backup', 'console', 'david', 'guest', 'john', 'owner', 'root', 'server',
    'sql', 'support', 'support_388945a0', 'sys', 'test2', 'test3',
    'defaultaccount', 'wdagutilityaccount'
)
$accountMarker = 'Agency interactive test user'
$administratorsSid = 'S-1-5-32-544'
$azureDevOpsHost = 'dev.azure.com'
$maxDownloadBytes = [long] 2147483648
$maxExtractedBytes = [long] 8589934592
$maxArchiveEntries = 200000
$maxSummaryBytes = 65536
$desktopWaitSeconds = 300
$taskGraceMinutes = 20
$pollSeconds = 10
$leftoverProcessNames = @(
    'dotnet.exe', 'testhost.exe', 'testhost.x86.exe', 'node.exe', 'chrome.exe',
    'msedge.exe', 'firefox.exe', 'headless_shell.exe', 'MSBuild.exe',
    'VBCSCompiler.exe', 'Playwright.exe', 'WebKitWebProcess.exe', 'WebKitNetworkProcess.exe'
)

function ConvertFrom-Base64Url {
    param([Parameter(Mandatory)][string] $Value, [Parameter(Mandatory)][string] $Name)

    if ($Value -cnotmatch '^[A-Za-z0-9_-]{2,1400}$' -or $Value.Length % 4 -eq 1) {
        throw "Invalid $Name."
    }
    $text = $Value.Replace('-', '+').Replace('_', '/')
    $text += '=' * ((4 - $text.Length % 4) % 4)
    return [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($text))
}

function Test-RelativeFilePath {
    param([AllowEmptyString()][string] $Value, [Parameter(Mandatory)][string] $Extension)

    if ($Value.Length -gt 200 -or $Value -cnotmatch ('^[A-Za-z0-9_][A-Za-z0-9_.-]*(?:/[A-Za-z0-9_.-]+)*\.' + $Extension + '$')) {
        return $false
    }
    return @($Value.Split('/') | Where-Object { $_ -ceq '.' -or $_ -ceq '..' }).Count -eq 0
}

if ($Organization -cnotmatch '^[A-Za-z0-9](?:[A-Za-z0-9-]{0,48}[A-Za-z0-9])?$') {
    throw "Invalid Organization '$Organization'."
}
foreach ($pair in @(@('Project', $Project), @('Repository', $Repository))) {
    if ($pair[1] -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$') {
        throw "Invalid $($pair[0]) '$($pair[1])'."
    }
}
if ($Commit -cnotmatch '^[0-9a-f]{40}$') {
    throw "Invalid Commit '$Commit'."
}
if (-not (Test-RelativeFilePath -Value $ProjectPath -Extension 'csproj')) {
    throw "Invalid ProjectPath '$ProjectPath'."
}
if ($SettingsPath -and -not (Test-RelativeFilePath -Value $SettingsPath -Extension 'runsettings')) {
    throw "Invalid SettingsPath '$SettingsPath'."
}
$filter = ''
if ($TestFilter) {
    $filter = ConvertFrom-Base64Url -Value $TestFilter -Name 'TestFilter'
    if ($filter -cnotmatch '^[A-Za-z0-9_.=!~&|() ,-]{1,256}$') {
        throw 'Invalid TestFilter.'
    }
}
if ($allowedBrowsers -cnotcontains $Browser) {
    throw "Unsupported Browser '$Browser'."
}
if ($TimeoutMinutes -cnotmatch '^[0-9]{1,3}$' -or [int] $TimeoutMinutes -lt 5 -or [int] $TimeoutMinutes -gt 240) {
    throw "Invalid TimeoutMinutes '$TimeoutMinutes'."
}
$timeout = [int] $TimeoutMinutes
if ($Username -cnotmatch '^[a-z][a-z0-9]{2,19}$') {
    throw "Invalid Username '$Username'."
}
if ($reservedNames -ccontains $Username) {
    throw "Username '$Username' is reserved."
}
if ($StorageAccount -cnotmatch '^[a-z0-9]{3,24}$') {
    throw "Invalid StorageAccount '$StorageAccount'."
}
if ($Container -cnotmatch '^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$' -or $Container.Contains('--')) {
    throw "Invalid Container '$Container'."
}
$identityId = ConvertFrom-Base64Url -Value $IdentityResourceId -Name 'IdentityResourceId'
if ($identityId -cnotmatch '^/subscriptions/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/resourceGroups/[A-Za-z0-9][A-Za-z0-9._()-]{0,88}[A-Za-z0-9_]/providers/Microsoft\.ManagedIdentity/userAssignedIdentities/[A-Za-z0-9][A-Za-z0-9_-]{2,127}$') {
    throw 'Invalid IdentityResourceId.'
}
if ($VmName -cnotmatch '^[A-Za-z][A-Za-z0-9-]{0,13}[A-Za-z0-9]$') {
    throw "Invalid VmName '$VmName'."
}
if ($RunId -cnotmatch '^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}$') {
    throw "Invalid RunId '$RunId'."
}
if ($AccessToken.Length -gt 16384 -or $AccessToken -cnotmatch '^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*$') {
    throw 'Invalid AccessToken.'
}
if (-not [Security.Principal.WindowsIdentity]::GetCurrent().IsSystem) {
    throw 'This script must run as SYSTEM through Azure Run Command.'
}
if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
    throw 'This script must run in 64-bit PowerShell.'
}

$nativeSource = @'
using System;
using System.Runtime.InteropServices;

namespace AgencyInteractiveSession
{
    public static class ConsoleSession
    {
        [DllImport("kernel32.dll")]
        public static extern uint WTSGetActiveConsoleSessionId();
    }
}
'@

# The runner runs as the test user in its desktop session, together with the
# test code. It never receives the Azure DevOps token.
$runnerSource = @'
param([Parameter(Mandatory)][string] $RunDirectory)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$settings = [IO.File]::ReadAllText((Join-Path $RunDirectory 'settings.json')) | ConvertFrom-Json
$resultsDirectory = $settings.resultsDirectory
$contentDirectory = Join-Path $resultsDirectory 'content'
$logDirectory = Join-Path $contentDirectory 'logs'
$screenshotDirectory = Join-Path $contentDirectory 'screenshots'
$trxDirectory = Join-Path $contentDirectory 'trx'
$evidenceDirectory = Join-Path $contentDirectory 'evidence'
$archivePath = Join-Path $resultsDirectory 'upload\evidence.zip'
$summaryPath = Join-Path $resultsDirectory 'summary.json'
$runnerLog = Join-Path $logDirectory 'runner.log'
$maxArchiveBytes = [long] 2147483648
$maxScreenshots = 40
$screenshotIntervalMilliseconds = 15000
$script:screenshotNumber = 0
$deadline = (Get-Date).AddMinutes([int] $settings.timeoutMinutes)

foreach ($directory in @($contentDirectory, $logDirectory, $screenshotDirectory, $trxDirectory, $evidenceDirectory)) {
    [IO.Directory]::CreateDirectory($directory) | Out-Null
}

function Write-RunnerLog {
    param([Parameter(Mandatory)][string] $Message)

    try {
        Add-Content -LiteralPath $runnerLog -Value ('{0} {1}' -f [DateTime]::UtcNow.ToString('u'), $Message)
    }
    catch {
    }
}

function ConvertTo-CommandLineArgument {
    param([Parameter(Mandatory)][AllowEmptyString()][string] $Value)

    if ($Value.Length -gt 0 -and $Value -notmatch '[\s"]') {
        return $Value
    }
    $builder = New-Object System.Text.StringBuilder
    [void] $builder.Append('"')
    $backslashes = 0
    foreach ($character in $Value.ToCharArray()) {
        if ($character -eq [char] '\') {
            $backslashes++
            continue
        }
        if ($character -eq [char] '"') {
            [void] $builder.Append('\', 2 * $backslashes + 1).Append('"')
        }
        else {
            [void] $builder.Append('\', $backslashes).Append($character)
        }
        $backslashes = 0
    }
    [void] $builder.Append('\', 2 * $backslashes).Append('"')
    return $builder.ToString()
}

function Save-Screenshot {
    param([Parameter(Mandatory)][string] $Name)

    try {
        $bounds = [System.Windows.Forms.SystemInformation]::VirtualScreen
        $bitmap = New-Object System.Drawing.Bitmap($bounds.Width, $bounds.Height)
        try {
            $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
            try {
                $graphics.CopyFromScreen($bounds.Left, $bounds.Top, 0, 0, $bitmap.Size)
            }
            finally {
                $graphics.Dispose()
            }
            $bitmap.Save((Join-Path $screenshotDirectory "$Name.png"), [System.Drawing.Imaging.ImageFormat]::Png)
        }
        finally {
            $bitmap.Dispose()
        }
        $rolling = @(Get-ChildItem -LiteralPath $screenshotDirectory -Filter 'desktop-*.png' | Sort-Object Name)
        if ($rolling.Count -gt $maxScreenshots) {
            $rolling | Select-Object -First ($rolling.Count - $maxScreenshots) | Remove-Item -Force
        }
    }
    catch {
        Write-RunnerLog "Screenshot $Name failed: $($_.Exception.Message)"
    }
}

function Invoke-Phase {
    param(
        [Parameter(Mandatory)][string] $Name,
        [Parameter(Mandatory)][string] $FilePath,
        [Parameter(Mandatory)][string[]] $Arguments,
        [switch] $Screenshots
    )

    $remaining = ($deadline - (Get-Date)).TotalMilliseconds
    if ($remaining -le 0) {
        Write-RunnerLog "$Name skipped: the time limit was reached."
        return [pscustomobject]@{ ExitCode = -1; TimedOut = $true }
    }
    $line = @($Arguments | ForEach-Object { ConvertTo-CommandLineArgument $_ }) -join ' '
    Write-RunnerLog "$Name started: $FilePath $line"
    $process = Start-Process -FilePath $FilePath -ArgumentList $line -WorkingDirectory $settings.sourceRoot `
        -RedirectStandardOutput (Join-Path $logDirectory "$Name.log") `
        -RedirectStandardError (Join-Path $logDirectory "$Name.err.log") `
        -WindowStyle Hidden -PassThru
    $null = $process.Handle
    $interval = if ($Screenshots) { $screenshotIntervalMilliseconds } else { 5000 }
    while (-not $process.WaitForExit([int] [Math]::Max(0, [Math]::Min($interval, $remaining)))) {
        if ($Screenshots) {
            $script:screenshotNumber++
            Save-Screenshot -Name ('desktop-{0:d5}' -f $script:screenshotNumber)
        }
        $remaining = ($deadline - (Get-Date)).TotalMilliseconds
        if ($remaining -le 0) {
            & (Join-Path $env:SystemRoot 'System32\taskkill.exe') /PID $process.Id /T /F | Out-Null
            [void] $process.WaitForExit(60000)
            Write-RunnerLog "$Name stopped: the time limit was reached."
            return [pscustomobject]@{ ExitCode = -1; TimedOut = $true }
        }
    }
    $process.WaitForExit()
    Write-RunnerLog "$Name exited with code $($process.ExitCode)."
    return [pscustomobject]@{ ExitCode = $process.ExitCode; TimedOut = $false }
}

function Find-PlaywrightCli {
    $binDirectory = Join-Path (Split-Path -Parent $settings.projectFile) 'bin'
    $cli = Get-ChildItem -LiteralPath $binDirectory -Recurse -Filter 'cli.js' -File -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -like '*\.playwright\package\cli.js' } |
        Select-Object -First 1
    if (-not $cli) {
        throw 'The build output has no .playwright\package\cli.js. Is Microsoft.Playwright referenced by the test project?'
    }
    $playwrightDirectory = Split-Path -Parent (Split-Path -Parent $cli.FullName)
    $node = Join-Path $playwrightDirectory 'node\win32_x64\node.exe'
    if (-not (Test-Path -LiteralPath $node -PathType Leaf)) {
        throw "The Playwright driver has no node.exe at '$node'."
    }
    return [pscustomobject]@{ Node = $node; Cli = $cli.FullName }
}

function Get-TrxCounters {
    $totals = [ordered]@{ total = 0; passed = 0; failed = 0 }
    $readerSettings = New-Object System.Xml.XmlReaderSettings
    $readerSettings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
    $readerSettings.XmlResolver = $null
    foreach ($file in @(Get-ChildItem -LiteralPath $trxDirectory -Recurse -Filter '*.trx' -File)) {
        $reader = [System.Xml.XmlReader]::Create($file.FullName, $readerSettings)
        try {
            while ($reader.Read()) {
                if ($reader.NodeType -eq [System.Xml.XmlNodeType]::Element -and $reader.LocalName -ceq 'Counters') {
                    foreach ($name in @('total', 'passed', 'failed')) {
                        $value = 0
                        if ([int]::TryParse([string] $reader.GetAttribute($name), [ref] $value) -and $value -ge 0) {
                            $totals[$name] += $value
                        }
                    }
                    break
                }
            }
        }
        finally {
            $reader.Dispose()
        }
    }
    return $totals
}

function New-EvidenceArchive {
    # Entries are added one by one so their names always use '/' and never
    # leave the content folder.
    $root = $contentDirectory.TrimEnd('\') + '\'
    $stream = [IO.File]::Open($archivePath, [IO.FileMode]::CreateNew, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    try {
        $archive = New-Object System.IO.Compression.ZipArchive($stream, [System.IO.Compression.ZipArchiveMode]::Create, $true)
        try {
            foreach ($file in @(Get-ChildItem -LiteralPath $contentDirectory -Recurse -File -Force)) {
                if ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                    continue
                }
                $name = $file.FullName.Substring($root.Length).Replace('\', '/')
                $entry = $archive.CreateEntry($name, [System.IO.Compression.CompressionLevel]::Optimal)
                $target = $entry.Open()
                try {
                    $source = [IO.File]::OpenRead($file.FullName)
                    try {
                        $source.CopyTo($target)
                    }
                    finally {
                        $source.Dispose()
                    }
                }
                finally {
                    $target.Dispose()
                }
            }
        }
        finally {
            $archive.Dispose()
        }
    }
    finally {
        $stream.Dispose()
    }
}

function Get-ManagedIdentityToken {
    $uri = 'http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=' +
        [Uri]::EscapeDataString('https://storage.azure.com/') + '&msi_res_id=' + [Uri]::EscapeDataString($settings.identityResourceId)
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        try {
            $request = [Net.HttpWebRequest]::Create($uri)
            $request.Method = 'GET'
            $request.Proxy = $null
            $request.Timeout = 60000
            $request.Headers.Add('Metadata', 'true')
            $response = $request.GetResponse()
            try {
                $reader = New-Object IO.StreamReader($response.GetResponseStream())
                $body = $reader.ReadToEnd() | ConvertFrom-Json
            }
            finally {
                $response.Close()
            }
            if (-not $body.access_token) {
                throw 'The instance metadata service returned no access token.'
            }
            return [string] $body.access_token
        }
        catch {
            Write-RunnerLog "Managed identity token attempt $attempt failed: $($_.Exception.Message)"
            if ($attempt -eq 5) {
                throw
            }
            Start-Sleep -Seconds (5 * $attempt)
        }
    }
}

function Send-EvidenceArchive {
    param([Parameter(Mandatory)][long] $Length)

    $token = Get-ManagedIdentityToken
    $uri = 'https://{0}.blob.core.windows.net/{1}/{2}' -f $settings.storageAccount, $settings.container, $settings.blobName
    $request = [Net.HttpWebRequest]::Create($uri)
    $request.Method = 'PUT'
    $request.AllowAutoRedirect = $false
    $request.AllowWriteStreamBuffering = $false
    $request.ContentLength = $Length
    $request.ContentType = 'application/zip'
    $request.Timeout = 3600000
    $request.ReadWriteTimeout = 600000
    $request.Headers.Add('Authorization', 'Bearer ' + $token)
    $request.Headers.Add('x-ms-version', '2021-08-06')
    $request.Headers.Add('x-ms-blob-type', 'BlockBlob')
    # Never overwrite: each run has its own blob name.
    $request.Headers.Add('If-None-Match', '*')
    $token = $null
    $body = $request.GetRequestStream()
    try {
        $file = [IO.File]::OpenRead($archivePath)
        try {
            $file.CopyTo($body)
        }
        finally {
            $file.Dispose()
        }
    }
    finally {
        $body.Dispose()
    }
    try {
        $response = $request.GetResponse()
    }
    catch [Net.WebException] {
        $status = 0
        if ($_.Exception.Response) {
            $status = [int] $_.Exception.Response.StatusCode
            $_.Exception.Response.Close()
        }
        throw "The evidence upload failed (HTTP $status, $($_.Exception.Status))."
    }
    try {
        if ([int] $response.StatusCode -ne 201) {
            throw "The evidence upload returned HTTP $([int] $response.StatusCode), not 201."
        }
    }
    finally {
        $response.Close()
    }
}

function Remove-DirectoryTree {
    param([Parameter(Mandatory)][string] $Path)

    # Links are removed, never followed. Returns the number of entries that
    # could not be removed.
    $failures = 0
    if (-not [IO.Directory]::Exists($Path) -and -not [IO.File]::Exists($Path)) {
        return 0
    }
    $attributes = [IO.File]::GetAttributes($Path)
    if (($attributes -band [IO.FileAttributes]::ReparsePoint) -or -not ($attributes -band [IO.FileAttributes]::Directory)) {
        try {
            if ($attributes -band [IO.FileAttributes]::Directory) {
                [IO.Directory]::Delete($Path, $false)
            }
            else {
                [IO.File]::Delete($Path)
            }
        }
        catch {
            $failures++
        }
        return $failures
    }

    $pending = New-Object System.Collections.Stack
    $directories = New-Object System.Collections.Generic.List[string]
    $pending.Push($Path)
    while ($pending.Count -gt 0) {
        $directory = [string] $pending.Pop()
        $directories.Add($directory)
        try {
            $entries = [IO.Directory]::GetFileSystemEntries($directory)
        }
        catch {
            $failures++
            continue
        }
        foreach ($entry in $entries) {
            try {
                $entryAttributes = [IO.File]::GetAttributes($entry)
                if ($entryAttributes -band [IO.FileAttributes]::ReparsePoint) {
                    if ($entryAttributes -band [IO.FileAttributes]::Directory) {
                        [IO.Directory]::Delete($entry, $false)
                    }
                    else {
                        [IO.File]::Delete($entry)
                    }
                }
                elseif ($entryAttributes -band [IO.FileAttributes]::Directory) {
                    $pending.Push($entry)
                }
                else {
                    [IO.File]::Delete($entry)
                }
            }
            catch {
                $failures++
            }
        }
    }
    for ($index = $directories.Count - 1; $index -ge 0; $index--) {
        try {
            [IO.Directory]::Delete($directories[$index], $false)
        }
        catch {
            $failures++
        }
    }
    return $failures
}

function Write-Summary {
    param([Parameter(Mandatory)][System.Collections.IDictionary] $Summary)

    # SYSTEM created the empty summary file; the test user may only write to it.
    $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes(($Summary | ConvertTo-Json -Compress))
    $file = [IO.File]::Open($summaryPath, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        $file.SetLength(0)
        $file.Write($bytes, 0, $bytes.Length)
    }
    finally {
        $file.Dispose()
    }
}

$summary = [ordered]@{
    schemaVersion = 1
    runId         = [string] $settings.runId
    uploaded      = $false
    errorStage    = $null
    failedPhase   = $null
    exitCode      = 0
    timedOut      = $false
    blob          = [string] $settings.blobName
    sha256        = $null
    bytes         = 0
    total         = 0
    passed        = 0
    failed        = 0
}
$stage = 'runner'
try {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing, System.IO.Compression
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

    $env:DOTNET_CLI_TELEMETRY_OPTOUT = '1'
    $env:DOTNET_NOLOGO = '1'
    $env:DOTNET_SKIP_FIRST_TIME_EXPERIENCE = '1'
    $env:MSBUILDDISABLENODEREUSE = '1'
    $env:HEADED = '1'
    $env:BROWSER = [string] $settings.browser
    $env:AGENCY_EVIDENCE_DIR = $evidenceDirectory
    Write-RunnerLog "Run $($settings.runId) started as $env:USERDOMAIN\$env:USERNAME."
    Save-Screenshot -Name 'start'

    $dotnet = [string] $settings.dotnet
    $project = [string] $settings.projectFile
    $phases = New-Object System.Collections.Generic.List[object]
    $phases.Add(@('restore', $dotnet, @('restore', $project, '--source', 'https://api.nuget.org/v3/index.json')))
    $phases.Add(@('build', $dotnet, @('build', $project, '--no-restore', '-c', 'Debug', '-nodeReuse:false', '-p:UseSharedCompilation=false')))
    $phases.Add(@('install', $null, $null))
    $testArguments = @(
        'test', $project, '--no-build', '-c', 'Debug',
        '--logger', 'trx;LogFileName=results.trx',
        '--results-directory', $trxDirectory
    )
    if ($settings.settingsFile) {
        $testArguments += @('--settings', [string] $settings.settingsFile)
    }
    if ($settings.filter) {
        $testArguments += @('--filter', [string] $settings.filter)
    }
    $testArguments += @('--', 'Playwright.LaunchOptions.Headless=false')
    if ($settings.browser -ceq 'msedge') {
        $testArguments += @('Playwright.BrowserName=chromium', 'Playwright.LaunchOptions.Channel=msedge')
    }
    else {
        $testArguments += "Playwright.BrowserName=$($settings.browser)"
    }
    $phases.Add(@('test', $dotnet, $testArguments))

    foreach ($phase in $phases) {
        $name = $phase[0]
        if ($name -ceq 'install') {
            if ($settings.browser -ceq 'msedge') {
                continue
            }
            try {
                $driver = Find-PlaywrightCli
            }
            catch {
                Write-RunnerLog "install failed: $($_.Exception.Message)"
                $summary.failedPhase = 'install'
                $summary.exitCode = -1
                break
            }
            $result = Invoke-Phase -Name 'install' -FilePath $driver.Node -Arguments @($driver.Cli, 'install', [string] $settings.browser)
        }
        else {
            $result = Invoke-Phase -Name $name -FilePath $phase[1] -Arguments $phase[2] -Screenshots:($name -ceq 'test')
        }
        $summary.exitCode = $result.ExitCode
        if ($result.TimedOut -or $result.ExitCode -ne 0) {
            $summary.failedPhase = $name
            $summary.timedOut = [bool] $result.TimedOut
            break
        }
    }

    Save-Screenshot -Name 'final'
    $shutdown = Start-Process -FilePath $dotnet -ArgumentList 'build-server shutdown' -WorkingDirectory $settings.sourceRoot -WindowStyle Hidden -PassThru
    [void] $shutdown.WaitForExit(120000)
    $counters = Get-TrxCounters
    $summary.total = $counters.total
    $summary.passed = $counters.passed
    $summary.failed = $counters.failed
    Write-RunnerLog "Tests: $($counters.total) total, $($counters.passed) passed, $($counters.failed) failed."

    $stage = 'archive'
    New-EvidenceArchive
    $length = (Get-Item -LiteralPath $archivePath).Length
    if ($length -gt $maxArchiveBytes) {
        throw "The evidence archive is $length bytes, more than the upload limit."
    }
    $summary.bytes = $length
    $summary.sha256 = (Get-FileHash -LiteralPath $archivePath -Algorithm SHA256).Hash.ToLowerInvariant()

    $stage = 'upload'
    Send-EvidenceArchive -Length $length
    $summary.uploaded = $true

    # The sources and evidence are removed here, as the test user, so SYSTEM
    # never has to delete a tree that the test user can change.
    $stage = 'cleanup'
    $null = Remove-DirectoryTree -Path ([string] $settings.sourceDirectory)
    $null = Remove-DirectoryTree -Path $contentDirectory
    $null = Remove-DirectoryTree -Path $archivePath
    $null = Remove-DirectoryTree -Path (Split-Path -Parent $archivePath)
}
catch {
    if ($stage -cne 'cleanup') {
        $summary.errorStage = $stage
    }
    Write-RunnerLog "Failed during ${stage}: $($_.Exception.Message)"
}
finally {
    Write-Summary -Summary $summary
}
'@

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

function Test-AzureDevOpsAuthorizationTarget {
    param([Parameter(Mandatory)][System.Uri] $Uri)

    return $Uri.IsAbsoluteUri -and
        $Uri.Scheme -ceq 'https' -and
        $Uri.Host -ceq $azureDevOpsHost -and
        $Uri.IsDefaultPort -and
        [string]::IsNullOrEmpty($Uri.UserInfo)
}

function Save-SourceArchive {
    param([Parameter(Mandatory)][string] $Destination)

    $query = 'path=%2F&%24format=zip&download=true&recursionLevel=full' +
        "&versionDescriptor.version=$Commit&versionDescriptor.versionType=commit&api-version=7.1"
    $current = New-Object System.Uri("https://$azureDevOpsHost/$Organization/$Project/_apis/git/repositories/$Repository/items?$query")
    # Redirects are followed manually so the token is only ever sent to
    # dev.azure.com.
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
        if (Test-AzureDevOpsAuthorizationTarget -Uri $current) {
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
                throw "Azure DevOps refused the access token for '$target' (HTTP $status)."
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
            $mediaType = ([string] $response.ContentType).Split(';')[0].Trim()
            if ($status -ne 200 -or @('application/zip', 'application/octet-stream') -notcontains $mediaType) {
                throw "Azure DevOps did not return the repository archive for '$target' (HTTP $status, '$mediaType'). The access token may have been rejected."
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
    throw 'Too many redirects for the repository archive.'
}

function Test-ArchiveEntryName {
    param([Parameter(Mandatory)][AllowEmptyString()][string] $Name)

    if ($Name.Length -eq 0 -or $Name.StartsWith('/') -or $Name -match '[\x00-\x1f:*?"<>|\\]') {
        return $false
    }
    foreach ($segment in $Name.TrimEnd('/').Split('/')) {
        if ($segment.Length -eq 0 -or $segment -eq '.' -or $segment -eq '..' -or $segment.EndsWith('.') -or
            $segment.EndsWith(' ') -or $segment -imatch '^(CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(\..*)?$') {
            return $false
        }
    }
    return $true
}

function Expand-SourceArchive {
    param(
        [Parameter(Mandatory)][string] $Path,
        [Parameter(Mandatory)][string] $Destination
    )

    $root = [System.IO.Path]::GetFullPath($Destination).TrimEnd('\') + '\'
    $archive = [System.IO.Compression.ZipFile]::OpenRead($Path)
    try {
        $entries = @($archive.Entries)
        if ($entries.Count -gt $maxArchiveEntries) {
            throw "The repository archive has more than $maxArchiveEntries entries."
        }
        foreach ($entry in $entries) {
            if (-not (Test-ArchiveEntryName -Name $entry.FullName)) {
                throw "The repository archive contains a path that cannot be extracted on Windows: '$($entry.FullName)'."
            }
        }
        $written = 0L
        $buffer = New-Object byte[] 81920
        foreach ($entry in $entries) {
            $target = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($root, $entry.FullName.TrimEnd('/').Replace('/', '\')))
            if (-not $target.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase)) {
                throw "The repository archive entry '$($entry.FullName)' points outside the source folder."
            }
            if ($entry.FullName.EndsWith('/')) {
                [System.IO.Directory]::CreateDirectory($target) | Out-Null
                continue
            }
            [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($target)) | Out-Null
            $entryStream = $entry.Open()
            try {
                $file = [System.IO.File]::Open($target, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
                try {
                    while (($read = $entryStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                        $written += $read
                        if ($written -gt $maxExtractedBytes) {
                            throw 'The repository archive expands beyond the size limit.'
                        }
                        $file.Write($buffer, 0, $read)
                    }
                }
                finally {
                    $file.Dispose()
                }
            }
            finally {
                $entryStream.Dispose()
            }
        }
    }
    finally {
        $archive.Dispose()
    }
}

function Get-SourceRoot {
    param([Parameter(Mandatory)][string] $SourceDirectory)

    $relative = $ProjectPath.Replace('/', '\')
    if (Test-Path -LiteralPath (Join-Path $SourceDirectory $relative) -PathType Leaf) {
        return $SourceDirectory
    }
    $children = @(Get-ChildItem -LiteralPath $SourceDirectory -Force)
    if ($children.Count -eq 1 -and $children[0].PSIsContainer -and
        (Test-Path -LiteralPath (Join-Path $children[0].FullName $relative) -PathType Leaf)) {
        return $children[0].FullName
    }
    throw "'$ProjectPath' is not in the repository archive of commit $Commit."
}

function Grant-TestUserAccess {
    param(
        [Parameter(Mandatory)][string] $Path,
        [Parameter(Mandatory)][System.Security.Principal.SecurityIdentifier] $UserSid,
        [Parameter(Mandatory)][System.Security.AccessControl.FileSystemRights] $Rights,
        [switch] $File
    )

    $security = Get-Acl -LiteralPath $Path
    $inheritance = if ($File) { 'None' } else { 'ContainerInherit, ObjectInherit' }
    $security.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
        $UserSid, $Rights, $inheritance, 'None', 'Allow'
    )))
    if ($File) {
        [System.IO.File]::SetAccessControl($Path, $security)
    }
    else {
        [System.IO.Directory]::SetAccessControl($Path, $security)
    }
}

function Stop-TestUserProcess {
    param([Parameter(Mandatory)][string] $RunnerPath)

    foreach ($process in @(Get-CimInstance -ClassName Win32_Process)) {
        $isLeftover = $leftoverProcessNames -contains $process.Name -or
            ($process.Name -ieq 'powershell.exe' -and [string] $process.CommandLine -like "*$RunnerPath*")
        if (-not $isLeftover) {
            continue
        }
        $owner = Invoke-CimMethod -InputObject $process -MethodName GetOwner -ErrorAction SilentlyContinue
        if ($owner -and $owner.ReturnValue -eq 0 -and $owner.User -ieq $Username -and $owner.Domain -ieq $env:COMPUTERNAME) {
            Stop-Process -Id $process.ProcessId -Force -ErrorAction SilentlyContinue
        }
    }
}

function Read-RunnerSummary {
    param(
        [Parameter(Mandatory)][string] $Path,
        [Parameter(Mandatory)][string] $ExpectedBlob
    )

    if (-not [System.IO.File]::Exists($Path)) {
        throw 'The runner did not write a summary.'
    }
    if ([System.IO.File]::GetAttributes($Path) -band [System.IO.FileAttributes]::ReparsePoint) {
        throw 'The runner summary is a link.'
    }
    $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
    try {
        if ($stream.Length -eq 0) {
            throw 'The runner did not write a summary.'
        }
        if ($stream.Length -gt $maxSummaryBytes) {
            throw 'The runner summary is too large.'
        }
        $reader = New-Object System.IO.StreamReader($stream)
        $text = $reader.ReadToEnd()
    }
    finally {
        $stream.Dispose()
    }
    try {
        $summary = $text | ConvertFrom-Json
    }
    catch {
        throw 'The runner summary is not valid JSON.'
    }

    $names = @($summary.psobject.Properties.Name)
    foreach ($name in @('schemaVersion', 'runId', 'uploaded', 'errorStage', 'failedPhase', 'exitCode', 'timedOut', 'blob', 'sha256', 'bytes', 'total', 'passed', 'failed')) {
        if ($names -cnotcontains $name) {
            throw "The runner summary has no '$name'."
        }
    }
    $isInteger = { param($Value) $Value -is [int] -or $Value -is [long] }
    $valid = (& $isInteger $summary.schemaVersion) -and $summary.schemaVersion -eq 1 -and
        $summary.runId -is [string] -and $summary.runId -ceq $RunId -and
        $summary.uploaded -is [bool] -and $summary.timedOut -is [bool] -and
        ($null -eq $summary.errorStage -or ($summary.errorStage -is [string] -and @('runner', 'archive', 'upload') -ccontains $summary.errorStage)) -and
        ($null -eq $summary.failedPhase -or ($summary.failedPhase -is [string] -and @('restore', 'build', 'install', 'test') -ccontains $summary.failedPhase)) -and
        (& $isInteger $summary.exitCode) -and
        $summary.blob -is [string] -and $summary.blob -ceq $ExpectedBlob
    foreach ($counter in @('total', 'passed', 'failed', 'bytes')) {
        $valid = $valid -and (& $isInteger $summary.$counter) -and $summary.$counter -ge 0
    }
    if ($valid -and $summary.uploaded) {
        $valid = $summary.sha256 -is [string] -and $summary.sha256 -cmatch '^[0-9a-f]{64}$' -and
            $summary.bytes -ge 1 -and $summary.bytes -le $maxDownloadBytes
    }
    if (-not $valid) {
        throw 'The runner summary is invalid.'
    }
    return $summary
}

function Remove-RunDirectory {
    param([Parameter(Mandatory)][string] $RunDirectory)

    # Nothing here is recursive, so no link the test user may have created is
    # ever followed. Anything the runner left behind keeps its folder in place.
    $leftovers = 0
    $paths = @(
        @((Join-Path $RunDirectory 'results\summary.json'), $false),
        @((Join-Path $RunDirectory 'results\content'), $true),
        @((Join-Path $RunDirectory 'results\upload'), $true),
        @((Join-Path $RunDirectory 'results'), $true),
        @((Join-Path $RunDirectory 'source'), $true),
        @((Join-Path $RunDirectory 'runner.ps1'), $false),
        @((Join-Path $RunDirectory 'settings.json'), $false),
        @($RunDirectory, $true)
    )
    foreach ($entry in $paths) {
        try {
            if ($entry[1]) {
                if ([System.IO.Directory]::Exists($entry[0])) {
                    [System.IO.Directory]::Delete($entry[0], $false)
                }
            }
            elseif ([System.IO.File]::Exists($entry[0])) {
                [System.IO.File]::Delete($entry[0])
            }
        }
        catch {
            $leftovers++
        }
    }
    return $leftovers
}

$runDirectory = $null
$taskRegistered = $false
$taskPath = '\Agency\'
$taskName = "TestRun-$RunId"
try {
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    Add-Type -TypeDefinition $nativeSource

    $account = @(Get-LocalUser -Name $Username -ErrorAction SilentlyContinue)
    if ($account.Count -eq 0) {
        throw "Local account '$Username' does not exist. Provision the VM with interactiveTestSession enabled first."
    }
    Assert-TestAccount -Account $account[0]
    $userSid = $account[0].SID

    $deadline = (Get-Date).AddSeconds($desktopWaitSeconds)
    do {
        $state = Get-DesktopState
        if ($state.Ready) {
            break
        }
        Start-Sleep -Seconds $pollSeconds
    } while ((Get-Date) -lt $deadline)
    if (-not $state.Ready) {
        throw "The test user's desktop is not available: $($state.Reason). A Remote Desktop connection to a Windows client VM takes over the console session."
    }

    $dotnet = Join-Path $env:ProgramFiles 'dotnet\dotnet.exe'
    if (-not (Test-Path -LiteralPath $dotnet -PathType Leaf)) {
        throw "The .NET SDK is not installed ('$dotnet' is missing)."
    }
    if ($Browser -ceq 'msedge') {
        $edge = @(
            (Join-Path ${env:ProgramFiles(x86)} 'Microsoft\Edge\Application\msedge.exe'),
            (Join-Path $env:ProgramFiles 'Microsoft\Edge\Application\msedge.exe')
        ) | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf }
        if (-not $edge) {
            throw 'Microsoft Edge is not installed on the VM. Choose another browser.'
        }
    }

    $agencyRoot = Join-Path $env:ProgramData 'Agency'
    $testRunsRoot = Join-Path $agencyRoot 'TestRuns'
    foreach ($directory in @($agencyRoot, $testRunsRoot)) {
        Initialize-ProtectedDirectory -Path $directory
    }
    $candidate = Join-Path $testRunsRoot $RunId
    if (Test-Path -LiteralPath $candidate) {
        throw "Run directory '$candidate' already exists."
    }
    [System.IO.Directory]::CreateDirectory($candidate, (New-ProtectedDirectorySecurity)) | Out-Null
    $runDirectory = $candidate
    $sourceDirectory = Join-Path $runDirectory 'source'
    $resultsDirectory = Join-Path $runDirectory 'results'
    $archivePath = Join-Path $runDirectory 'source.zip'

    Save-SourceArchive -Destination $archivePath
    $AccessToken = $null
    [System.IO.Directory]::CreateDirectory($sourceDirectory) | Out-Null
    Expand-SourceArchive -Path $archivePath -Destination $sourceDirectory
    [System.IO.File]::Delete($archivePath)
    $sourceRoot = Get-SourceRoot -SourceDirectory $sourceDirectory
    # The test user may write only into content, upload and the summary file.
    # It cannot change the results folder itself, so it cannot replace it
    # with a link that SYSTEM would follow when reading or deleting the
    # summary.
    [System.IO.Directory]::CreateDirectory($resultsDirectory) | Out-Null
    $contentDirectory = Join-Path $resultsDirectory 'content'
    $uploadDirectory = Join-Path $resultsDirectory 'upload'
    $summaryPath = Join-Path $resultsDirectory 'summary.json'
    [System.IO.Directory]::CreateDirectory($contentDirectory) | Out-Null
    [System.IO.Directory]::CreateDirectory($uploadDirectory) | Out-Null
    [System.IO.File]::Open($summaryPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None).Dispose()

    $blobName = "testruns/$VmName/$RunId/evidence.zip"
    $settings = [ordered]@{
        runId              = $RunId
        sourceDirectory    = $sourceDirectory
        sourceRoot         = $sourceRoot
        projectFile        = Join-Path $sourceRoot $ProjectPath.Replace('/', '\')
        settingsFile       = if ($SettingsPath) { Join-Path $sourceRoot $SettingsPath.Replace('/', '\') } else { '' }
        filter             = $filter
        browser            = $Browser
        timeoutMinutes     = $timeout
        storageAccount     = $StorageAccount
        container          = $Container
        identityResourceId = $identityId
        blobName           = $blobName
        resultsDirectory   = $resultsDirectory
        dotnet             = $dotnet
    }
    if ($settings.settingsFile -and -not (Test-Path -LiteralPath $settings.settingsFile -PathType Leaf)) {
        throw "'$SettingsPath' is not in the repository archive of commit $Commit."
    }
    $runnerPath = Join-Path $runDirectory 'runner.ps1'
    [System.IO.File]::WriteAllText($runnerPath, $runnerSource, (New-Object System.Text.UTF8Encoding($true)))
    [System.IO.File]::WriteAllText((Join-Path $runDirectory 'settings.json'), ($settings | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))

    # The test user may read the run directory but change only the sources,
    # the evidence folders and the contents of the summary file.
    Grant-TestUserAccess -Path $runDirectory -UserSid $userSid -Rights ReadAndExecute
    Grant-TestUserAccess -Path $sourceDirectory -UserSid $userSid -Rights Modify
    Grant-TestUserAccess -Path $contentDirectory -UserSid $userSid -Rights Modify
    Grant-TestUserAccess -Path $uploadDirectory -UserSid $userSid -Rights Modify
    Grant-TestUserAccess -Path $summaryPath -UserSid $userSid -Rights Write -File

    $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $action = New-ScheduledTaskAction -Execute $powershell -WorkingDirectory $runDirectory `
        -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$runnerPath`" -RunDirectory `"$runDirectory`""
    $principal = New-ScheduledTaskPrincipal -UserId "$env:COMPUTERNAME\$Username" -LogonType Interactive -RunLevel Limited
    $taskSettings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes ($timeout + $taskGraceMinutes)) `
        -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    Register-ScheduledTask -TaskPath $taskPath -TaskName $taskName -Action $action -Principal $principal -Settings $taskSettings | Out-Null
    $taskRegistered = $true
    Start-ScheduledTask -TaskPath $taskPath -TaskName $taskName

    $taskDeadline = (Get-Date).AddMinutes($timeout + $taskGraceMinutes)
    $stoppedAt = $null
    while ($true) {
        if ((Get-Date) -ge $taskDeadline) {
            Stop-ScheduledTask -TaskPath $taskPath -TaskName $taskName -ErrorAction SilentlyContinue
            throw "The test run did not finish within $($timeout + $taskGraceMinutes) minutes and was stopped."
        }
        $task = Get-ScheduledTask -TaskPath $taskPath -TaskName $taskName
        if ($task.State -ne 'Running' -and $task.State -ne 'Queued') {
            # The runner writes the summary as its last action.
            if ((New-Object System.IO.FileInfo($summaryPath)).Length -gt 0) {
                break
            }
            if (-not $stoppedAt) {
                $stoppedAt = Get-Date
            }
            elseif (((Get-Date) - $stoppedAt).TotalSeconds -ge 60) {
                $info = Get-ScheduledTaskInfo -TaskPath $taskPath -TaskName $taskName
                throw "The test runner stopped without a summary (task result $($info.LastTaskResult)). Is '$Username' still signed in at the console?"
            }
        }
        else {
            $stoppedAt = $null
        }
        Start-Sleep -Seconds $pollSeconds
    }
    Unregister-ScheduledTask -TaskPath $taskPath -TaskName $taskName -Confirm:$false
    $taskRegistered = $false
    Stop-TestUserProcess -RunnerPath $runnerPath

    $summary = Read-RunnerSummary -Path $summaryPath -ExpectedBlob $blobName
    if (-not $summary.uploaded) {
        throw "The test runner failed during '$($summary.errorStage)' and no evidence was uploaded. Its log is in '$resultsDirectory\content\logs' on the VM."
    }

    if ((Remove-RunDirectory -RunDirectory $runDirectory) -gt 0) {
        Write-Output "Some files of the run were left in '$runDirectory'."
    }
    $report = [ordered]@{
        schemaVersion = 1
        runId         = $RunId
        failedPhase   = $summary.failedPhase
        exitCode      = $summary.exitCode
        timedOut      = $summary.timedOut
        blob          = $blobName
        sha256        = $summary.sha256
        bytes         = $summary.bytes
        total         = $summary.total
        passed        = $summary.passed
        failed        = $summary.failed
    }
    Write-Output ('AGENCY_TESTRUN ' + ($report | ConvertTo-Json -Compress))
}
catch {
    $message = $_.Exception.Message
    if (-not [string]::IsNullOrEmpty($AccessToken)) {
        $message = $message.Replace($AccessToken, '[REDACTED]')
    }
    if ($runDirectory) {
        $message += " The run directory '$runDirectory' was kept."
    }
    throw $message
}
finally {
    $AccessToken = $null
    if ($taskRegistered) {
        Stop-ScheduledTask -TaskPath $taskPath -TaskName $taskName -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskPath $taskPath -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
        if ($runnerPath) {
            Stop-TestUserProcess -RunnerPath $runnerPath
        }
    }
}
