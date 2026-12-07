# System probe: proves the public VS instance at __PATH__ is usable without a user session by building and
# running a tiny .NET Framework console app with that instance's own MSBuild and Roslyn (no restore, no network).
# Writes only to C:\ProgramData\akadevmon\probe\pubvs-use; never touches other instances.
$ErrorActionPreference = 'Continue'
$script:n = 0; function Out-Line([string]$t) { $script:n++; 'L{0:d5}: {1}' -f $script:n, $t }
$vs = '__PATH__'
$msb = Join-Path $vs 'MSBuild\Current\Bin\amd64\MSBuild.exe'
Out-Line "identity=$([Security.Principal.WindowsIdentity]::GetCurrent().Name) msbuild=$((Get-Item $msb -ErrorAction SilentlyContinue).VersionInfo.FileVersion)"
if (-not (Test-Path $msb)) { Out-Line 'RESULT pubvsuse=FAIL msbuild missing'; Out-Line 'PROBE_END'; return }

$refRoot = "${env:ProgramFiles(x86)}\Reference Assemblies\Microsoft\Framework\.NETFramework"
$tfm = @('v4.8.1', 'v4.8', 'v4.7.2') | Where-Object { Test-Path (Join-Path $refRoot "$_\mscorlib.dll") } | Select-Object -First 1
Out-Line "targetingPacks=[$(@(Get-ChildItem $refRoot -Directory -ErrorAction SilentlyContinue | ForEach-Object Name) -join ',')] tfm=$tfm"
if (-not $tfm) { Out-Line 'RESULT pubvsuse=FAIL no .NET Framework targeting pack'; Out-Line 'PROBE_END'; return }

$dir = 'C:\ProgramData\akadevmon\probe\pubvs-use'
Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force $dir | Out-Null
@'
class P { static int Main() { System.Console.WriteLine("AKADEVMON_PUBVS_OK " + System.Environment.Version); return 0; } }
'@ | Set-Content -Encoding utf8 (Join-Path $dir 'Program.cs')
@"
<Project ToolsVersion="Current" DefaultTargets="Build" xmlns="http://schemas.microsoft.com/developer/msbuild/2003">
  <Import Project="`$(MSBuildExtensionsPath)\`$(MSBuildToolsVersion)\Microsoft.Common.props" />
  <PropertyGroup>
    <OutputType>Exe</OutputType><TargetFrameworkVersion>$tfm</TargetFrameworkVersion><AssemblyName>pubvs</AssemblyName>
    <Configuration>Release</Configuration><Platform>AnyCPU</Platform><OutputPath>bin\</OutputPath>
  </PropertyGroup>
  <ItemGroup><Reference Include="System" /><Compile Include="Program.cs" /></ItemGroup>
  <Import Project="`$(MSBuildToolsPath)\Microsoft.CSharp.targets" />
</Project>
"@ | Set-Content -Encoding utf8 (Join-Path $dir 'pubvs.csproj')

$sw = [Diagnostics.Stopwatch]::StartNew()
$out = & $msb (Join-Path $dir 'pubvs.csproj') -nologo -v:n -nodeReuse:false 2>&1 | ForEach-Object { "$_" }
$buildExit = $LASTEXITCODE
Out-Line "build exit=$buildExit s=$([int]$sw.Elapsed.TotalSeconds)"
$csc = $out | Where-Object { $_ -match '\\csc\.exe' } | Select-Object -First 1
if ($csc) { $s = $csc.Trim() -replace '\s+', ' '; Out-Line ('csc ' + $s.Substring(0, [Math]::Min(200, $s.Length))) }
$out | Where-Object { $_ -match 'error|warning MSB' } | Select-Object -First 5 | ForEach-Object { Out-Line "msg $_" }
$exe = Join-Path $dir 'bin\pubvs.exe'
$run = if (Test-Path $exe) { & $exe 2>&1 | Out-String } else { '' }
$runExit = $LASTEXITCODE
Out-Line "run exit=$runExit output=$($run.Trim())"
$usesInstance = [bool]($csc -and $csc.Contains($vs))
Out-Line "cscFromInstance=$usesInstance"
Out-Line "RESULT pubvsuse=$(if ($buildExit -eq 0 -and $runExit -eq 0 -and $run -match 'AKADEVMON_PUBVS_OK' -and $usesInstance) { 'PASS' } else { 'FAIL' })"
Out-Line 'PROBE_END'
