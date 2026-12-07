# Dev Center System task (SYSTEM, session 0, Windows PowerShell 5.1).
# Ends a run: stops it if asked, removes the token material, records facts that the
# on-box agent cannot change (task result, vswhere, installer logs) and zips the evidence.
param(
    [Parameter(Mandatory = $true)][string] $RunId,
    [string] $StopIfRunning = 'false',
    [string] $VsChannel = 'none',
    [string] $RequiredComponents = ''
)
$ErrorActionPreference = 'Stop'
$base = 'C:\ProgramData\akadevmon'
$copilotTask = 'akadevmon-copilot'
$helperTask = 'akadevmon-vs-elevated'
$maxFileBytes = 16MB
$softZipBytes = 20MB
if ($RunId -cnotmatch '^\d{8}-\d{6}-[0-9a-f]{4}$') { throw 'RunId is not a run ID.' }
if (@('true', 'false') -cnotcontains $StopIfRunning) { throw 'StopIfRunning must be true or false.' }
if (@('none', 'int.main', 'IntPreview', 'Release') -cnotcontains $VsChannel) { throw "VsChannel '$VsChannel' is not allowed." }
$required = @($RequiredComponents.Split(',') | Where-Object { $_ })
foreach ($id in $required) {
    if ($id -cnotmatch '^Microsoft\.VisualStudio\.(Workload|Component|ComponentGroup)\.[A-Za-z0-9.]{1,120}$') { throw "Component ID '$id' is not allowed." }
}
$run = "$base\runs\$RunId"
$verify = "$base\verify\$RunId"
$system = "$verify\system"
if (-not (Test-Path -LiteralPath "$verify\run-info.json")) { throw "Run $RunId was never started." }
$info = Get-Content -LiteralPath "$verify\run-info.json" -Raw | ConvertFrom-Json
$started = [DateTime]::Parse([string] $info.startedUtc, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()

function Hide-Secret([string] $Text) {
    $Text = $Text -replace '(gh[opsu]_|github_pat_)[A-Za-z0-9_]+', '$1<redacted>'
    return $Text -replace '(?i)(bearer |sig=|access_token"?\s*[:=]\s*"?|authorization:\s*)[^\s&"]+', '$1<redacted>'
}

function Open-SharedReader([string] $Path) {
    $stream = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    return New-Object IO.StreamReader($stream)
}

function Invoke-VsWhere([string] $Path, [string[]] $Arguments, [string] $OutFile) {
    $process = Start-Process -FilePath $Path -ArgumentList $Arguments -NoNewWindow -PassThru -RedirectStandardOutput $OutFile -RedirectStandardError "$OutFile.err"
    $null = $process.Handle
    if (-not $process.WaitForExit(300000)) {
        $process.Kill()
        throw 'vswhere did not finish within 5 minutes.'
    }
    Remove-Item -LiteralPath "$OutFile.err" -Force -ErrorAction SilentlyContinue
    return $process.ExitCode
}

New-Item -ItemType Directory -Force -Path $system | Out-Null
$facts = [ordered]@{ schemaVersion = 1; runId = $RunId; completedUtc = $null; stoppedByHost = $false; skipped = @() }

# Stop the run.
$task = Get-ScheduledTask -TaskName $copilotTask -ErrorAction SilentlyContinue
$facts.taskFound = [bool] $task
if ($task) {
    # The launcher writes copilot.exit just before it exits; give it time to finish.
    for ($wait = 0; $wait -lt 60 -and $task.State -eq 'Running' -and (Test-Path -LiteralPath "$run\copilot.exit"); $wait += 5) {
        Start-Sleep -Seconds 5
        $task = Get-ScheduledTask -TaskName $copilotTask
    }
    if ($task.State -eq 'Running') {
        if ($StopIfRunning -cne 'true') { throw 'The Copilot run is still in progress.' }
        Stop-ScheduledTask -TaskName $copilotTask
        $facts.stoppedByHost = $true
    }
    $facts.taskLastResult = [long] (Get-ScheduledTaskInfo -TaskName $copilotTask).LastTaskResult
    Unregister-ScheduledTask -TaskName $copilotTask -Confirm:$false
}
foreach ($process in @(Get-CimInstance Win32_Process -Filter "Name='copilot.exe'")) {
    if ($process.ExecutablePath -and $process.ExecutablePath.StartsWith("$base\copilot\", [StringComparison]::OrdinalIgnoreCase)) {
        & taskkill.exe /PID $process.ProcessId /T /F 2>&1 | Out-Null
        $facts.stoppedByHost = $true
    }
}
$helper = Get-ScheduledTask -TaskName $helperTask -ErrorAction SilentlyContinue
if ($helper -and $helper.State -eq 'Running') {
    Stop-ScheduledTask -TaskName $helperTask
    $facts.helperStopped = $true
}

# Remove the token material and the run's authority to use the helper.
Remove-Item -LiteralPath "$run\token.enc", "$base\keys\run.key", "$base\keys\run.pub.xml", "$base\requests\vs-request.json" -Force -ErrorAction SilentlyContinue
if (Test-Path -LiteralPath "$base\state\current-run.json") {
    $current = Get-Content -LiteralPath "$base\state\current-run.json" -Raw | ConvertFrom-Json
    if ($current.runId -ceq $RunId) { Remove-Item -LiteralPath "$base\state\current-run.json" -Force }
}
$exitText = ''
if (Test-Path -LiteralPath "$run\copilot.exit") {
    $exitText = Get-Content -LiteralPath "$run\copilot.exit" -Raw
    if ($null -eq $exitText) { $exitText = '' }
}
$facts.copilotExit = $exitText.Trim()
'STOPPED_OK'

# Visual Studio facts.
$facts.vsChannel = $VsChannel
$vswhere = Join-Path ([Environment]::GetFolderPath('ProgramFilesX86')) 'Microsoft Visual Studio\Installer\vswhere.exe'
if ($VsChannel -cne 'none') {
    if (Test-Path -LiteralPath $vswhere) {
        $facts.vswhereAllExit = Invoke-VsWhere $vswhere @('-all', '-prerelease', '-products', '*', '-format', 'json', '-utf8') "$system\vswhere-all.json"
        if ($required.Count -gt 0) {
            $facts.vswhereRequiresExit = Invoke-VsWhere $vswhere (@('-all', '-prerelease', '-products', '*', '-format', 'json', '-utf8', '-requires') + $required) "$system\vswhere-requires.json"
        }
    }
    else {
        $facts.vswhereMissing = $true
    }

    $temps = @("$env:SystemRoot\Temp")
    $userProfile = Get-CimInstance Win32_UserProfile -Filter "SID='$($info.sid)'" -ErrorAction SilentlyContinue
    if ($userProfile) { $temps += Join-Path $userProfile.LocalPath 'AppData\Local\Temp' }
    $logs = @(Get-ChildItem -Path $temps -Filter 'dd_*.log' -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTimeUtc -ge $started -and $_.Length -le 64MB } | Sort-Object LastWriteTimeUtc)
    $facts.ddLogs = @($logs | ForEach-Object { $_.Name })
    $facts.manifestFailure = $false
    foreach ($log in $logs) {
        $reader = Open-SharedReader $log.FullName
        try {
            while ($null -ne ($line = $reader.ReadLine())) {
                if ($line.Contains('Unable to download the channel manifest')) { $facts.manifestFailure = $true; break }
            }
        }
        finally {
            $reader.Dispose()
        }
    }
    $copies = @($logs | Where-Object { $_.Length -le 5MB } | Select-Object -Last 4)
    if ($copies.Count -gt 0) { New-Item -ItemType Directory -Force -Path "$system\ddlogs" | Out-Null }
    foreach ($log in $copies) {
        $reader = Open-SharedReader $log.FullName
        $writer = New-Object IO.StreamWriter("$system\ddlogs\$($log.Name)", $false, (New-Object Text.UTF8Encoding($false)))
        try {
            while ($null -ne ($line = $reader.ReadLine())) { $writer.WriteLine((Hide-Secret $line)) }
        }
        finally {
            $writer.Dispose()
            $reader.Dispose()
        }
    }
}
Get-ChildItem -LiteralPath $verify -File | Where-Object { $_.Name -like 'vs-*.json' -or @('run-info.json', 'smoke.json', 'hotreload.json') -contains $_.Name } |
    ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $system -Force }
