# System probe: print log.txt and task state of detached probes. __NAMES__ = comma-separated names.
$ErrorActionPreference = 'Continue'
$script:n = 0; function Out-Line([string]$t) { $script:n++; 'L{0:d5}: {1}' -f $script:n, $t }
foreach ($name in '__NAMES__'.Split(',')) {
  $dir = "C:\ProgramData\akadevmon\probe\$name"
  $t = Get-ScheduledTask -TaskName "akadevmon-probe-$name" -ErrorAction SilentlyContinue
  Out-Line "== $name task=$($t.State) last=$(if ($t) { ($t | Get-ScheduledTaskInfo).LastTaskResult })"
  if (Test-Path "$dir\log.txt") { Get-Content "$dir\log.txt" | Select-Object -Last __TAIL__ | ForEach-Object { Out-Line $_ } }
}
Out-Line 'PROBE_END'
