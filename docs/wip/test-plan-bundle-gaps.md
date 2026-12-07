# Test plan: closing the bundle gaps

> **Status:** written 2026-12-06. This plan tests every gap in the appendix of [`akadevmon-bundle.example.md`](akadevmon-bundle.example.md) before we build the fix. Each test answers one yes/no question.
>
> - **Spikes:** run with the scripts in `docs/wip/spike/` (see `HANDOFF.md`).
> - **Product code:** the PR #2 coding session writes it, and only after the matching test passes.

## Constraints found today

- **The box quota is full:** VSVendors allows 4 boxes per user, and you have 4:
    - `JulioDBBox` (hibernated)
    - `JulioAnotherBox` (running)
    - `JulioDesk` (running)
    - `akadevmon-spike-01` (hibernated)

  **Any test that creates a box needs one of them deleted first.**
- **Every pool stops the box 60 minutes after you disconnect.** The box gets the scheduled action `idle-stopondisconnect` and hibernates.
    - A run longer than that window, such as a VS install of up to 95 minutes, may be cut off.
    - `az devcenter dev dev-box delay-action` exists and could push the stop back.
- **Pool images are rebuilt daily** (all published on 2026-12-06), so a new box gets a fresh image.
- **A box that restarts has no user session until you connect again.** No test can restart a box and continue unattended.
- **Copilot CLI ships `copilot-win32-arm64.zip`,** so ARM64 is possible. Latest is 1.0.121; the product pins 1.0.120 for x64.

## Overview

| # | Test | Box | Needs you | Unblocks bundle field |
|---|---|---|---|---|
| 0.1 | Resume from hibernation, then a full product run | spike | no | `machine`, `afterRun: hibernate` |
| 0.2 | Stop-on-disconnect timing and `delay-action` | spike | no | long runs (VS install) |
| 0.3 | Install a pinned .NET SDK machine-wide | spike | no | `sdks.dotnet` |
| 0.4 | Which language settings apply without a reconnect | spike | no | `windows.*` language fields |
| 0.5 | Clone from Azure Repos unattended | spike | repo choice | `test.source` (Dev Box) |
| 0.6 | Screenshots and UI automation while disconnected | spike | no | `kind: agent` |
| 1.1 | **Test A:** one manual VS Installer sign-in, then unattended int.main install | spike | **1 connect** | `visualStudio` install and update |
| 1.2 | VS language pack and Windows SDK component (modify) | spike | no, after 1.1 | `languagePacks`, `windowsSdk` |
| 1.3 | Japanese display language after one sign-out and sign-in | spike | **1 connect** | `displayLanguage` on an existing box |
| 2.1 | Create a new box from a pool, then first run | **new slot** | **1 connect** | `pool`, `createIfMissing` |
| 2.2 | Localize before the first sign-in | new box | (same connect) | `windows.*` on a new box |
| 2.3 | What the `*-languagepack` pools contain | new box | no | pool choice for localization |
| 2.4 | Windows 10 22H2 | new box | **1 connect** | `windows.version: 10` |
| 2.5 | ARM64 | new box | **1 connect** | `architecture: arm64` |
| 3.x | Azure VM path, first real run | Azure | subscription | `target: azureVm` |

## Wave 0: spike box, no connect (can start now)

> **Update, 2026-12-06 16:10 UTC:** you deleted `akadevmon-spike-01`. Wave 0 now runs on a new box, **`akadevmon-spike-02`** (pool `VSVendors`, en-US baseline), which the product itself creates with `createIfMissing: true`. That pulls test 2.1 forward. Plan hash `6b91c6f9…`; target IntPreview ≥ 18.15.12505.45.
>
> New order:
> 1. **Before your first connect (System only):** inventory, then test 0.3 (SDK), the System half of test 0.4 (`Install-Language ja-JP`, detached), and the timing in test 0.2.
> 2. **Your one connect:** sign in, open the VS Installer and sign in there (the seed for test 1.1), then disconnect without signing out.
> 3. **Then unattended:** a product run (tests 0.1 and 1.1 together; VS must update to the new IntPreview build), the user half of test 0.4, test 0.6 (twice: disconnected, then after `tscon`), and the user half of test 0.3.
>
> Probe scripts are in `docs/wip/spike/w0-*.ps1`, run through `Invoke-DcProbe.ps1` (System) and `Invoke-UserProbe.ps1` (your session through an interactive scheduled task).

### Wave 0 results on `akadevmon-spike-02` (live log)

