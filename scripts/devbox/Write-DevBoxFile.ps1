# Dev Center System task (SYSTEM, session 0, Windows PowerShell 5.1).
# Writes one host-supplied file after checking its pinned SHA-256: a helper into
# the admin-only bin folder, or an input of a run that has not started yet.
param(
    [Parameter(Mandatory = $true)][string] $Destination,
    [string] $RunId = '',
    [Parameter(Mandatory = $true)][string] $Name,
    [Parameter(Mandatory = $true)][string] $Sha256,
    [Parameter(Mandatory = $true)][string] $Data
)
$ErrorActionPreference = 'Stop'
$base = 'C:\ProgramData\akadevmon'
$maxBytes = 1048576

if ($Sha256 -cnotmatch '^[0-9a-f]{64}$') { throw 'Sha256 is not a SHA-256.' }
if (-not (Test-Path -LiteralPath "$base\verify")) { throw 'The box is not bootstrapped.' }
if ($Destination -ceq 'bin') {
    if (@('Invoke-VsElevated.ps1', 'Invoke-CopilotRun.ps1') -cnotcontains $Name) { throw "'$Name' is not an allowed helper." }
    $directory = "$base\bin"
}
elseif ($Destination -ceq 'run') {
    if ($RunId -cnotmatch '^\d{8}-\d{6}-[0-9a-f]{4}$') { throw 'RunId is not a run ID.' }
    if ($Name -cnotmatch '^(smoke/)?[A-Za-z0-9][A-Za-z0-9.-]{0,63}$') { throw "'$Name' is not an allowed run file name." }
    if (Test-Path -LiteralPath "$base\verify\$RunId") { throw "Run $RunId has already started." }
    $directory = "$base\runs\$RunId"
}
else {
    throw "Destination '$Destination' is not bin or run."
}

$compressed = New-Object IO.MemoryStream(, [Convert]::FromBase64String($Data))
$gzip = New-Object IO.Compression.GZipStream($compressed, [IO.Compression.CompressionMode]::Decompress)
$output = New-Object IO.MemoryStream
$buffer = New-Object byte[] 65536
while (($read = $gzip.Read($buffer, 0, $buffer.Length)) -gt 0) {
    if ($output.Length + $read -gt $maxBytes) { throw "'$Name' is larger than $maxBytes bytes." }
    $output.Write($buffer, 0, $read)
}
$bytes = $output.ToArray()
$sha = [Security.Cryptography.SHA256]::Create()
$actual = [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '').ToLowerInvariant()
if ($actual -cne $Sha256) { throw "'$Name' has SHA-256 $actual, not the pinned $Sha256." }

$target = Join-Path $directory ($Name.Replace('/', '\'))
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $target) | Out-Null
if ($Destination -ceq 'run' -and (Test-Path -LiteralPath $target)) { throw "'$Name' already exists for run $RunId." }
[IO.File]::WriteAllBytes($target, $bytes)
"FILE_OK=$Destination/$Name $actual"
