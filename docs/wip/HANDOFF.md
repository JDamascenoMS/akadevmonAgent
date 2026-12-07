# Handoff: akadevmon Dev Box work (PR #2), 2026-12-07

Owner: @JDamascenoMS. Continue from here on the next machine.

> Work in progress. Delete `docs/wip/` when the work is finished.

This folder lets you continue on another machine. The work came from a local Copilot app chat and a PR #2 coding session; neither travels with the repo, so everything needed is here.

## Where things are

- **Branch:** the work is now on **`main`**. It was fast-forwarded from the PR branch `jdamascenoms-internal-vs-headed-playwright`, which points at the same commit; that push merges [JDamascenoMS/akadevmonAgent#2](https://github.com/JDamascenoMS/akadevmonAgent/pull/2).
- **Last finished commit:** `ecceab4`. The VM target, Dev Box target and live run 2 passed, with 392/392 Pester tests.
- **The System-only commits on top:** System-only Dev Box steps from the Wave 0 findings.
  - `185cf90`: the code.
  - `5fc7512`: the tests, with a mocked az.
  - `c2c4abb`: README and agent docs.
  - `8816ddb`: fix for the language checks, found in the first live run.

  `origin/main` is at `4ab8322` (through trial 1a), pushed as a fast-forward. The first live System-only run on spike-02 **passed** after the fix (see "Live System-only run").
- **The runnable bundle commits on top** (2026-12-07): the hot reload trial (`10d002e`), then the bundle reader, the public VS step, the hot reload step, their checks and the docs. See "Runnable bundle".
- **Docs in this folder:**
  - `plan-internal-vs-headed-playwright.md`: the main living plan (design, phases, decisions, spike-01 results).
  - `akadevmon-bundle.example.md`: the proposed declarative bundle (machine → Windows and localization → SDK → VS → tests). The appendix lists what PR #2 supports and what spike-02 proved. The runnable subset is `.agency/bundles/spike-03-ja-vs18.md`.
  - `test-plan-bundle-gaps.md`: the gap test plan (Waves 0–3) with the **live results table for spike-02**.
  - `bundle-tests-unrun.patch`: Pester tests for the bundle work that were written but never run (see "Runnable bundle").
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
5. Read "Code state" below, then continue with "Next steps".

## Code state (System-only steps)

**Summary:**
- The five items below and the VS-as-SYSTEM guard are implemented in the module, box scripts, schema and entry script.
- Every item has tests with a mocked az (see "Tests written").
- The smoke project compiles.
- `README.md` and both agent docs describe both modes.
- A live System-only run passed on spike-02 on 2026-12-06 (see "Live System-only run").

`playwright.browser` selects the mode: `chromium` is a System-only run (no user session, no Copilot CLI), and `msedge` is the existing user-session run.

### Per file

- **`scripts/AzureDevVm.psm1`:**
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
- **`scripts/Invoke-DevBoxRun.ps1`.** Resolves the SDKs and prints the mode, browser, NuGet sources, SDKs and Windows settings.
- **`.agency/devbox.schema.json`.** Adds `playwright.browser`, `headless` and `nugetSources`; `dotnetSdks`; `windows`. `copilotCli` is optional.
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
  - **Compiles** with 0 warnings and 0 errors in both modes:
    - System mode: with the generated `global.json` (SDK 10.0.404) and the generated feed-proxy `nuget.config`.
    - User mode: with the default SDK (11.0.100).
- **`scripts/devbox/smoke/nuget.config`.** Deleted. It is now generated from `nugetSources`; the default is the feed proxy.
- **`scripts/devbox/HANDOFF.template.md`.** The on-box agent must not modify `global.json`.
- **`tests/Invoke-DevBoxRun.Tests.ps1`.** 85 tests were added: 9 for the escalation and 76 for the rest (see "Tests written").
- **`README.md`.** The Dev Box section covers both modes:
  - setup;
  - the new config fields;
  - the plan hash;
  - the System-only steps on the box;
  - the NotStarted nudge and restart;
  - the new evidence checks;
  - security trade-offs;
  - what is not yet verified;
  - cleanup.
- **`agents/azure-dev-vm.md` and `.github/agents/azure-dev-vm.md`.** Both describe the two modes, and they are byte-identical.

### Fixed tests (stale assertions)

3 tests failed at `185cf90`. In each case the code was right and the assertion still expected the old values, so only the tests changed:
- **"builds a stable plan from a pinned configuration":** it expected 12 artifacts, but there are now 11 because the static `nuget.config` is gone.
- **"renders the handoff and prompt for a run":** the run-file order changed; the generated `run/smoke/nuget.config` is now last.
- **"parse with the Windows PowerShell 5.1 parser":** there are now 12 box scripts, not 8.

### Tests written

All of these mock az and use no network. They are in the `Dev Box System-only runs` Describe, plus guards in `Dev Box scripts`.

1. **Escalation:** 9 tests (in `Dev Box customization groups`).
2. **Configuration:**
   - The System-only example is accepted.
   - Mode rules are rejected before the schema: chromium with `visualStudio` or `copilotCli`; msedge without `copilotCli`, with `windows` or with `headless: true`.
   - SDK rules are rejected: the same channel twice, a version outside its channel, a SHA-512 with `latest`.
   - The schema rejects an `http` or query-string NuGet source and a time zone with a quote.
3. **Plan:**
   - The offline plan has no Copilot CLI, Visual Studio or handoff.
   - The hash changes with headless, the NuGet sources, the SDK version or SHA-512, the display language and the time zone.
   - The feed proxy is the default source.
   - Unconfigured SDK and Windows steps are left out.
   - Visual Studio is refused without the config check.
   - SDKs must be resolved.
   - The staged `global.json` and `nuget.config` are correct.
   - The smoke task gets the right parameters, and init runs with `-Mode System`.
   - The entry script prints the plan.
4. **NuGet sources:** these are refused: `http`, XML markup, a space, a query string, credentials, a local folder. The generated `nuget.config` lists only the planned sources, after `<clear/>`.
5. **.NET SDKs:**
   - `Resolve-DevBoxDotnetSdk`: `latest`, a pinned SHA-512 check, bad metadata, and offline with and without pins.
   - `Format-DevBoxGlobalJson`.
   - `Invoke-DevBoxSdkStep`: present vs installed, and an unconfirmed version.
6. **Windows settings** (`Invoke-DevBoxWindowsStep`):
   - The full flow: language, apply, restart, verify.
   - An interrupted install starts again, and the step gives up after 3 starts.
   - A failed install reports its `NOTE:` lines.
   - The step gives up after 60 min.
   - The step stops on an unknown language state, settings that were not applied, a box that does not come back after the restart, and settings that were not read back.
7. **Evidence:**
   - A good run passes, and the neutral UI language (`ja`) is accepted.
   - Headed vs headless is checked.
   - These fail the run: a smoke step, SDK or locale mismatch, or the wrong browser.
8. **Apply** (mocked `Restart-DevBox` and `Wait-DevBoxInterval`):
   - A full System run uses no token and no user session, and writes `host-facts.json`.
   - A run with no SDK or Windows settings skips those steps.
   - A failed smoke test is reported.
   - Evidence is collected when the smoke task does not finish.
9. **Guards:**
   - No System-only script starts the VS Installer.
   - `Invoke-VsElevated.ps1` refuses SYSTEM before it touches the installer.
   - The VS helper is registered only in User mode.

A mutation check made 9 temporary changes to the module and box scripts. The tests caught all 9, and the files were then restored. **The tests found no code bugs.**

### Test command and result

```powershell
pwsh -NoProfile -Command "Import-Module Pester -MinimumVersion 5.0; Invoke-Pester -Path ./tests -Output Detailed"
```

At `8816ddb`, with Pester 6.1.0 on PowerShell 7.7:
- **480/480 passed** in about 90 s.
- `Invoke-AzureDevVm.Tests.ps1`: 289.
- `Invoke-DevBoxRun.Tests.ps1`: 191.

**Not rerun since the runnable bundle.** Before the bundle tests were written, the Dev Box file gave 190 passed and 1 failed; the failure was the 5.1 parser test's script count, now 14. See "Runnable bundle" for the unrun tests.

If you run the suite from a harness that leaves stdin open, give it stdin from an empty file (for example `Start-Process -RedirectStandardInput`). Otherwise the tests that start `powershell.exe` can hang.

### Live System-only run (spike-02, 2026-12-06)

Command: `scripts/Invoke-DevBoxRun.ps1 -ConfigPath .agency/devbox.system.example.json -Plan`, then `-Apply -ExpectedPlanHash <hash>`. The box was Running, with the ja-JP pack already installed and localization reverted to en-US/UTC. Nobody had signed in.

**Run 1 (`20261206-235045-ec6b`, at `bf86530`) failed in the language step after about 7 min:** "The ja-JP language pack install stopped before it finished 3 times."
- **Cause:** as SYSTEM under Windows PowerShell 5.1, `Get-InstalledLanguage` writes its whole `List` as one pipeline object.
  - `Test-LanguageInstalled` read `LanguageId` as `en-US ja-JP und-Jpan` and never matched.
  - Every status reported `interrupted`, even though the detached task logged `DONE` after 7 s.
- `Set-DevBoxLocale.ps1` had the same pattern and would have thrown "not installed" in apply mode.
- **Fix (`8816ddb`):** both scripts unroll the list. A `DONE` without the pack now reports `failed`, with the installed languages in a NOTE, instead of retrying. New tests run the scripts under Windows PowerShell 5.1 with a mock that returns the box's real shape.

**Run 2 (`20261207-000914-7443`, at `8816ddb`) passed all 9 checks in 15 min:** facts, smoke, dotnet-sdk, windows-locale, playwright-png, playwright-webm, playwright-zip, playwright-result and secret-scan.

| Step | Took | Result |
|---|---|---|
| Language pack | 51 s | `done` at the first start (pack already installed) |
| Locale apply | 21 s | `LOCALE_APPLIED` |
| Restart and verify | 8 min | Restart about 3.7 min. Then the verify group stuck at `NotStarted`; see the escalation below. Read back: ja-JP, UI `ja`, Tokyo Standard Time, welcome screen and new users ja-JP, no reboot pending. |
| Init | 39 s | `SYSTEM_OK` |
| .NET SDK | 51 s | `SDK_PRESENT=10.0.404` |
| Stage | 61 s | 4 files |
| Smoke | 72 s | Build, Chromium install and smoke all exit 0. Headed Chromium 159 as SYSTEM, playwright.dev returned 200, PNG, video and trace saved. |
| Complete and fetch | 1 min 56 s | Evidence in 2 chunks, SHA-256 checked |

**Escalation:** it triggered after the planned restart.
- At 00:14:11Z the host queued nudge `-n1` because the box had just booted.
- The verify group was still `NotStarted` after 3 min, so the host queued `-n2` at 00:17:37Z.
- Verify finished by 00:18:30Z. No escalation restart was needed.

The host logs are in `host/escalations.log` of the run's evidence folder. The evidence stayed on the host that ran it and is not in the repo.

### Unproven

- The escalation thresholds come from 3 boots plus run 2. Only the nudge path has run live; the escalation restart has not. (Since proven: the escalation restart ran live on spike-03; see "Box creation".)
- A fresh language pack install through the run (the `running` polls) has not run live, because spike-02 already had the pack. The spike proved the detached install separately. (Since proven on spike-03: 16 min.)
- A restart during the language install is untested.
- The customization-task time limit is unknown.
- That the first sign-in shows a Japanese UI.

## Runnable bundle (2026-12-07)

A bundle `.md` that the user can plan and apply from PowerShell, outside Copilot. It holds only items already proven on spike-02 with nobody signed in. How to run it: `README.md`, "Run a bundle yourself".

- **`.agency/bundles/spike-02-ja-vs18.md`** (renamed to `spike-03-ja-vs18.md` for box creation; see "Box creation" below): spike-02; ja-JP with Tokyo Standard Time; .NET SDK 10.0.404; public VS 18 Release Enterprise with ManagedDesktop, en-US and ja-JP, `ifInstalled: keep`; tests `smoke` (bundled Chromium, feed proxy) and `hot-reload` (`dotnet watch`, port 5199); `afterRun: keep`, `taskMinutes: 20`. The profile `.agency/devbox.vsvendors.profile.json` holds the tenant and Dev Center.
- **Entry:** `scripts/Invoke-DevBoxRun.ps1 -Bundle <file.md> -Plan`, then `-Apply -ExpectedPlanHash <hash>`. Give exactly one of `-ConfigPath` or `-Bundle`. The plan prints the bundle, the tests, VS, the bootstrapper and hot reload.
- **`ConvertFrom-DevBoxBundle`** (module):
  - Reads only fences tagged exactly `json akadevmon`; any other info string containing `akadevmon`, or an unclosed fence, is an error. Top-level keys are merged (a duplicate is an error); `test` blocks are collected in order.
  - Maps the bundle to a System-only config (`playwright.browser` `chromium`) and validates it with `Assert-DevBoxConfig -ConfigJson`, so the schema and mode rules are the same as for `-ConfigPath`.
  - Fails with "not supported yet" for: `reset`, `azureVm` (`createIfMissing` and `pool` are supported since "Box creation" below); `inputMethods`, Windows `version` and `architecture`; `windowsSdk` and SDK `quality`; internal VS channels, a VS `version` other than `latest`, `includeRecommended`, `minimumVersion`, `maxAttempts`; `dotnet-test` and `agent` tests, Edge, test `source`, `projectPath`, `settingsPath`, `filter`, `evidence`, `timeoutMinutes`, `expect`; `afterRun` other than `keep`, `secretScan: false`, run `timeoutMinutes`, `vsMaxAttempts` and `evidence`.
  - Tests: exactly one `playwright-smoke` test, listed first, plus at most one `dotnet-watch-hot-reload` test.
- **Public VS step** (`Invoke-DevBoxVisualStudioStep`, `scripts/devbox/Install-DevBoxVisualStudio.ps1`):
  - The plan follows `aka.ms/vs/18/stable`, downloads the bootstrapper, checks that its SHA-256 matches the URL and that Microsoft signed it, and reads the channel build. URL, SHA-256, signer, version and channel build are in the plan hash, so a new public release needs a new approval. `-Offline` refuses it.
  - On the box, before the smoke test: `vswhere` first. An instance at the path with everything is `present` and kept (never updated). An incomplete instance, or one that lacks something, fails with "Modifying or repairing an instance is not supported yet." Otherwise the box downloads and rechecks the bootstrapper, and a detached SYSTEM task (`akadevmon-vs`) runs `--installPath … --add … --addProductLang … --quiet --wait --norestart`. Polled every 60 s for up to 120 min; at most 2 starts. Exit 0 or 3010 plus `vswhere` count as success. A failure throws before the smoke test.
  - The command is 7,203 of the 7,500 allowed characters.
- **Hot reload step** (`Invoke-DevBoxHotReloadStep`, `scripts/devbox/Invoke-DevBoxHotReload.ps1`): after the smoke test, in one task. It creates the app, runs `dotnet watch --non-interactive --no-launch-profile` on `127.0.0.1:<port>`, edits `HR_V1` → `HR_V2`, records the PID and start times before and after, then kills the tree, shuts the build servers down and checks the port. A failure runs the stop group.
- **New checks:** `visual-studio-install`, `visual-studio-languages`, `visual-studio-others` (every other instance unchanged), `hot-reload` (marker, same PID, app start and process start, pinned SDK) and `hot-reload-cleanup`. `visual-studio` and `visual-studio-components` are shared with user-session runs; `visual-studio-manifest` is user-session only.
- **Tests: skipped at the user's request.** The Pester tests for all of the above (bundle reader cases, the plan, the evidence pass and fail cases, apply with mocked `vs-start`/`vs-status`/`hotreload` groups, the box scripts) were written but never run, and are kept in `bundle-tests-unrun.patch`. To use them: `git apply docs/wip/bundle-tests-unrun.patch`, then run the suite (see "Test command and result") and fix what fails. The only test change committed is the Windows PowerShell 5.1 parser test, which now expects 14 box scripts. If `git apply` complains about line endings after a checkout, add `--ignore-whitespace`.
- **Live run (2026-12-07): Passed**, all 16 checks, 962 s, exactly as the README tells the user to run it (Plan, then Apply with the hash; stdin empty). Run `20261207-030931-4866`, plan hash `af1d821d…`, evidence in the session's `devbox-evidence` folder.

  | Step (time since Apply started) | Took | Result |
  |---|---|---|
  | Language pack (58 s) | 58 s | Already installed |
  | Localization apply (97 s) | 39 s | Applied; restart |
  | Restart and read-back (544 s) | 447 s | Group `NotStarted` after boot: nudge n1 at 288 s, n2 at 496 s; no escalation restart. ja-JP and Tokyo for SYSTEM, the welcome screen and new users |
  | Prepare (584 s) | 40 s | |
  | .NET SDK (618 s) | 34 s | 10.0.404 `present` |
  | Visual Studio (668 s) | 50 s | `present`: 18.12.12412.261 at `18\Enterprise`, complete, launchable, ManagedDesktop, en-US and ja-JP; kept. IntPreview 18.15.12505.45 unchanged |
  | Stage, 4 files (712 s) | 44 s | |
  | Smoke (783 s) | 71 s | Build, Chromium install and smoke exit 0; headed Chromium; png, webm, trace |
  | Hot reload (851 s) | 68 s | Ready 14.5 s; `HR_V2` 2.1 s after the edit from PID 10768 (`changes applied in 2050ms`); 4 processes ended, port 5199 free |
  | Complete, fetch (2 chunks), verify (962 s) | 111 s | Secret scan clean |

- **Bug found live and fixed:** the first Apply (run `20261207-025653-601e`) failed at staging with "Run … has already started". The VS step runs before staging and wrote `vs-install.json` into `verify\<run>`, and `Write-DevBoxFile.ps1` treats any `verify\<run>` folder as a started run. The mocked tests couldn't catch it, because they mock both box scripts. Fix: the VS step keeps `vs-install.json` and `vs-logs\` in `C:\ProgramData\akadevmon\vs\runs\<run>`, and `Complete-DevBoxRun.ps1` copies them into `system\`. The run gate is unchanged. The second Apply above passed with the fix.
- **Not exercised live:** a new VS install through the run's own task (`started`, `running`, `done`, the log copy into `vs-logs`), because the spike's instance was there and was kept. Done since; see "Box creation".

## Box creation (2026-12-07)

The user asked to test creating the box. `akadevmon-spike-02` was deleted (its settings were recorded first; `delete` took 275 s) to free the quota slot, and the bundle was renamed `.agency/bundles/spike-03-ja-vs18.md`, with `machine.devBox` `{ name: akadevmon-spike-03, pool: VSVendors, createIfMissing: true }`.

- **Bundle reader:** `machine.devBox` allows `name`, `pool` and `createIfMissing`. `createIfMissing` must be a boolean; when it is true, `pool` is required. `reset` is still "not supported yet".
- **Create** (`Start-DevBoxIfNeeded`, `Wait-DevBoxProvisioned`): `dev-box create --no-wait`, then poll `Get-DevBoxState` every 60 s for up to 90 min (`$script:DevBoxCreateMinutes`). NotFound is tolerated for 3 polls after the create. `Creating`, `Provisioning`, `Updating`, `Starting` and `Stopping` keep waiting; `Succeeded` and `ProvisionedWithWarning` continue; any other state fails with the box's error code and message. A timeout leaves the box as it is and says to apply the same plan again. Apply never deletes a box. An existing box that is still provisioning is waited for the same way (adopted). `host-facts.json` records `devBox` `{Created, Started, Minutes}`.
- **Plan:** step 1 says the box is created if missing and waited for. When the box is missing, preflight checks read-only that the pool exists (`dev pool show`) and that the user has a free slot (`maxDevBoxesPerUser` from `dev project show` against `dev-box list --user-id me`), and prints the pool's image. The box state is not in the plan hash: the hash was the same before the create and after it, so the approved apply command also works for a rerun.
- **Tests:** 3 new mocked tests in the "Dev Box state" describe (wait until provisioned, timeout without delete, failed provisioning), 11/11 passing. The reader cases in `bundle-tests-unrun.patch` were updated but are still unrun.
- **Live run: Passed**, all 16 checks, first try, 96 min. Run `20261207-102856-4b40`, plan hash `36250d78…`, evidence in the session's `devbox-evidence` folder. Times are since Apply started:

  | Step | Took | Result |
  |---|---|---|
  | Create (0 → 38.6 min) | 38.4 min | `Creating` 1 min, then `Provisioning`, then `Succeeded` |
  | Language pack (→ 59 min) | 20.5 min | After boot: nudge n1, then n2 at 3 min; installed from scratch in 16 min (10 status checks) |
  | Localization (→ 80 min) | 21 min | Group `NotStarted` after n1, so the **escalation restart ran live for the first time** at 8 min (restart 3.7 min, then n2); applied; planned restart; read-back after n1 and n2. ja-JP, Tokyo, for SYSTEM, the welcome screen and new users |
  | Prepare, .NET SDK (→ 82.5 min) | 2.5 min | 10.0.404 `installed` |
  | Visual Studio (→ 89 min) | 6.3 min | **New install through the run's task:** exit 0 in 304 s; 18.12.12412.261 complete, launchable, ManagedDesktop, en-US and ja-JP; 4 `dd_*` logs in `system\vs-logs`. IMDS and vsdrop attempts from the IntPreview update check were noise. IntPreview 18.15.12505.45 unchanged |
  | Stage, smoke (→ 92 min) | 3 min | Exit codes 0; headed Chromium; png, webm, trace |
  | Hot reload (→ 93 min) | 1 min | Ready 13.7 s; `HR_V2` 1 s after the edit from PID 11892 (`changes applied in 883ms`); 4 processes ended, port 5199 free |
  | Complete, fetch (3 chunks), verify (→ 96 min) | 3 min | Secret scan clean |

- **No bugs found** in this run; nothing was changed after the plan.
- **Still unproven:** a restart during the language pack or VS install; reset; a create in an unhealthy pool; the first sign-in in Japanese.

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
- A fresh **public** install as SYSTEM into a new path works. Trial 1a (2026-12-07): exit 0 in 231 s; the new instance builds code; IntPreview was untouched. See `test-plan-bundle-gaps.md`, "Trial 1a".

## Live resources

- **`akadevmon-spike-03`** (Dev Center project `VSVendors`, pool `VSVendors`, image `vs-vendors` 2026.1206.0, Windows 11 Enterprise 25H2, `general_i_16c64gb2048ssd_v2`; endpoint in `.agency/devbox.vsvendors.profile.json`). Created by the bundle run on 2026-12-07 (10:29Z). It is **Running**, and nobody has ever signed in to it.
  - Installed by the run: the ja-JP language pack; .NET SDK 10.0.404 (next to the image's 11.0.100); public VS Enterprise 18.12.1 at `C:\Program Files\Microsoft Visual Studio\18\Enterprise` (ManagedDesktop, en-US and ja-JP). The image's VS IntPreview 18.15.12505.45 is unchanged.
  - Localization is **ja-JP** (system locale, display language, formats, Tokyo Standard Time) for the machine, the welcome screen and new users. The next sign-in is the first one, which checks whether the UI is Japanese.
  - Leftovers: `C:\ProgramData\akadevmon\runs\`, `verify\` and `vs\runs\` for run `20261207-102856-4b40`, plus the language and VS installers' logs under `C:\ProgramData\akadevmon`. The `akadevmon-lang` and `akadevmon-vs` scheduled tasks unregister themselves once their status is read. The box has no probe leftovers.
  - **Billing:** the pool has `stopOnNoConnect` disabled and `stopOnDisconnect` at 60 min; active hours 8–22 America/Los_Angeles. Hibernate it when you're done: `az devcenter dev dev-box hibernate`.
  - The quota is full again (4 of 4 boxes: spike-03 plus the user's JulioDBBox, JulioAnotherBox and JulioDesk). **Never delete a box without asking.**
- `akadevmon-spike-02` was **deleted** on 2026-12-07 to free the slot. Its settings before the delete are in the session's `create-run\spike-02-before-delete.json`. Its Japanese first-sign-in check moves to spike-03.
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
- **`Get-InstalledLanguage` as SYSTEM** (Windows PowerShell 5.1) writes its whole list as one object. Unroll it (`| ForEach-Object { $_ }`) before reading `LanguageId`. After the restart, `Get-SystemPreferredUILanguage` reports `ja`, not `ja-JP`.
- **`vswhere -format json | ConvertFrom-Json`** has the same problem under 5.1: the instances arrive as one merged object. Unroll the array the same way.
- **Public VS 18** is `aka.ms/vs/18/stable` (`VisualStudio.18.Release`); `aka.ms/vs/18/release` doesn't exist. The bootstrapper's SHA-256 is the last segment of its download URL.
- **A registered internal channel** (the image's IntPreview) makes any installer run try IMDS, then vsdrop, then log "UI is required" during its update check. For a public install this is non-fatal noise.
- **`customization-task show-logs`** can return 204 No Content for a while after a group completes; retry it. Under Windows PowerShell 5.1 with `$ErrorActionPreference = 'Stop'`, az's stderr becomes a terminating error even with `2>$null`, so run polling calls with `Continue` (`Invoke-AzQuiet` in `Invoke-DcProbe.ps1`).
- **`dotnet watch`** writes its own messages to **stderr**; stdout carries the build and app logs. With SDK 10.0.404 a hot reload logs `C# and Razor changes applied in Nms`, not "Hot reload succeeded". Judge a hot reload by behavior (same PID and start time, new output), not by the log text.
- **Azure VM lead:** the VS installer tries a managed identity first. A VM managed identity with read access to the drop might allow an unattended internal install (Wave 3).

## Next steps

1. ~~Finish the work in progress above, then fix and add the Pester tests (mocked az; no live calls).~~ Done; see "Code state". ~~Prove it with a live System-only run.~~ Run 2 passed; see "Live System-only run". Pushed (`origin/main` `424541f`).
2. **VS without a sign-in.** ~~Trial 1a: public VS as SYSTEM~~ passed (see the Guard above). Internal VS (int.main) from an offline layout in Blob Storage (option A) waits for your decision on storage.
   - ~~Hot reload as SYSTEM~~ passed (2026-12-07): `dotnet watch` reloaded an edit into the running app with the same PID in 1 s. See `test-plan-bundle-gaps.md`, "Hot reload trial". IDE hot reload in VS needs a user session.
3. **Needs one connect to spike-03** (spike-02 was deleted).
   - First check that the first sign-in shows a Japanese UI.
   - Open the VS Installer and sign in there, then disconnect without signing out.
   - Then run the user-session tests: 0.1 resume and product run, 1.1 int.main install, 0.4 user part, 0.6 UI capture, 1.3.
4. ~~Write the bundle parser and schema~~ The runnable subset is done (see "Runnable bundle"), ~~including create~~ (see "Box creation"). Still to do:
   - Apply and run the skipped tests (`bundle-tests-unrun.patch`).
   - The rest of `akadevmon-bundle.example.md`: reset, internal VS (needs a layout or a sign-in), modifying an instance, `dotnet-test` and agent tests, repo sources, other `afterRun` actions.
   - What a restart does to a running language pack or VS install.
   - ~~A new VS install through the run's own task~~ passed on spike-03 (304 s).
5. Remaining waves:
   - 0.5 needs an Azure DevOps repo.
   - Wave 2 needs a free box slot; 2.1 (create from a pool, localized before the first sign-in) is done except the first sign-in check.
   - Wave 3 is the Azure VM path, including the managed-identity VS install test.

## Spike harness (`spike/`)

Run these from a host signed in to az. The scripts default to spike-02, `VSVendors` and the endpoint above.

- `Invoke-DcProbe.ps1 -Name <n> -ScriptPath <file> [-Replace @{...}] [-TimeoutSec N] [-MaxNudges N] [-Az <az.cmd>]` runs one script as a System customization task and returns `{Group, Status, Nudges, Lines}`. Print lines as `L00001: ...` to keep their order. It finds az on PATH, at user scope or at the MSI path. A group `NotStarted` for 3 min gets a nudge group (up to 2).
- `New-DetachedProbe.ps1` wraps a long script in a detached SYSTEM scheduled task (for work longer than a task allows). Poll it with `w0-jobstatus.ps1` (`__NAMES__`, `__TAIL__`).
- `Invoke-UserProbe.ps1` runs a script in the signed-in user's session through an interactive scheduled task. It needs a connected or disconnected user session.
- `w0-*.ps1` are the individual probes: inventory, SDK, language, localization, the VS modify and its revert, Playwright as SYSTEM, and auto-logon diagnostics. The `w0-pubvs*` files are trial 1a: `.inner` is the detached install, `-status` takes the vswhere and log snapshot, and `-use` runs the build check. `w0-hotreload.inner.ps1` is the hot reload trial (a detached `dotnet watch` run; placeholders `__SDK__`, `__PORT__`, `__FEED__`).
- `smoke-sys/` is the smoke project with the channel and headless switches and the feed-proxy `nuget.config`.
