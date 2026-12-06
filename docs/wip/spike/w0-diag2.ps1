$i=0; function O($s){ $script:i++; $s=($s -replace '\s+',' '); 'L{0:D5}: {1}' -f $script:i, $s.Substring(0,[Math]::Min(330,$s.Length)) }
$vw="${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$v=& $vw -all -prerelease -products * -format json | ConvertFrom-Json | Select-Object -First 1
O "vs complete=$($v.isComplete) launchable=$($v.isLaunchable) state=$($v.state) ver=$($v.installationVersion)"
O ("tempdirs: " + ((Get-ChildItem C:\Windows\SystemTemp,C:\Windows\Temp -Filter 'dd_*' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime | Select-Object -Last 8 | ForEach-Object { "$($_.FullName)|$($_.Length)|$($_.LastWriteTime.ToString('HH:mm:ss'))" }) -join ' ; '))
$logs = Get-ChildItem C:\Windows\SystemTemp,C:\Windows\Temp -Filter 'dd_*.log' -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -gt (Get-Date).AddMinutes(-60) } | Sort-Object Length -Descending | Select-Object -First 3
foreach($l in $logs){ O "== $($l.Name)"; Select-String -Path $l.FullName -Pattern 'UI is required|AADSTS|Unauthoriz|\b40[13]\b|Error|fail|1603|Exception|sign in|signin|credential' | Select-Object -Last 12 | ForEach-Object { O $_.Line } }
$e="${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe"
$ud='C:\Windows\Temp\edge-sys-t'; Remove-Item $ud -Recurse -Force -ErrorAction SilentlyContinue
$p=Start-Process $e -ArgumentList '--headless=new','--no-sandbox','--disable-gpu','--no-first-run',"--user-data-dir=$ud",'--enable-logging=stderr','--v=0','--dump-dom','https://example.com' -NoNewWindow -PassThru -RedirectStandardOutput C:\Windows\Temp\edge-o.txt -RedirectStandardError C:\Windows\Temp\edge-e.txt
if(-not $p.WaitForExit(60000)){ $p.Kill(); O 'edge timeout' }
O "edge direct exit=$($p.ExitCode) domBytes=$((Get-Item C:\Windows\Temp\edge-o.txt).Length)"
Get-Content C:\Windows\Temp\edge-e.txt -ErrorAction SilentlyContinue | Select-Object -Last 8 | ForEach-Object { O "stderr $_" }
Get-ChildItem 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' -ErrorAction SilentlyContinue | Out-Null; $pol=Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' -ErrorAction SilentlyContinue
if($pol){ O ("edge policies: " + (($pol.PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' } | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join ',')) }
Get-WinEvent -FilterHashtable @{LogName='Application';StartTime=(Get-Date).AddMinutes(-30)} -ErrorAction SilentlyContinue | Where-Object { $_.Message -match 'msedge' } | Select-Object -First 3 | ForEach-Object { O "evt $($_.Id) $($_.ProviderName) $($_.Message)" }
