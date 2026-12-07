# Dev Center System task (SYSTEM, Windows PowerShell 5.1). Installs public Visual Studio 18
# as a new instance in a detached SYSTEM task (start) and reports it (status). A satisfied
# instance at the path is kept, never updated; other instances are never touched.
param(
    [Parameter(Mandatory = $true)][string] $Action,
    [Parameter(Mandatory = $true)][string] $RunId,
    [Parameter(Mandatory = $true)][string] $Edition,
    [Parameter(Mandatory = $true)][string] $UrlBase64,
    [Parameter(Mandatory = $true)][string] $Sha256,
    [Parameter(Mandatory = $true)][string] $Add,
    [Parameter(Mandatory = $true)][string] $Languages
)
$ErrorActionPreference = 'Stop'
$base = 'C:\ProgramData\akadevmon'
$taskName = 'akadevmon-vs'
$directory = "$base\vs"
$log = "$directory\vs.log"
$verify = "$base\verify\$RunId"

if (@('start', 'status') -cnotcontains $Action) { throw 'Action must be start or status.' }
if ($RunId -cnotmatch '^\d{8}-\d{6}-[0-9a-f]{4}$') { throw 'RunId is not a run ID.' }
if (@('Enterprise', 'Professional', 'Community') -cnotcontains $Edition) { throw 'Edition is not allowed.' }
$url = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($UrlBase64))
if ($url -cnotmatch "^https://download\.visualstudio\.microsoft\.com/download/pr/[0-9a-f-]{36}/([0-9a-f]{64})/vs_$Edition\.exe$" -or $Matches[1] -cne $Sha256) {
    throw 'The bootstrapper URL is not a public Visual Studio download with this SHA-256.'
}
$ids = @($Add.Split(',') | Where-Object { $_ })
$langs = @($Languages.Split(',') | Where-Object { $_ })
if ($ids.Count -eq 0 -or $langs.Count -eq 0) { throw 'Add and Languages must not be empty.' }
foreach ($id in $ids) { if ($id -cnotmatch '^Microsoft\.VisualStudio\.(Workload|Component|ComponentGroup)\.[A-Za-z0-9.]{1,120}$') { throw "Component ID '$id' is not allowed." } }
foreach ($lang in $langs) { if ($lang -cnotmatch '^[a-z]{2,3}-[A-Z]{2}$') { throw "Language '$lang' is not a language tag." } }
$installPath = "C:\Program Files\Microsoft Visual Studio\18\$Edition"
$channelId = 'VisualStudio.18.Release'
$productId = "Microsoft.VisualStudio.Product.$Edition"
$vswhere = Join-Path ([Environment]::GetFolderPath('ProgramFilesX86')) 'Microsoft Visual Studio\Installer\vswhere.exe'

