# Dev Center System task (SYSTEM, session 0, Windows PowerShell 5.1).
# Prints one chunk of a completed run's evidence.zip as base64 lines.
param(
    [Parameter(Mandatory = $true)][string] $RunId,
    [Parameter(Mandatory = $true)][string] $Offset,
    [Parameter(Mandatory = $true)][string] $Length
)
$ErrorActionPreference = 'Stop'
if ($RunId -cnotmatch '^\d{8}-\d{6}-[0-9a-f]{4}$') { throw 'RunId is not a run ID.' }
if ($Offset -cnotmatch '^\d{1,9}$') { throw 'Offset is not a byte offset.' }
if ($Length -cnotmatch '^\d{1,7}$' -or [int] $Length -lt 1 -or [int] $Length -gt 1000000) { throw 'Length must be 1 to 1000000.' }
$zipPath = "C:\ProgramData\akadevmon\verify\$RunId\evidence.zip"
if (-not (Test-Path -LiteralPath $zipPath)) { throw "Run $RunId has no evidence.zip." }

$stream = [IO.File]::OpenRead($zipPath)
try {
    $total = $stream.Length
    $start = [long] $Offset
    if ($start -gt $total) { throw "Offset $start is past the end ($total bytes)." }
    $count = [int] [Math]::Min([long] $Length, $total - $start)
    $buffer = New-Object byte[] $count
    $stream.Position = $start
    $read = 0
    while ($read -lt $count) {
        $step = $stream.Read($buffer, $read, $count - $read)
        if ($step -le 0) { throw 'evidence.zip ended early.' }
        $read += $step
    }
}
finally {
    $stream.Dispose()
}
"ZIP_LEN=$total"
"ZIP_SHA=$((Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant())"
"CHUNK_OFFSET=$start"
"CHUNK_LEN=$count"
$text = [Convert]::ToBase64String($buffer)
for ($index = 0; $index -lt $text.Length; $index += 2000) {
    'D:' + $text.Substring($index, [Math]::Min(2000, $text.Length - $index))
}
'CHUNK_END'
