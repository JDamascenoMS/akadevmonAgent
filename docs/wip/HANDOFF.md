# Handoff: unattended Dev Box runs from a bundle, 2026-12-07

Owner: @JDamascenoMS. This file is self-contained: a person on another machine, or a new agent, can continue from it alone. It replaces every earlier version of this handoff.

> Work in progress. Delete `docs/wip/` when the work is finished.

## Goal

The user's requirement, verbatim:

> I want to create (or reset) the devbox, then install SDK version (defined by bundle) then install VS version (defined by bundle) then run a test (defined by bundle). all of this unnatend, which means without logging in.

So the flow is **create or reset → SDK (from the bundle) → VS (from the bundle) → test (from the bundle)**, all unattended, with nobody ever signing in to the box.

User decisions so far:
- The bundle must support both **internal VS** (int.main, IntPreview) and **public VS**.
- The tests are **non-UI only**: `dotnet test`, CLI, Playwright in bundled Chromium.
- Earlier, the user chose **System-only** runs and dropped user-session runs for now. Auto-logon is blocked on Cloud PC; see "Gotchas".

**Status:** every step works unattended **except reset and internal VS**. The runnable bundle `.agency/bundles/spike-03-ja-vs18.md` does create → Windows ja-JP → SDK → public VS 18 → Chromium smoke + hot reload. It passed live on a box it created itself.

## Proven, with evidence

All runs used Dev Center project `VSVendors`, pool `VSVendors` and image `vs-vendors` (Windows 11 Enterprise 25H2), with nobody signed in. The main proof is the create run **`20261207-102856-4b40`** on `akadevmon-spike-03`:
- plan hash `36250d78cde6ba8a46d4986a35fc4330a56926356ec572a6ce53e08b7fa87c57`;
- the code at `a5d2b7e`;
- **all 16 checks passed in 96 min, on the first try.**

| Step | Proof | Time | Code |
|---|---|---|---|
| **Create** a missing box (`createIfMissing`) | Run `…102856-4b40`: `create --no-wait`, then `Creating` → `Provisioning` → `Succeeded`. A re-plan afterwards gave the same hash, so the same Apply command adopts the box. | 38.4 min | `a5d2b7e` |
| **ja-JP language pack**, from scratch, as SYSTEM | Run `…102856-4b40`: a detached `Install-Language ja-JP`, with 10 status polls. | 20.5 min (16 min install) | `185cf90`, fix `8816ddb` |
| **Machine locale** ja-JP + Tokyo Standard Time, for SYSTEM, the welcome screen and new users, with a planned restart and a read-back | Runs `20261207-000914-7443` (spike-02, pack already there) and `…102856-4b40` | 21 min, including the escalation restart below | `185cf90`, `8816ddb` |
| **NotStarted escalation**: nudge, then restart | The nudge has run live many times (e.g. run `…000914-7443`). The **escalation restart ran live for the first time** in `…102856-4b40`: the group stayed `NotStarted` 8 min after nudge n1, the box restarted (3.7 min), then n2, then the group ran. | included above | `185cf90` |
| **.NET SDK 10.0.404**, pinned with SHA-512, machine-wide | `installed` in `…102856-4b40`, `present` in `…030931-4866`; spike 0.3 (49 s install) | 2.5 min with prepare | `185cf90` |
| **Public VS 18 Enterprise as SYSTEM**, side by side (ManagedDesktop, en-US + ja-JP) | Trial 1a on spike-02: exit 0 in 231 s, builds code (`4ab8322`). Bundle run `…030931-4866`: `present`, kept. **New install through the run's own task** in `…102856-4b40`: exit 0 in 304 s, 18.12.12412.261, complete, launchable. The image's IntPreview 18.15.12505.45 was unchanged in every run. | 6.3 min | `9fdbc68`, fix `a22e8f7` |
| **Chromium smoke**: bundled Playwright Chromium, headed, in session 0 | Every run since `…000914-7443`: build, `install chromium` and test all exit 0; png, webm and trace saved. | about 1–3 min | `185cf90` |
| **`dotnet watch` hot reload** as SYSTEM | Trial on spike-02 (`10d002e`). In `…102856-4b40`: `HR_V1` → `HR_V2` 1 s after the edit, same PID 11892 and same start time, `changes applied in 883ms`; 4 processes ended, port 5199 free. | 1 min | `9fdbc68` |
| **16 evidence checks** | `…102856-4b40`: facts, smoke, visual-studio, -components, -install, -languages, -others, dotnet-sdk, windows-locale, hot-reload, hot-reload-cleanup, playwright-png, -webm, -zip, -result, secret-scan | 3 min (complete, fetch, verify) | |