function Get-Instance {
    if (-not (Test-Path -LiteralPath $vswhere)) { return @() }
    $out = "$directory\vswhere.json"
    $process = Start-Process -FilePath $vswhere -ArgumentList @('-all', '-prerelease', '-products', '*', '-include', 'packages', '-format', 'json', '-utf8') `
        -NoNewWindow -PassThru -RedirectStandardOutput $out -RedirectStandardError "$out.err"
    $null = $process.Handle
    if (-not $process.WaitForExit(300000)) { $process.Kill(); throw 'vswhere did not finish within 5 minutes.' }
    $text = [IO.File]::ReadAllText($out, [Text.Encoding]::UTF8)
    Remove-Item -LiteralPath $out, "$out.err" -Force -ErrorAction SilentlyContinue
    if (-not $text.Trim()) { return @() }
    # Windows PowerShell 5.1 writes the JSON array as one object; unroll it.
    return @($text | ConvertFrom-Json | ForEach-Object { $_ })
}

function Get-Summary($Instance) {
    $packageIds = @($Instance.packages | ForEach-Object { [string] $_.id })
    $found = @($Instance.packages | Where-Object { $_.language -and [string] $_.language -ne 'neutral' } | ForEach-Object { [string] $_.language } | Sort-Object -Unique)
    [ordered]@{
        instanceId       = [string] $Instance.instanceId
        path             = [string] $Instance.installationPath
        channelId        = [string] $Instance.channelId
        productId        = [string] $Instance.productId
        version          = [string] $Instance.installationVersion
        complete         = $Instance.isComplete -eq $true
        launchable       = $Instance.isLaunchable -eq $true
        missingIds       = @($ids | Where-Object { $packageIds -notcontains $_ })
        languages        = $found
        missingLanguages = @($langs | Where-Object { $found -notcontains $_ })
    }
}

function Test-Satisfied($Summary) {
    return $Summary -and $Summary.channelId -eq $channelId -and $Summary.productId -eq $productId -and $Summary.complete -and $Summary.launchable -and
    $Summary.missingIds.Count -eq 0 -and $Summary.missingLanguages.Count -eq 0
}

function Get-Other($Instances) {
    @($Instances | Where-Object { [string] $_.installationPath -ne $installPath } | ForEach-Object {
            [ordered]@{ instanceId = [string] $_.instanceId; path = [string] $_.installationPath; version = [string] $_.installationVersion; complete = $_.isComplete -eq $true; launchable = $_.isLaunchable -eq $true }
        })
}

function Write-Result([string] $State, $ExitCode, $Seconds, $Target, $Others, $Hits) {
    New-Item -ItemType Directory -Force -Path $verify | Out-Null
    $result = [ordered]@{
        schemaVersion = 1; runId = $RunId; state = $State; exitCode = $ExitCode; seconds = $Seconds; bootstrapperSha256 = $Sha256
        installPath = $installPath; requestedIds = $ids; requestedLanguages = $langs; target = $Target; othersBefore = @($Others); logHits = $Hits
    }
    [IO.File]::WriteAllText("$verify\vs-install.json", ([pscustomobject] $result | ConvertTo-Json -Depth 6))
}

New-Item -ItemType Directory -Force -Path $directory | Out-Null
$task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
$running = $task -and @('Running', 'Queued') -contains [string] $task.State
if (Test-Path -LiteralPath $log) {
    Get-Content -LiteralPath $log -Tail 4 | ForEach-Object { "NOTE:$_" }
}
if ($running) {
    'VS_STATE=running'
    return
}

if ($Action -ceq 'start') {
    $instances = @(Get-Instance)
    $others = Get-Other $instances
    $target = $instances | Where-Object { [string] $_.installationPath -eq $installPath } | Select-Object -First 1
    if ($target) {
        $summary = Get-Summary $target
        if (Test-Satisfied $summary) {
            Write-Result 'present' $null $null $summary $others $null
            "VS_VERSION=$($summary.version)"
            'VS_STATE=present'
            return
        }
        "NOTE:The instance at $installPath ($($summary.channelId) $($summary.version), complete $($summary.complete), launchable $($summary.launchable)) lacks: $(@($summary.missingIds + $summary.missingLanguages) -join ', '). Modifying or repairing an instance is not supported yet."
        'VS_STATE=failed'
        return
    }
    if ((Test-Path -LiteralPath $installPath) -and @(Get-ChildItem -LiteralPath $installPath -Force -ErrorAction SilentlyContinue).Count -gt 0) {
        "NOTE:$installPath is not empty, but no instance uses it."
        'VS_STATE=failed'
        return
    }
    $free = (Get-PSDrive -Name C).Free
    if ($free -lt 30GB) {
        "NOTE:C: has $([Math]::Round($free / 1GB, 1)) GB free; the install needs 30 GB."
        'VS_STATE=failed'
        return
    }
    [IO.File]::WriteAllText("$directory\others-$RunId.json", (ConvertTo-Json -InputObject @($others) -Depth 4))
    $arguments = "--installPath `"$installPath`" $(@($ids | ForEach-Object { "--add $_" }) -join ' ') $(@($langs | ForEach-Object { "--addProductLang $_" }) -join ' ') --quiet --wait --norestart"
    $lines = @(
        '$ErrorActionPreference = ''Stop'''
        '$ProgressPreference = ''SilentlyContinue'''
        '$log = ''__LOG__'''
        'function Write-Note([string] $Text) { Add-Content -LiteralPath $log -Encoding UTF8 -Value ((Get-Date).ToUniversalTime().ToString(''o'') + '' '' + $Text) }'
        'Write-Note ''START __RUNID__'''
        'try {'
        '    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12'
        '    $exe = ''__EXE__'''
        '    Remove-Item -LiteralPath $exe -Force -ErrorAction SilentlyContinue'
        '    Invoke-WebRequest -Uri ''__URL__'' -OutFile $exe -UseBasicParsing'
        '    $sha = (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash.ToLowerInvariant()'
        '    if ($sha -cne ''__SHA__'') { throw (''SHA-256 '' + $sha + '' does not match the plan.'') }'
        '    $signature = Get-AuthenticodeSignature -LiteralPath $exe'
        '    $signer = if ($signature.SignerCertificate) { [string] $signature.SignerCertificate.Subject } else { '''' }'
        '    if ($signature.Status -ne ''Valid'' -or $signer -notmatch ''(^|, )O=Microsoft Corporation(,|$)'') { throw (''Signature '' + $signature.Status + '' by '' + $signer + '' is not a valid Microsoft signature.'') }'
        '    Write-Note ''VERIFIED'''
        '    $process = Start-Process -FilePath $exe -ArgumentList ''__ARGS__'' -PassThru'
        '    $null = $process.Handle'
        '    $process.WaitForExit()'
        '    Write-Note (''EXIT '' + $process.ExitCode)'
        '}'
        'catch {'
        '    Write-Note (''FAILED '' + ($_.Exception.Message -replace ''\s+'', '' ''))'
        '}'
    )
    $text = ($lines -join "`r`n").Replace('__LOG__', $log).Replace('__RUNID__', $RunId).Replace('__EXE__', "$directory\vs_$Edition.exe").Replace('__URL__', $url).Replace('__SHA__', $Sha256).Replace('__ARGS__', $arguments)
    [IO.File]::WriteAllText("$directory\vs-install.ps1", $text)
    Remove-Item -LiteralPath $log -Force -ErrorAction SilentlyContinue
    $taskAction = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$directory\vs-install.ps1`""
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Hours 3) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    Register-ScheduledTask -TaskName $taskName -Action $taskAction -Principal $principal -Settings $settings -Force | Out-Null
    Start-ScheduledTask -TaskName $taskName
    'VS_STATE=started'
    return
}

# status
$started = $null
$finished = $null
$exitCode = $null
$failure = $null
$mine = $false
foreach ($line in @(Get-Content -LiteralPath $log -ErrorAction SilentlyContinue)) {
    $parts = $line.Split(' ', 3)
    if ($parts.Count -lt 2) { continue }
    $stamp = [DateTime]::Parse($parts[0], [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
    if ($parts[1] -ceq 'START') { $mine = $parts.Count -eq 3 -and $parts[2] -ceq $RunId; $started = $stamp }
    elseif ($parts[1] -ceq 'EXIT' -and $parts.Count -eq 3) { $exitCode = [int] $parts[2]; $finished = $stamp }
    elseif ($parts[1] -ceq 'FAILED') { $failure = $line }
}
if ($task) { Unregister-ScheduledTask -TaskName $taskName -Confirm:$false }
if (-not $mine -or ($null -eq $exitCode -and -not $failure)) {
    'VS_STATE=interrupted'
    return
}
if ($failure) {
    'VS_STATE=failed'
    return
}
"VS_EXIT=$exitCode"

$patterns = [ordered]@{
    imds     = '169\.254\.169\.254|IMDS|\[Managed Identity\]'
    vsdrop   = 'vsdrop\.microsoft\.com|VSINSTALLER_MANAGED_IDENTITY'
    authFail = 'AADSTS|\(401\)|\(403\)|UI is required|interaction required'
    manifest = 'Unable to download the channel manifest'
}
$hits = [ordered]@{ imds = 0; vsdrop = 0; authFail = 0; manifest = 0 }
$temps = @("$env:SystemRoot\SystemTemp", "$env:SystemRoot\Temp", "$env:SystemRoot\System32\config\systemprofile\AppData\Local\Temp")
$logs = @(Get-ChildItem -Path $temps -Filter 'dd_*.log' -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTimeUtc -ge $started -and $_.Length -le 64MB -and $_.Name -match '^dd_(bootstrapper|setup|client|installer|installer_elevated)_\d+\.log$' } |
        Sort-Object LastWriteTimeUtc)
$copies = @($logs | Where-Object { $_.Length -le 5MB } | Select-Object -Last 4)
if ($copies.Count -gt 0) { New-Item -ItemType Directory -Force -Path "$verify\system\vs-logs" | Out-Null }
foreach ($file in $logs) {
    foreach ($line in [IO.File]::ReadLines($file.FullName)) {
        foreach ($key in $patterns.Keys) { if ($line -match $patterns[$key]) { $hits[$key]++ } }
    }
}
foreach ($file in $copies) { [IO.File]::WriteAllText("$verify\system\vs-logs\$($file.Name)", ([IO.File]::ReadAllText($file.FullName) -replace '(?i)(sig=|bearer )[^\s&"]+|eyJ[\w-]+\.eyJ[\w.-]+', '$1<redacted>')) }
"VS_LOG_HITS=imds:$($hits.imds),vsdrop:$($hits.vsdrop),authFail:$($hits.authFail),manifest:$($hits.manifest)"

$target = Get-Instance | Where-Object { [string] $_.installationPath -eq $installPath } | Select-Object -First 1
$summary = if ($target) { Get-Summary $target } else { $null }
$others = @()
if (Test-Path -LiteralPath "$directory\others-$RunId.json") {
    $others = @(Get-Content -LiteralPath "$directory\others-$RunId.json" -Raw | ConvertFrom-Json | ForEach-Object { $_ })
}
$ok = @(0, 3010) -contains $exitCode -and (Test-Satisfied $summary)
$state = if ($ok) { 'done' } else { 'failed' }
Write-Result $state $exitCode ([int] ($finished - $started).TotalSeconds) $summary $others $hits
if ($summary) {
    "VS_VERSION=$($summary.version)"
    if (-not $ok) { "NOTE:Instance at ${installPath}: complete $($summary.complete), launchable $($summary.launchable), missing $(@($summary.missingIds + $summary.missingLanguages) -join ', ')." }
}
else { "NOTE:No instance at $installPath after the install." }
"VS_STATE=$state"
