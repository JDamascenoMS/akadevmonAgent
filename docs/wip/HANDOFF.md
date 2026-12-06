# Handoff: akadevmon Dev Box work (PR #2), 2026-12-06

Owner: @JDamascenoMS. Continue from here on the next machine.

> Work in progress. Delete `docs/wip/` when the work is finished.

This folder lets you continue on another machine. The work came from a local Copilot app chat and a PR #2 coding session; neither travels with the repo, so everything needed is here.

## Where things are

- **Branch:** the work is now on **`main`**. It was fast-forwarded from the PR branch `jdamascenoms-internal-vs-headed-playwright`, which points at the same commit; that push merges [JDamascenoMS/akadevmonAgent#2](https://github.com/JDamascenoMS/akadevmonAgent/pull/2).
- **Last finished commit:** `ecceab4`. The VM target, Dev Box target and live run 2 passed, with 392/392 Pester tests.
- **The WIP commit on top:** System-only Dev Box steps from the Wave 0 findings. **It is not finished** (see "Code state"), and some tests fail.
- **Docs in this folder:**
  - `plan-internal-vs-headed-playwright.md`: the main living plan (design, phases, decisions, spike-01 results).
  - `akadevmon-bundle.example.md`: the proposed declarative bundle (machine → Windows and localization → SDK → VS → tests). The appendix lists what PR #2 supports and what spike-02 proved.
  - `test-plan-bundle-gaps.md`: the gap test plan (Waves 0–3) with the **live results table for spike-02**.
  - `spike/`: the scripts used for the Wave 0 experiments (see "Spike harness").

## Resume on a new machine

1. `git fetch; git switch main; git pull --ff-only`
2. Install the prerequisites:
   - PowerShell 7 and Pester 6.1.0.
   - Azure CLI with the `devcenter` extension.
   - `gh`.
   - The .NET SDK, only if you build the smoke project locally.
3. Sign in: `az login --tenant 72f988bf-86f1-41af-91ab-2d7cd011db47`. The vsdrop token and Dev Center both use this account.
4. Run the tests: `Invoke-Pester ./tests -Output Detailed`. The Dev Box tests are in `tests/Invoke-DevBoxRun.Tests.ps1`.
5. Read "Code state" below, then finish the work in progress.

## Code state (WIP commit)

**Summary:**
- The five items below and the VS-as-SYSTEM guard are implemented in the module, box scripts, schema and entry script.
- Only item 1 (escalation) has tests.
- Nothing from this commit has run live.
- `README.md` and the agent docs are not updated yet.

`playwright.browser` selects the mode: `chromium` is a System-only run (no user session, no Copilot CLI), and `msedge` is the existing user-session run.

### Per file

- **`scripts/AzureDevVm.psm1`.** Left: tests for everything except the escalation. Done:
  - **Escalation in `Invoke-DevBoxTaskGroup`:**
    - A nudge group after 180 s of `NotStarted`.
    - A restart after 300 s more, at most 2 restarts, and only in System mode; user-mode runs never restart.
    - A nudge right after a box start or create.
    - New `Restart-DevBox`.
  - **Config:** `Assert-DevBoxModeRule` checks the mode rules before `Test-Json`, so a wrong combination gets a clear message.
  - **New helpers:**
    - `Resolve-DevBoxDotnetSdk` (exported). It resolves `latest`, checks a pinned version against the release metadata, and works offline only when the version and SHA-512 are pinned.
    - `Format-DevBoxNugetConfig` and `Format-DevBoxGlobalJson`.
  - **Mode-aware run files and `New-DevBoxPlan`:**
    - The plan hash also covers the mode, playwright, dotnetSdks and windows settings.
    - System-mode plans have no Copilot CLI or handoff, and they reject `visualStudio`.
  - **New steps:**
    - `Invoke-DevBoxSdkStep`.
    - `Invoke-DevBoxWindowsStep`: language start, then status polls with up to 3 starts, then locale apply, a planned restart and locale verify.
  - **System flow in `Invoke-DevBoxRunPlan`:**
    - No GitHub token.
    - Init must print `SYSTEM_OK`, then the `-smoke` group runs.
    - Writes `host-facts.json`.
  - **`Test-DevBoxEvidence` new checks:**
    - `smoke`.
    - `dotnet-sdk`.
    - `windows-locale`: the UI language may be the neutral prefix, e.g. `ja`.
    - Playwright `browser` and `headed`.
- **`scripts/Invoke-DevBoxRun.ps1`.** Done: resolves the SDKs and prints the mode, browser, NuGet sources, SDKs and Windows settings. Left: tests.
- **`.agency/devbox.schema.json`.** Done: `playwright.browser`, `headless` and `nugetSources`; `dotnetSdks`; `windows`; `copilotCli` is optional. Left: rejection tests.
- **`.agency/devbox.system.example.json` (new).** A System-only example: Chromium, the feed proxy, SDK 10.0.404, ja-JP. Its offline plan builds.
- **`scripts/devbox/Initialize-DevBox.ps1`.** `-Mode System` prepares only the folders and ACLs, then prints `SYSTEM_OK`.
- **`scripts/devbox/Invoke-DevBoxSmoke.ps1` (new).** The System smoke:
  - Checks the staged files, builds, runs `install chromium` and runs the test.
  - Writes `smoke.json`.
- **`scripts/devbox/Install-DevBoxDotnetSdk.ps1` (new).** A SHA-512-checked SDK install.
- **`scripts/devbox/Install-DevBoxLanguage.ps1` (new).** `start` and `status` actions for a detached `Install-Language`.
- **`scripts/devbox/Set-DevBoxLocale.ps1` (new).** `apply` and `verify` modes for machine localization.
- **`scripts/devbox/Complete-DevBoxRun.ps1`.** Copies `smoke.json`, and leaves `tmp` out of the evidence zip.
- **`scripts/devbox/Invoke-VsElevated.ps1`.** The guard: it refuses to run as SYSTEM.
- **`scripts/devbox/smoke/Program.cs`.**
  - Adds the `install` passthrough, `AKADEVMON_CHANNEL` and `AKADEVMON_HEADLESS`, and records `browser` in `pw-result.json`.
  - **Not compiled locally.**
- **`scripts/devbox/smoke/nuget.config`.** Deleted. It is now generated from `nugetSources`; the default is the feed proxy.
- **`scripts/devbox/HANDOFF.template.md`.** The on-box agent must not modify `global.json`.
- **`tests/Invoke-DevBoxRun.Tests.ps1`.** 9 escalation tests were added.
- **Not updated yet:**
  - `README.md` (Dev Box section).
  - `agents/azure-dev-vm.md` and `.github/agents/azure-dev-vm.md`. Keep these two byte-identical.

### Failing tests

3 tests fail, all on count assertions that still expect the old values (the code is not wrong):
- **"builds a stable plan from a pinned configuration":** expects 12 artifacts, gets 11, because the static `nuget.config` is gone.
- **"renders the handoff and prompt for a run":** the run-file order changed; `run/smoke/nuget.config` is now last.
- **"parse with the Windows PowerShell 5.1 parser":** there are now 12 box scripts, not 8.

### Tests to write

All with a mocked az and no network:

1. **Escalation:** done.
2. **Chromium System mode:**
   - **Config rejections:**
     - chromium with `visualStudio`, or with `copilotCli`.
     - msedge without `copilotCli`, with `windows`, or with `headless: true`.
   - **System plan:** the artifacts and steps; no Copilot CLI or handoff; the hash changes with browser or headless.
   - **System apply flow:** no token; `SYSTEM_OK`; the `-smoke` group; `host-facts.json`.
   - **Evidence:** `smoke`, and the `playwright-result` browser and headed checks.
   - **Apply mock:**
     - It must handle the stages `sdk`, `smoke`, `lang-start*`, `lang-status-*`, `locale` and `locale-verify`.
     - Mock `Restart-DevBox` and `Wait-DevBoxInterval`.
3. **NuGet sources:**
   - `Format-DevBoxNugetConfig`: the output, XML escaping, rejected URLs.
   - The default source.
   - The hash changes with the sources.
4. **.NET SDK:**
   - `Resolve-DevBoxDotnetSdk`: pinned, `latest`, offline without a SHA-512, a SHA mismatch, a bad URL.
   - `Format-DevBoxGlobalJson`.
   - `Invoke-DevBoxSdkStep`: present vs installed.
   - Evidence `dotnet-sdk`.
5. **Windows:**
   - `Invoke-DevBoxWindowsStep`:
     - running then done;
     - an interrupted start retried, up to 3 starts;
     - failed, with the `NOTE:` lines;
     - the planned restart;
     - the verify facts.
   - Evidence `windows-locale`, including the `ja` prefix.
6. **Guard:**
   - System-mode scripts contain no `setup.exe`, `vs_installer` or `vs_*.exe`.
   - `Invoke-VsElevated.ps1` has the IsSystem refusal.
   - Config rejects chromium with `visualStudio`.

### Test command and result

```powershell
pwsh -NoProfile -Command "Import-Module Pester -MinimumVersion 5.0; Invoke-Pester -Path ./tests/Invoke-DevBoxRun.Tests.ps1 -Output Detailed"
```

At this commit: **109 passed, 3 failed** (112 tests). The full suite (`./tests`) was not run.

### Unproven

- The escalation thresholds come from 3 boots.
- A restart during the language install is untested.
- The customization-task time limit is unknown.

## The work in progress (spec)

These are the Dev Box product gaps found on spike-02 (evidence in `test-plan-bundle-gaps.md`, "Wave 0 results on akadevmon-spike-02"):

1. **`NotStarted` handling in `Invoke-DevBoxTaskGroup`.** Customization groups can stick at `NotStarted`:
   - After every boot, the first group sticks until a second group is queued; it then starts within about 40 s.
   - Mid-session, only a `dev-box restart` released them.
   - Once, after a restart, they stayed stuck for 20+ min until a second restart.

   Wanted:
   - After about 3 min, queue a nudge group (a trivial System `~/powershell` task).
   - After about 5 more min, restart (3–4 min) and nudge again; allow one more restart; then fail clearly.
   - Log each step. Don't re-create the original group; pending groups survive a restart.
2. **System-only Playwright with Playwright's bundled Chromium.** Edge (the `msedge` channel) as SYSTEM exits with code 1002 in under 1 s. Bundled Chromium as SYSTEM works:
   - `install chromium` takes 14 s.
   - Headless and headed in session 0 both pass, with PNG, video and trace.

   Design:
   - `AKADEVMON_CHANNEL` is `msedge` (default) or `chromium`; `AKADEVMON_HEADLESS=1` means headless.
   - Bundle field `browser: msedge|chromium`. `chromium` must not require a user session.

   Reference: `spike/smoke-sys/Program.cs` and `spike/w0-syspw3.inner.ps1`.
3. **Configurable NuGet sources** (`nugetSources`).
   - nuget.org failed with a TLS `HandshakeFailure` on spike-02 and on the host on 2026-12-06; run 2 on 2026-12-04 was fine.
   - `https://packagefeedproxy.microsoft.io/nuget/v3/index.json` works anonymously.
4. **Pinned .NET SDK, installed machine-wide (System).**
   - The host resolves the version and SHA-512. The box downloads the installer, verifies the hash, and runs `/install /quiet /norestart`. 10.0.404 installed in 49 s next to the image's 11.0.100.
   - `global.json` pins it for builds.

   Reference: `spike/w0-sdk.ps1`.
5. **Language pack plus machine localization before the first sign-in (System).**
   - `Install-Language ja-JP` took 14.6 min, run detached in a scheduled task (`spike/w0-lang-start.ps1`).
   - Machine localization (`spike/w0-locmachine.ps1`, modes apply, verify and revert) runs:
     - `Set-WinSystemLocale`, `Set-SystemPreferredUILanguage`, `Set-TimeZone`.
     - SYSTEM's culture, home location, language list and UI override.
     - `Copy-UserInternationalSettingsToSystem -WelcomeScreen $true -NewUser $true`.
     - A reboot.
   - Verified after reboot, then reverted. SYSTEM's UI-language change only lands at the next boot.
   - Unproven: that the first sign-in shows a Japanese UI.

**Guard:** never run the VS installer `modify` or update as SYSTEM on Dev Box.
- It failed with 1603: the installer tried a managed-identity token via IMDS (HTTP 400 on Cloud PC), then the internal package downloads failed.
- It left the instance `isComplete=False` and not launchable.
- Repair: `modify --remove <comp> --removeProductLang <lang> --quiet`.

## Live resources

- **`akadevmon-spike-02`** (Dev Center project `VSVendors`; endpoint in `.agency/devbox.system.example.json`). It is **Running**, and nobody has ever signed in to it.
  - Installed: Windows 11 Ent 25H2; VS IntPreview 18.15.12505.45 (complete, launchable); .NET SDK 11.0.100 and pinned 10.0.404; the ja-JP language pack.
  - Localization was **reverted** to en-US/UTC.
  - Probe leftovers removed; only `C:\ProgramData\akadevmon\probe\locmachine-orig.json` is left.
  - **Billing:** the pool has `stopOnNoConnect` disabled, so the box runs until the scheduled stop (2026-12-08 06:00Z). Hibernate it when you're done: `az devcenter dev dev-box hibernate`.
  - The quota is full (4 boxes). **Never delete a box without asking.**
- `akadevmon-spike-01` was deleted.

## Facts that cost time to learn

- **No user session on Dev Box:**
  - Auto-logon is blocked on the Cloud PC console: `LogonUI.exe` resets `AutoAdminLogon` 44 s after boot.
  - A password-logon scheduled task for a local user stays `Queued` forever and seemed to stall the customization agent.
  - So Copilot with your identity, Edge, VS UI and the internal VS install need **one manual connect**.
- **Product exit codes:** 0 Passed, 2 NoUserSession, 1 other.
- **`delay-action`** on the scheduled stop only works within 24 h of it (`DevBoxActionPreferenceUpdateNotInAllowedTimeWindow`).
- **Commands:** the Dev Center task command limit is about 7,500 characters; the spike harness gzip+base64-encodes scripts to fit. A `dev-box restart` takes 3–4 min.
- **SYSTEM's temp** on 24H2+ is `C:\Windows\SystemTemp`; VS installer logs written as SYSTEM go there.
- **`customization-task show-logs`** can return 204 No Content for a while after a group completes; retry it.
- **Azure VM lead:** the VS installer tries a managed identity first. A VM managed identity with read access to the drop might allow an unattended internal install (Wave 3).

## Next steps

1. Finish the work in progress above, then fix and add the Pester tests (mocked az; no live calls).
2. **Needs one connect to spike-02.** Sign in, open the VS Installer and sign in there, then disconnect without signing out. Then run the user-session tests: 0.1 resume and product run, 1.1 int.main install, 0.4 user part, 0.6 UI capture, 1.3.
3. Write the bundle parser and schema (`akadevmon-bundle.example.md`).
4. Remaining waves:
   - 0.5 needs an Azure DevOps repo.
   - Wave 2 needs a free box slot.
   - Wave 3 is the Azure VM path, including the managed-identity VS install test.

## Spike harness (`spike/`)

Run these from a host signed in to az. The scripts default to spike-02, `VSVendors` and the endpoint above.

- `Invoke-DcProbe.ps1 -Name <n> -ScriptPath <file> [-Replace @{...}] [-TimeoutSec N]` runs one script as a System customization task and returns `{Group, Status, Lines}`. Print lines as `L00001: ...` to keep their order.
- `New-DetachedProbe.ps1` wraps a long script in a detached SYSTEM scheduled task (for work longer than a task allows). Poll it with `w0-jobstatus.ps1` (`__NAMES__`, `__TAIL__`).
- `Invoke-UserProbe.ps1` runs a script in the signed-in user's session through an interactive scheduled task. It needs a connected or disconnected user session.
- `w0-*.ps1` are the individual probes: inventory, SDK, language, localization, the VS modify and its revert, Playwright as SYSTEM, and auto-logon diagnostics.
- `smoke-sys/` is the smoke project with the channel and headless switches and the feed-proxy `nuget.config`.
