# Runs as the signed-in user at High integrity, from scheduled task
# akadevmon-vs-elevated (Interactive, Highest), which the user's session may start.
# Runs only the signed Visual Studio Installer, only for the channel, edition and
# components of the current run, and at most the approved number of times.
$ErrorActionPreference = 'Stop'
$base = 'C:\ProgramData\akadevmon'
$requestPath = "$base\requests\vs-request.json"
$resultPath = "$base\requests\vs-result.json"
$result = [ordered]@{ schemaVersion = 1; startedUtc = (Get-Date).ToUniversalTime().ToString('o'); ok = $false }
$attemptPath = $null
$channels = @{
    'int.main'   = @{ Uri = 'https://aka.ms/vs/18/int.main/channel'; Id = 'VisualStudio.18.int.main'; Path = 'C:\Program Files\Microsoft Visual Studio\18\IntMain' }
    'IntPreview' = @{ Uri = 'https://aka.ms/vs/18/intpreview/channel'; Id = 'VisualStudio.18.IntPreview'; Path = 'C:\Program Files\Microsoft Visual Studio\18\IntPreview' }
}

function Hide-Secret([string] $Text) {
    $Text = $Text -replace '(gh[opsu]_|github_pat_)[A-Za-z0-9_]+', '$1<redacted>'
    return $Text -replace '(?i)(bearer |sig=|access_token"?\s*[:=]\s*"?|authorization:\s*)[^\s&"]+', '$1<redacted>'
}

function Read-SharedLines([string] $Path) {
    $stream = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    $reader = New-Object IO.StreamReader($stream)
    try {
        while ($null -ne ($line = $reader.ReadLine())) { $line }
    }
    finally {
        $reader.Dispose()
    }
}

