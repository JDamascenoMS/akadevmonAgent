# System task: print probe status files.
$script:n = 0
function Out-Line([string]$t) { $script:n++; 'L{0:d5}: {1}' -f $script:n, $t }
foreach ($f in Get-ChildItem 'C:\ProgramData\akadevmon\probe\*.txt' -ErrorAction SilentlyContinue) {
  Out-Line "== $($f.Name)"
  Get-Content $f.FullName | ForEach-Object { Out-Line $_ }
}
foreach ($t in Get-ScheduledTask -TaskName 'akadevmon-*' -ErrorAction SilentlyContinue) {
  Out-Line "task $($t.TaskName) state=$($t.State) last=$((Get-ScheduledTaskInfo -TaskName $t.TaskName).LastTaskResult)"
}
(query session 2>&1) | ForEach-Object { Out-Line "$_" }
Out-Line 'PROBE_END'
