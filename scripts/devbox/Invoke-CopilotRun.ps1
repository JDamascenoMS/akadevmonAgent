# Runs as the signed-in user at Medium integrity, from scheduled task
# akadevmon-copilot (Interactive, Limited); works while the session is disconnected.
# Decrypts the GitHub token, then runs Copilot CLI unattended on the run's HANDOFF.md.
param(
    [Parameter(Mandatory = $true)][string] $RunId,
    [Parameter(Mandatory = $true)][string] $CliVersion,
    [Parameter(Mandatory = $true)][int] $TimeoutMinutes
)
$ErrorActionPreference = 'Stop'
$base = 'C:\ProgramData\akadevmon'
if ($RunId -cnotmatch '^\d{8}-\d{6}-[0-9a-f]{4}$') { exit 2 }
if ($CliVersion -cnotmatch '^\d{1,4}\.\d{1,4}\.\d{1,6}$') { exit 2 }
$run = "$base\runs\$RunId"
$exe = "$base\copilot\$CliVersion\copilot.exe"
$exitCode = 1

function Write-LauncherNote([string] $Message) {
    [IO.File]::AppendAllText("$run\launcher.txt", (Get-Date).ToUniversalTime().ToString('o') + ' ' + $Message + "`r`n")
}

try {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $elevated = (New-Object Security.Principal.WindowsPrincipal($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    Write-LauncherNote "start identity=$($identity.Name) session=$((Get-Process -Id $PID).SessionId) elevated=$elevated"
    if ($elevated) { throw 'The launcher must not run elevated.' }

    Add-Type -AssemblyName System.Security
    $keyBytes = [Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes("$base\keys\run.key"), $null, [Security.Cryptography.DataProtectionScope]::LocalMachine)
    $rsa = New-Object Security.Cryptography.RSACryptoServiceProvider
    try {
        $rsa.FromXmlString([Text.Encoding]::UTF8.GetString($keyBytes))
        [Array]::Clear($keyBytes, 0, $keyBytes.Length)
        $tokenBytes = $rsa.Decrypt([Convert]::FromBase64String([IO.File]::ReadAllText("$run\token.enc")), $true)
    }
    finally {
        $rsa.Clear()
        Remove-Item -LiteralPath "$run\token.enc" -Force -ErrorAction SilentlyContinue
    }
    $token = [Text.Encoding]::UTF8.GetString($tokenBytes)
    [Array]::Clear($tokenBytes, 0, $tokenBytes.Length)
    if ($token -cnotmatch '^(gho_|ghu_|github_pat_)[A-Za-z0-9_]+$') { throw 'The token is not a type Copilot CLI accepts.' }

    $prompt = [IO.File]::ReadAllText("$run\prompt.txt").Trim()
    if ($prompt.Contains('"')) { throw 'The prompt contains a double quote.' }
    $arguments = '-p "' + $prompt + '" --allow-all --no-ask-user --no-color --share "' + "$run\transcript.md" + '" --log-dir "' + "$run\copilot-logs" + '"'
    $env:COPILOT_GITHUB_TOKEN = $token
    try {
        $process = Start-Process -FilePath $exe -ArgumentList $arguments -WorkingDirectory $run -NoNewWindow -PassThru `
            -RedirectStandardOutput "$run\copilot-stdout.txt" -RedirectStandardError "$run\copilot-stderr.txt"
    }
    finally {
        Remove-Item -LiteralPath env:COPILOT_GITHUB_TOKEN -ErrorAction SilentlyContinue
        $token = $null
    }
    # Windows PowerShell only reports ExitCode if the handle was opened before the exit.
    $null = $process.Handle
    Write-LauncherNote "copilot start pid=$($process.Id)"
    if ($process.WaitForExit($TimeoutMinutes * 60000)) {
        $exitCode = $process.ExitCode
        Write-LauncherNote "copilot exit=$exitCode"
        [IO.File]::WriteAllText("$run\copilot.exit", [string] $exitCode)
    }
    else {
        & taskkill.exe /PID $process.Id /T /F 2>&1 | Out-Null
        Write-LauncherNote "copilot timeout after $TimeoutMinutes minutes"
        [IO.File]::WriteAllText("$run\copilot.exit", 'timeout')
        $exitCode = 124
    }
}
catch {
    Write-LauncherNote ('launcher error: ' + ($_.Exception.Message -replace '\s+', ' '))
    [IO.File]::WriteAllText("$run\copilot.exit", 'launcher-error')
    $exitCode = 1
}
finally {
    Remove-Item -LiteralPath env:COPILOT_GITHUB_TOKEN -ErrorAction SilentlyContinue
}
exit $exitCode