try {
    # As SYSTEM the installer cannot sign in to vsdrop (it tries IMDS, which fails on
    # Dev Box), exits 1603 and leaves the instance incomplete and not launchable.
    if ([Security.Principal.WindowsIdentity]::GetCurrent().IsSystem) { throw 'The Visual Studio Installer must never run as SYSTEM on Dev Box.' }
    Remove-Item -LiteralPath $resultPath -Force -ErrorAction SilentlyContinue
    $state = Get-Content -LiteralPath "$base\state\current-run.json" -Raw | ConvertFrom-Json
    if (-not $channels.ContainsKey([string] $state.channel)) { throw 'The current run does not install Visual Studio.' }
    $channel = $channels[[string] $state.channel]
    $verify = "$base\verify\$($state.runId)"
    $attempt = @(Get-ChildItem -LiteralPath $verify -Filter 'vs-attempt-*.json' -ErrorAction SilentlyContinue).Count + 1
    $rejected = @(Get-ChildItem -LiteralPath $verify -Filter 'vs-rejected-*.json' -ErrorAction SilentlyContinue).Count + 1
    if ($rejected -le 20) { $attemptPath = "$verify\vs-rejected-$rejected.json" }

    if (-not (Test-Path -LiteralPath $requestPath)) { throw 'There is no request.' }
    if ((Get-Item -LiteralPath $requestPath).Length -gt 65536) { throw 'The request is larger than 64 KB.' }
    $text = [IO.File]::ReadAllText($requestPath)
    Remove-Item -LiteralPath $requestPath -Force
    $request = $text | ConvertFrom-Json
    if ($null -eq $request -or $request.GetType().FullName -ne 'System.Management.Automation.PSCustomObject') { throw 'The request is not a JSON object.' }
    foreach ($property in $request.PSObject.Properties) {
        if (@('action', 'add', 'ui', 'channel') -cnotcontains $property.Name) { throw "Request property '$($property.Name)' is not supported." }
    }
    if ($attempt -gt [int] $state.maxAttempts) { throw "The run already used its $($state.maxAttempts) installer attempts." }

    $action = [string] $request.action
    if (@('install', 'update', 'modify') -cnotcontains $action) { throw "Action '$action' is not allowed." }
    if ($null -ne $request.channel -and [string] $request.channel -ne [string] $state.channel) { throw "Channel '$($request.channel)' is not this run's channel." }
    $add = @($state.components)
    if ($null -ne $request.add) {
        $add = @($request.add | ForEach-Object { [string] $_ })
        foreach ($id in $add) {
            if (@($state.components) -cnotcontains $id) { throw "Component '$id' is not in the approved plan." }
        }
    }
    $ui = 'passive'
    if ($null -ne $request.ui) { $ui = [string] $request.ui }
    if (@('passive', 'quiet') -cnotcontains $ui) { throw "UI mode '$ui' is not allowed." }

    $setup = Join-Path ([Environment]::GetFolderPath('ProgramFilesX86')) 'Microsoft Visual Studio\Installer\setup.exe'
    $signature = Get-AuthenticodeSignature -LiteralPath $setup
    if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notlike 'CN=Microsoft Corporation,*') { throw "setup.exe is not validly signed by Microsoft ($($signature.Status))." }

    $arguments = @($action)
    if ($action -ceq 'install') {
        $arguments += '--channelUri', $channel.Uri, '--channelId', $channel.Id, '--productId', "Microsoft.VisualStudio.Product.$($state.edition)"
    }
    $arguments += '--installPath', ('"' + $channel.Path + '"')
    if ($action -cne 'update') {
        foreach ($id in $add) { $arguments += '--add', $id }
        if ($state.includeRecommended) { $arguments += '--includeRecommended' }
    }
    $arguments += "--$ui", '--norestart'
    $result.action = $action
    $result.channelId = $channel.Id
    $result.arguments = $arguments -join ' '
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $result.identity = $identity.Name
    $result.elevated = (New-Object Security.Principal.WindowsPrincipal($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

    $since = (Get-Date).AddSeconds(-5)
    $result.attempt = $attempt
    $attemptPath = "$verify\vs-attempt-$attempt.json"
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $process = Start-Process -FilePath $setup -ArgumentList ($arguments -join ' ') -PassThru -WindowStyle Hidden
    $null = $process.Handle
    if (-not $process.WaitForExit(90 * 60000)) {
        & taskkill.exe /PID $process.Id /T /F 2>&1 | Out-Null
        throw 'setup.exe did not finish within 90 minutes.'
    }
    $result.exitCode = $process.ExitCode
    $result.seconds = [int] $watch.Elapsed.TotalSeconds

    $logs = @(Get-ChildItem -Path $env:TEMP, "$env:SystemRoot\Temp" -Filter 'dd_*.log' -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -ge $since } | Sort-Object LastWriteTime | Select-Object -Last 20)
    $result.logs = @($logs | ForEach-Object { $_.Name })
    $result.manifestFailure = $false
    $authLines = New-Object Collections.Generic.List[string]
    foreach ($log in $logs) {
        foreach ($line in (Read-SharedLines $log.FullName)) {
            if ($line.Contains('Unable to download the channel manifest')) { $result.manifestFailure = $true }
            if ($authLines.Count -lt 50 -and $line -match 'Authenticat|WAM|UI is required|channel manifest|Azure Pipelines|Managed Identity') {
                $clean = Hide-Secret $line
                if ($clean.Length -gt 400) { $clean = $clean.Substring(0, 400) }
                $authLines.Add("$($log.Name): $clean")
            }
        }
    }
    $result.authLines = @($authLines)
    $result.ok = $true
}
catch {
    $result.error = $_.Exception.Message -replace '\s+', ' '
}
$result.finishedUtc = (Get-Date).ToUniversalTime().ToString('o')
$json = [pscustomobject] $result | ConvertTo-Json -Depth 4
[IO.File]::WriteAllText($resultPath, $json)
if ($attemptPath) { [IO.File]::WriteAllText($attemptPath, $json) }
