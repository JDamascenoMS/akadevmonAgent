# Agency Azure Development VM Agent

This repository contains an Agency-compatible GitHub Copilot agent that plans and provisions a private Azure Windows development VM. It installs selected .NET SDKs and Visual Studio workloads, enables Microsoft Entra sign-in, assigns VM-scoped login roles, and configures auto-shutdown. Visual Studio comes from the public 2022 release or, optionally, from an [internal build](#internal-visual-studio-builds). Optionally, a local test user signs in automatically so that [headed Playwright tests](#headed-test-runs) can run on the VM and upload their evidence.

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

## Prerequisites

- Agency with the GitHub Copilot engine.
- PowerShell 7.4 or later.
- Azure CLI authenticated to the configured tenant (`az login --tenant <tenant-id>`). On Windows, use the MSI or winget installation, which bundles Python next to `az.cmd`. Other batch-shim installations are refused.
- Azure permissions to create the VM and related resources, install VM extensions, and create VM-scoped role assignments. Restarting the VM is also required when `interactiveTestSession` is enabled.
- An existing VNet and subnet with approved private client connectivity, private name resolution, and outbound HTTPS access for Azure/Entra endpoints, `dot.net`, `aka.ms`, and Visual Studio downloads. Internal builds also need `vsdrop.microsoft.com` and the storage locations it redirects to. Headed test runs also need `dev.azure.com`, `api.nuget.org`, the Playwright browser downloads (except for `msedge`), and the evidence storage account.
- Same-tenant Entra user or group object IDs. Guest accounts cannot sign in through `AADLoginForWindows`.

The provisioning identity generally needs VM/resource creation rights and `Microsoft.Authorization/roleAssignments/write`. A user needs `Virtual Machine Administrator Login` or `Virtual Machine User Login`; Owner or Contributor alone does not grant VM sign-in.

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

## Run through Agency

From this repository:

```powershell
agency copilot --agent azure-dev-vm
```

Ask the agent to provision the VM described by `.agency/azure-dev-vm.json`. It will run preflight, show the full Azure CLI plan and plan hash, and request explicit approval before applying it.

To run headed tests on a provisioned VM, ask the agent to run the tests described by `.agency/vm-test-run.json`. A test run is planned and approved separately: approving a provisioning plan never approves a test run.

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

## Test

Tests never contact Azure, vsdrop or Azure DevOps. They exercise local validation and deterministic planning. Apply logic, including test runs and evidence download, runs against a mocked Azure CLI, vsdrop and Azure DevOps requests against a fake HTTP handler, and argument passing is checked with a stand-in process. On Windows, VM-side scripts are also run under Windows PowerShell 5.1 to check that invalid input is rejected before anything changes. Pester 5 or later is required:

```powershell
pwsh -NoProfile -Command "Import-Module Pester -MinimumVersion 5.0; Invoke-Pester -Path .\tests -Output Detailed"
```
