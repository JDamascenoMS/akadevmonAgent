Set-Location C:\ProgramData\akadevmon\probe\syspw\smoke
$env:DOTNET_CLI_TELEMETRY_OPTOUT='1'; $env:DOTNET_NOLOGO='1'
$i=0; & dotnet build -c Release -nologo -v q 2>&1 | Where-Object { $_ -match 'error|warn' } | Select-Object -First 8 | ForEach-Object { $i++; 'L{0:D5}: {1}' -f $i, (($_ -replace '\s+',' ').Substring(0,[Math]::Min(400,($_ -replace '\s+',' ').Length))) }
