# Agency Azure Development VM Agent

This repository contains an Agency-compatible GitHub Copilot agent that plans and provisions a private Azure Windows development VM. It installs selected .NET SDKs and Visual Studio workloads, enables Microsoft Entra sign-in, assigns VM-scoped login roles, and configures auto-shutdown. Visual Studio comes from the public 2022 release or, optionally, from an [internal build](#internal-visual-studio-builds). Optionally, a local test user signs in automatically so that [headed Playwright tests](#headed-test-runs) can run on the VM and upload their evidence. The same Visual Studio and headed Playwright work can instead run unattended on an existing [Microsoft Dev Box](#microsoft-dev-box-runs), driven by GitHub Copilot CLI on the box. A System-only Dev Box run needs no user session or Copilot CLI: it installs pinned .NET SDKs, Windows language settings and public Visual Studio as SYSTEM, then runs the smoke test in Playwright's bundled Chromium and, optionally, a `dotnet watch` hot reload test. A [bundle](#run-a-bundle-yourself) describes such a run in one Markdown file that you can plan and apply yourself.

It can run directly as a repository agent or be installed as an Agency/Copilot plugin.

## Safety model

- The VM attaches to an existing private subnet and receives no public IP or new NSG.
- Configuration is strict JSON; arbitrary commands, scripts, package sources, and package identifiers are rejected.
- Planning performs Azure preflight checks but changes nothing.
- Apply requires the SHA-256 hash of the exact reviewed command plan.
- The hash also covers the content of every VM-side script, so changing one invalidates approval. Plans contain no local absolute paths. At apply time each script is copied to a private directory and re-hashed; that verified copy is what Azure CLI uploads.
- Plan values that Azure CLI would expand as `@file` references (for example a tag value starting with `@`) are rejected. Only runtime placeholders become `@file` references.
- Runtime secrets, such as the strong bootstrap password, are generated only at apply time. They are never read from configuration, printed, or included in the plan or its hash. They are never passed on the Azure CLI command line, where other local processes could read them. Instead they are written to a per-run directory that only the invoking user can read and passed with Azure CLI `@file` syntax. The directory is overwritten and deleted when apply finishes. Secret values are redacted from every error message. The local bootstrap account is disabled after toolchain installation succeeds.
- Access tokens for internal Visual Studio builds and Azure DevOps test sources are short-lived Microsoft Entra tokens of the account signed in to Azure CLI; no passwords or PATs are stored. Only the vsdrop and Azure DevOps resources can be requested. Planning uses a token to check the files it pins and then discards it. Apply requests a fresh token, handles it like a runtime secret, and passes it to the VM only as a Run Command protected parameter. On the VM it stays in memory, is sent only to its own host, and is cleared after the download.
- On Windows, Azure CLI is invoked through its bundled Python rather than the `az.cmd` batch shim. `cmd.exe` would otherwise drop empty arguments, strip JSON quotes, and expand `%VAR%`, `^`, and `&`.
- The VM-side installer verifies that `dotnet-install.ps1` and the public Visual Studio bootstrapper carry a valid Authenticode signature from Microsoft Corporation before executing them, so a compromised endpoint or proxy cannot turn a download into SYSTEM-level code execution. Internal Visual Studio builds are unsigned; they are checked against SHA-256 hashes bound into the plan hash instead. Downloads are staged in fresh directories under `C:\ProgramData\Agency` that only SYSTEM and Administrators can change. The installer refuses pre-existing directories owned by other users, and refuses reparse points.
- Toolchain setup uses managed Run Command with a four-hour timeout to accommodate Visual Studio workloads. Azure CLI reports success even when a Run Command script fails, so apply reads the instance view and fails unless the execution succeeded with exit code 0. The script output tail is included in the error. The Run Command resource is always deleted afterwards.
- Auto-shutdown is created as a `Microsoft.DevTestLab/schedules` resource so that the configured Windows time zone ID is honored. `az vm auto-shutdown` always uses UTC.
- Preflight selects the configured subscription, then verifies that it belongs to the configured tenant.
- Provisioning stops on the first failure and reports partial state. It never silently deletes resources.
- The optional interactive test user is a local non-administrator whose password is generated on the VM and stored only as an LSA secret. See [Interactive test session](#interactive-test-session).
- Headed test runs are a separate entry point with their own plan and approval hash, which covers the resolved commit. Test code runs only as the test user and is treated as untrusted by the SYSTEM-side script and by the host that extracts its evidence. See [Headed test runs](#headed-test-runs).
- Dev Box runs are a third entry point with their own configuration, plan and approval hash. The only Azure changes they make are the following:
  - starting the box, or creating it when configured;
  - restarting it in System-only runs, for a `windows` step or to release a stuck customization group;
  - adding customization tasks to it.

  In user-session runs, your GitHub token reaches the box only encrypted to a one-run key. System-only runs use no token. Either way, the host verifies the result from facts recorded by SYSTEM rather than from the on-box agent's report. See [Microsoft Dev Box runs](#microsoft-dev-box-runs).

## Prerequisites

- Agency with the GitHub Copilot engine.
- PowerShell 7.4 or later.
- Azure CLI authenticated to the configured tenant (`az login --tenant <tenant-id>`). On Windows, use the MSI or winget installation, which bundles Python next to `az.cmd`. Other batch-shim installations are refused.
- Azure permissions to create the VM and related resources, install VM extensions, and create VM-scoped role assignments. Restarting the VM is also required when `interactiveTestSession` is enabled.
- An existing VNet and subnet with approved private client connectivity, private name resolution, and outbound HTTPS access for Azure/Entra endpoints, `dot.net`, `aka.ms`, and Visual Studio downloads. Internal builds also need `vsdrop.microsoft.com` and the storage locations it redirects to. Headed test runs also need `dev.azure.com`, `api.nuget.org`, the Playwright browser downloads (except for `msedge`), and the evidence storage account.
- Same-tenant Entra user or group object IDs. Guest accounts cannot sign in through `AADLoginForWindows`.

The provisioning identity generally needs VM/resource creation rights and `Microsoft.Authorization/roleAssignments/write`. A user needs `Virtual Machine Administrator Login` or `Virtual Machine User Login`; Owner or Contributor alone does not grant VM sign-in.

Dev Box runs have [their own prerequisites](#microsoft-dev-box-runs) and need none of the VM permissions above.

## Configure

Copy [`.agency/azure-dev-vm.example.json`](.agency/azure-dev-vm.example.json) to `.agency/azure-dev-vm.json` and replace every example identifier. The contract is [`.agency/azure-dev-vm.schema.json`](.agency/azure-dev-vm.schema.json).

Supported SDK package IDs:

- `Microsoft.DotNet.SDK.8`
- `Microsoft.DotNet.SDK.9`
- `Microsoft.DotNet.SDK.10`

.NET 8 and .NET 9 reached end of support on 2026-11-10. They remain installable, but the plan shows a warning when they are selected.

The schema also allowlists Visual Studio editions, workloads, and components. Extend both the schema and VM-side allowlist in a reviewed change if another tool is needed; never put an installer command in configuration.

## Internal Visual Studio builds

Set `toolchain.visualStudio.source` to `internal` to install an internal Visual Studio build instead of the public release. [`.agency/azure-dev-vm.internal-playwright.example.json`](.agency/azure-dev-vm.internal-playwright.example.json) is a complete example:

```json
"visualStudio": {
  "source": "internal",
  "edition": "Enterprise",
  "internal": { "majorVersion": 18, "channel": "int.main", "build": "latest" },
  ...
}
```

`majorVersion` is `17` or `18`. `channel` is `int.main` or `IntPreview`; channel names are case-sensitive.

### Which build is installed

`latest` is resolved during planning from `https://aka.ms/vs/<major>/<channel>/channel`, the link that existing installs of the channel update from. The bootstrapper is taken from the same vsdrop drop. The separate aka.ms bootstrapper link is not used because it can point to a newer drop than the channel for a long time. Preinstall.exe is resolved from `https://aka.ms/vspreinstall`.

Planning prints the resolved drop as a `build` object. Paste it over `"latest"` to pin the build so that later plans, and the VM, use exactly that drop. `latest` cannot be planned with `-Offline`. A pinned build can, but that plan says the hashes were not checked against vsdrop. Apply always checks them online before changing anything.

The VM installs the approved drop with `--installChannelUri <drop channel manifest>` and keeps `--channelUri https://aka.ms/vs/<major>/<channel>/channel`, so Visual Studio updates continue to follow the channel.

### Access token

vsdrop requires a Microsoft Entra access token for `https://microsoft.onmicrosoft.com/c7d9c532-1caa-435b-b505-59ee3c539f04` in the Microsoft tenant. The provisioner requests it with `az account get-access-token` for the account signed in to Azure CLI. No passwords or PATs are stored, and no other resource or tenant can be requested.

- Planning uses a token to hash the files on vsdrop, then discards it.
- Apply requests a fresh token immediately before the download step. The token is never part of the plan, its hash, the displayed commands, or error messages. It is written to the private per-run directory and passed to the VM as a Run Command protected parameter.
- On the VM the token stays in memory. It is sent only in the `Authorization` header of requests to `https://vsdrop.microsoft.com`, never to the storage locations vsdrop redirects to, and is cleared once the downloads finish. The Run Command resource is deleted afterwards.
- The token is valid for about 60-90 minutes. VM administrators could read protected parameters while the download step runs; the plan warns about this.

If sign-in needs interaction, for example for multifactor authentication, the provisioner prints the `az login --tenant ... --scope .../.default` command to run. If Entra returns `AADSTS65001`, Azure CLI is not consented for vsdrop. The provisioner has no other way to obtain a token, so internal builds cannot be installed with it; use `"source": "public"` instead.

### Verification and Preinstall.exe

Internal bootstrappers and Preinstall.exe are not Authenticode-signed. Their SHA-256 hashes are computed on the host during planning and bound into the plan hash. On the VM, [`scripts/Get-InternalVisualStudioBuild.ps1`](scripts/Get-InternalVisualStudioBuild.ps1) downloads both files to a protected directory and checks both hashes before running anything. The installer checks the bootstrapper hash again before running it. Visual Studio checks its payloads against the drop's channel manifest. The public path is unchanged and still requires a Microsoft Authenticode signature.

Preinstall.exe runs once as SYSTEM with no arguments, before Visual Studio is installed. This tool does not know or limit what it changes. If it does not finish within 30 minutes, its process tree is stopped and the step fails. Exit codes 0 and 3010 count as success. Exit code 3010 is assumed to mean that a restart was requested; it is reported, but the VM is not restarted.

### Not yet verified

- The Visual Studio bootstrapper runs as SYSTEM and downloads the channel manifest and payloads from vsdrop itself. Whether it can authenticate to vsdrop without the user's token has not been verified on a real VM. If it cannot, the install step fails after Preinstall.exe has run.
- Whether Entra issues vsdrop tokens to Azure CLI (rather than returning `AADSTS65001`) has not been verified.

## Interactive test session

Headed UI tests, such as headed Playwright, need a signed-in, unlocked desktop. Set `interactiveTestSession` to make a local test user sign in automatically whenever the VM starts:

```json
"interactiveTestSession": { "enabled": true, "username": "pwtester" }
```

The user name has 3-20 lower-case letters and digits and starts with a letter. It must differ from `vm.adminUsername` and cannot be a name Azure reserves or a built-in Windows account. Omitting the setting or setting `enabled` to `false` leaves the plan unchanged.

After the toolchain is installed, apply runs three more steps:

1. [`scripts/Enable-InteractiveTestSession.ps1`](scripts/Enable-InteractiveTestSession.ps1) runs as SYSTEM in `Configure` mode. It creates the user as a member of Users only and generates a random 32-character password on the VM. It stores the password as the LSA secret `DefaultPassword` and turns on Winlogon automatic sign-in. It also turns off the idle lock, display and sleep timeouts, the password prompt on wake, the first sign-in animation, and the privacy settings screen. It sets `DevicePasswordLessBuildVersion` to 0, because otherwise Windows 11 can hide the password sign-in that automatic sign-in uses.
2. The VM restarts. This needs `Microsoft.Compute/virtualMachines/restart/action`, which preflight checks only when the session is enabled.
3. The script runs in `Verify` mode. It waits up to 10 minutes for the user's desktop to be running in the active console session with no sign-in or lock screen showing, and fails if a screen saver is configured for the user. Apply fails if the desktop does not start.

Running `Configure` again for a user this tool created resets its password. Before changing anything, the script refuses an existing account that this tool did not create, an account that is a member of Administrators, and a configured sign-in message (`legalnoticecaption` or `legalnoticetext`), because Windows cannot sign in automatically while a sign-in message is set.

### Windows 11 or Windows Server 2025

Windows 11 allows one interactive session at a time. Signing in over RDP or Bastion, as any user, disconnects the test user's desktop, and headed tests cannot run until the VM restarts. Windows Server 2025 keeps remote sign-ins in separate sessions, so you can connect while the test desktop keeps running. [`.agency/azure-dev-vm.internal-playwright.example.json`](.agency/azure-dev-vm.internal-playwright.example.json) uses Windows Server 2025, and the plan warns when the session is enabled on Windows 11.

### Security trade-offs

- The password never leaves the VM. It is not part of the plan, and is never printed, logged, written to a file, or stored in the registry. Any existing plaintext Winlogon `DefaultPassword` value is removed, because Windows would use it instead of the LSA secret.
- VM administrators can read the LSA secret. The test desktop stays unlocked, so anyone who reaches the VM console gets it.
- Group Policy or Intune settings applied after `Configure`, such as a sign-in message or an enforced idle lock, can block or end automatic sign-in. `Verify` reports which check failed.

### Not yet verified on a VM

- Automatic sign-in of a local user on a Microsoft Entra joined Windows Server 2025 VM with `DefaultDomainName` set to the computer name.
- Whether turning off the first sign-in animation and the privacy settings screen is enough for the first automatic sign-in to reach the desktop.
- Whether every `powercfg` change is accepted on Azure VM sizes.

## Headed test runs

[`scripts/Invoke-VmTestRun.ps1`](scripts/Invoke-VmTestRun.ps1) runs a Microsoft.Playwright for .NET test project headed, in the desktop of the [interactive test user](#interactive-test-session) of a provisioned VM, and downloads the evidence. It is separate from provisioning, with its own plan and approval hash. The only Azure resource it creates is a temporary Run Command, which it deletes again.

### Set up

The VM configuration needs `interactiveTestSession` enabled and an `evidence` section:

```json
"evidence": {
  "storageAccountResourceId": "/subscriptions/.../providers/Microsoft.Storage/storageAccounts/stdevvmevidence",
  "containerName": "playwright-evidence",
  "identityResourceId": "/subscriptions/.../providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-devvm-evidence"
}
```

The storage account, container and user-assigned managed identity must already exist. Assign the identity **Storage Blob Data Contributor** on the container. Provisioning attaches the identity to the VM next to its system-assigned identity, which needs `Microsoft.ManagedIdentity/userAssignedIdentities/assign/action` on the identity. Preflight checks this action, the container, and the identity's role at the container, storage account, resource group or subscription scope. Assignments made at a management group are not detected. The VM's subnet must reach the storage account's blob endpoint, which needs a private endpoint and private DNS if public network access is disabled.

The account signed in to Azure CLI when tests run needs:

- `Microsoft.Compute/virtualMachines/runCommands/write`, `read` and `delete` on the VM;
- Storage Blob Data Reader (or Contributor) on the container, because the evidence is downloaded with Azure CLI `--auth-mode login`;
- read access to the Azure DevOps repository.

Copy [`.agency/vm-test-run.example.json`](.agency/vm-test-run.example.json) to `.agency/vm-test-run.json`. The contract is [`.agency/vm-test-run.schema.json`](.agency/vm-test-run.schema.json):

- `source` is an Azure DevOps Git repository and the Microsoft Entra tenant of its organization. GitHub repositories are not supported. Use IDs for project or repository names that contain spaces. `ref` is either a `commit` or a `branch`. A branch is resolved to its current commit whenever a plan is made, and the commit is part of the plan hash, so a new commit needs a new approval.
- `test.projectPath` is the repository-relative `.csproj` of the test project. `settingsPath` is an optional `.runsettings` file and `filter` an optional `dotnet test --filter` expression.
- `test.browser` is `chromium`, `firefox`, `webkit` or `msedge`. `msedge` uses the Microsoft Edge installed on the VM. The others are installed by Playwright for the test user on every run, which reuses earlier downloads.
- `test.timeoutMinutes` (5-240) limits restoring, building, installing the browser and running the tests together.

The VM must be running with the test user's desktop signed in. On Windows 11, a Remote Desktop connection disconnects that desktop until the VM restarts. Start only one run per VM at a time: runs share the desktop and the Run Command name `agency-test-run`.

### Plan and run

```powershell
pwsh -NoProfile -File .\scripts\Invoke-VmTestRun.ps1 `
  -VmConfigPath .\.agency\azure-dev-vm.json `
  -TestConfigPath .\.agency\vm-test-run.json `
  -Plan
```

Planning checks that the VM is running, has the identity, and that the signed-in account has the permissions above. It requests an Azure DevOps token to check that the commit, the test project and the settings file exist, then discards it. `-Offline` skips all of this, needs a `commit` rather than a branch, and must not be used as evidence that a run can work.

```powershell
pwsh -NoProfile -File .\scripts\Invoke-VmTestRun.ps1 `
  -VmConfigPath .\.agency\azure-dev-vm.json `
  -TestConfigPath .\.agency\vm-test-run.json `
  -Apply `
  -ExpectedPlanHash <64-character-plan-hash>
```

Apply prints a JSON result with `status`, `runId`, `commit`, the failed phase if any, the test counts and the evidence folder. It exits with 0 only when the status is `Passed`: every phase succeeded within the time limit, no test failed, and at least one test ran, so a filter that matches nothing fails the run. Failed tests exit with 1. Any other failure prints an error and no result. If the tests ran but the evidence could not be retrieved, the error names the run and its blob.

### What happens on the VM

1. Apply requests a fresh Azure DevOps token (resource `499b84ac-1321-427f-aa17-267ca6975798`) for `source.tenantId` and runs [`scripts/Invoke-PlaywrightTestRun.ps1`](scripts/Invoke-PlaywrightTestRun.ps1) as SYSTEM through Run Command, with a timeout of `timeoutMinutes` plus 45 minutes.
2. The script checks that the test user was created by this tool and is not an administrator. It waits up to 5 minutes for the user's unlocked desktop in the console session, and checks that the .NET SDK, and Microsoft Edge for `msedge`, are installed.
3. It downloads a zip of the approved commit from the Azure DevOps REST API into `C:\ProgramData\Agency\TestRuns\<run-id>`, which only SYSTEM and Administrators can change. There is no Git on the VM. The archive contains only the files of the commit: submodules are not included, and Git LFS files are their pointer files. The token is then cleared. SYSTEM checks every entry name, the entry count and the expanded size before extracting the archive.
4. A scheduled task starts the runner as the test user in its desktop (logon type Interactive, limited rights). It runs `dotnet restore` against nuget.org only (`--source` overrides `nuget.config` sources, so private feeds are not available), `dotnet build`, `playwright install <browser>` except for `msedge`, and `dotnet test` with a TRX logger and `Playwright.LaunchOptions.Headless=false`. It sets `HEADED=1`, `BROWSER` and `AGENCY_EVIDENCE_DIR`. It takes desktop screenshots at the start, every 15 seconds while tests run (keeping the last 40), and at the end.
5. The runner zips the logs, screenshots, TRX files and `AGENCY_EVIDENCE_DIR` and uploads the zip with the user-assigned identity to `testruns/<vm-name>/<run-id>/evidence.zip`. It never overwrites an existing blob. It then deletes the sources and evidence as the test user and writes a small summary.
6. SYSTEM reads and strictly validates the summary, unregisters the task, stops leftover `dotnet`, test host, MSBuild and browser processes of the test user, removes the run directory, and reports the result. If anything fails, the run directory is kept on the VM for diagnosis; when the runner itself failed, the error gives the path of its logs.
7. The host downloads the blob, checks that its size and SHA-256 match what the VM reported, and extracts it into `test-evidence\<run-id>\evidence` (change this with `-EvidenceDirectory`). It refuses an existing run folder, and checks every entry name, at most 20,000 entries and 8 GB expanded, before writing anything.

The evidence folder contains `logs` (the runner log and the output of each phase), `screenshots`, `trx` and `evidence`. Playwright records video and traces only when test code asks for them, so write them under `AGENCY_EVIDENCE_DIR`: for example, set `BrowserNewContextOptions.RecordVideoDir` to a folder in it and save traces there with `Context.Tracing.StopAsync`. Open a trace with `pwsh bin/Debug/<tfm>/playwright.ps1 show-trace <trace.zip>` in the test project, or at <https://trace.playwright.dev>.

Blobs are never deleted by this tool. Use a lifecycle management rule on the `testruns/` prefix to expire them.

### Security trade-offs

- The Azure DevOps token is handled like the vsdrop token: it is never part of the plan, its hash, the displayed commands, or error messages; it is passed as a Run Command protected parameter and kept in memory on the VM. It is sent only to `https://dev.azure.com`; redirects to any other host are followed without it. It is cleared before the test user's task starts, so test code never receives it. VM administrators could read it while the step runs.
- Test code is treated as untrusted. It runs as the non-administrator test user, which can change only the sources, the evidence folders and the content of the summary file. The test user cannot change the run or results folders themselves, so it cannot redirect SYSTEM through a link. SYSTEM never deletes a folder tree the test user can write to; the runner deletes those as the test user.
- Any process on the VM, including test code, can get tokens for the VM's managed identities from the instance metadata service. With Storage Blob Data Contributor on the container, test code can read, overwrite and delete other runs' evidence there. Give the identity no other roles, and run only test code you trust. This tool grants the system-assigned identity no roles.
- Screenshots capture the whole desktop of the test user, including anything the tests display.

### Not yet verified on a VM

- The layout and redirects of the Azure DevOps zip download for a pinned commit.
- Starting a scheduled task with logon type Interactive in the automatic sign-in session, and taking screenshots from it.
- Reaching the instance metadata service and the storage account from the test user's session, especially through a private endpoint.
- Microsoft Edge being present on the Windows Server 2025 image.
- The access control of the summary file and the results folder on a real VM.

## Microsoft Dev Box runs

[`scripts/Invoke-DevBoxRun.ps1`](scripts/Invoke-DevBoxRun.ps1) does the Visual Studio and headed Playwright work on an existing [Microsoft Dev Box](https://learn.microsoft.com/azure/dev-box/) instead of a VM, and nobody connects to the box. `playwright.browser` selects one of two modes.

**User-session runs** (`msedge`, the default):

1. The host starts the box and prepares it through Dev Center customization tasks.
2. GitHub Copilot CLI then runs on the box as you and follows a generated `HANDOFF.md`. It installs or updates the internal Visual Studio build and runs a headed Playwright smoke test in Microsoft Edge.
3. The host downloads the evidence and decides pass or fail from facts it collects itself.

**System-only runs** (`chromium`):

- Every step is a customization task that runs as SYSTEM. The box needs no signed-in session, and no Copilot CLI or GitHub token is used.
- They can install pinned .NET SDKs and a Windows language with machine-wide localization. They then build the smoke project and run it in Playwright's bundled Chromium, headed or headless.
- They can install public Visual Studio (`channel` `Release`) as a new instance, and run a `dotnet watch` hot reload test after the smoke test.
- They never run the Visual Studio Installer for internal channels, and never modify, update or repair an existing instance.
- A System-only run passed on a box in December 2026; see [Not yet verified on a box](#not-yet-verified-on-a-box) for what is still open.

Each configuration selects one target with `target`. The VM path above is unchanged.

### Set up

Both modes need:

- The Dev Box User role in the Dev Center project and an existing dev box of your own in it. You are a local administrator on your boxes.
- Azure CLI signed in to the project's tenant, with the `devcenter` extension (`az extension add --name devcenter`) at a version that has `az devcenter dev customization-group`.
- Only one run per box at a time, because runs share `C:\ProgramData\akadevmon` and the scheduled tasks.

User-session runs also need:

- A GitHub account with Copilot. Its token is taken from `COPILOT_GITHUB_TOKEN`, `GH_TOKEN` or `GITHUB_TOKEN`, or, if none of these is set, from `gh auth token`.
  - Accepted: OAuth tokens (`gho_`, `ghu_`) and fine-grained personal access tokens (`github_pat_`).
  - Refused: classic personal access tokens (`ghp_`), which Copilot CLI does not accept.
- A signed-in user session on the box; it may be disconnected. Customization tasks run without anyone signed in, but the scheduled tasks that run as you need your session.
  - After the box restarts, and on a new box, connect once and disconnect without signing out.
  - Without a session, apply reports `NoUserSession` and exits with 2.

Copy [`.agency/devbox.example.json`](.agency/devbox.example.json) (a user-session run) or [`.agency/devbox.system.example.json`](.agency/devbox.system.example.json) (a System-only run) to `.agency/devbox.json`. The contract is [`.agency/devbox.schema.json`](.agency/devbox.schema.json). The mode rules below are checked before the schema, so a wrong combination gets a clear message.

- **`devCenter`:**
  - `endpoint` is the project's data-plane endpoint, as shown by `az devcenter dev project list`. It must belong to `tenantId`.
  - `project` is the project name.
- **`devBox`:**
  - `name` is your box.
  - With `createIfMissing` and `pool`, apply creates a missing box in that pool, which is billed, and waits up to 90 minutes for it to be provisioned. Apply never deletes a box. When the box is missing, the plan checks read-only that the pool exists and that you have a free Dev Box slot in the project. A new box has no user session yet, so a user-session run then stops and asks you to connect once; a System-only run continues.
- **`copilotCli`:** required for user-session runs and refused for System-only runs.
  - It pins the Copilot CLI release by version and by the SHA-256 of `copilot-win32-x64.zip` from the `github/copilot-cli` release.
  - The box refuses any other download.
- **`visualStudio`** is optional:
  - `majorVersion` is 18.
  - `workloads` and `components` come from the allowlist in the schema.
  - In user-session runs, `channel` is `int.main` or `IntPreview` (`Release` is refused):
    - `minimumVersion` is either a four-part version or `latest`. The host resolves `latest` to the channel's current build when it plans.
    - `maxAttempts` (1-5) limits how often the installer may run.
  - In System-only runs, `channel` must be `Release` (public Visual Studio). Internal channels are refused: on a Dev Box, the Visual Studio Installer running as SYSTEM cannot sign in to vsdrop, fails with 1603 and leaves the instance incomplete and not launchable.
    - `languagePacks` lists Visual Studio UI languages, such as `en-US` and `ja-JP`.
    - `ifInstalled` is `keep`, the only value so far.
    - `minimumVersion`, `maxAttempts` and `includeRecommended` are not supported yet.
- **`hotReload`** is optional, and only for System-only runs. `port` (1024-65535) is the local port of the test app.
- **`playwright`:**
  - `smokeUrl` is the HTTPS page that the smoke test opens.
  - `browser` is `msedge` (the default) or `chromium`, and selects the mode. Edge exits with code 1002 when it runs as SYSTEM, so System-only runs use Playwright's bundled Chromium.
  - `headless` is allowed only with `chromium`; the default is `false`. Edge runs are always headed.
  - `nugetSources` lists 1-5 HTTPS package sources, without query strings or credentials. They are written to a generated `nuget.config` for the smoke project, which clears all other sources.
    - The default is `https://packagefeedproxy.microsoft.io/nuget/v3/index.json`, because nuget.org failed with a TLS handshake error from a Dev Box.
    - This applies to both modes.
- **`dotnetSdks`** is optional and lists 1-3 .NET SDKs:
  - Each entry has a `channel` such as `10.0`, and a `version`, which is either a pinned SDK version such as `10.0.404` or `latest`.
  - The host takes the version and the installer's SHA-512 from the .NET release metadata on `builds.dotnet.microsoft.com`. An optional `sha512` must match it.
  - A System task installs each missing SDK machine-wide, after checking the installer's SHA-512.
  - `global.json` pins the first SDK for the smoke build and disables roll-forward.
  - This applies to both modes.
- **`windows`** is optional, and only for System-only runs, because it restarts the box:
  - `displayLanguage` is required, for example `ja-JP`.
  - `regionalFormat` and `systemLocale` default to the display language.
  - `timeZone` is a Windows time zone ID such as `Tokyo Standard Time`. When it is omitted, the time zone is not changed.
- **`timeouts`:**
  - `runMinutes` (15-480) limits the on-box run.
  - `taskMinutes` (5-60) limits each customization task.
  - `pollSeconds` (30-600) sets the interval between status checks.

### Plan and run

```powershell
pwsh -NoProfile -File .\scripts\Invoke-DevBoxRun.ps1 -ConfigPath .\.agency\devbox.json -Plan
```

Planning checks that Azure CLI is signed in to the configured tenant and that the box exists, and shows its power state. For a Visual Studio `latest`, it follows the channel's public `aka.ms` redirect. It then reads the build version from the channel manifest with a vsdrop token, which it discards, as for [internal builds](#internal-visual-studio-builds) on a VM. For public Visual Studio (`channel` `Release`), it follows `aka.ms/vs/<major>/stable`, downloads the bootstrapper, checks that its SHA-256 matches the one in its download URL and that Microsoft signed it, and reads the current build from the public channel manifest. For `dotnetSdks`, it reads the .NET release metadata to resolve `latest` and to find the SHA-512 of each installer. Planning changes nothing. It prints the mode, the browser, the NuGet sources, the SDKs, the Windows settings, Visual Studio and hot reload.

The plan hash covers:

- the mode, the tenant, endpoint, project and box;
- the Copilot CLI version and SHA-256, in user-session runs;
- the resolved Visual Studio build, or for public Visual Studio the bootstrapper's URL, SHA-256, signer and version, the channel's build, the install path and the languages; the Playwright settings (smoke URL, browser, headless and NuGet sources) and the timeouts;
- each resolved .NET SDK with its SHA-512, the Windows settings and the hot reload port. The generated `nuget.config` and `global.json` follow from these settings;
- the SHA-256 of every box script and smoke project file, and, in user-session runs, of the generated handoff and prompt;
- the steps.

It never includes the GitHub token. A new build in the channel, a new public Visual Studio release, a new SDK for `latest`, or any changed file needs a new approval. `-Offline` skips the Azure and release metadata checks. It refuses a Visual Studio `latest`, public Visual Studio, and any SDK whose version and `sha512` are not both pinned.

```powershell
pwsh -NoProfile -File .\scripts\Invoke-DevBoxRun.ps1 `
  -ConfigPath .\.agency\devbox.json `
  -Apply `
  -ExpectedPlanHash <64-character-plan-hash>
```

Apply prints a JSON result with these fields:

- `status`: `Passed`, `Failed` or `NoUserSession`;
- `runId`, `message` and `timedOut`;
- the evidence folder, zip and SHA-256;
- every check.

The exit code is 0 for `Passed`, 2 for `NoUserSession` and 1 for `Failed`. System-only runs need no session, so they never report `NoUserSession`. An infrastructure failure prints an error instead of a result. That error says whether the run was stopped and where its evidence and the host logs are.

The evidence is extracted into `devbox-evidence\<run-id>\evidence`; change the location with `-EvidenceDirectory`. `verification.json` and `host-facts.json` are written next to it. `host-facts.json` holds the SDK, Windows, Visual Studio and hot reload results that the host read from SYSTEM task output.

How long a run takes:

- A user-session run takes at least several minutes, plus Visual Studio installation time, and uses AI credits.
- A System-only run uses no AI credits. In the live runs, creating a box took 38 minutes, a language pack took about 16 minutes to install, a restart took 3-4 minutes, and a new public Visual Studio 18 Enterprise instance with one workload took about 4-5 minutes. A run that creates the box took 96 minutes in all.

### Run a bundle yourself

A bundle is a Markdown file whose fenced blocks tagged `json akadevmon` describe one System-only run: the machine, Windows, SDKs, Visual Studio, the tests and the run settings. [`.agency/bundles/spike-03-ja-vs18.md`](.agency/bundles/spike-03-ja-vs18.md) is the runnable example: it creates the Dev Box `akadevmon-spike-03` in the `VSVendors` pool if it does not exist, then sets up Japanese Windows (Tokyo time), .NET SDK 10.0.404 and public Visual Studio 18 Enterprise with the ManagedDesktop workload in English and Japanese, and runs the bundled-Chromium smoke test and a `dotnet watch` hot reload test. It reads the tenant and Dev Center from [`.agency/devbox.vsvendors.profile.json`](.agency/devbox.vsvendors.profile.json).

`-Bundle` compiles the bundle into a System-only configuration and validates it against the same schema and mode rules as `-ConfigPath`. Give exactly one of the two. Only blocks tagged exactly `json akadevmon` are read; their top-level keys are merged, a key defined twice is an error, and each `test` block adds one test in file order. The first test must be the `playwright-smoke` test.

Anything the product cannot run yet fails the plan with "not supported yet" instead of being ignored:

- resetting a box (`reset`) and Azure VMs;
- internal Visual Studio channels (`int.main`, `IntPreview`), a pinned Visual Studio `version` other than `latest`, `includeRecommended`;
- Edge, `dotnet-test` and `agent` tests, and test sources from repositories;
- `windowsSdk`, SDK `quality`, `inputMethods`;
- any `afterRun` other than `keep`, and turning off the secret scan.

You need:

- PowerShell 7.4 or later (`pwsh`).
- Azure CLI and its `devcenter` extension:

  ```powershell
  winget install Microsoft.AzureCLI
  az extension add --name devcenter
  ```

  winget installs Azure CLI under `%LOCALAPPDATA%\Programs\AzureCLI\bin` for a user-scope install. If `az` is not found in a new window, add that folder to `PATH`, for example `$env:PATH = "$env:LOCALAPPDATA\Programs\AzureCLI\bin;$env:PATH"`.
- A sign-in to the tenant: `az login --tenant 72f988bf-86f1-41af-91ab-2d7cd011db47`.
- The Dev Box User role in the `VSVendors` project. For a box the bundle creates, you also need a free Dev Box slot in the project (the plan says when you have none). Nobody needs to be signed in to the box, and nobody should sign in before the run ends.

From the repository root, plan first. Planning reads the box's state (and, for a missing box, the pool and your free slots), downloads today's public Visual Studio bootstrapper to check its SHA-256 and Microsoft signature, and changes nothing:

```powershell
pwsh -NoProfile -File .\scripts\Invoke-DevBoxRun.ps1 -Bundle .\.agency\bundles\spike-03-ja-vs18.md -Plan
```

Review the steps and warnings, then apply with the printed plan hash:

```powershell
pwsh -NoProfile -File .\scripts\Invoke-DevBoxRun.ps1 -Bundle .\.agency\bundles\spike-03-ja-vs18.md -Apply -ExpectedPlanHash <plan-hash>
```

Add `-EvidenceDirectory <folder>` to choose where the evidence goes. The exit code is 0 for `Passed` and 1 for `Failed`; an infrastructure failure prints an error that says whether the run was stopped. A plan with public Visual Studio cannot be made with `-Offline`.

Before you run it, know that:

- **A new public Visual Studio release changes the plan hash.** The plan pins today's bootstrapper (its URL, SHA-256 and version), not a Visual Studio build, because the bootstrapper installs the channel's current release. Plan again and approve the new hash.
- **An existing instance is kept, never updated.** If the instance at the bundle's path already has every workload and language, the run reports `present` and keeps it, even when a newer release exists. If it lacks any of them, the run fails, because modifying, updating or repairing is not supported yet. Other instances, such as the image's IntPreview, are never touched; the `visual-studio-others` check proves it.
- **The Windows step always restarts the box**, also when the settings already match. That ends any session signed in to the box.
- **An escalation restart can interrupt the Visual Studio install.** The install is started again once. If the interrupted install left an incomplete instance at the path, the second start fails with "Modifying or repairing an instance is not supported yet."
- **Hot reload is `dotnet watch` hot reload as SYSTEM.** Visual Studio IDE hot reload needs devenv in a signed-in session and is not tested.
- **A missing box is created, and never deleted.** With `createIfMissing: true` and a `pool`, Apply creates the box, which is billed from then on, and waits up to 90 minutes for it to be provisioned. If creation fails or times out, or a later step fails, the box is left as it is: apply the same plan again to continue on it, or delete it yourself. A box that already exists is used as it is and started if it is stopped; resetting it is not supported yet. The plan hash does not depend on whether the box exists, so the same approved plan works for the first run and for a rerun.
- **The first sign-in is not verified.** That the first user to sign in sees the configured display language is still unproven.

### What happens on the box

Every box-side step is a Dev Center customization task (`~/powershell`, `runAs: System`). It runs as SYSTEM in session 0 under Windows PowerShell 5.1, even while you are disconnected. Each task's script is a hash-pinned file from [`scripts/devbox`](scripts/devbox), sent inline with its arguments.

A user-session run has these steps:

1. **Prepare** ([`Initialize-DevBox.ps1`](scripts/devbox/Initialize-DevBox.ps1)):
   - Creates `C:\ProgramData\akadevmon`, which Administrators own and users can only read, and finds the signed-in user.
   - Downloads the pinned Copilot CLI and checks its SHA-256.
   - Creates a fresh RSA-3072 key for this run and prints its public key. The private key is protected with DPAPI (machine scope), and only SYSTEM, Administrators and you can read it.
   - Registers the Visual Studio helper task.
   - Then, when `dotnetSdks` is set, one task per SDK ([`Install-DevBoxDotnetSdk.ps1`](scripts/devbox/Install-DevBoxDotnetSdk.ps1)) installs it if `dotnet --list-sdks` does not list it yet:
     - It downloads the installer from `builds.dotnet.microsoft.com` and checks the SHA-512 from the plan.
     - It runs the installer with `/install /quiet /norestart`.
2. **Stage** ([`Write-DevBoxFile.ps1`](scripts/devbox/Write-DevBoxFile.ps1)):
   - Writes the launcher, the Visual Studio helper, `HANDOFF.md`, the prompt and the smoke project with its generated `nuget.config` and, when SDKs are pinned, `global.json`. It checks the SHA-256 of each.
   - Helpers go to an admin-only `bin` folder. Run inputs go to `runs\<run-id>`.
3. **Start** ([`Start-DevBoxRun.ps1`](scripts/devbox/Start-DevBoxRun.ps1)):
   - The host encrypts your GitHub token to the box's public key with RSA-OAEP. Only the ciphertext leaves the host.
   - The task rechecks the staged inputs and saves the ciphertext as `token.enc` in the run folder.
   - It starts scheduled task `akadevmon-copilot` in your session (logon type Interactive, limited rights).
4. **Run** ([`Invoke-CopilotRun.ps1`](scripts/devbox/Invoke-CopilotRun.ps1)):
   - As you, the launcher decrypts the token, deletes `token.enc`, and passes the token only as `COPILOT_GITHUB_TOKEN`.
   - It then runs `copilot -p <prompt> --allow-all --no-ask-user` with the run folder as working directory.
   - The agent follows `HANDOFF.md`:
     - It checks Visual Studio with `vswhere`.
     - If needed, it asks the elevated helper ([`Invoke-VsElevated.ps1`](scripts/devbox/Invoke-VsElevated.ps1)) to install, update or modify it.
     - It runs the staged smoke project, which opens the URL headed in Microsoft Edge and saves a screenshot, a video and a trace.
     - It writes `result.json`.
5. **Poll** ([`Get-DevBoxRunStatus.ps1`](scripts/devbox/Get-DevBoxRunStatus.ps1)): every `pollSeconds`, a task reports the run state, for up to `runMinutes` plus 15 minutes.
6. **Complete** ([`Complete-DevBoxRun.ps1`](scripts/devbox/Complete-DevBoxRun.ps1)):
   - Stops the run if it is still going, and deletes the token material and any pending helper request.
   - Records facts that the agent cannot change: the scheduled task's result, `vswhere`, and whether any installer log says "Unable to download the channel manifest".
   - Zips them with the run folder, without build output.
7. **Fetch** ([`Read-DevBoxEvidence.ps1`](scripts/devbox/Read-DevBoxEvidence.ps1)):
   - Tasks return the zip as base64 in 1 MB chunks.
   - The host checks the zip's length and SHA-256 and refuses more than 40 MB. It then extracts the zip with the same entry checks as VM test runs.

The Visual Studio helper is scheduled task `akadevmon-vs-elevated`. It runs as you at the highest run level, and your normal session may start it. It is the only elevation path, because nobody can answer UAC on an unattended box. It reads one JSON request from `C:\ProgramData\akadevmon\requests`, accepts only `install`, `update` or `modify`, and runs only the signed Visual Studio Installer. It is limited to the channel, edition, install path and components of the plan, and to `maxAttempts` runs. It refuses to run as SYSTEM.

A System-only run has no Copilot CLI, token, handoff, helper or polling:

1. **Windows**, when `windows` is set:
   - [`Install-DevBoxLanguage.ps1`](scripts/devbox/Install-DevBoxLanguage.ps1) starts `Install-Language` in a detached SYSTEM scheduled task (`akadevmon-lang`), because it takes longer than a customization task should run.
     - A task checks its state every minute, for up to 60 minutes.
     - An interrupted install is started again, at most 3 times in all.
   - [`Set-DevBoxLocale.ps1`](scripts/devbox/Set-DevBoxLocale.ps1) applies the machine settings:
     - It sets the system locale, the preferred UI language and the time zone.
     - It sets SYSTEM's formats, location and languages, and copies them to the welcome screen and to new user profiles. Profiles that already exist keep their own settings.
   - The host restarts the box, and the same script reads the settings back.
2. **Prepare** (`Initialize-DevBox.ps1 -Mode System`):
   - Creates `C:\ProgramData\akadevmon` with the same permissions and prints `SYSTEM_OK`.
   - It does not download Copilot CLI or register any task.
   - The .NET SDKs are then installed as in a user-session run.
3. **Visual Studio**, when `visualStudio` is set ([`Install-DevBoxVisualStudio.ps1`](scripts/devbox/Install-DevBoxVisualStudio.ps1)):
   - It records every instance with `vswhere` first. If an instance at the planned path already has every workload, component and language, it reports `present` and stops; the instance is kept and not updated (`ifInstalled` `keep`). An incomplete instance, or one that lacks something, fails the run, because modifying or repairing is not supported yet.
   - Otherwise it downloads the planned public bootstrapper, checks its SHA-256 and Microsoft signature again, and starts it in a detached SYSTEM scheduled task (`akadevmon-vs`) with `--installPath <path> --add <workloads and components> --addProductLang <languages> --quiet --wait --norestart`. It never passes `update` or `modify`, and never names another instance.
   - A task checks its state every minute, for up to 120 minutes. An interrupted install is started again once. Exit codes 0 and 3010 count as success, and the result is saved in `vs-install.json` with the instance before and after and any installer log lines that mention IMDS, vsdrop, sign-in failures or the channel manifest. It is kept in `C:\ProgramData\akadevmon\vs\runs\<run>`, outside the run's `verify` folder, because staging refuses a run that has already started; the Complete step adds it to the evidence.
4. **Stage** (`Write-DevBoxFile.ps1`): writes the smoke project with its generated `nuget.config` and `global.json`.
5. **Smoke** ([`Invoke-DevBoxSmoke.ps1`](scripts/devbox/Invoke-DevBoxSmoke.ps1)): as SYSTEM, it does the following:
   - Rechecks the staged files.
   - Builds the smoke project.
   - Runs Playwright's `install chromium`.
   - Opens the URL in the bundled Chromium, headed in session 0 or headless, and saves a screenshot, a video and a trace.
   - Records the SDK version and each exit code in `smoke.json`.
6. **Hot reload**, when `hotReload` is set ([`Invoke-DevBoxHotReload.ps1`](scripts/devbox/Invoke-DevBoxHotReload.ps1)): as SYSTEM, with `DOTNET_CLI_UI_LANGUAGE=en`, it does the following:
   - Rechecks the staged `nuget.config`, and creates a minimal ASP.NET Core app whose only endpoint answers `HR_V1`, next to the staged `global.json`.
   - Starts `dotnet watch --non-interactive` on `127.0.0.1:<port>`, waits until the app answers, and records the app process's PID and start time.
   - Changes the source to answer `HR_V2`, waits for the new answer and records the PID and start time again.
   - Stops the whole process tree, checks that no process of it is left and that the port is free, and saves `hotreload.json` with the `dotnet watch` log.
7. **Complete** and **Fetch**, as in a user-session run.

If a customization group stays `NotStarted`, apply queues a trivial nudge group after 3 minutes; a new group often releases a stuck one. Apply also queues a nudge right after it starts or creates the box.

- A System-only run then restarts the box after 5 more minutes and nudges again, at most twice per run. A restart ends any session that is signed in to the box.
- A user-session run never restarts the box, because it needs your session. It fails with instructions instead.

### Verification

The host ignores the agent's own verdict in `result.json` and passes the run only when every check passes:

| Check | Runs in | Passes when |
| --- | --- | --- |
| `facts` | Both modes | `system/facts.json` was recorded for this run. |
| `copilot-exit`, `copilot-task` | User-session runs | Copilot CLI and its scheduled task exited with 0. |
| `finished-in-time` | User-session runs | The host did not have to stop the run. |
| `smoke` | System-only runs | `system/smoke.json` is for this run, and the build, `install chromium` and the smoke test exited with 0. |
| `visual-studio` | With `visualStudio` | `vswhere` shows the configured channel, edition and path, complete and launchable, at the minimum version or later. In System-only runs, there is no minimum; the detail shows the installed version and the channel's build when the plan was made. |
| `visual-studio-components` | With `visualStudio` | `vswhere -requires` matches that instance. |
| `visual-studio-manifest` | User-session runs with `visualStudio` | No installer log says "Unable to download the channel manifest". |
| `visual-studio-install` | System-only runs with `visualStudio` | `system/vs-install.json` is for this run and this bootstrapper. Either the instance was already there with everything (`present`, kept), or the installer exited with 0 or 3010 and installed the channel's planned build or a later one. The host saw the same state. |
| `visual-studio-languages` | System-only runs with `visualStudio` | The instance has every language in `languagePacks`. |
| `visual-studio-others` | System-only runs with `visualStudio` | Every other instance seen before the step is still there, at the same version, complete and launchable as before. |
| `dotnet-sdk` | With `dotnetSdks` | The SYSTEM task reported every SDK installed. In System-only runs, the smoke build also used the SDK that `global.json` pins. |
| `windows-locale` | With `windows` | After the restart, the system locale, the formats of SYSTEM, the welcome screen and new users, the time zone and the UI language match. The language may read as its neutral form, such as `ja` for `ja-JP`. |
| `hot-reload` | With `hotReload` | `system/hotreload.json` is for this run. The app answered `HR_V1`, then `HR_V2` after the edit, with the same PID, process start time and app start time, using the pinned SDK. |
| `hot-reload-cleanup` | With `hotReload` | No process of the `dotnet watch` tree and no new build server is left, and the port is free. |
| `playwright-png`, `playwright-webm`, `playwright-zip` | Both modes | The screenshot, video and trace exist and have valid file signatures. |
| `playwright-result` | Both modes | The smoke test reports exit code 0 with the planned browser, headed or headless as planned. |
| `secret-scan` | Both modes | No GitHub token, JWT or SAS signature pattern is found in any file, including inside the trace. |

An exit code of 0 from `setup.exe` is not enough, because `setup.exe update` can exit with 0 from a cached manifest without updating anything. The `windows-locale` check cannot show what the first sign-in looks like.

### Security trade-offs

- **Task parameters are not secret.** The Dev Center API returns them when a customization group is read, and the task log echoes them. They carry only the scripts, hashes and the encrypted token, never a token, password or SAS. The key that decrypts the token is new for every run and is deleted when the run completes.
- **Copilot CLI runs as you, with `--allow-all`.** Anything the agent does, it does with your rights on the box and your GitHub token, and it uses AI credits. The handoff tells it what not to do, but that is an instruction, not a boundary.
  - You are a local administrator on the box, so the helper limits what the agent is asked to elevate. It does not stop a determined process from elevating some other way.
  - Run only on boxes you are prepared to reset.
- **The evidence is partly produced by the agent.** The facts, `vswhere` output and installer-log scan come from SYSTEM tasks. The Playwright files are written by code that the agent runs, so the checks prove that they exist and are well formed, not how they were made.
- **System-only runs run their code as SYSTEM.** No agent is involved, and no token or AI credits are used. However, the smoke project, its NuGet packages and Playwright's Chromium download from `cdn.playwright.dev` all run with full rights on the box.
  - The packages come only from `nugetSources`, but their transitive versions are not locked.
  - The Windows step changes machine-wide settings and restarts the box. Use only boxes that nobody else is using.
- **Playwright traces record network requests.** The secret scan covers common token formats in ASCII, UTF-8 and UTF-16 text, one level into zip files. It cannot prove that the evidence holds no secrets. Review the evidence before sharing it.

### Not yet verified on a box

The spike proved preparation, the token channel, an unattended Copilot CLI run, the elevated helper and headed Playwright on a disconnected box. On 2026-12-04 a full run of this tool passed all checks on `akadevmon-spike-01`:
- It took about 12 minutes end to end. Copilot CLI took 1.5 minutes and 3.19 AI credits.
- Staging used 7 tasks in one group, and the largest command was 6.2 KB. Both worked.
- The smoke project built and ran on the box.
- The resolved `latest` build matched the installed build.
- The box already had that build, so Visual Studio was not installed or updated.

These are still open:

- **Unattended internal Visual Studio installs.** In the spike, the installer could not sign in to vsdrop when elevated ("UI is required"), although silent sign-in works at medium integrity. Until that is solved, expect the Visual Studio checks to fail when the box is below the minimum version. The plan warns about this.
- **The maximum length of a task command.** The host refuses commands over 7,500 characters; the limit Dev Center enforces is unknown.
- **The `latest` build version.** It is read from the channel manifest's `info.buildVersion`, and only major version 18 is supported.
- **Leftover customization groups.** Groups accumulate on the box; this tool does not delete them. Each status or fetch task adds roughly a minute.
- **The smoke project's dependencies.** It pins Microsoft.Playwright, but its transitive packages are not locked. Without `dotnetSdks`, it builds with whichever .NET SDK the box has.
- **System-only runs.** On 2026-12-06 a System-only run of this tool, with `.agency/devbox.system.example.json`, passed all checks on `akadevmon-spike-02` in about 15 minutes:
  - The ja-JP language pack was already on the box, so the language step finished at once.
  - The machine localization was applied and the box restarted. The settings read back as ja-JP and Tokyo Standard Time for SYSTEM, the welcome screen and new users.
  - After the restart, the next customization group stayed `NotStarted` until the second nudge, about 4 minutes after the box came back. No escalation restart was needed.
  - .NET SDK 10.0.404 was already present.
  - The smoke project restored from the NuGet feed proxy and built with that SDK. It ran headed in Playwright's bundled Chromium as SYSTEM and saved a screenshot, a video and a trace.

  Separate spike scripts, each run as a SYSTEM customization task on the same box, proved the steps the run skipped:
  - Bundled Chromium as SYSTEM: `install chromium` took 14 seconds. Edge exited with code 1002.
  - .NET SDK 10.0.404 installed in 49 seconds, next to the image's SDK.
  - The ja-JP language pack installed in 14.6 minutes in a detached task.
  - The NuGet feed proxy worked anonymously when nuget.org failed.

  On 2026-12-07, two more spike scripts on the same box, each a SYSTEM customization task with nobody signed in, proved the steps that bundles add:
  - Public Visual Studio 18.12.1 Enterprise with the ManagedDesktop workload, in English and Japanese, installed as a new instance with exit code 0 in 231 seconds, complete and launchable. The installer's update check for the image's IntPreview channel tried IMDS and vsdrop and failed without effect; the new install needed no sign-in, and the IntPreview instance was unchanged.
  - `dotnet watch` hot reload with .NET SDK 10.0.404: the app answered `HR_V2` about 1 second after the edit from the same process, and its process tree and port were cleaned up.

- **The runnable bundle.** On 2026-12-07, the bundle (then `.agency/bundles/spike-02-ja-vs18.md`) ran on the same box with `-Bundle`, Plan then Apply, and passed all 16 checks in 16 minutes:
  - The language step, the localization with its restart, and the read-back took 9 minutes, including two nudges after the restart.
  - .NET SDK 10.0.404 and the public Visual Studio instance from the spike were already there. The run reported both `present`, kept the instance as it was, and found the IntPreview instance unchanged.
  - The smoke test took about 1 minute.
  - The hot reload test was ready in 14.5 seconds. The app answered `HR_V2` 2.1 seconds after the edit from the same process, and nothing was left running.

- **Creating the box.** Later on 2026-12-07, `akadevmon-spike-02` was deleted and `.agency/bundles/spike-03-ja-vs18.md` ran Plan then Apply with nobody signed in. Apply created `akadevmon-spike-03` in the `VSVendors` pool and passed all 16 checks in 96 minutes, on the first try:
  - Creating the box took 38 minutes.
  - The ja-JP language pack installed from scratch through the run in 16 minutes, after two nudges.
  - The localization group stayed `NotStarted` after a nudge, so after 8 minutes the run restarted the box (3.7 minutes) and nudged again; the group then ran. With the planned restart and the read-back, which needed two more nudges, the localization took 21 minutes.
  - .NET SDK 10.0.404 installed in about 1.5 minutes.
  - Public Visual Studio 18.12.1 Enterprise installed through the run's own SYSTEM task in 304 seconds (exit 0), complete and launchable with ManagedDesktop, en-US and ja-JP; its installer logs were collected. The installer's update check for the image's IntPreview channel tried IMDS and vsdrop, without effect, and the IntPreview instance was unchanged.
  - The smoke test took 2 minutes and hot reload 1 minute; both passed as before.

  Still unproven:
  - That the first sign-in shows the configured display language.
  - What happens when the box restarts during a language pack or Visual Studio install.
  - The nudge and restart thresholds, which come from eight boots, one of them an escalation restart.
  - The customization task time limit.
  - Resetting a box, and creating one when the pool or image is unhealthy.
  - Updating, modifying or repairing a public Visual Studio instance, and installing internal Visual Studio builds, as SYSTEM.
  - Mocked Pester tests for the bundle reader, the Visual Studio step, the hot reload step and their checks. They were written but not run, and are kept in [`docs/wip/bundle-tests-unrun.patch`](docs/wip/bundle-tests-unrun.patch). The box creation wait has run tests.

## Run through Agency

From this repository:

```powershell
agency copilot --agent azure-dev-vm
```

Ask the agent to provision the VM described by `.agency/azure-dev-vm.json`. It will run preflight, show the full Azure CLI plan and plan hash, and request explicit approval before applying it.

To run headed tests on a provisioned VM, ask the agent to run the tests described by `.agency/vm-test-run.json`. A test run is planned and approved separately: approving a provisioning plan never approves a test run.

To use a Dev Box instead, ask the agent for a Dev Box run described by `.agency/devbox.json`, which may be a user-session run or a System-only run. It is also planned and approved separately.

The existing GitHub MCP server may remain enabled. It is not used for Azure provisioning, and no additional MCP server is required.

## Test as a local plugin

From a separate Git repository containing `.agency/azure-dev-vm.json`, load this checkout as a plugin:

```powershell
agency copilot `
  --plugin local:C:\path\to\agent-devtests `
  --agent agent-devtests:azure-dev-vm
```

For a local plugin, the namespace is the checkout directory name (`agent-devtests` above). The plugin uses `COPILOT_PLUGIN_ROOT` for its bundled scripts and reads configuration from the consumer repository.

## Publish to an Agency marketplace

This repository includes:

- `.github/plugin/plugin.json`, the Copilot plugin manifest.
- `.claude-plugin/plugin.json`, the Claude plugin manifest. Copilot accepts any one of the manifests, but the Claude engine requires this specific file, and both `agency plugin install` and `agency marketplace add` target every engine unless `--engine` is passed.
- `.claude-plugin/marketplace.json`, a catalog contributing the plugin.
- `agents/azure-dev-vm.md`, the plugin agent definition. It is intentionally kept identical to the repository-agent definition under `.github/agents`.

Agency acquires GitHub-hosted plugins through the GitHub CLI, not through Git's credential helper. Install and authenticate `gh` first, otherwise installation fails with `No GitHub accounts found`:

```powershell
winget install --id GitHub.cli
gh auth login --web --hostname github.com --git-protocol ssh --skip-ssh-key --clipboard
```

After pushing the repository to an approved GitHub organization, test direct installation:

```powershell
agency plugin install github:<org>/<repo>:. --engine copilot
agency plugin list --engine copilot
agency copilot --agent azure-dev-vm:azure-dev-vm
```

Consumers can register the repository as a custom marketplace:

```powershell
agency marketplace add --marketplace <org>/<repo> --engine copilot
```

Publication to Agency's curated company marketplace requires review and a change to the internally owned curated marketplace repository; the Agency CLI intentionally has no direct publish command.

## Run the provisioner directly

Plan with live Azure validation:

```powershell
pwsh -NoProfile -File .\scripts\Invoke-AzureDevVm.ps1 `
  -ConfigPath .\.agency\azure-dev-vm.json `
  -Plan
```

Apply only the exact reviewed plan:

```powershell
pwsh -NoProfile -File .\scripts\Invoke-AzureDevVm.ps1 `
  -ConfigPath .\.agency\azure-dev-vm.json `
  -Apply `
  -ExpectedPlanHash <64-character-plan-hash>
```

`-Offline` exists only for local tests and example generation. It skips Azure validation and must not be used as evidence that a real deployment is ready.

## Connect

The VM uses `AADLoginForWindows` and a system-assigned managed identity. For passwordless RDP, use a supported Windows client, select **Use a web account to sign in to the remote computer**, and connect using a private DNS hostname that matches the Entra device name. The web-account flow does not accept an IP address.

The client must reach the private subnet through an approved corporate connection. Conditional Access and tenant policy still apply.

On Windows 11 with `interactiveTestSession` enabled, connecting disconnects the test user's desktop until the VM restarts.

## Troubleshoot and lifecycle

Inspect the VM and extensions:

```powershell
az vm show --resource-group <resource-group> --name <vm-name> --show-details
az vm extension show --resource-group <resource-group> --vm-name <vm-name> --name AADLoginForWindows
az vm get-instance-view --resource-group <resource-group> --name <vm-name>
```

Stop compute charges while retaining disks:

```powershell
az vm deallocate --resource-group <resource-group> --name <vm-name>
```

Deletion is intentionally outside the agent workflow. Review all resources in the target resource group before deleting the VM or resource group.

After a failed test run, the VM may keep `C:\ProgramData\Agency\TestRuns\<run-id>` for diagnosis. If the runner failed, its `results\content\logs` folder holds the runner log and the output of each phase. Delete the folder as an administrator once it is no longer needed. If apply itself was interrupted, the Run Command `agency-test-run` and the scheduled task `\Agency\TestRun-<run-id>` may also remain:

```powershell
az vm run-command delete --resource-group <resource-group> --vm-name <vm-name> --run-command-name agency-test-run --yes
```

Evidence blobs stay in the container until a lifecycle management rule or a person deletes them.

On a Dev Box, each run leaves the following behind:

- `C:\ProgramData\akadevmon\runs\<run-id>` and `C:\ProgramData\akadevmon\verify\<run-id>\evidence.zip`, which an administrator on the box can delete;
- its customization groups (`akadevmon-<run-id>-…`), including any nudge groups, which this tool does not delete;
- the .NET SDKs it installed, and the language pack and machine-wide language settings of a `windows` step. This tool does not remove or revert them.

The scheduled tasks `akadevmon-copilot` and `akadevmon-vs-elevated` are reused by later user-session runs. The language task `akadevmon-lang` is removed once it reports its result. If apply is interrupted after Copilot CLI started, the error says whether the run was stopped and where its evidence is.

## Test

Tests never contact Azure, Dev Center, GitHub, vsdrop, Azure DevOps or the .NET release metadata. They exercise local validation and deterministic planning. Apply logic, including test runs, Dev Box runs and evidence download, runs against a mocked Azure CLI, vsdrop and Azure DevOps requests against a fake HTTP handler, and argument passing is checked with a stand-in process. .NET release metadata requests are mocked. On Windows, VM-side and box-side scripts are also parsed or run under Windows PowerShell 5.1, and box commands are round-tripped through `powershell.exe -EncodedCommand`. Pester 5 or later is required:

```powershell
pwsh -NoProfile -Command "Import-Module Pester -MinimumVersion 5.0; Invoke-Pester -Path .\tests -Output Detailed"
```
