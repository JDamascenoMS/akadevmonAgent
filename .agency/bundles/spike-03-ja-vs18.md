# akadevmon bundle: new Dev Box with public VS 18 on Japanese Windows, Chromium smoke and dotnet watch hot reload

> **Runnable bundle v1.** Every item here has been proven on Dev Box with nobody signed in. Everything runs as SYSTEM customization tasks; the box is never signed in to.
>
> - **What the host reads:** only the fenced blocks tagged `json akadevmon`. Their top-level keys are merged (a duplicate key is an error); each `test` block adds one test, in file order.
> - **Not supported yet** (the plan fails with a clear message): resetting a box, internal VS channels (`int.main`, `IntPreview`), a pinned VS version, Edge or headed-in-a-session tests, `dotnet-test` and `agent` tests, test sources from repos, `windowsSdk`, and any `afterRun` other than `keep`.
>
> Run it: see "Run a bundle yourself" in `README.md`.

## 1. Machine

```json akadevmon
{
  "schemaVersion": 1,
  "machine": {
    "target": "devbox",
    "profile": "../devbox.vsvendors.profile.json",
    "devBox": { "name": "akadevmon-spike-03", "pool": "VSVendors", "createIfMissing": true }
  }
}
```

- **`createIfMissing: true`:** if the box does not exist, Apply creates it in `pool` (here `VSVendors`: the `vs-vendors` image, Windows 11 Enterprise 25H2, 16 vCPU, 64 GB) and waits up to 90 minutes for it to be provisioned. It is billed from then on. Apply never deletes it, also when a later step fails.
- If the box already exists, it is used as it is (started if it is stopped or hibernated). A box that is still being created is waited for.
- The plan checks read-only that the pool exists and that you have a free Dev Box slot in the project (`VSVendors` allows 4 per user).
- `profile` is relative to this file. It holds only the tenant and the Dev Center endpoint and project.

## 2. Windows

```json akadevmon
{
  "windows": {
    "displayLanguage": "ja-JP",
    "regionalFormat": "ja-JP",
    "systemLocale": "ja-JP",
    "timeZone": "Tokyo Standard Time"
  }
}
```

- A SYSTEM task installs the language pack if needed (a pack that is already there finishes at once), then sets the system locale, the time zone and the defaults copied to the welcome screen and new user profiles. The host then restarts the box once, also when the settings already matched, and reads them back.
- The first user to sign in afterwards gets Japanese. A profile that already exists keeps its own language.

## 3. SDKs

```json akadevmon
{
  "sdks": {
    "dotnet": [
      {
        "channel": "10.0",
        "version": "10.0.404",
        "sha512": "c86b0aeb8c5ce0cd6dd290fb2b10bb112302d849d05cbcbcbc0ed4e5a15f66d1376e05bc77910bf66580d6a779390ec863e2bd6e51e7e21880d587b8b30c7b08"
      }
    ]
  }
}
```

- Installed machine-wide by a SYSTEM task from builds.dotnet.microsoft.com if it is missing, checked against the SHA-512. Image SDKs stay installed.
- The run's `global.json` pins the first SDK, so the tests below use it.

## 4. Visual Studio

```json akadevmon
{
  "visualStudio": {
    "majorVersion": 18,
    "channel": "Release",
    "version": "latest",
    "edition": "Enterprise",
    "workloads": ["Microsoft.VisualStudio.Workload.ManagedDesktop"],
    "languagePacks": ["en-US", "ja-JP"],
    "ifInstalled": "keep"
  }
}
```

- **Public Visual Studio only.** The plan follows `aka.ms/vs/18/stable`, downloads today's bootstrapper on the host, checks its SHA-256 and Microsoft signature, and records the URL, SHA-256 and channel build in the plan hash. A new public release changes the hash, so Apply needs a new plan.
- **On the box** a detached SYSTEM scheduled task downloads the same bootstrapper, checks the SHA-256 and signature again, and installs a new instance in `C:\Program Files\Microsoft Visual Studio\18\Enterprise` with `--quiet --wait --norestart`. The host polls it every minute.
- **`ifInstalled: keep`:** if an instance at that path already has every workload and language, it is kept as is and never updated. An instance there that lacks something fails the run ("not supported yet"); nothing is modified or repaired.
- Other instances (such as the image's IntPreview) are never touched; the evidence checks they are unchanged.

## 5. Tests

### Smoke: Playwright with bundled Chromium

```json akadevmon
{
  "test": {
    "id": "smoke",
    "kind": "playwright-smoke",
    "browser": "chromium",
    "headless": false,
    "url": "https://playwright.dev",
    "nugetSources": ["https://packagefeedproxy.microsoft.io/nuget/v3/index.json"]
  }
}
```

- Builds the smoke project with only the listed NuGet sources, installs Playwright's Chromium and opens the page as SYSTEM. `headless: false` still has no visible desktop (SYSTEM runs in session 0); it records a screenshot, a video and a trace.
- It must be listed first.

### Hot reload: dotnet watch

```json akadevmon
{
  "test": {
    "id": "hot-reload",
    "kind": "dotnet-watch-hot-reload",
    "port": 5199
  }
}
```

- Creates a minimal ASP.NET Core app that answers `HR_V1`, runs `dotnet watch` as SYSTEM, edits the source to `HR_V2`, and checks the app answers `HR_V2` from the same process (same PID and start time, so no rebuild or restart). Then it stops the whole process tree and checks the port is free.
- This is `dotnet watch` hot reload, not Visual Studio's: IDE hot reload needs devenv in a signed-in session.

## 6. Run settings

```json akadevmon
{
  "run": {
    "afterRun": "keep",
    "taskMinutes": 20
  }
}
```

- `afterRun: keep` leaves the box running. The evidence (logs, vswhere, screenshots, hot reload result) is downloaded to the host and scanned for secrets.
