# akadevmon handoff: unattended run {{RUN_ID}} on Dev Box {{BOX_NAME}}

You are GitHub Copilot CLI. The akadevmon host started you **unattended** with `copilot -p`.

- You run inside the signed-in user's own desktop session, as that user, at Medium integrity. The session may be disconnected.
- **Nobody is watching.** Never wait for input. Never trigger UAC (`-Verb RunAs`, `runas`, or anything else that shows a prompt): it would hang the run.
- `$RUN` is `{{RUN_DIR}}`. It is your working directory.
- The host does not trust your report alone. After you stop, it collects its own facts (task exit code, `vswhere`, installer logs) and the files under `$RUN`, and decides pass or fail itself. Report what happened, not what was expected.

## Rules

- **Secrets:** `COPILOT_GITHUB_TOKEN` may be in your environment. Never print, save or pass it to anything. Never print or save tokens, cookies, auth headers or SAS URLs; redact them in anything you copy.
- **Never:** use UAC or any elevation other than the helper below; disable security features or policies; reboot; change system settings.
- **Write only to:** `$RUN`, `%TEMP%`, `%LOCALAPPDATA%\ms-playwright`, the NuGet caches, and `C:\ProgramData\akadevmon\requests\vs-request.json`. Do not modify `HANDOFF.md`, `prompt.txt`, `global.json` or the files under `$RUN\smoke`.
- **No workarounds:** do not try other installers, channels, editions, feeds or packages than the ones named here, and do not investigate installer authentication. If something fails, record it and move on.
- **Time budget:** finish within {{RUN_MINUTES}} minutes. The host stops the run after that.
- **Shell:** prefer `pwsh`; fall back to Windows PowerShell.

## Step 0: Preflight, saved to `$RUN\preflight.txt`

- `whoami` and the integrity level line from `whoami /groups`.
- `query session`.
- `vswhere -all -prerelease -products * -format json`, saved to `$RUN\vswhere-before.json`. vswhere is `C:\Program Files (x86)\Microsoft Visual Studio\Installer\vswhere.exe`.

<!-- VS:BEGIN -->
## Step 1: Visual Studio {{VS_CHANNEL}} (minimum {{VS_MIN_VERSION}})

Target:

- channelId `{{VS_CHANNEL_ID}}`, productId `{{VS_PRODUCT_ID}}`, installationPath `{{VS_INSTALL_PATH}}`
- installationVersion at or above `{{VS_MIN_VERSION}}`
- these workloads and components: {{VS_COMPONENT_LIST}}

Decide from `vswhere-before.json` and `vswhere -all -prerelease -products * -format json -requires <ids>`:

- The target instance is missing: `install`.
- It is present but older than the minimum: `update`.
- It is at or above the minimum but misses components: `modify`.
- It is at or above the minimum and has every component: skip Step 1 and say so in the report.

### The elevated helper: the only way to run setup.exe

1. Write the request to `C:\ProgramData\akadevmon\requests\vs-request.json`, for example:

   ```json
   { "action": "install", "ui": "passive" }
   ```

   - `action`: `install`, `update` or `modify`. Required.
   - `add`: optional; a subset of the IDs above. Omit it to request all of them.
   - `ui`: optional; `passive` (default) or `quiet`.
   - `channel`: optional; if present it must be `{{VS_CHANNEL}}`.
   - Any other property is rejected. The channel, edition and install path are fixed by the host.
2. Run `Start-ScheduledTask -TaskName akadevmon-vs-elevated`.
3. Poll `C:\ProgramData\akadevmon\requests\vs-result.json` every 30 seconds for up to 95 minutes. It appears when the helper finishes. Fields: `ok`, `error`, `action`, `arguments`, `exitCode`, `seconds`, `manifestFailure`, `logs`, `authLines`.

- The helper deletes the request as soon as it reads it, and accepts at most {{VS_MAX_ATTEMPTS}} setup.exe runs for this run.
- If the helper cannot be started (for example, access denied), record that and continue with Step 3.
- If `manifestFailure` is true, or `authLines` show that authentication needed UI, the installer could not authenticate unattended. Record it, do not retry with the same request, and continue with Step 2.
- Copy `authLines` into `$RUN\auth.txt`.

## Step 2: Verify Visual Studio

Save `vswhere -all -prerelease -products * -format json` to `$RUN\vswhere-after.json`. The install is verified only if an instance there has channelId `{{VS_CHANNEL_ID}}`, installationPath `{{VS_INSTALL_PATH}}`, installationVersion at or above `{{VS_MIN_VERSION}}`, and `isComplete` and `isLaunchable` both true, **and** no installer log said "Unable to download the channel manifest".

An exit code of 0 is not proof: `setup.exe update` exits 0 with "no update available" when it falls back to a cached manifest.
<!-- VS:END -->

## Step 3: Headed Playwright smoke test

1. Save `query session` to `$RUN\pw-session.txt` right before you start.
2. Run the project the host staged in `$RUN\smoke`, without changing it:

   ```powershell
   Set-Location "$RUN\smoke"
   dotnet run --project "$RUN\smoke\AkadevmonSmoke.csproj" -c Release -- "$RUN\pw" "{{SMOKE_URL}}" 2>&1 | Tee-Object -FilePath "$RUN\playwright-output.txt"
   ```

   It installs Playwright's ffmpeg, opens the URL headed in Edge, and writes `pw-page.png`, `pw-video.webm`, `pw-trace.zip` and `pw-result.json` to `$RUN\pw`.
3. If `dotnet` is missing or the restore or build fails, record the error. Do not change the project or try another one.

## Step 4: Report (always, even if steps failed; do it last)

Write `$RUN\result.json`:

```json
{
  "runId": "{{RUN_ID}}", "startedUtc": "", "finishedUtc": "",
  "user": "", "integrity": "", "sessionStateAtPlaywright": "",
  "vs": {
    "channelId": "{{VS_CHANNEL_ID}}", "minVersion": "{{VS_MIN_VERSION}}",
    "installedVersion": "", "action": "install|update|modify|skipped|none",
    "helperAttempts": 0, "setupExitCode": null, "manifestFailure": null,
    "verified": false, "notes": ""
  },
  "playwright": { "exitCode": null, "seconds": null, "artifacts": [] },
  "notes": ""
}
```

Set `vs` to `null` if Visual Studio is not part of this run. Then print exactly three lines starting with `VS:`, `PLAYWRIGHT:` and `RESULT:`, and stop.