The per-step tables are in `test-plan-bundle-gaps.md` ("Create bundle run", "Runnable bundle run", "Trial 1a", "Hot reload trial", "Wave 0 results").

**The evidence is not in the repo.** It stayed on the host that ran it: `C:\Users\v-jdamasceno\.copilot\session-state\bfca7538-cdac-4347-8e8d-c06e247b9176\files\devbox-evidence\<run-id>\` (runs `20261206-235045-ec6b`, `…000914-7443`, `…025653-601e`, `…030931-4866`, `…102856-4b40`).

## How to run it

### Prerequisites

- **PowerShell 7.4+ (`pwsh`).** The box scripts themselves run under Windows PowerShell 5.1 on the box.
- **Azure CLI plus the `devcenter` extension:** `winget install Microsoft.AzureCLI`, then `az extension add --name devcenter`.
  - A user-scope install lands in `%LOCALAPPDATA%\Programs\AzureCLI\bin`, which may not be on `PATH` in an already-open or non-login shell. Run `$env:PATH = "$env:LOCALAPPDATA\Programs\AzureCLI\bin;$env:PATH"`.
- **`az login --tenant 72f988bf-86f1-41af-91ab-2d7cd011db47`**, with the Dev Box User role in `VSVendors`. A box the bundle creates also needs a free quota slot; the plan checks this.
- **For tests:** Pester 6.1.0 (`Install-Module Pester -Scope CurrentUser`).
- **Optional:** the .NET SDK, only to build `scripts/devbox/smoke` locally. nuget.org fails here with a TLS `HandshakeFailure`; use the feed proxy (see "Gotchas").

### Plan, then Apply

From the repository root:

```powershell
pwsh -NoProfile -File .\scripts\Invoke-DevBoxRun.ps1 -Bundle .\.agency\bundles\spike-03-ja-vs18.md -Plan
pwsh -NoProfile -File .\scripts\Invoke-DevBoxRun.ps1 -Bundle .\.agency\bundles\spike-03-ja-vs18.md -Apply -ExpectedPlanHash <hash printed by -Plan>
```

- **Plan** is read-only:
  - It reads the box state. For a missing box, it also checks the pool and your free slots.
  - It downloads today's public VS bootstrapper to pin its URL, SHA-256, Microsoft signature and version.
- **A new public VS release changes the hash**, so always plan again first. The last hash, `36250d78…`, is only valid while the same bootstrapper is current.
- **Exit codes:** 0 Passed, 1 Failed. `-EvidenceDirectory <folder>` chooses where the evidence goes.
- **More detail:** what each step does, and the limits, are in `README.md`, "Run a bundle yourself".
- **spike-03 already exists**, so a rerun adopts it:
  - The Windows step still restarts the box, even when the settings already match.
  - SDK and VS report `present`.

### Tests

```powershell
pwsh -NoProfile -Command "Import-Module Pester -MinimumVersion 5.0; Invoke-Pester -Path ./tests -Output Detailed"
```

- **Empty stdin:** if your harness leaves stdin open (an agent shell, CI), give pwsh stdin from an empty file, e.g. `Start-Process pwsh -RedirectStandardInput <empty file> ...`. Otherwise the tests that start `powershell.exe` can hang.
- **Coverage:** all tests mock `az` and use no network. Dev Box tests are in `tests/Invoke-DevBoxRun.Tests.ps1`; VM tests are in `tests/Invoke-AzureDevVm.Tests.ps1`.

### Pushing

- **Credentials:** in this setup `GH_TOKEN` holds an msft.ghe.com token, and the github.com token is in the gh keyring. To push to `github.com/JDamascenoMS/akadevmonAgent`, drop `GH_TOKEN` for the process and use gh as the credential helper:

  ```powershell
  Remove-Item Env:GH_TOKEN -ErrorAction SilentlyContinue
  git -c credential.helper= -c 'credential.https://github.com.helper=!gh auth git-credential' push origin HEAD:main
  ```

- **Fast-forward only.** Never force-push. Check first with `git ls-remote origin refs/heads/main` (same `-c` flags) and `git merge-base --is-ancestor <remote-sha> HEAD`.

## Current state

- **Git:**
  - Everything is on `main` and pushed. Before this handoff commit, `origin/main` was `c46867d` ("Docs: box creation and the live create bundle run"). This handoff is the next commit on top.
  - Main commits, oldest first:
    - `ecceab4`: VM and Dev Box targets, user-session run.
    - `185cf90` through `8816ddb`: System-only steps, with tests.
    - `4ab8322`: trial 1a.
    - `10d002e`: hot reload trial.
    - `9fdbc68`: bundle, public VS, hot reload.
    - `a22e8f7`: staging fix.
    - `a5d2b7e`: create.
    - `c46867d`: docs.
- **`akadevmon-spike-02`** was deleted on 2026-12-07 to free a quota slot. Its settings before the delete are in the session file `create-run\spike-02-before-delete.json` on the original host. `akadevmon-spike-01` was deleted earlier.
- **`akadevmon-spike-03`** (pool `VSVendors`, image `vs-vendors` 2026.1206.0, `general_i_16c64gb2048ssd_v2`; endpoint in `.agency/devbox.vsvendors.profile.json`):
  - **State:** created by run `…102856-4b40` at 10:29Z. **Running.** Nobody has ever signed in.
  - **Installed:**
    - the ja-JP language pack;
    - .NET SDK 10.0.404, next to the image's 11.0.100;
    - public VS Enterprise 18.12.1 at `C:\Program Files\Microsoft Visual Studio\18\Enterprise`, next to the image's IntPreview 18.15.12505.45, which is unchanged.
  - **Locale:** ja-JP for the machine, the welcome screen and new users; time zone Tokyo Standard Time.
  - **Leftovers on the box:**
    - in `C:\ProgramData\akadevmon`: `runs\`, `verify\` and `vs\runs\` for run `20261207-102856-4b40`;
    - the language and VS installer logs;
    - Playwright's bundled Chromium, installed as SYSTEM by the smoke test.

    The `akadevmon-lang` and `akadevmon-vs` scheduled tasks unregister themselves. No probe leftovers.
  - **Billing:** the pool has `stopOnNoConnect` disabled and `stopOnDisconnect` at 60 min; active hours 8–22 America/Los_Angeles. Hibernate it when you're done (`az devcenter dev dev-box hibernate`).
- **Quota:** full, 4/4: spike-03 plus the user's `JulioDBBox`, `JulioAnotherBox` and `JulioDesk`. **Never delete a box without asking the user.**

## Not done / open, in priority order

1. **Internal VS (int.main, IntPreview) is blocked by auth.**
   - **What fails:**
     - As SYSTEM, the installer tries a managed-identity token via IMDS (HTTP 400 on Cloud PC), then fails with 1603. That was a `modify` (Wave 0 A3); it left the instance incomplete until it was reverted.
     - Elevated as the user, it fails with "UI is required to authenticate".
     - Dev Boxes have no managed identity.
     - The bundle refuses internal channels with "not supported yet".
   - **Options:**
     - **A. Offline layout + Blob + SAS (recommended to try first).** The host, signed in as the user, builds a `--layout` with the drop bootstrapper and uploads it to Blob Storage. A SYSTEM task downloads it with a short-lived, read-only, user-delegation SAS scoped to the layout prefix, then installs a new side-by-side instance with `--noWeb --quiet`.
       - **Trial 1b** was **planned but not started**. It is written down only here:
         - 1b-a: discover storage options read-only.
         - 1b-b: build a small en-US + ja-JP layout on the host; record size and time, and whether auth was silent.
         - 1b-c: upload, SAS, SYSTEM install, check the logs for vsdrop or IMDS.
       - **No storage account has been chosen.** The user has none to offer yet; ask before creating anything.
       - The SAS must not travel as a task parameter (see "Gotchas"); design how to protect it.
     - **B. Use the image's IntPreview.** Pick a pool image whose preinstalled internal instance already matches. No install at all; the bundle only verifies the version. Limited to what the image team ships.
     - **C. Ask the VS Installer team** for a supported unattended path on Dev Box, e.g. an auth mode or feed that works without UI or a managed identity.
     - **D. Azure VM instead of Dev Box.** A VM can have a managed identity, and the installer tries managed identity first. An identity with read access to the drop might install unattended (Wave 3, untested). The repo already has a VM target (`scripts/Invoke-AzureDevVm.ps1`).
2. **Reset.** It is "not supported yet" in the bundle. Snapshot or restore of a Dev Box is untested, and so is the alternative, delete plus create, which needs approval because of the quota.
3. **Unrun Pester tests:** `docs/wip/bundle-tests-unrun.patch`.
   - **What it covers:** tests for the bundle reader, the plan, the VS and hot reload steps, the evidence checks, and the box scripts. They were written but never run, because the user said "skip the tests".
   - **How to run them:** `git apply docs/wip/bundle-tests-unrun.patch` (add `--ignore-whitespace` if line endings complain), run the suite, and fix what fails.
   - **Already committed:** only the PS 5.1 parser test (14 box scripts) and 3 create tests in the "Dev Box state" describe (11/11 passed).
4. **The full suite has not been rerun since `8816ddb`.** It last passed there: 480/480 (289 VM + 191 Dev Box) on Pester 6.1.0 and pwsh 7.7, about 90 s.
5. **Untested:**
   - a restart (escalation or other) during the language pack or VS install. The VS install is restarted once, but a half-installed instance then fails with "not supported yet";
   - Razor or CSS hot reload, and rude edits (a PID change means "restarted", not "reloaded");
   - a create in an unhealthy pool, or one that hits a quota race;
   - the customization-task time limit;
   - larger VS workload sets that may not fit `taskMinutes`.
6. **The first sign-in in Japanese is unverified.** The machine, welcome screen and new-user settings are ja-JP. Whether the first user to sign in to spike-03 actually sees a Japanese UI needs one manual connect, which the user wants to do themselves. **Do not sign in to spike-03 before that.**
7. **The Windows step always restarts the box**, even when the settings already match. Make it skip when the read-back already matches.
8. Further bundle gaps (`akadevmon-bundle.example.md`, appendix):
   - modifying or updating a VS instance;
   - `dotnet-test` and agent tests;
   - repository test sources (Azure Repos);
   - `afterRun` other than `keep`;
   - `windowsSdk`, `inputMethods`;
   - Windows 10 and ARM64.

## Gotchas

- **PS 5.1 array unrolling.**
  - **The problem:** on the box (Windows PowerShell 5.1, SYSTEM), some list-returning calls arrive as **one** pipeline object, so property reads join every item:
    - `Get-InstalledLanguage` returned `LanguageId` = `en-US ja-JP und-Jpan`, which caused live run 1 to fail (fixed in `8816ddb`).
    - `vswhere -format json | ConvertFrom-Json` merged all instances into one object, which caused a false `FAIL` in trial 1a.
  - **The fix:** unroll with `| ForEach-Object { $_ }` before reading properties.
  - **Related:** `Get-SystemPreferredUILanguage` reports `ja`, not `ja-JP`, after the restart.
- **`customization-task show-logs` returns 204 No Content** for a while after a group completes; retry it. Under 5.1 with `$ErrorActionPreference = 'Stop'`, az's stderr becomes a terminating error even with `2>$null`, so poll with `Continue` (`Invoke-AzQuiet` in `spike/Invoke-DcProbe.ps1`).
- **NotStarted after boot.** After every boot or create, the first customization group sits `NotStarted` until a second group is queued (a "nudge"). Sometimes only a `dev-box restart` releases it.
  - **Product behavior** (`Invoke-DevBoxTaskGroup`):
    - nudge after 180 s;
    - restart after 300 s more, at most 2 restarts, System mode only;
    - a nudge right after a start, create or restart.
  - A restart takes 3–4 min.
- **Task parameters are not secret.** Dev Center returns them verbatim by GET and echoes them in logs. Never put tokens or SAS URLs in them. The task command limit is about 7,500 characters; the VS step's command is 7,203.
- **nuget.org → feed proxy.** nuget.org fails with a TLS `HandshakeFailure` on the box network and on the host. Use `https://packagefeedproxy.microsoft.io/nuget/v3/index.json` (anonymous), which is the default of `nugetSources`.
- **Auth noise from registered internal channels.** Any installer run on the image tries IMDS, then vsdrop, for IntPreview's update check, then logs "UI is required". This is noise for a public install; judge by exit code and vswhere.
- **Never run the VS installer `modify` or update as SYSTEM** on an internal instance (Wave 0 A3).
  - **Repair:** `modify --remove <component> --removeProductLang <lang> --quiet`.
  - **Code guards:** `Invoke-VsElevated.ps1` refuses SYSTEM. The bundle step never touches another instance; the `visual-studio-others` check proves it.
