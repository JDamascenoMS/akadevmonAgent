# Plan: Internal VS builds + headed Playwright on the akadevmonAgent VM

Repository: `JDamascenoMS/akadevmonAgent` (commit `0662319`). Plan only — no code changed.

> **Status 2026-12-04:** Phases 0–4 (VM path) implemented in [PR #2](https://github.com/JDamascenoMS/akadevmonAgent/pull/2). Phase 0 correction: az *does* expand `@file`, so the password/script transport was fine. Direction changed: **target Microsoft Dev Box first** (revision below). The VM-path sections after it are kept for reference.
>
> **Status 2026-12-04 (later):** The **automated on-box Copilot handoff works end to end** (run `20261204-171819`): host starts the box, bootstraps it, launches Copilot CLI unattended under the user's identity in a disconnected session, and pulls verified evidence back. Headed Playwright passes while disconnected. **Unattended int.main VS install is still blocked** by installer auth when elevated. The Dev Box target is being added to PR #2.

## Revision 2026-12-04 — Dev Box first

Sources: Dev Box customizations concept + user customizations docs, `az devcenter dev dev-box` reference, REST `Dev Boxes - Create Customization Group` (api-version 2025-02-01).

### What Dev Box changes

| Area | VM path (PR #2) | Dev Box path |
|---|---|---|
| Create machine | `az vm create` in our subnet, bootstrap admin password, NIC/no public IP | `az devcenter dev dev-box create --project --pool --name` as a Dev Box User. No VNet, NSG, password, or managed identity handling |
| Entra sign-in, RBAC | AADLoginForWindows + role assignments | Built in: the dev box is yours, Entra/Intune joined by the pool |
| Certificates, device compliance | Our problem | Handled by the corp image / Intune (per user) |
| Auto shutdown | DevTestLab schedule | Pool stop/hibernate schedule; `set-active-hours`, `delay-action` |
| Clean baseline | Recreate VM | `capture-snapshot` / `restore-snapshot` |
| Run scripts remotely | Managed Run Command (SYSTEM only) | **Customization groups**: `PUT {endpoint}/projects/{p}/users/me/devboxes/{name}/customizationGroups/{group}` with `tasks[]`, each `runAs: System` or `User`; poll status; per-task `logUri` |
| Signed-in desktop | Auto-logon local test user (LSA secret) | **Drop.** `runAs: User` tasks run in *your* session (status `WaitingForUserSession` until you connect) |
| Headed Playwright | Interactive scheduled task as test user | `runAs: User` task in your session |
| Internal VS download | Host token → Run Command protected parameter → SYSTEM | Prefer your own SSO on the corp device in a **User** task (download / `--layout`), then a **System** task installs from the layout (`--noWeb`). Do **not** pass tokens as task parameters: they are not secret (returned by GET, may appear in logs) |
| Test repo | ADO items zip with token header | `~/gitclone` or a User task using your SSO (Git Credential Manager) |
| Evidence | UAMI via IMDS → Blob | No managed identity for us. Host creates a short-lived, write-only **user-delegation SAS** for one blob prefix (`az storage blob generate-sas --as-user --auth-mode login`) and passes it to the User task; or OneDrive; text summary via `logUri` |

### Constraints to design around

1. **Task permissions.** Standard dev box users cannot run built-in `~/powershell`/`~/winget` in **System** context. System tasks (VS install) need either (a) custom tasks preapproved in a **catalog attached to the project** (project admin), or (b) you being **local admin** on the dev box. Otherwise elevation becomes `WaitingForUserInputUac`.
2. **User tasks need you connected.** Headed browsers in a disconnected or minimized Windows App/RDP session may not render (black screenshots, input failures). Spike: keep the session open vs. disconnected vs. minimized.
3. **Our hash-pinned scripts** become catalog tasks pinned to a commit, or inline `~/powershell` commands (if allowed). The plan hash must then cover task names + parameters + catalog commit.
4. Data-plane token scope `https://devcenter.azure.com/.default`; `az devcenter` is an extension (auto-installs).
5. Dev box creation is slow; prefer **reuse + snapshot restore** over create-per-run.

### Reuse from PR #2

- Keep: plan/approval-hash model, schema-driven config, aka.ms → vsdrop resolution with SHA-256 pinning, `Get-InternalVisualStudioBuild.ps1`, `Install-DeveloperToolchain.ps1`, `Invoke-PlaywrightTestRun.ps1` (as task bodies), host-side evidence validation, Pester suite.
- Inactive for Dev Box: VM create, AADLogin, role assignments, DevTestLab schedule, `Enable-InteractiveTestSession.ps1`, Run Command transport, IMDS upload.
- Proposed shape: `target: "devbox" | "vm"` in config; Dev Box provider added beside the VM provider rather than replacing it.

### Dev Box phases

- **D0 — Discover:** which dev center / project / pool; user customizations enabled?; attached catalog tasks; are you local admin; is VS (which channel) already on the image?
- **D1 — Spike on your dev box (manual, no automation):** User-task download of the int.main bootstrapper via SSO; `--layout` without admin; System-task install from layout; headed Playwright as a User task connected vs. disconnected; SAS upload.
- **D2 — Implement** the Dev Box provider: create/reuse/snapshot, customization-group runner with status polling and log collection, install + test-run flows, evidence via SAS.
- **D3 — Tests and docs**, then a PR stacked on or after PR #2.

### Decisions (Dev Box) — 2026-12-04

1. **Existing corporate project/pool**; user is a Dev Box User only → no catalog of our own. Use built-in `~/powershell` / `~/winget` / `~/gitclone` tasks plus whatever the corp catalog already offers.
2. **User is local admin** on the dev boxes.
3. **Fresh dev box per run** (create → customize → test → collect evidence → delete). No snapshot reuse.
4. **Keep both targets**: `target: "vm" | "devbox"`; the VM path from PR #2 stays.

### Consequences of these decisions

- **Elevation (VS install, Preinstall):** Dev Box Users can't run built-in tasks as `System`. Being local admin means a `User` task *can* elevate, but under UAC it pauses at `WaitingForUserInputUac` until you click Yes in the session. Spike options, in order: (a) a corp-catalog task already installs VS or runs elevated; (b) UAC approval once per run; (c) an elevated helper registered during the first approved prompt (scheduled task as SYSTEM) that runs the rest unattended.
- **First sign-in gate:** On a fresh box, `User` tasks stay `WaitingForUserSession` until you connect once (Windows App/RDP). Each run therefore has a manual step: connect, then the tool continues. Headed Playwright also needs that session open (not minimized), so this is a spike item.
- **Run duration:** create (~tens of minutes) + VS layout/install + tests per run. Use `--no-wait` plus polling, and `schedule-delete` as a safety net so a failed run doesn't leave a box running.
- **Plan hash** covers: endpoint, project, pool, box name, the tasks array (names, parameters, runAs, timeouts), pinned script SHA-256 for inline `~/powershell` bodies, VS bootstrapper/channel/Preinstall SHA-256, test repo commit.
- **Cost/quotas:** corp pool limits on dev boxes per user apply; the tool must check the count before creating.

### Dev Box MCP Server (`@microsoft/devbox-mcp`, MIT, Node 18+, npx)

- Tools: dev box CRUD, projects, pools, start/stop/restart/repair, `getRemoteConnection`, schedules (delay/skip), customization task definitions, **validate tasks**, **create/get customization groups**, **Run Tasks On Dev Box**, **task logs**, operation status. Auth: DefaultAzureCredential chain → Azure CLI → WAM.
- Same Dev Center data-plane API as `az devcenter dev` / REST, so the same limits apply (`runAs` System vs User, `WaitingForUserSession`, `WaitingForUserInputUac`). It adds agent-native access, not new capabilities. The repo publishes only the README, so the source can't be audited.
- **Use in akadevmon:** add it to the agent definition as an optional tool for **read-only discovery, status, and log reading** and interactive troubleshooting. Keep the **deterministic PowerShell provider** for create, apply, test-run, and delete so the plan hash pins exactly what runs. Don't let LLM-composed `Run Tasks` calls bypass the approval hash.
- Host note: this machine has no Node, and `registry.npmjs.org` fails a TLS handshake here, so `npx` would fail without a proxy or mirror.

### Spike results (akadevmon-spike-01, pool VSVendors, westus2) — 2026-12-04

- Project **VSVendors** (dev center `devcenter-tfotz75rskxty-dc`, westus3 endpoint); max 4 boxes/user; pool image `vs-vendors` 2026.1204.0 (rebuilt daily), Win11 Enterprise 25H2 (26200), 16 vCPU/64 GB/2 TB, local admin enabled, hibernate on, stop 60 min after disconnect.
- Create → `Succeeded`/`Running` in about 70 min (14:23 → ~15:35 UTC).
- Catalog `DevBox.Catalog`: git-clone, powershell, choco, winget, install-vs-extension, sbcli; intrinsic `~/powershell`, `~/winget`, `~/gitclone`. `customization-task validate` passed for `~/powershell` and `DevBox.Catalog/powershell` as both **System** and **User**.
- **`~/powershell` runAs System works for a Dev Box User here**, with no signed-in user: queued ~5 min, ran in 7 s. Runs as `NT AUTHORITY\SYSTEM`, session 0, elevated, **Windows PowerShell 5.1**. Log through `customization-task show-logs`.
- **The image already has VS Enterprise 2026 IntPreview 18.15.12503.192** (`C:\Program Files\Microsoft Visual Studio\18\IntPreview`). VS setup policy `AdministratorUpdatesEnabled=2`.
- Entra-joined; `<DOMAIN>\<user>` is in local Administrators. git, .NET SDK 11.0.100, pwsh 7, Edge 158 present; node, az, gh, choco, and SYSTEM-path winget absent.
- aka.ms → vsdrop redirects work from the box (Preinstall now `16153545`).
- **Task parameters are returned verbatim by GET and echoed in logs** → never put tokens or SAS in parameters.
- Lesson: avoid one-letter function names in task scripts (`h` is the Get-History alias in PS 5.1).
- Probe 2 (System): the preinstalled IntPreview is **`18.15.0 Canary [12503.192.main]`**, installed by the image build at 08:43 UTC today. Its channel is `aka.ms/vs/18/intpreview/channel`, no extra workloads, and the installer is 4.15.4.51882.
- **Anonymous vsdrop access returns 401 + Bearer** for the int.main bootstrapper, the IntPreview channel and Preinstall, so SYSTEM still needs a token.
- LocalMachine\Root includes **Microsoft Internal Corporate Root**, which is likely the "certification issues" Dev Box handles.
- The host running this spike is itself a dev box (`CPC-vjdam-Y9QGK`). Connecting to the spike box from it is a normal RDP double hop, not nesting.
- **User tasks** (`~/powershell` runAs User) wait in `WaitingForUserSession` until the user connects, then start almost immediately (<20 s queue once a session exists).
  - Process chain: `services.exe → Microsoft.DevCenter.DevBoxAgent.exe (session 0) → powershell.exe (session 2)`.
  - Identity `<DOMAIN>\<user>`, **Medium integrity** (filtered admin token, not elevated), Windows PowerShell 5.1.
  - Desktop **`WinSta0\Default` = input desktop**, so the task drives the user's real desktop. No interactive scheduled task is needed, though one works too.
  - User PATH has winget, git, dotnet 11, pwsh 7; no node.
- **Headed Playwright .NET (Microsoft.Playwright, `Channel="msedge"`, Edge 158) works from a User task.**
  - Nuget.org restore took 11.5 s.
  - No browser download is needed. Video requires `playwright.ps1 install ffmpeg` (≈0.1 MiB, 2 s; ms-playwright CDN reachable).
  - Evidence produced: page PNG, `.webm` video, trace zip.
  - Warm rerun takes 7–11 s.

| Session state | Task starts? | Full-desktop screenshot (CopyFromScreen) | Playwright headed + screenshot/video/trace |
|---|---|---|---|
| Connected, visible | yes | ✅ (luma ≈207, 100% non-black) | ✅ |
| Connected, client minimized | yes | ❌ "handle is invalid" | ✅ (identical PNG) |
| Just connected (task fired instantly) | yes | ❌ once, same error | ✅ (Edge visible window) |
| Disconnected | not tested (skipped) | – | – |

- Consequences:
  - Playwright evidence is independent of RDP visibility, so it is safe to minimize.
  - Desktop-level evidence (VS UI screenshots or recordings) needs a visible session. The runner must retry or wait for a drawable desktop and degrade gracefully.
  - The fresh-box-per-run model still needs one user connect per box.

#### VS installer auth against vsdrop (2026-12-04)

- **Host:** `az account get-access-token --resource https://microsoft.onmicrosoft.com/c7d9c532-1caa-435b-b505-59ee3c539f04` works. The token is delegated, from the Azure CLI app, with no AADSTS65001. With that Bearer token, vsdrop returns a 302 to a SAS blob URL, so the host can resolve channel versions.
  - IntPreview: `18.15.12503.192`. The image already ships this, because it is rebuilt daily.
  - int.main: `18.15.12504.39`.
- **On the box, without auth:** vsdrop returns 401 with a Bearer challenge.
- **Installer 4.15.4.51882 (MSAL 4.85.2)** tries auth providers in this order:
  1. "Authentication Environment variable" (the variable's name is unknown).
  2. Azure Pipelines. Skipped because its environment variables are not set.
  3. WAM silent.
  4. Managed identity via IMDS (`VSINSTALLER_MANAGED_IDENTITY_CLIENT_ID`, falling back to the installer's built-in client ID).
- **Results by context:**

| Context | WAM silent | Managed identity | Outcome |
|---|---|---|---|
| SYSTEM (Dev Center System task) | "UI is required" | IMDS: "Identity not found" (dev boxes have no MI) | ❌ |
| User via Task Scheduler, RunLevel Highest, Interactive, High integrity, session 2 | "UI is required" | same | ❌ exit 1 in 7 s |
| Same, via the elevated helper during run `20261204-171819` (session Disc), twice | "UI is required", 0 internal cache partitions | same | ❌ exit 1 in 7 s, then 4 s |
| User, **Medium** integrity, same session (MSAL + Broker probe, `AcquireTokenSilent(OperatingSystemAccount)`) | ✅ with the Azure CLI client ID **and** the installer's client ID | n/a | token acquired (never printed); broker account count 0 → 1 |

- **Revised diagnosis (on-box agent decompiled `Microsoft.VisualStudio.Setup.Download.dll`):**
  - The session and PRT are fine: silent WAM works at Medium integrity in the same disconnected session.
  - The installer's silent provider enumerates cached accounts (`ListOperatingSystemAccounts=false`) and finds none. It never asks for `OperatingSystemAccount`. Whether elevated WAM *would* work with `OperatingSystemAccount` is unproven.
  - `VS_INSTALLER_AUTH` is the "Authentication Environment variable": `disable` (case-insensitive) turns auth off; any other value leaves it on. It is **not** a token input.
  - The Azure Pipelines provider needs `AZURESUBSCRIPTION_CLIENT_ID`, `AZURESUBSCRIPTION_SERVICE_CONNECTION_ID` and `SYSTEM_ACCESSTOKEN` (a pipeline service connection).
  - Dev boxes have no managed identity.
- **False pass:** when auth fails, `setup.exe update` exits 0 and reports "no update available" from the cached manifest. **The runner must check the installed version against the channel version resolved on the host. It must also fail if the logs contain "Unable to download the channel manifest".**

#### Automated on-box Copilot handoff (user direction, 2026-12-04)

The user asked for full automation: the host starts the box, then Copilot CLI on the box reads a handoff and does the work. No one connects or clicks.

Reference implementation (spike-01, not kept; superseded by `scripts/Invoke-DevBoxRun.ps1` and `scripts/devbox/`): `Invoke-DevBoxHandoff.ps1` and `Get-DevBoxEvidence.ps1` (host, pwsh 7); `devbox-bootstrap.ps1`, `devbox-launch.ps1`, `devbox-status.ps1`, `devbox-fetch.ps1`, `vs-elevated.ps1` (box, Windows PowerShell 5.1). Its handoff became `scripts/devbox/HANDOFF.template.md`.

Flow:

1. **Ensure Running:** `dev-box show`, then `dev-box start` if needed.
2. **Bootstrap** (System task, idempotent):
   - Find the interactive user from the `explorer.exe` owner; stop with `NO_USER_SESSION` if none.
   - Create `C:\ProgramData\akadevmon\{bin,copilot,keys,requests,runs}` with tight ACLs (`requests` user-writable, `keys` user-read).
   - Install Copilot CLI from the pinned release zip, verified by SHA-256 (download into ProgramData: SYSTEM's `%TEMP%` does not exist on the box).
   - Generate an RSA-3072 key pair; the private key is DPAPI LocalMachine-protected; print the public key.
   - Install the **elevated helper** and task `akadevmon-vs-elevated` (user, Interactive, RunLevel Highest), with an SDDL ACE that lets the Medium-integrity user start it.
3. **Secret channel:** the host encrypts the GitHub token with RSA-OAEP-SHA1. Task parameters carry only ciphertext (they are visible in GET responses and logs).
4. **Launch** (System task):
   - Stage `C:\Users\Public\akadevmon-run\<runId>\` with `HANDOFF.md`, `token.enc` and the prompt.
   - Register `akadevmon-copilot` (user, Interactive, Limited) and start it. It runs in the user's existing session, **even disconnected**.
   - As the user, `launch.ps1` decrypts the token, deletes `token.enc`, sets `COPILOT_GITHUB_TOKEN` and runs `copilot -p <prompt> --allow-all --no-ask-user --no-color --share transcript.md --log-dir copilot-logs`.
5. **On-box Copilot** runs the handoff: preflight, VS via the helper, strict vswhere verification, headed Playwright, then `result.json` and a three-line summary.
6. **Poll** with a status System task until `COPILOT_EXIT=` appears.
7. **Fetch evidence** (System task): zip the run folder (excluding `tools`, `bin`, `obj`), return it in 1 MB base64 chunks through task logs with numbered lines, and verify SHA-256 on the host.

**Elevated helper contract** (the only elevation path; no UAC): reads and deletes `requests\vs-request.json`; `action` install|update|modify; `channel` int.main|intpreview (fixed URI, channel ID, install path); `add` VS workload/component IDs only (≤ 40); `ui` passive|quiet|full; `env` restricted to installer/Azure/Pipelines names. Runs only the fixed `setup.exe`, 90-min limit, writes `vs-result.json`.

Results, run `20261204-171819` (box `akadevmon-spike-01`, session **Disc** throughout):

| Item | Result |
|---|---|
| Start → bootstrap → launch | ✅ no user input (first try failed on SYSTEM `%TEMP%`; fixed) |
| Copilot CLI 1.0.120, `gho_` token via RSA channel | ✅ started; `token.enc` deleted; no trust/terms prompt; model forced to `auto` by admin policy |
| Copilot run | 5 min 17 s, 13.45 AI credits, exit observed |
| Headed Playwright (Edge 158) | ✅ exit 0 in 12 s; PNG, WebM and trace produced **while disconnected** |
| Elevated helper | ✅ ran `setup.exe` at High integrity, no UAC |
| int.main VS install | ❌ exit 1 twice (auth); vswhere unchanged (IntPreview only) — correctly reported `verified: false` |
| Medium-integrity silent WAM probe | ✅ (see auth table) |
| Evidence fetch | ✅ 25 files, 2.2 MB, SHA-256 verified, token scan clean |

Gotchas found:

- `customization-task show-logs` can return before the log is complete: retry until `Command exited with code`.
- Large logs come back with lines **out of order**: number each line and sort on the host.
- The first log line echoes the whole command (`Running command …`): filter it.
- Windows PowerShell 5.1 `Start-Process -PassThru`: read `$p.Handle` before `WaitForExit()`, or `ExitCode` is null (the spike's `copilot.exit` was empty; fixed).
- Interactive scheduled tasks need an existing logon session: after a reboot or on a fresh box, the user must connect once. Bootstrap reports `NO_USER_SESSION`.
- The on-box agent may leave build output in the run folder (first zip was 31 MB): exclude `bin`, `obj`, `tools`.

Paths to an unattended int.main install (none verified yet):

- **A. Seed the installer's cache (recommended next test, needs the user once):** connect, sign in to the VS Installer by hand, disconnect, rerun unattended. Tells whether later installs and updates then succeed silently.
- **B. Azure Pipelines provider:** a service connection with federated identity, passed via the helper's `env`.
- **C. Ask the VS Installer team** to support `OperatingSystemAccount` or a token-input variable.

### Next

- ✅ **D2–D3 in PR #2** (`90b2402`, `ecceab4`): `target: devbox` provider (`scripts/Invoke-DevBoxRun.ps1`, `scripts/devbox/`), 392/392 Pester tests. Live run `20261204-220627-410a` on `akadevmon-spike-01` passed all 12 checks (VS already current, so the install path was not exercised). Open: unattended VS install/update, fresh-box (`createIfMissing`) path, ADO test source on Dev Box, customization-group accumulation.
- **Bundle (2026-12-06):** the proposed input format is in [`akadevmon-bundle.example.md`](akadevmon-bundle.example.md). The tests for its gaps are in [`test-plan-bundle-gaps.md`](test-plan-bundle-gaps.md); Test A became test 1.1 there.
- **Test A** when the user can connect once.
- **Cleanup** (ask first): delete `akadevmon-spike-01`; otherwise remove `C:\ProgramData\akadevmon*`, `C:\Users\Public\akadevmon*` and tasks `akadevmon-vs-elevated` / `akadevmon-copilot`.

## Goals

1. Install the **latest internal (unsigned/test) Visual Studio build** on the VM, authenticated with a **short-lived token of the user running the CLI** (option 2).
2. Give the VM a **signed-in desktop session** (auto-logon) so **headed Playwright** runs, with evidence (screenshots, video, traces) collected back to the host.

## Facts verified today (2026-11-16)

| Item | Result |
|---|---|
| `aka.ms/vs/18/int.main/vs_enterprise.exe` | 301 → `vsdrop.microsoft.com/file/v1/Products/DevDiv/VS/<commit>/<dropId>;x86ret/enu/VisualStudio.18.int.main.Bootstrappers.Enterprise/vs_Enterprise.exe` |
| `aka.ms/vs/18/int.main/channel` | 301 → same drop, `VisualStudio.18.int.main.Manifest/VisualStudio.18.int.main.chman` |
| `aka.ms/vs/18/intpreview/...`, `aka.ms/vs/17/{int.main,intpreview}/...` | Same pattern for other channels |
| `aka.ms/vspreinstall` (note: `VS_Preinstall` does **not** exist) | 301 → `vsdrop.../Products/DevDiv/Preinstall/main/16035525;Preinstall.exe` |
| vsdrop auth | `401`, `Bearer`, tenant `72f988bf-86f1-41af-91ab-2d7cd011db47`, resource `https://microsoft.onmicrosoft.com/c7d9c532-1caa-435b-b505-59ee3c539f04` (**not** the Azure DevOps resource) |

The aka.ms redirects are public, so "latest" can be **resolved on the host at plan time without auth** and pinned into the plan hash.

---

## Phase 0 — Fix existing defects first (new features depend on them)

The new steps reuse the same Run Command path, which is currently broken.

1. **Run Command transport + result check.** Replace `az vm run-command create --script @path` with `az rest --method put` to `.../virtualMachines/{vm}/runCommands/{name}` using a JSON body file (`--body @file`) in the existing ACL-restricted temp dir. Body carries `source.script` (file contents), `parameters`, `protectedParameters`, `timeoutInSeconds`, `asyncExecution`. Then poll `GET ...?$expand=instanceView` and fail unless `executionState == Succeeded` and `exitCode == 0`. Surface `output`/`error`.
2. **Admin password.** `az vm create --admin-password @file` sets a literal password. Move VM creation to an ARM/Bicep deployment with a `secureString` parameter loaded from the private parameters file (`az deployment group create --parameters @file`).
3. **Auto-shutdown.** `--time-zone` doesn't exist. Create `Microsoft.DevTestLab/schedules/shutdown-computevm-{vm}` via `az rest` with `timeZoneId`.
4. **Tenant check** after `az account set`, against the selected subscription's `tenantId`.

## Phase 1 — Internal VS build source

### Config (schema v2 or additive)

```json
"visualStudio": {
  "source": "internal",
  "internal": { "majorVersion": 18, "channel": "int.main", "build": "latest" },
  "edition": "Enterprise",
  "workloads": ["..."],
  "components": ["..."],
  "includeRecommended": true
}
```

- `source`: `public` (current behavior) | `internal`.
- `channel` allowlist: `int.main`, `IntPreview`. `majorVersion`: `17`, `18`.
- `build`: `latest` (resolved at plan time) or an explicit pinned vsdrop path.

### Plan time (host)

1. Resolve `https://aka.ms/vs/{major}/{channel}/vs_{edition}.exe`, `.../channel`, and `https://aka.ms/vspreinstall` with **one redirect hop, no follow**.
2. Validate each target: host `vsdrop.microsoft.com`, path prefix `/file/v1/Products/DevDiv/VS/` (or `/Preinstall/`). Reject anything else.
3. Pin the three URLs into the plan → plan hash binds the exact build.
4. **Online preflight only:** acquire the vsdrop token, download bootstrapper + `Preinstall.exe` (small files), compute SHA-256, pin hashes in the plan. HEAD the channel manifest → expect 200. Clear error on `AADSTS65001`/consent failures.
5. **Offline plan:** require explicit pinned URLs + hashes; refuse `latest`.

### Integrity (unsigned builds)

- Replace `Assert-MicrosoftSigned` for these two files with **pinned SHA-256** verification on the VM.
- Payload integrity is delegated to the installer's channel manifest (package hashes).
- Public path keeps the Authenticode check unchanged.

### Apply time: token handling

- Immediately before the download step: `az account get-access-token --resource https://microsoft.onmicrosoft.com/c7d9c532-1caa-435b-b505-59ee3c539f04 --tenant 72f988bf-86f1-41af-91ab-2d7cd011db47`.
- Token is **never** in the plan, hash, display, or logs. Extend `Invoke-AzCommand` redaction to it.
- Sent only via Run Command `protectedParameters` inside the private body file.
- VM script keeps it in memory (request header only), never on disk.
- Delete the Run Command resource after the step finishes.
- Lifetime is ~60–90 min → download must finish inside that window.

### VM steps (split)

- **Step A — "Download internal VS build"** (token): download `Preinstall.exe` + bootstrapper, verify pinned hashes, run `Preinstall.exe` (silent switches TBD), optionally create a layout.
- **Step B — "Install Visual Studio"** (no token): `vs_Enterprise.exe --channelUri <pinned chman> --installChannelUri <pinned chman> --quiet --wait --norestart --add ...` (or `--noWeb` from the layout).

### Spike required before building Phase 1 fully

Does the bootstrapper download payloads from vsdrop **non-interactively as SYSTEM**? Test on one scratch VM:

- (a) Does `Preinstall.exe` configure drop auth / allow test-signed payloads?
- (b) Can a layout be created inside the token window?
- (c) **Fallback:** build the layout on the host (user already signed in), upload to Blob Storage, VM pulls with managed identity — no user token on the VM at all.

## Phase 2 — Interactive test user + auto-logon

### Config

```json
"interactiveTestSession": { "enabled": true, "username": "pwtester" }
```

### New VM script `Enable-InteractiveTestSession.ps1` (hash-pinned artifact)

1. Create a **local, non-admin** user. Password generated **on the VM**; never leaves it.
2. Store password as the LSA secret `DefaultPassword` via `LsaStorePrivateData` P/Invoke (not plaintext registry, no Sysinternals download).
3. Set `HKLM\...\Winlogon`: `AutoAdminLogon=1`, `DefaultUserName`, `DefaultDomainName=<computername>`.
4. Keep the session usable: no screensaver/lock for that user, `powercfg` never sleep/display-off, no sign-in on resume.
5. New plan step `az vm restart`, then a verification Run Command: confirm `explorer.exe` owned by the test user in an active console session.

### Risks / decisions

- **Windows 11 client allows one interactive session.** An RDP sign-in kicks the auto-logon user (and the reverse). Options: use the allowed **Windows Server 2025** image (console + RDP sessions), or don't RDP during test runs.
- Entra-joined VM: Intune/GPO may block auto-logon or enforce lock — verify on the first VM.
- LSA secret is readable by VM admins; account is local, non-admin, low value.
- Bootstrap admin account is still disabled at the end (unchanged).

## Phase 3 — Headed Playwright run + evidence

Separate entry point (e.g. `Invoke-VmTestRun.ps1`) with its **own plan + hash**, not part of provisioning.

1. **Runtime install** (installer allowlist): Node.js LTS (pinned MSI hash) **or** `Microsoft.Playwright` for .NET. Browsers in `C:\ms-playwright` via machine-level `PLAYWRIGHT_BROWSERS_PATH`.
2. **Test source:** host uploads a test bundle to Blob Storage (or git clone with a token) — decision.
3. **Run:** Run Command (SYSTEM) registers a scheduled task with principal = test user, `LogonType Interactive` ("only when user is logged on"), executing fixed `Invoke-PlaywrightRun.ps1` with `--headed`, `video: on`, `screenshot: on`, `trace: on`. Waits for completion; returns exit code + summary.
4. **Evidence:** zip `test-results/` + `playwright-report/`, upload to a Blob container using a **pre-provisioned user-assigned managed identity** (Storage Blob Data Contributor on that container). Keeps the plan deterministic (system identity's principal ID isn't known at plan time). Preflight checks the subnet can reach the storage account (private endpoint/DNS).
5. **Host:** downloads the zip; AI reviews screenshots; traces via `npx playwright show-trace`.
6. Optional: full-desktop recording (e.g. ffmpeg `gdigrab`) for VS UI — needs another allowlisted tool; out of scope unless required.

## Phase 4 — Tests and docs

- Pester cases: schema accept/reject for new sections; plan pins resolved URLs + hashes; `latest` refused offline; token absent from plan/display/hash/errors; Run Command body contains script contents and uses `protectedParameters`; instanceView non-zero exit fails apply; auto-logon script never writes plaintext `DefaultPassword`.
- Current suite only passes on **Pester 3.4** — decide whether to migrate to Pester 5 first.
- Update `README.md` and both agent definitions (`agents/` and `.github/agents/`, kept identical): new safety model (user token handling, auto-logon), approval text, lifecycle.

## Open decisions (need your input)

1. Channel: `18/int.main`, `18/IntPreview`, or 17.
2. `Preinstall.exe`: what it changes and its silent switches (docs link?).
3. Where Playwright tests come from (blob bundle vs repo clone).
4. Node.js vs .NET Playwright.
5. Image: Windows 11 (one session) vs Windows Server 2025.
6. Storage account for evidence (existing? reachable from the subnet?).

## Suggested order

Phase 0 → Phase 1 spike (one real VM) → Phase 1 → Phase 2 → Phase 3 → Phase 4 (tests written alongside each phase).
