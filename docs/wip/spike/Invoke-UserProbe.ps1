[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$Name,
  [Parameter(Mandatory)][string]$InnerPath,
  [hashtable]$Replace = @{},
  [int]$WaitSec = 600,
  [switch]$Tscon,
  [string]$DevBox = 'akadevmon-spike-02'
)
# Runs an inner script in the signed-in user's session through w0-user-wrap.ps1 (System task -> interactive scheduled task).
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$inner = Get-Content $InnerPath -Raw
foreach ($k in $Replace.Keys) { $inner = $inner.Replace($k, [string]$Replace[$k]) }
$errs = $null
[void][Management.Automation.Language.Parser]::ParseInput($inner, [ref]$null, [ref]$errs)
if ($errs.Count) { throw "inner parse error: $($errs[0].Message) at line $($errs[0].Extent.StartLineNumber)" }
$ms = [IO.MemoryStream]::new()
$gz = [IO.Compression.GZipStream]::new($ms, [IO.Compression.CompressionMode]::Compress)
$b = [Text.Encoding]::UTF8.GetBytes($inner); $gz.Write($b, 0, $b.Length); $gz.Close()
$wrapReplace = @{
  '__NAME__'      = $Name
  '__INNER_B64__' = [Convert]::ToBase64String($ms.ToArray())
  '__WAIT_SEC__'  = "$WaitSec"
  '__TSCON__'     = $(if ($Tscon) { '1' } else { '0' })
}
& (Join-Path $here 'Invoke-DcProbe.ps1') -Name $Name -ScriptPath (Join-Path $here 'w0-user-wrap.ps1') -Replace $wrapReplace -DevBox $DevBox -TimeoutSec ($WaitSec + 900)
