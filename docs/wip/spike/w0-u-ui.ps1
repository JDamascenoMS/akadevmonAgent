param([string]$Result, [string]$Done)
# User session: test 0.6. __TAG__ labels the pass (e.g. disc / tscon). __KILL__ = 1 closes devenv at the end.
$ErrorActionPreference = 'Continue'
$tag = '__TAG__'
$out = 'C:\Users\Public\akadevmon-probe'
New-Item -ItemType Directory -Force $out | Out-Null
function W([string]$t) { Add-Content -Encoding utf8 $Result $t }
try {
  Add-Type -AssemblyName System.Drawing, System.Windows.Forms, UIAutomationClient, UIAutomationTypes
  Add-Type @'
using System; using System.Collections.Generic; using System.Runtime.InteropServices; using System.Text;
public static class U {
  public delegate bool EP(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EP f, IntPtr l);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
  [StructLayout(LayoutKind.Sequential)] public struct R { public int L, T, Rt, B; }
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out R r);
  [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr h, IntPtr dc, uint f);
  [DllImport("user32.dll", SetLastError=true)] public static extern IntPtr OpenInputDesktop(uint f, bool i, uint a);
  [DllImport("user32.dll")] public static extern bool CloseDesktop(IntPtr h);
  public static List<IntPtr> Wins(uint pid) { var l = new List<IntPtr>(); EnumWindows((h, x) => { uint p; GetWindowThreadProcessId(h, out p); if (p == pid && IsWindowVisible(h)) l.Add(h); return true; }, IntPtr.Zero); return l; }
  public static string Title(IntPtr h) { var s = new StringBuilder(256); GetWindowText(h, s, 256); return s.ToString(); }
}
'@
  function Get-Luma([Drawing.Bitmap]$bmp) {
    $n = 0; $nb = 0; $sum = 0.0
    for ($x = 0; $x -lt $bmp.Width; $x += [Math]::Max(1, [int]($bmp.Width / 40))) {
      for ($y = 0; $y -lt $bmp.Height; $y += [Math]::Max(1, [int]($bmp.Height / 40))) {
        $p = $bmp.GetPixel($x, $y); $l = 0.299 * $p.R + 0.587 * $p.G + 0.114 * $p.B; $sum += $l; $n++; if ($l -gt 8) { $nb++ }
      }
    }
    "meanLuma=$([Math]::Round($sum / [Math]::Max(1,$n), 1)) nonBlack=$([Math]::Round(100.0 * $nb / [Math]::Max(1,$n), 1))%"
  }
  function Shot-Screen([string]$file) {
    try {
      $b = [Windows.Forms.SystemInformation]::VirtualScreen
      $bmp = New-Object Drawing.Bitmap $b.Width, $b.Height; $g = [Drawing.Graphics]::FromImage($bmp)
      $g.CopyFromScreen($b.Left, $b.Top, 0, 0, $bmp.Size); $bmp.Save("$out\$file")
      W "copyFromScreen $file ok $($b.Width)x$($b.Height) $(Get-Luma $bmp)"; $g.Dispose(); $bmp.Dispose()
    } catch { W "copyFromScreen $file failed: $($_.Exception.InnerException.Message) $($_.Exception.Message)" }
  }
  function Shot-Window([IntPtr]$h, [string]$file) {
    try {
      $r = New-Object U+R; [void][U]::GetWindowRect($h, [ref]$r)
      $w = $r.Rt - $r.L; $hh = $r.B - $r.T
      if ($w -le 0 -or $hh -le 0) { W "printWindow $file skipped rect=${w}x$hh"; return }
      $bmp = New-Object Drawing.Bitmap $w, $hh; $g = [Drawing.Graphics]::FromImage($bmp); $dc = $g.GetHdc()
      $ok = [U]::PrintWindow($h, $dc, 2); $g.ReleaseHdc($dc); $bmp.Save("$out\$file")
      W "printWindow $file ok=$ok ${w}x$hh $(Get-Luma $bmp)"; $g.Dispose(); $bmp.Dispose()
    } catch { W "printWindow $file failed: $($_.Exception.Message)" }
  }
  function Dump([IntPtr]$h, [string]$label) {
    $root = [Windows.Automation.AutomationElement]::FromHandle($h)
    $all = $root.FindAll([Windows.Automation.TreeScope]::Descendants, [Windows.Automation.Condition]::TrueCondition)
    W "uia $label count=$($all.Count)"
    $k = 0
    foreach ($e in $all) {
      $c = $e.Current
      if (($c.Name -or $c.AutomationId) -and $c.ControlType.ProgrammaticName -match 'Button|Hyperlink|ListItem|Text|Edit|MenuItem') {
        if ($k++ -lt 45) { W ("  {0} name='{1}' id='{2}' enabled={3}" -f $c.ControlType.ProgrammaticName.Replace('ControlType.', ''), $c.Name, $c.AutomationId, $c.IsEnabled) }
      }
    }
    $all
  }
  function Get-Inv($e) { $p = $null; if ($e.TryGetCurrentPattern([Windows.Automation.InvokePattern]::Pattern, [ref]$p)) { $p } }

  $hd = [U]::OpenInputDesktop(0, $false, 1)
  W "[$tag] identity=$([Security.Principal.WindowsIdentity]::GetCurrent().Name) session=$((Get-Process -Id $PID).SessionId) inputDesktop=$(if ($hd -ne [IntPtr]::Zero) { 'ok' } else { 'fail' }) screen=$([Windows.Forms.SystemInformation]::VirtualScreen.Size)"
  if ($hd -ne [IntPtr]::Zero) { [void][U]::CloseDesktop($hd) }
  Shot-Screen "$tag-a-desktop.png"

  $vs = (& "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe" -latest -prerelease -products * -format json | ConvertFrom-Json)
  $proc = Get-Process devenv -ErrorAction SilentlyContinue | Select-Object -First 1
  if (-not $proc) {
    $proc = Start-Process -FilePath $vs.productPath -PassThru
    W "launched devenv $($vs.installationVersion) pid=$($proc.Id)"
  } else { W "devenv already running pid=$($proc.Id)" }
  $wins = @()
  for ($i = 0; $i -lt 60; $i++) { Start-Sleep 3; $wins = [U]::Wins([uint32]$proc.Id); if ($wins.Count -and $i -ge 5) { break } }
  W "devenv visible windows=$($wins.Count) after ~$(3 * ($i + 1))s"

  for ($round = 1; $round -le 3; $round++) {
    $wins = [U]::Wins([uint32]$proc.Id)
    $j = 0
    foreach ($h in $wins) {
      $j++; W "round $round window $j title='$([U]::Title($h))'"
      Shot-Window $h "$tag-r$round-w$j.png"
    }
    if (-not $wins.Count) { break }
    $all = Dump $wins[0] "round$round"
    $target = $null
    foreach ($pat in 'CreateNewProject|NewProject', 'Skip|NotNow|Later', 'StartVisualStudio|Start') {
      $target = $all | Where-Object { ($_.Current.AutomationId -match $pat -or $_.Current.Name -match $pat) -and $_.Current.IsEnabled -and (Get-Inv $_) } | Select-Object -First 1
      if ($target) { break }
    }
    if (-not $target) { W "round $round no invokable target"; break }
    W "round $round invoke name='$($target.Current.Name)' id='$($target.Current.AutomationId)'"
    try { (Get-Inv $target).Invoke(); W 'invoke ok' } catch { W "invoke failed: $($_.Exception.Message)" }
    Start-Sleep 8
    if ($target.Current.AutomationId -match 'CreateNewProject|NewProject' -or $target.Current.Name -match 'new project') {
      foreach ($h in [U]::Wins([uint32]$proc.Id)) { W "after create title='$([U]::Title($h))'"; Shot-Window $h "$tag-create.png" }
      [void](Dump ([U]::Wins([uint32]$proc.Id))[0] 'create')
      W 'RESULT ui_create_new_project=REACHED'
      break
    }
  }
  Shot-Screen "$tag-z-desktop.png"
  if ('__KILL__' -eq '1') { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue; W 'devenv closed' }
  Get-ChildItem $out -Filter "$tag-*" | ForEach-Object { W "file $($_.Name) $($_.Length)" }
} catch { W "error: $($_.Exception.Message) at $($_.InvocationInfo.ScriptLineNumber)" }
finally { Set-Content $Done 'x' }
