[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$Name,
  [Parameter(Mandatory)][string]$ScriptPath,
  [hashtable]$Replace = @{},
  [string]$DevBox = 'akadevmon-spike-02',
  [string]$Project = 'VSVendors',
  [string]$Endpoint = 'https://72f988bf-86f1-41af-91ab-2d7cd011db47-devcenter-tfotz75rskxty-dc.westus3.devcenter.azure.com/',
  [int]$TimeoutSec = 1800,
  [int]$MaxNudges = 2,
  [string]$Az
)
# Runs one box script as a System customization task and returns its output lines (sorted by L00000: prefix when present).
# A group still NotStarted after 3 minutes is nudged like the product does: a trivial extra group is queued (up to -MaxNudges).
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$az = if ($Az) { $Az } else {
  @((Get-Command az.cmd -ErrorAction SilentlyContinue).Source, "$env:LOCALAPPDATA\Programs\AzureCLI\bin\az.cmd", 'C:\Program Files\Microsoft SDKs\Azure\CLI2\wbin\az.cmd') |
    Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
}
if (-not $az) { throw 'az.cmd not found; pass -Az.' }
$dc = @('--endpoint', $Endpoint, '--project', $Project, '--dev-box-name', $DevBox, '--user-id', 'me')
function Invoke-AzQuiet([scriptblock]$Call) {
  # Windows PowerShell 5.1 turns native stderr into a terminating error under 'Stop', even with 2>$null
  # (show-logs answers "No Content" until the logs exist), so polling calls run with 'Continue'.
  $ErrorActionPreference = 'Continue'
  & $Call
}

$script = Get-Content $ScriptPath -Raw
foreach ($k in $Replace.Keys) { $script = $script.Replace($k, [string]$Replace[$k]) }
$errs = $null
[void][Management.Automation.Language.Parser]::ParseInput($script, [ref]$null, [ref]$errs)
if ($errs.Count) { throw "parse error: $($errs[0].Message) at line $($errs[0].Extent.StartLineNumber)" }

$ms = [IO.MemoryStream]::new()
$gz = [IO.Compression.GZipStream]::new($ms, [IO.Compression.CompressionMode]::Compress)
$bytes = [Text.Encoding]::UTF8.GetBytes($script); $gz.Write($bytes, 0, $bytes.Length); $gz.Close()
$b64 = [Convert]::ToBase64String($ms.ToArray())
$cmd = "`$b=[Convert]::FromBase64String('$b64');`$ms=New-Object IO.MemoryStream(,`$b);`$gz=New-Object IO.Compression.GZipStream(`$ms,[IO.Compression.CompressionMode]::Decompress);`$sr=New-Object IO.StreamReader(`$gz);Invoke-Expression `$sr.ReadToEnd()"
if ($cmd.Length -gt 7500) { throw "command too long ($($cmd.Length))" }
$group = "akadevmon-$Name-$(Get-Date -Format 'HHmmss')".ToLower()
$tasksFile = Join-Path $here "tasks-$group.json"
ConvertTo-Json -InputObject @(@{ name = '~/powershell'; displayName = $Name; runAs = 'System'; parameters = @{ command = $cmd } }) -Depth 5 | Set-Content -Encoding utf8 $tasksFile
Push-Location $here
try { $null = & $az devcenter dev customization-group create @dc --name $group --tasks "@tasks-$group.json" -o json --only-show-errors 2>&1 }
finally { Pop-Location; Remove-Item $tasksFile -Force -ErrorAction SilentlyContinue }
if ($LASTEXITCODE) { throw "customization-group create $group failed" }

$deadline = (Get-Date).AddSeconds($TimeoutSec)
$nudges = @(); $stuck = 0
do {
  Start-Sleep 15
  $raw = Invoke-AzQuiet { & $az devcenter dev customization-group show @dc --name $group -o json --only-show-errors 2>$null | Out-String }
  if ($raw -notmatch '\S') { continue }
  $g = $raw | ConvertFrom-Json
  if ($g.status -like 'WaitingFor*') { throw "customization group $group is $($g.status)" }
  if ($g.status -ne 'NotStarted') { $stuck = 0; continue }
  $stuck += 15
  if ($stuck -ge 180 -and $nudges.Count -lt $MaxNudges) {
    $nudge = "$group-n$($nudges.Count + 1)"
    $nudgeFile = Join-Path $here "tasks-$nudge.json"
    ConvertTo-Json -InputObject @(@{ name = '~/powershell'; displayName = 'nudge'; runAs = 'System'; parameters = @{ command = "Write-Output 'AKADEVMON_NUDGE'" } }) -Depth 5 | Set-Content -Encoding utf8 $nudgeFile
    Push-Location $here
    try { $null = & $az devcenter dev customization-group create @dc --name $nudge --tasks "@tasks-$nudge.json" -o none --only-show-errors 2>&1 }
    finally { Pop-Location; Remove-Item $nudgeFile -Force -ErrorAction SilentlyContinue }
    $nudges += "$((Get-Date).ToUniversalTime().ToString('HH:mm:ss'))Z $nudge"
    Write-Host "NotStarted after $stuck s; queued $nudge"
    $stuck = 0
  }
} while ($g.status -notin 'Succeeded', 'Failed', 'ValidationFailed' -and (Get-Date) -lt $deadline)

$lines = @()
for ($try = 1; $try -le 18; $try++) {
  $raw = Invoke-AzQuiet { & $az devcenter dev customization-task show-logs @dc --customization-group-name $group --customization-task-id $g.tasks[0].id --only-show-errors 2>$null | Out-String }
  $i = $raw.IndexOf('"[')
  if ($i -ge 0) {
    $text = $raw.Substring($i).Trim() | ConvertFrom-Json
    $lines = @(($text -split "`n") | ForEach-Object { $_ -replace '^\[[^\]]+\] ?', '' } | Where-Object { $_ -and $_ -notmatch '^Running command ' })
    if ($g.status -ne 'Succeeded' -or ($lines -match 'PROBE_END')) { break }
  }
  Start-Sleep 10
}
if ($lines -match '^L\d{5}:') { $lines = @($lines | Where-Object { $_ -match '^L\d{5}:' } | Sort-Object) }
$lines | Set-Content -Encoding utf8 (Join-Path $here "$group.log")
[pscustomobject]@{ Group = $group; Status = $g.status; Nudges = $nudges; Lines = $lines }