- **Public VS 18** is `aka.ms/vs/18/stable` (`VisualStudio.18.Release`); `aka.ms/vs/18/release` does not exist. The bootstrapper's SHA-256 is the last segment of its download URL.
- **No user session on Dev Box.** Auto-logon is blocked: `LogonUI.exe` resets `AutoAdminLogon` 44 s after boot. A password-logon scheduled task stays `Queued` and stalls customization groups.
- **`dotnet watch`** writes its own messages to stderr. On SDK 10.0.404 the success line is `C# and Razor changes applied in Nms`. Set `DOTNET_CLI_UI_LANGUAGE=en` on localized boxes. Judge hot reload by behavior (same PID and start time), not log text.
- **Misc:**
  - SYSTEM's temp on 24H2+ is `C:\Windows\SystemTemp`; VS logs written as SYSTEM go there.
  - `delay-action` on a scheduled stop only works within 24 h of it.
  - A VS result written into `verify\<run>` before staging makes staging think the run started (fixed in `a22e8f7`: VS results live in `vs\runs\<run>`).

## Where things are

**Code**
- `scripts/Invoke-DevBoxRun.ps1`: the entry point (`-Bundle` or `-ConfigPath`; `-Plan`, then `-Apply -ExpectedPlanHash`).
- `scripts/AzureDevVm.psm1`: all host logic:
  - `ConvertFrom-DevBoxBundle`, `New-DevBoxPlan`, `Invoke-DevBoxRunPlan`;
  - `Invoke-DevBoxTaskGroup` (escalation);
  - `Start-DevBoxIfNeeded` and `Wait-DevBoxProvisioned` (create);
  - the steps for SDK, Windows, VS and hot reload;
  - `Test-DevBoxEvidence`.