| Item | Result | Evidence |
|---|---|---|
| 2.1 (pulled forward): `createIfMissing` creates the box | **Pass**, about 40 min (create 16:10Z, "Preparing the box" done about 16:50Z) | product run `20261206-161001-850f`, `wave0-create-apply.log` |
| First customization group on a fresh box | **Quirk:** the product's init group stayed `NotStarted` about 15 min, then started 20 s after a second group was queued. **Product gap:** `Invoke-DevBoxTaskGroup` treats `NotStarted` as plain waiting and would time out (exit 1). | group `akadevmon-20261206-161001-850f-init` |
| System tasks before anyone signs in | **Pass.** Groups run with no user session (console session 1 is `Conn` with no user). | `akadevmon-inventory-*` |
| Inventory | Win 11 Ent 25H2 10.0.26200.9974, en-US only, UTC; **VS IntPreview 18.15.12505.45 already installed** (target already met, so no install path exercised); .NET SDK 11.0.100; Edge 158; 16 CPU / 64 GB / 895 GB free | `akadevmon-inventory-*.log` |
| 0.3 System part: pinned SDK 10.0.404 | **Pass.** Download 6 s, SHA-512 ok, `/install /quiet` exit 0 in 49 s; 10.0.404 and 11.0.100 both listed; `global.json` selects 10.0.404, default stays 11.0.100. | `akadevmon-sdk-141456.log` |
| 0.4 System part: `Install-Language ja-JP` as SYSTEM | **Pass**, 878 s (14.6 min). ja-JP LpCab plus BasicTyping, Handwriting, Speech, TextToSpeech, OCR. No reboot pending afterwards. | `lang.txt` on the box |
| Auto-logon policy check (option B) | **No blocker found:** no logon banner, `scforceoption=0`, no excluded credential providers, no WHfB policy, `AutoAdminLogon` unset. **Watch:** MDM `MaxInactivityTimeDeviceLock=60` (locks after 60 min idle); MDM password rules (15+ chars, complexity) apply to local accounts. | `akadevmon-alcheck-141818.log` |
| `dev-box restart` | 3.6 to 4 min per call, one clean boot each time. **After every restart, the first group sits `NotStarted` again** until a second group is queued (3 of 3 times; the "nudge" released it within about 40 s). | `akadevmon-status-143844`, `nudge-144903` |
| **Option B: auto-logon of a local account** | **Fail, blocked by the Cloud PC logon screen.** 3 restarts: one-shot (`AutoLogonCount=1`), one-shot with `DevicePasswordLessBuildVersion=0`, and persistent with registry auditing. Every time, the console stayed at LogonUI with no 4624 or 4625 for the user. The registry audit shows **`LogonUI.exe` itself set `AutoAdminLogon` 1→0** 44 s after boot, so the credential was never submitted. The likely cause is the AVD `RdpCredentialProviderFilter` on the Cloud PC console (not proven). | `akadevmon-auditread-150754.log`, `aldiag*.log`, `boottl-145202.log` |
| Revert | Done: local user removed (it never signed in, so no profile), LSA secret deleted, `DevicePasswordLessBuildVersion` restored to 2, auditing off. | `alrevert-151147`, `auditoff-151230` |
| Your decision | **Option A: System-only.** Skip user-session tests for now. | |
| 0.2 `delay-action` on the scheduled stop | **Rejected by Dev Center:** `DevBoxActionPreferenceUpdateNotInAllowedTimeWindow` ("more than 24 hours away"). Skip or delay only works in the last 24 h. Pool facts: `stopOnDisconnect` 60 min, **`stopOnNoConnect` disabled** (a never-connected box runs until the active-hours stop, Mon–Fri 22:00 PT), hibernate supported. | host `az` output |
| A1: build on the pinned SDK as SYSTEM | **Pass** after a fix. nuget.org is **blocked** on the box network and on this host (TLS `HandshakeFailure`). The shipped smoke `nuget.config` (nuget.org only) fails with NU1301. It built in 22 s through `https://packagefeedproxy.microsoft.io/nuget/v3/index.json` (anonymous). `global.json` pinned 10.0.404; TFM net10.0. **Product gap:** the package feed must be configurable. | `syspw-*`, `builderr-*`, `syspw2` job log |
| A2: Playwright + Edge as SYSTEM | **Fail.** `msedge.exe` exits with code 1002 in under 1 s, headless and headed, with no stderr. Playwright's ffmpeg and winldd downloaded fine from `cdn.playwright.dev`. | `syspw2` job log |
| A3: VS `modify` as SYSTEM (`--add Windows11SDK.22621 --addProductLang ja-JP`) | **Fail, and it broke the instance.** Exit 1603 after 354 s. The installer tried a managed-identity token from IMDS (`169.254.169.254`, HTTP 400 on Cloud PC), then the internal package `Microsoft.VisualStudio.UIInternal.Resources` failed to download. Afterwards vswhere reports `isComplete=False`, `isLaunchable=False`. **Lead for Azure VM:** the VS installer tries managed identity, so a VM with an identity that can read the drop might install unattended. Logs are in `C:\Windows\SystemTemp` (SYSTEM's temp on 24H2+). | `sysvs` job log, `diag2-*` |
| A3 repair | **Pass.** `modify --remove Windows11SDK.22621 --removeProductLang ja-JP --quiet` exit 0 in 191 s; vswhere `isComplete=True`, `isLaunchable=True`. **Rule:** never run a SYSTEM `modify` on Dev Box without this revert. | `vsrevert` job log |
| A2b: Playwright's bundled Chromium as SYSTEM | **Pass.** `playwright install chromium` (159.0.8154.6) in 14 s from `cdn.playwright.dev`. Headless: 10 s, HTTP 200, PNG 35 KB, trace 166 KB, video 350 KB. **Headed in session 0:** 4.3 s, PNG 36 KB, video 358 KB. **Product direction:** System-only mode uses bundled Chromium (`AKADEVMON_CHANNEL=chromium`), not the `msedge` channel. | `syspw3` job log |
| A2c: Edge as a temporary local admin (password-logon scheduled task) | **Fail.** The inner task stayed `Queued` for 20 min and never ran. Cleaned up (user removed, no profile). **Side effect:** during that window, customization groups stuck `NotStarted`, and a nudge did **not** release them; a `dev-box restart` did. Avoid this approach. | `pwuser2` job log, `pwudiag-*`, `pwuclean-*` |
| Machine-level ja-JP before the first sign-in (part of 0.4 and 2.2) | **Pass (System view).** Applied as SYSTEM: system locale, preferred UI language, time zone Tokyo, `Copy-UserInternationalSettingsToSystem`, Default user hive (LocaleName, PreferredUILanguages, Geo 122, keyboard 0411). After restart: `Get-WinSystemLocale`=ja-JP, system culture ja-JP, preferred UI ja, `.DEFAULT` and Default user ja-JP, no reboot pending. **Not yet proven:** that the first sign-in lands in a Japanese UI (needs a connect). Originals saved in `C:\ProgramData\akadevmon\probe\locmachine-orig.json` for revert. **Reverted** at your request (revert mode plus restart): after reboot, everything is back to en-US, UTC, Geo 244, keyboard 0409. `PreferredUILanguages` now reads en-US instead of empty, which behaves the same. The ja-JP language pack stays installed. Note: SYSTEM's UI-language change only lands at the next boot (pending value). | `locapply-174312`, `locverify-175118`, `locrevert-*`, `locverify2-*` |
| `NotStarted` after the localization restart | **Quirk, not locale breakage.** After the first restart, the verify group plus a nudge stayed `NotStarted` for 20+ min. A **second** restart released both within 90 s. **Product gap:** `Invoke-DevBoxTaskGroup` needs nudge → restart → nudge escalation for `NotStarted`. | groups `locverify-175118`, `nudge3-175234` |

### Trial 1a: public VS as SYSTEM on `akadevmon-spike-02` (2026-12-07)

**Result: Pass.** Public Visual Studio 18 installed as SYSTEM, from a customization task, with nobody signed in. It exited 0 in 231 s. The new instance is complete and launchable, and it builds and runs code. The image's IntPreview instance is unchanged.

| Item | Result | Evidence |
|---|---|---|
| Channel | Public VS 18 is `aka.ms/vs/18/stable` (`VisualStudio.18.Release`). `aka.ms/vs/18/release` doesn't exist. | host |
| Bootstrapper | `vs_Enterprise.exe` 18.12.12412.261 (manifest `18.12.1+12412.261`), 5,997,192 bytes, SHA-256 `02dd8c91d30c1802167c2b2261a168c32f2cf6b3fc349ad94de6790b5657e5b9`, which is also the last segment of its download URL. Authenticode Valid on the host and again on the box: signer `CN=Microsoft Corporation`, issuer `Microsoft Code Signing PCA 2024`. | host, `log.txt` |
| Staging | Not through the task command (6 MB is far over the ~7,500-character limit). As in the SDK step, the host pins the URL and hash. The box downloads the file (under 1 s) and checks the hash and signature again. | `log.txt` |
| Before | One instance: IntPreview 18.15.12505.45, complete, launchable, 9 workloads, en-US. Installer 4.15.4.51882. 885.9 GB free. No user session. | `akadevmon-pubvs-before-215024` |
| Install | A detached SYSTEM scheduled task, `akadevmon-probe-pubvs`. Its customization group took 56 s and needed no nudge. Arguments: `--installPath "C:\Program Files\Microsoft Visual Studio\18\Enterprise" --add Microsoft.VisualStudio.Workload.ManagedDesktop --addProductLang en-US --addProductLang ja-JP --quiet --wait --norestart`, with `VS_INSTALLER_AUTH` unset. **Exit 0 in 231 s** (00:52:39 to 00:56:30Z). The whole task, including the log scan and vswhere, took 4 min 42 s. | `akadevmon-pubvs-start-215211`, `log.txt` |
| Auth attempts | **Non-fatal, and only for the image's internal channel.** The update check for the registered `VisualStudio.18.IntPreview` channel did three things: tried a managed-identity token through IMDS (`[Managed Identity] Authentication unavailable`), fell back to the vsdrop client ID, then logged `UI is required to authenticate` and `Failed checking for product updates` (`aka.ms/vs/18/intpreview/channel`). Every IMDS, vsdrop and auth-failure hit (84, 6 and 4 lines) is in `dd_installer_*` or `dd_BackgroundDownload_*` (`_result_UpdateCheckOnlyFailure`). The setup, elevated and 480+ package logs have none. `Unable to download the channel manifest` never appeared. No retry with `VS_INSTALLER_AUTH=disable` was needed. | `dd-logs.zip` (1.8 MB) in the probe folder on the box |
| Other installer activity | The only `setup.exe` runs were for the new install: the install itself (`/finalizeInstall install`, operation `Install`), its elevated helper, and its finalize step at 00:56:26Z. Nothing modified or updated IntPreview, and the installer stayed at 4.15.4.51882. The elevated helper ran with `--locale ja-JP`, following the machine's ja-JP locale. | `akadevmon-pubvs-after-220119` |
| After | Two instances. **New:** `…\18\Enterprise`, `VisualStudio.18.Release` 18.12.12412.261 (18.12.1). It is complete and launchable, needs no reboot, has the ManagedDesktop and CoreEditor workloads, and has en-US and ja-JP. **IntPreview:** 18.15.12505.45, complete, launchable, the same 9 workloads, en-US. It is unchanged. Disk: 880.1 GB free (about 5.8 GB used). | `akadevmon-pubvs-after-220119` |
| Usable | **Pass.** As SYSTEM, the new instance's MSBuild 18.12.3.55912 and its own Roslyn `csc.exe` built a .NET Framework 4.8.1 console app in 1 s. The app ran and printed `AKADEVMON_PUBVS_OK`. | `akadevmon-pubvs-use-220336` |
| Harness | `Invoke-DcProbe.ps1` now finds az at user scope and nudges groups that are `NotStarted` for 3 min. No nudge was needed in this trial. Under Windows PowerShell 5.1, `ConvertFrom-Json` emits vswhere's array as one object, so the first result line was a false `FAIL`. The scripts now unroll the array. | |

**Verdict:** public VS installs unattended on Dev Box as SYSTEM, as a new side-by-side instance, with no sign-in. The HANDOFF guard still holds for internal channels: anything that needs internal packages (A3) needs auth that Dev Box lacks. For the product:
- Pin the bootstrapper on the host (URL, SHA-256, Microsoft signature), then download it and verify it again on the box.
- Install into a new path, and refuse a path that's in use. Never `modify` or update an image's internal instance.
- Run the install detached (a scheduled task) and poll it. One workload took 231 s; larger workload sets may not fit in one task.
- Expect auth noise from registered internal channels, and don't treat it as a failure. Judge success by the exit code (0 or 3010) and vswhere (`isComplete`, `isLaunchable`, the required workloads).

To rerun it, use a host signed in to az, in a folder outside the repo (probe logs aren't ignored), with copies of the `spike/` scripts:

```powershell
$vs = 'C:\Program Files\Microsoft Visual Studio\18\Enterprise'
.\New-DetachedProbe.ps1 -Name pubvs -InnerPath .\w0-pubvs.inner.ps1 -OutPath .\gen-pubvs.ps1 -Replace @{
  '__URL__' = '<pinned bootstrapper URL>'; '__SHA256__' = '<sha256>'; '__PATH__' = $vs
  '__WORKLOAD__' = 'Microsoft.VisualStudio.Workload.ManagedDesktop'; '__LANGS__' = 'en-US,ja-JP'; '__AUTH__' = '' }
.\Invoke-DcProbe.ps1 -Name pubvs-start -ScriptPath .\gen-pubvs.ps1
.\Invoke-DcProbe.ps1 -Name pubvs-after -ScriptPath .\w0-pubvs-status.ps1      # repeat until log.txt ends with DONE
.\Invoke-DcProbe.ps1 -Name pubvs-use -ScriptPath .\w0-pubvs-use.ps1 -Replace @{ '__PATH__' = $vs }
```

### Hot reload trial: `dotnet watch` as SYSTEM on `akadevmon-spike-02` (2026-12-07)

**Result: Pass.** As SYSTEM, with nobody signed in, `dotnet watch` (SDK 10.0.404) hot-reloaded a source edit into a running ASP.NET Core app. The page changed from `HR_V1` to `HR_V2` 1 s after the edit. The app process (PID and start time) stayed the same, and there was no rebuild or restart. Neither VS instance was touched.

| Item | Result | Evidence |
|---|---|---|
| Scope | **`dotnet watch` only.** Hot reload from the VS IDE needs `devenv` in a user session, so it can't run unattended and wasn't tested. | |
| App | A minimal `net10.0` web app (`Microsoft.NET.Sdk.Web`). `global.json` pins 10.0.404 with `rollForward: disable`. `nuget.config` has `<clear/>` plus the feed proxy only. `GET /` returns `"{Marker.Value()} pid={ProcessId} started={utc}"`, where `Marker.cs` is `static class Marker { public static string Value() => "HR_V1"; }`. | `probe\hotreload\app` |
| Start | A detached SYSTEM scheduled task, `akadevmon-probe-hotreload`, started from one customization group (`akadevmon-hr-start-223401`, 60 s, no nudge). It runs `dotnet watch --non-interactive --no-launch-profile`, with `DOTNET_CLI_UI_LANGUAGE=en`, `DOTNET_WATCH_SUPPRESS_EMOJIS=1`, `DOTNET_WATCH_SUPPRESS_LAUNCH_BROWSER=1` and `ASPNETCORE_URLS=http://127.0.0.1:5199`. Stdout and stderr go to files. The machine culture stays ja-JP; only the CLI messages are English. | `log.txt` |
| Before | Ready in **13.5 s**: restore (97 ms, feed proxy) plus build (6.2 s) plus start. The page showed `HR_V1 pid=10732 started=…01:34:35.50Z`. The process tree was `dotnet.exe 11436` (watch) → `dotnet.exe 3804` → `dotnet.exe 11176` → `hr.exe 10732` (the app). | `log.txt` |
| Edit | `Marker.cs` was changed to `HR_V2` at 01:34:39.684Z, with nothing restarted. | `log.txt` |
| After | **`HR_V2` 1 s later, from the same PID 10732, with the same `started` and the same OS process start time.** Watch stderr showed `File updated: .\Marker.cs` and **`C# and Razor changes applied in 866ms.`** There were no restart, build, rude-edit or "Unable to apply" lines. | `log.txt`, `watch.err.txt` |
| Screenshots | Optional, and both taken. Bundled Chromium (`chromium-1255`, installed as SYSTEM by run 2 under the system profile's `ms-playwright`) ran headless as SYSTEM. `v1.png` shows `HR_V1 pid=10732 …` and `v2.png` shows `HR_V2 pid=10732 …`, with the same start time. Each is about 4.8 KB, and each took 1–3 s. | `probe\hotreload\v1.png`, `v2.png` |
| Cleanup | `taskkill /T /F` on the watch PID ended all 4 processes. Afterwards nothing in the tree was alive, port 5199 wasn't listening, and no `dotnet`, `VBCSCompiler`, `MSBuild` or `hr` process was left. A later check confirmed it: the task was `Ready` with last result 0, and there was no `hr.exe`, nothing on 5199, no `explorer.exe`, and no user logon. | `akadevmon-hr-status-223633`, `akadevmon-hr-fetch-223738` |
| Times | Ready 13.5 s, reload 1 s, task total **26 s**. The host dry run had the same result (ready 10.9 s, reload 1.6 s). | |
| Harness | **`dotnet watch` writes its own messages to stderr**, not stdout (stdout carries the build and app logs). The success line for 10.0.404 is `changes applied in Nms`, not "Hot reload succeeded". A fix in `Invoke-DcProbe.ps1`: under Windows PowerShell 5.1 with `$ErrorActionPreference = 'Stop'`, the `2>$null` on the `show-logs` call still turned az's `No Content` stderr into a terminating error, so the first status poll died instead of retrying. The polling calls now run through `Invoke-AzQuiet`, which uses `Continue`. | |

**Verdict:** a hot reload test kind is feasible for the bundle, unattended and as SYSTEM. For the product:
- Judge it by behavior: the marker changes, the PID and start time stay the same, and there's no restart. The log text varies by SDK version, so use it only as supporting evidence.
- Use `--non-interactive`, set `DOTNET_CLI_UI_LANGUAGE=en` on localized boxes, read stderr for watch messages, and bind to loopback.
- Run it in a detached task and kill the whole tree (`taskkill /T`), then check that the port is free and nothing is left over.
- Only a method-body edit was tested. Rude edits weren't tried; per the `dotnet watch` docs, `--non-interactive` restarts the app on a rude edit, so a test must treat a PID change as "restarted", not "reloaded". Razor and CSS edits weren't tried either.
- IDE hot reload in VS remains a user-session test.

To rerun it from the same kind of host folder:

```powershell
.\New-DetachedProbe.ps1 -Name hotreload -InnerPath .\w0-hotreload.inner.ps1 -OutPath .\gen-hotreload.ps1 -Replace @{
  '__SDK__' = '10.0.404'; '__PORT__' = '5199'; '__FEED__' = 'https://packagefeedproxy.microsoft.io/nuget/v3/index.json' }
.\Invoke-DcProbe.ps1 -Name hr-start -ScriptPath .\gen-hotreload.ps1
.\Invoke-DcProbe.ps1 -Name hr-status -ScriptPath .\w0-jobstatus.ps1 -Replace @{ '__NAMES__' = 'hotreload'; '__TAIL__' = '200' }   # until DONE
```

### Runnable bundle run on `akadevmon-spike-02` (2026-12-07)

**Result: Pass**, all 16 checks in 962 s. The run used `.agency/bundles/spike-02-ja-vs18.md` (since renamed `spike-03-ja-vs18.md`) through `scripts/Invoke-DevBoxRun.ps1 -Bundle`: Plan (6–9 s), then Apply with the plan hash, with nobody signed in. It is the user's runnable path for the items proven above.

| Item | Result |
|---|---|
| Windows | The language pack was already there (58 s). The localization was applied, the box restarted, and the next group needed two nudges (n1 right after the boot, n2 3 minutes later), with no escalation restart. The read-back showed ja-JP and Tokyo Standard Time for SYSTEM, the welcome screen and new users, 544 s after the start. |
| .NET SDK | 10.0.404 `present` (34 s). |
| Visual Studio | `present` (50 s): the instance from trial 1a (18.12.1, ManagedDesktop, en-US and ja-JP, complete and launchable) was kept, not updated. IntPreview 18.15.12505.45 was unchanged (`visual-studio-others`). |
| Smoke | Headed bundled Chromium as SYSTEM, build, install and test exit 0 (71 s). |
| Hot reload | Ready 14.5 s; `HR_V1` → `HR_V2` 2.1 s after the edit in the same process (PID 10768), `C# and Razor changes applied in 2050ms`; 4 processes ended, port 5199 free (68 s). |
| Evidence | 16/16 checks: facts, smoke, visual-studio, -components, -install, -languages, -others, dotnet-sdk, windows-locale, hot-reload, hot-reload-cleanup, the 4 Playwright checks, secret-scan. |
| Bug | The first Apply failed at staging: the VS step had written `vs-install.json` into `verify\<run>`, which the staging script treats as a started run. Fixed by keeping VS results in `vs\runs\<run>` until Complete copies them; the second Apply passed. |
| Not exercised | A new VS install through the run's own task, because the instance was already there. (Done since; see the next section.) |

### Create bundle run: new box `akadevmon-spike-03` (2026-12-07)

**Result: Pass**, all 16 checks in 96 min, first try, with nobody signed in. `akadevmon-spike-02` was deleted first (275 s) to free the quota slot. Then `.agency/bundles/spike-03-ja-vs18.md` (`createIfMissing: true`, pool `VSVendors`) ran Plan (14 s), then Apply with the plan hash. This answers 2.1's questions "Does `createIfMissing` work live?" and "How long does a box take to create?", except the first sign-in.

| Item | Time since Apply | Took | Result |
|---|---|---|---|
| Create | 38.6 min | 38.4 min | `create --no-wait`; `Creating` for 1 min, then `Provisioning`, then `Succeeded` |
| Language pack | 59 min | 20.5 min | The first group after the boot needed nudges n1 and n2. `Install-Language ja-JP` ran from scratch in 16 min (10 status checks) |
| Localization | 80 min | 21 min | The group stayed `NotStarted` after n1; at 8 min the run restarted the box (**first live escalation restart**, 3.7 min), queued n2, and the group ran. Then the planned restart; the read-back needed n1 and n2. ja-JP, Tokyo, for SYSTEM, the welcome screen and new users |
| .NET SDK | 82.5 min | 2.5 min (with prepare) | 10.0.404 `installed` |
| Visual Studio | 89 min | 6.3 min | **New install through the run's task:** `started`, `running`, `done`; exit 0 in 304 s. 18.12.12412.261 complete, launchable, ManagedDesktop, en-US and ja-JP. Log matches: IMDS 30, vsdrop 3, auth failures 2 (the IntPreview update check; no effect), channel manifest 0. 4 `dd_*` logs copied to `system\vs-logs`. IntPreview 18.15.12505.45 unchanged |
| Smoke | 92 min | 3 min (with staging) | Build, Chromium install and smoke exit 0; headed; png, webm, trace |
| Hot reload | 93 min | 1 min | Ready 13.7 s; `HR_V2` 1 s after the edit in the same process (PID 11892), `changes applied in 883ms`; 4 processes ended, port 5199 free |
| Evidence | 96 min | 3 min | 16/16 checks, secret scan clean |

- **Re-plan after the create:** the plan hash was unchanged (`36250d78…`) and the plan reported the box `Running`, so the same approved apply command would adopt the box on a rerun.
- **Bugs:** none found.
- **Still unproven:** a restart during the language pack or VS install; reset; a create in an unhealthy pool; that the first sign-in shows Japanese.

The text below still describes the original plan on `akadevmon-spike-01`.

### 0.1 Resume from hibernation, then a full product run

- **Question:** after a resume from hibernation, does the interactive task still find your session?
- **How:** run the product's `scripts/Invoke-DevBoxRun.ps1` as it is, in the child's worktree.
- **Pass:** exit 0 and all 12 checks, the same as run 2.
- **Cost:** about 12 minutes and about 3 AI credits.

### 0.2 Stop-on-disconnect timing and `delay-action`

- **Question:** how long does a resumed box keep running with nobody connected, and does `delay-action` extend that?
- **How:**
  1. After 0.1, poll `dev-box show-action --action-name idle-stopondisconnect` and record the scheduled time.
  2. Run `delay-action --delay-time 02:00` and check that the scheduled time moved.
  3. Record when the box actually hibernates.
- **Pass:** we know the window, and the delay moves it. If the delay doesn't move it, VS installs must fit inside 60 minutes, or the pool policy has to change.
- **Cost:** about 2 hours of wall clock, mostly idle billing.

### 0.3 Install a pinned .NET SDK machine-wide

- **Question:** can a System task install an exact .NET SDK, hash-checked, without breaking the image's SDK 11.0.100?
- **How:**
  1. On the host, resolve `10.0` `latest` from `releases.json`, including the SHA-512.
  2. A System task downloads `dotnet-sdk-<v>-win-x64.exe`, checks the hash, and runs it with `/install /quiet /norestart`.
  3. In your session, the task captures `dotnet --list-sdks`.
  4. Build the smoke project once with a `global.json` pinned to that version.
- **Pass:** both SDKs are listed, and the pinned build succeeds.
- **Cost:** about 5 minutes. It is reversible with `/uninstall`.

### 0.4 Which language settings apply without a reconnect

- **Question:** which language settings can we apply on an existing box without a restart or sign-out?
- **How:**
  1. A System task runs `Install-Language ja-JP` and `Set-TimeZone`, and captures `Get-InstalledLanguage`.
  2. A task in your session runs `Set-Culture ja-JP`, `Set-WinHomeLocation` and `Set-WinUILanguageOverride ja-JP`.
  3. A new process in your session reports `Get-Culture`, `Get-UICulture` and `Get-TimeZone`.
  4. Revert at the end.
- **Expected:** the regional format and time zone work immediately. The display language needs sign-out and sign-in (test 1.3). The system locale needs a restart (wave 2 only).
- **Watch:** whether `Install-Language` can download as SYSTEM on this corporate image.
- **Cost:** about 10 minutes.

### 0.5 Clone from Azure Repos unattended

- **Question:** can your session on the box get an Azure DevOps token without a prompt and clone a pinned commit?
- **How:**
  1. In your session, run `az account get-access-token --resource 499b84ac-1321-427f-aa17-267ca6975798`. This is the same silent sign-in path that already worked for vsdrop.
  2. Run `git -c http.extraHeader="Authorization: Bearer …" clone`, then check out the commit.
  3. Never print the token.
- **Pass:** the commit is checked out, and the token doesn't appear in any log.
- **Needs you:** an Azure Repos repo and test project. Any readable repo works for the clone; T1 in the bundle needs a real Playwright .NET test project.
- **Cost:** about 5 minutes.

### 0.6 Screenshots and UI automation while disconnected

- **Question:** can a script in a *disconnected* session take non-black screenshots of Visual Studio and click through it?
  - Playwright worked because the browser renders its own screenshots.
  - Desktop capture in a disconnected session is often black or fails. This is a hypothesis to test.
- **How:** launch `devenv` in your session, then try each of these:
  - (a) `Graphics.CopyFromScreen`.
  - (b) `PrintWindow` with `PW_RENDERFULLCONTENT`.
  - (c) UI Automation, selecting elements by `AutomationId` rather than localized names, to invoke "Create a new project".
  - (d) Steps (a) to (c) again after a System task moves your session to the console with `tscon <id> /dest:console`.
- **Pass:** non-black PNGs and a working click, with or without `tscon`. That gives the recipe for the `agent` test kind.
- **Watch:** VS first-launch dialogs (sign-in, theme) block automation. We need a way to skip them.
- **Cost:** about 15 minutes.

## Wave 1: one connect from you on the spike box

These tests can share one session. Do test 1.1, then test 1.3, and stay connected only a few minutes.

### 1.1 Test A: seed the VS Installer sign-in, then an unattended int.main install

- **Question:** after one manual sign-in to the VS Installer, does the elevated helper install and update int.main without a prompt?
- **Your part:** connect, open the VS Installer, sign in when it asks, then disconnect.
- **Then, unattended:** a product run with `channel: int.main` and `minimumVersion: latest`. The box only has IntPreview, so this is an `install`.
- **Pass:** vswhere shows int.main at or above the host-resolved version, `isComplete` and `isLaunchable`, and no manifest-download error.
- **Follow-up:**
  - Repeat a few days later to see how long the cached sign-in lasts.
  - Repeat after a hibernate and resume.
- **If it fails:** path B (Azure Pipelines service connection) or path C (ask the VS Installer team).
- **Cost:** about 60 to 90 minutes for the install, and 1 of 2 VS attempts. Needs test 0.2's `delay-action` result first.

### 1.2 VS language pack and Windows SDK component

- **Question:** does a `modify` with `--addProductLang ja-JP` and `Microsoft.VisualStudio.Component.Windows11SDK.26100` work through the helper?
- **How:** a one-time helper change in the spike scripts; the product changes come later.
- **Pass:** vswhere lists both, and VS starts in Japanese when its language setting is ja-JP.
- **Cost:** about 20 minutes.

### 1.3 Japanese display language after one sign-out and sign-in

- **Question:** after test 0.4 sets `Set-WinUILanguageOverride ja-JP`, do one sign-out and sign-in make the session Japanese for unattended runs?
- **Your part:** in the same connect as test 1.1, sign out and sign back in, then disconnect.
- **Then, unattended:** check `Get-UICulture`, and take a screenshot of the VS start window using the method from test 0.6.
- **Revert afterwards:** set the override back to `en-US`; it needs another sign-out.

## Wave 2: needs a free box slot

**Before Wave 2, you decide which box to delete.** For example, delete `akadevmon-spike-01` after Wave 1, or `JulioDBBox`. Each wave 2 test uses the slot in turn, and each new box needs your first connect.

### 2.1 and 2.2 New box from a pool, localized before the first sign-in

- **Questions:**
  - Does `createIfMissing` work live?
  - How long does a box take to create?
  - If we localize before your first sign-in, is your profile Japanese from the start?
- **How:**
  1. Create the box in pool `cti-win11-25H2` with `createIfMissing: true`.
  2. Before you connect, a System task runs `Install-Language ja-JP -CopyToSettings`, `Set-WinSystemLocale ja-JP` and `Set-TimeZone`, then restarts the box.
  3. You connect once.
  4. An unattended run with the bundle in `akadevmon-bundle.example.md` (T1 and T2 are trimmed to what wave 0 proved).
- **Pass:**
  - The OS facts match the bundle: 25H2, ja-JP UI, culture, locale and time zone.
  - The run reaches its tests.
- **Cost:** box creation time, which we will measure; plus about 30 minutes.

### 2.3 What the `*-languagepack` pools contain

- **Question:** do these pools already include languages, so we can skip `Install-Language`?
- **How:** on a new box from `cti-win11-languagepack`, before the first connect, a System task captures `Get-InstalledLanguage`, `Get-WinSystemLocale` and `vswhere`.
- **Shortcut:** the pool owner (CTI team) may simply tell us.

### 2.4 Windows 10 22H2 and 2.5 ARM64

- **2.4:** on a `cti-win10` box, check `Install-Language` on Windows 10, plus Copilot CLI and headed Playwright under PowerShell 5.1.
- **2.5:** on `cti-win11-26H2-intpreview-arm64`, check the arm64 Copilot CLI zip, Playwright with Edge on arm64, and VS 18 on arm64. The product needs the Copilot CLI pin to depend on the architecture.
- **Priority:** lower. Run these only if you need those targets.

## Wave 3: Azure VM (deferred)

The VM path in PR #2 has never run on a real VM. It needs a subscription, resource group and network, and it has the corporate certificate problems that Dev Box avoids. **I suggest deferring it** until the Dev Box bundle works end to end.

## Build work after each test (PR #2 session)

| After test | Build |
|---|---|
| none (start now) | Bundle parser: Markdown blocks to JSON, `bundle.schema.json`, compiled to the existing Dev Box config and HANDOFF. Pester tests. |
| 0.1, 0.2 | `afterRun`; `delay-action` during long runs. |
| 0.3 | SDK step and its check. |
| 0.4, 1.3, 2.2 | Localization step: before first sign-in on a new box, or flagged as "needs reconnect" on an existing one. |
| 0.5 | Azure Repos test source on Dev Box (`kind: dotnet-test`). |
| 0.6 | `kind: agent`: steps go into the HANDOFF, the host checks `expect`, plus the UI capture recipe. |
| 1.1, 1.2 | Unattended VS install, `languagePacks` and `windowsSdk`. |
| 2.5 | Copilot CLI pin that depends on the architecture. |

## Decisions needed from you

1. **Start Wave 0 now?** Tests 0.1 to 0.4 and 0.6 need nothing from you. Together they are about 6 customization-task rounds plus 1 product run.
2. **Which Azure Repos repo and Playwright test project** to use for test 0.5 and the bundle's T1.
3. **When you can connect for about 10 minutes** for Wave 1 (tests 1.1 and 1.3).
4. **Which box to free** for Wave 2.
5. **Defer the Azure VM path?** I recommend yes.
