# akadevmon bundle: VS int.main on Japanese Windows 11, Playwright smoke and a new-project check

> **Proposal, bundle v1 (draft).** One file describes one run, in this order: machine, Windows, SDKs, Visual Studio, tests, then run settings.
>
> **Runnable today:** only the subset in [`.agency/bundles/spike-03-ja-vs18.md`](../../.agency/bundles/spike-03-ja-vs18.md) (`Invoke-DevBoxRun.ps1 -Bundle`), which can also create a missing box (`pool` and `createIfMissing`). This proposal uses int.main, reset, agent tests and other parts that the runnable reader rejects with "not supported yet".
>
> - **What the host reads:** only the fenced blocks tagged `json akadevmon`. Each block is a fragment of one JSON document. The host merges their top-level keys (a duplicate key is an error) and validates the result against `bundle.schema.json`.
> - **Tests:** each `test` block is paired with the Markdown under the same heading. That text goes to the on-box Copilot agent as its instructions.
> - **Profile:** infrastructure that rarely changes stays in the profile, `.agency/devbox.json` or `.agency/azure-dev-vm.json`. That covers the tenant, Dev Center endpoint, subscription, network and Copilot CLI pin.

## 1. Machine

```json akadevmon
{
  "schemaVersion": 1,
  "machine": {
    "target": "devbox",
    "profile": ".agency/devbox.json",
    "devBox": {
      "pool": "cti-win11-25H2",
      "name": "akadevmon-ja-01",
      "createIfMissing": true
    }
  }
}
```

- `target` is `devbox` or `azureVm`. For `azureVm`, use `azureVm.size` and `azureVm.image` with an `azure-dev-vm.json` profile.
- On Dev Box, **the pool is the Windows image**. The VSVendors pools today are:
  - `VSVendors*`: `vs-vendors`, 25H2.
  - `cti-win10`: 22H2.
  - `cti-win11`: 23H2.
  - `cti-win11-25H2`: 25H2.
  - `*-languagepack`: Windows 10 22H2 and Windows 11 23H2.
  - `*-intpreview-languagepack`: Windows 10 and 11 22H2, and Windows 11 "24H2" (it reports 25H2).
  - `cti-win11-26H2-intpreview-arm64`.
- An existing box keeps its image, so changing the Windows version means a new box.
- A new box needs **one user connect** before the run can continue, because the interactive task needs a signed-in session.

## 2. Windows

```json akadevmon
{
  "windows": {
    "version": "11 25H2",
    "architecture": "x64",
    "displayLanguage": "ja-JP",
    "regionalFormat": "ja-JP",
    "systemLocale": "ja-JP",
    "inputMethods": ["ja-JP"],
    "timeZone": "Tokyo Standard Time"
  }
}
```

- **Version and architecture are checked, not installed.** On Dev Box they come from the pool. The host fails the plan if the pool's image doesn't match, and verifies again on the box with `Get-ComputerInfo`.
- **The language is applied before the user's first sign-in:**
  - A System task runs `Install-Language <lang> -CopyToSettings`, then `Set-WinSystemLocale` and the time zone, then restarts the box.
  - The user's profile is then created already localized.
  - On a box whose profile already exists, changing the display language needs sign-out and sign-in, which means one user connect.
- **Verified in the user's session** with `Get-WinUILanguageOverride`, `Get-Culture`, `Get-WinSystemLocale` and `Get-TimeZone`.
- `inputMethods` and `timeZone` are optional. Leave out every language field for en-US.

## 3. SDKs

```json akadevmon
{
  "sdks": {
    "dotnet": [
      { "channel": "10.0", "version": "latest", "quality": "ga" }
    ],
    "windowsSdk": "10.0.26100"
  }
}
```

- **.NET SDK:** `version` is `latest` or an exact version such as one from a repo's `global.json`.
  - The host resolves `latest` to an exact version and records it in the plan hash.
  - It is installed machine-wide by a System task, checked against the release metadata's hash.
  - It passes when `dotnet --list-sdks` on the box lists it.
