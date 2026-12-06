[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$Name,
  [Parameter(Mandatory)][string]$InnerPath,
  [hashtable]$Files = @{},
  [hashtable]$Replace = @{},
  [string]$OutPath
)
# Builds a System probe script that drops files plus run.ps1 into C:\ProgramData\akadevmon\probe\<Name>\
# and starts run.ps1 as a detached SYSTEM scheduled task (logs to log.txt, ends with DONE).
$ErrorActionPreference = 'Stop'
function Pack([byte[]]$bytes) {
  $ms = [IO.MemoryStream]::new(); $gz = [IO.Compression.GZipStream]::new($ms, [IO.Compression.CompressionMode]::Compress)
  $gz.Write($bytes, 0, $bytes.Length); $gz.Close(); [Convert]::ToBase64String($ms.ToArray())
}
$inner = Get-Content $InnerPath -Raw
foreach ($k in $Replace.Keys) { $inner = $inner.Replace($k, [string]$Replace[$k]) }
$prelude = @'
$ErrorActionPreference = 'Continue'
$dir = $PSScriptRoot; $log = Join-Path $dir 'log.txt'
function Note([string]$m) { ((Get-Date).ToUniversalTime().ToString('HH:mm:ss') + ' ' + $m) | Add-Content -Encoding utf8 $log }
Note ('start identity=' + [Security.Principal.WindowsIdentity]::GetCurrent().Name)
try {
'@
$epilogue = @'

} catch { Note ('FATAL ' + $_.Exception.GetType().Name + ': ' + $_.Exception.Message) }
Note 'DONE'
'@
$inner = $prelude + $inner + $epilogue
$e = $null; [void][Management.Automation.Language.Parser]::ParseInput($inner, [ref]$null, [ref]$e)
if ($e.Count) { throw "inner parse error: $($e[0].Message) line $($e[0].Extent.StartLineNumber)" }
$entries = [ordered]@{ 'run.ps1' = Pack ([Text.Encoding]::UTF8.GetBytes($inner)) }
foreach ($k in $Files.Keys) { $entries[$k] = Pack ([IO.File]::ReadAllBytes($Files[$k])) }
$sb = [Text.StringBuilder]::new()
[void]$sb.AppendLine('$ErrorActionPreference = ''Continue''')
[void]$sb.AppendLine('$script:n = 0; function Out-Line([string]$t) { $script:n++; ''L{0:d5}: {1}'' -f $script:n, $t }')
[void]$sb.AppendLine("`$name = '$Name'; `$dir = ""C:\ProgramData\akadevmon\probe\`$name""")
[void]$sb.AppendLine('if (Test-Path $dir) { Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue }; New-Item -ItemType Directory -Force $dir | Out-Null')
[void]$sb.AppendLine('$f = [ordered]@{')
foreach ($k in $entries.Keys) { [void]$sb.AppendLine("  '$k' = '$($entries[$k])'") }
[void]$sb.AppendLine('}')
[void]$sb.AppendLine(@'
foreach ($k in $f.Keys) {
  $p = Join-Path $dir $k; New-Item -ItemType Directory -Force (Split-Path $p) | Out-Null
  $ms = New-Object IO.MemoryStream(, [Convert]::FromBase64String($f[$k])); $gz = New-Object IO.Compression.GZipStream($ms, [IO.Compression.CompressionMode]::Decompress)
  $o = [IO.File]::Create($p); $gz.CopyTo($o); $o.Close(); $gz.Close()
}
$tn = "akadevmon-probe-$name"
$a = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$dir\run.ps1`"" -WorkingDirectory $dir
$pr = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$st = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Hours 2) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
Register-ScheduledTask -TaskName $tn -Action $a -Principal $pr -Settings $st -Force | Out-Null
Start-ScheduledTask -TaskName $tn
Start-Sleep 20
Out-Line "files=$((Get-ChildItem $dir -Recurse -File).Count) task=$((Get-ScheduledTask -TaskName $tn).State)"
if (Test-Path "$dir\log.txt") { Get-Content "$dir\log.txt" | ForEach-Object { Out-Line $_ } }
Out-Line 'PROBE_END'
'@)
$out = $sb.ToString()
if (-not $OutPath) { $OutPath = Join-Path $PSScriptRoot "gen-$Name.ps1" }
Set-Content -Encoding utf8 $OutPath $out
$OutPath