# The System-only VS step runs before the run starts, so it keeps its results under vs\runs\<run>.
$vsResults = "$base\vs\runs\$RunId"
if (Test-Path -LiteralPath "$vsResults\vs-install.json") { Copy-Item -LiteralPath "$vsResults\vs-install.json" -Destination $system -Force }
if (Test-Path -LiteralPath "$vsResults\vs-logs") { Copy-Item -LiteralPath "$vsResults\vs-logs" -Destination $system -Recurse -Force }
$facts.completedUtc = (Get-Date).ToUniversalTime().ToString('o')
[IO.File]::WriteAllText("$system\facts.json", ([pscustomobject] $facts | ConvertTo-Json -Depth 4))
'FACTS_OK'

# Zip system\ and run\ in a fixed order, without build output or token files.
Add-Type -AssemblyName System.IO.Compression
$excludedFolders = @('bin', 'obj', 'tools', 'tmp', '.store', 'node_modules')
$entries = New-Object Collections.Generic.List[object]
foreach ($root in @(@{ Prefix = 'system'; Path = $system }, @{ Prefix = 'run'; Path = $run })) {
    if (-not (Test-Path -LiteralPath $root.Path)) { continue }
    foreach ($file in @(Get-ChildItem -LiteralPath $root.Path -Recurse -File -Force)) {
        $relative = $file.FullName.Substring($root.Path.Length + 1).Replace('\', '/')
        $folders = @($relative.Split('/') | Select-Object -SkipLast 1)
        if (@($folders | Where-Object { $excludedFolders -contains $_ }).Count -gt 0) { continue }
        if ($file.Name -like 'token*' -or $file.Name -like '*.enc') { continue }
        $entries.Add(@{ Name = "$($root.Prefix)/$relative"; File = $file })
    }
}
$zipPath = "$verify\evidence.zip"
Remove-Item -LiteralPath $zipPath -Force -ErrorAction SilentlyContinue
$skipped = New-Object Collections.Generic.List[string]
$zipStream = New-Object IO.FileStream($zipPath, [IO.FileMode]::CreateNew)
$archive = New-Object IO.Compression.ZipArchive($zipStream, [IO.Compression.ZipArchiveMode]::Create)
try {
    foreach ($entry in @($entries | Sort-Object { $_.Name })) {
        if ($entry.File.Length -gt $maxFileBytes) { $skipped.Add("$($entry.Name) larger-than-16MB"); continue }
        if ($zipStream.Length -gt $softZipBytes) { $skipped.Add("$($entry.Name) zip-size-cap"); continue }
        try {
            $source = New-Object IO.FileStream($entry.File.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        }
        catch {
            $skipped.Add("$($entry.Name) unreadable")
            continue
        }
        try {
            $item = $archive.CreateEntry($entry.Name, [IO.Compression.CompressionLevel]::Optimal)
            $item.LastWriteTime = $entry.File.LastWriteTime
            $target = $item.Open()
            try { $source.CopyTo($target) } finally { $target.Dispose() }
        }
        finally {
            $source.Dispose()
        }
    }
    if ($skipped.Count -gt 0) {
        $item = $archive.CreateEntry('system/skipped.txt')
        $writer = New-Object IO.StreamWriter($item.Open(), (New-Object Text.UTF8Encoding($false)))
        try { $skipped | ForEach-Object { $writer.WriteLine($_) } } finally { $writer.Dispose() }
    }
}
finally {
    $archive.Dispose()
    $zipStream.Dispose()
}
$skipped | ForEach-Object { "SKIPPED=$_" }
"ZIP_LEN=$((Get-Item -LiteralPath $zipPath).Length)"
"ZIP_SHA=$((Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant())"
'COMPLETE_OK'