- **Windows SDK:** `windowsSdk` becomes the Visual Studio component `Microsoft.VisualStudio.Component.Windows11SDK.<build>`.
- **Image SDKs stay installed.** For example, `vs-vendors` ships .NET SDK 11.0.100. Pin the SDK in the test repo's `global.json` if the test depends on it.

## 4. Visual Studio

```json akadevmon
{
  "visualStudio": {
    "majorVersion": 18,
    "channel": "int.main",
    "version": "latest",
    "edition": "Enterprise",
    "workloads": [
      "Microsoft.VisualStudio.Workload.ManagedDesktop",
      "Microsoft.VisualStudio.Workload.NetWeb"
    ],
    "components": [],
    "languagePacks": ["en-US", "ja-JP"]
  }
}
```

- `channel` is `int.main` or `IntPreview`.
- `version` is one of:
  - `latest`, which the host resolves from the channel manifest.
  - A minimum such as `18.15.12504.39`. An exact older build can't be installed.
  - `none`, to leave Visual Studio as it is on the image.
- **It passes when** vswhere on the box shows all of these:
  - The channel and edition.
  - A version at or above the resolved one.
  - All workloads, components and language packs.
  - `isComplete` and `isLaunchable`.
  - No "Unable to download the channel manifest" error in the installer logs.

## 5. Tests

Tests run in order in the signed-in user's desktop session, headed. Each test has its own timeout and evidence folder `$RUN\tests\<id>\`.

### T1: Playwright smoke suite

```json akadevmon
{
  "test": {
    "id": "pw-smoke",
    "kind": "dotnet-test",
    "source": {
      "type": "azureRepos",
      "organization": "contoso",
      "project": "WebApp",
      "repository": "WebApp.UITests",
      "commit": "0123456789abcdef0123456789abcdef01234567"
    },
    "projectPath": "tests/WebApp.UITests/WebApp.UITests.csproj",
    "settingsPath": "tests/WebApp.UITests/headed.runsettings",
    "filter": "TestCategory=Smoke",
    "nugetSources": ["https://packagefeedproxy.microsoft.io/nuget/v3/index.json"],
    "browser": "msedge",
    "timeoutMinutes": 30,
    "evidence": ["trx", "screenshots", "video", "trace"]
  }
}
```