- `scripts/devbox/`: the box scripts, run as SYSTEM customization tasks.
- `.agency/devbox.schema.json` and `.agency/devbox.system.example.json`.
- `.agency/bundles/spike-03-ja-vs18.md` and `.agency/devbox.vsvendors.profile.json`.

**Docs**
- `README.md`, Dev Box section: setup, both modes, "Run a bundle yourself", and the limits.
- `agents/azure-dev-vm.md` and `.github/agents/azure-dev-vm.md`: the agent docs. **Keep them byte-identical.**
- `docs/wip/akadevmon-bundle.example.md`: the full proposed bundle format. Its appendix covers what is supported.
- `docs/wip/test-plan-bundle-gaps.md`: the gap test plan (Waves 0–3) with every live result table.
- `docs/wip/plan-internal-vs-headed-playwright.md`: the original design plan, including the internal VS and SAS design notes.
- `docs/wip/bundle-tests-unrun.patch`: the unrun Pester tests.

**Spike harness:** `docs/wip/spike/`. Run it from a host signed in to az, from a copy outside the repo, because probe logs are not ignored.
- `Invoke-DcProbe.ps1 -Name <n> -ScriptPath <file> [-Replace @{...}]` runs one script as a System task, with nudges.
- `New-DetachedProbe.ps1` wraps long work in a detached SYSTEM scheduled task; poll it with `w0-jobstatus.ps1`.
- `w0-*.ps1` are the individual probes. The `w0-pubvs*` files are trial 1a; `w0-hotreload.inner.ps1` is the hot reload trial.
- `test-plan-bundle-gaps.md` has the exact rerun commands.
- **`Invoke-DcProbe.ps1` and `Invoke-UserProbe.ps1` still default to the deleted spike-02.** Pass `-DevBox akadevmon-spike-03`.