- `nugetSources` replaces the repo's package sources for the run. nuget.org is blocked on the Dev Box network (TLS handshake failure), so a feed is needed.
- `browser` is `msedge` (needs a signed-in user session) or `chromium` (Playwright's bundled browser, which also works as SYSTEM with no user signed in).

The host runs it deterministically, with no agent judgment: it fetches the repo at the pinned commit and runs `dotnet test` with the filter and run settings. It passes when the exit code is 0 and the TRX has no failed tests.

### T2: New console app in Japanese Visual Studio

```json akadevmon
{
  "test": {
    "id": "vs-new-console-ja",
    "kind": "agent",
    "timeoutMinutes": 20,
    "expect": {
      "files": [
        "vs-start-window.png",
        "error-list.png",
        "build.log",
        "work/HelloJa/bin/Debug/net10.0/HelloJa.dll"
      ]
    }
  }
}
```

**Steps.** Follow these exactly and don't improvise beyond them:

1. Start the Visual Studio instance from section 4. Wait for the start window and save a screenshot of it as `vs-start-window.png`.
2. Create a C# Console App for .NET 10 named `HelloJa` in `work\HelloJa`.
3. Build the solution and save the build output as `build.log`.
4. Open the Error List and save a screenshot of it as `error-list.png`.
5. Close Visual Studio.

**Pass when** the build has 0 errors and the start window's UI text is Japanese.

**Checks.** The host checks every file in `expect.files`. The agent records its pass or fail and reasons in `result.json`. The host can review the screenshots with AI, so the box isn't the only judge.

## 6. Run settings

```json akadevmon
{
  "run": {
    "timeoutMinutes": 120,
    "vsMaxAttempts": 2,
    "evidence": ["screenshots", "video", "trace", "logs", "transcript"],
    "secretScan": true,
    "afterRun": "hibernate"
  }
}
```

- `afterRun` is `keep`, `hibernate`, `stop` or `delete`.
- The evidence is fetched to `devbox-evidence\<runId>\` on the host and scanned for secrets.

---

## Appendix: support in PR #2 as of 2026-12-06

| Section | Dev Box | Azure VM | Missing |
|---|---|---|---|
| 1 Machine | Existing box: start or resume works live. `pool` and `createIfMissing` are coded but never run live. | Coded but never run on a real VM. | Bundle parser and compiler; `afterRun`. |
| 2 Windows version | Chosen by pool, only when a box is created. | 3 images: Windows 11 24H2 Enterprise and Windows Server 2022 and 2025. | Version-to-pool check; facts captured on the box. ARM64 is untested, because the product pins the x64 Copilot CLI zip. |
| 2 Localization | Not supported. The `*-languagepack` pool contents are unknown. | Not supported. | System task before the first sign-in. `Install-Language` on Windows 10 is unverified. |
| 3 SDKs | Not supported; the image's SDK is used. | winget .NET 8, 9 or 10 (latest patch only). | Pinned .NET SDK installed machine-wide, then checked. |
| 4 Visual Studio | Channel and minimum version work; skip when already current is proven. The **unattended install or update is not proven** (auth). | Coded but not verified. | Auth path A, B or C; `languagePacks` (`--addProductLang`); exact build pins. |
| 5 Tests: `dotnet-test` | Built-in smoke URL only. | Azure Repos source, filter and run settings. | Azure Repos source on Dev Box. |
| 5 Tests: `agent` | Not supported. | Not supported. | Steps compiled into the HANDOFF, `expect` checks on the host, and a **desktop UI tool on the box**. Copilot CLI alone can run commands but can't click in VS. |

### Proven on `akadevmon-spike-02` with no user signed in (System tasks only), 2026-12-06

| Section | Result | Impact on the bundle |
|---|---|---|
| 1 Machine | `createIfMissing` created the box in about 40 min. Groups can stick at `NotStarted`; a nudge group usually releases them, and sometimes only a `dev-box restart` does. | The product needs nudge → restart → nudge handling. Budget 40 min for a new box. |
| 2 Localization | `Install-Language ja-JP` as SYSTEM: 14.6 min. System locale, UI language, time zone, Geo, keyboard, `.DEFAULT` and the Default user hive set before the first sign-in; verified after a restart. | Localization can be a System step before the first sign-in. That the first sign-in shows a Japanese UI is still unproven. |
| 3 SDKs | Pinned SDK 10.0.404 installed machine-wide with SHA-512 in 49 s, next to the image's 11.0.100. A smoke project built on it as SYSTEM in 22 s. | Pinned SDKs work. Add `global.json` pinning for test builds. |
| 4 Visual Studio | `modify` as SYSTEM failed (1603): the installer tried a managed identity via IMDS (HTTP 400 on Cloud PC), then internal packages failed to download, and the instance was left broken. A `--remove` modify repaired it. | Internal VS install or update still needs a user session on Dev Box. **Azure VM lead:** a VM managed identity with drop access might install unattended. |
| 5 Tests: Playwright | Edge as SYSTEM exits with code 1002. Edge as a temporary local user (password-logon task) never ran. **Bundled Chromium as SYSTEM works headless and headed in session 0**, with PNG, video and trace. | `browser: chromium` enables a System-only test mode. `msedge` needs a signed-in user. |
| Not provable without a user session | Copilot CLI with your identity, VS UI tests, Edge, the VS install or update, and the Japanese first sign-in. | Auto-logon is blocked on Cloud PC (`LogonUI` resets `AutoAdminLogon`), so these need one connect. |
