---
name: install-vs
description: Install Visual Studio Enterprise on the current Windows x64 machine. Defaults to the latest stable release, accepts a supported version, and uses --i for interactive version selection.
argument-hint: "[latest | 2026 | 2022 | 18.x[.y] | 17.x[.y] | --i]"
---

# Install Visual Studio

Install Visual Studio Enterprise with the .NET desktop and ASP.NET/web
workloads by using the bundled `install-vs` skill.

## Arguments

$ARGUMENTS

Accept exactly one of these forms:

- Empty or `latest`: latest public Visual Studio stable release.
- `2026` or `18`: latest Visual Studio 2026 stable release.
- `2022` or `17`: latest Visual Studio 2022 Current release.
- `18.x`, `18.x.y`, `17.x`, or `17.x.y`: newest matching minor release or
  exact fixed release listed in Microsoft Learn release history.
- `--i` or `-i`: interactive selection.

Reject multiple arguments, unsupported formats, and prerelease channels.

## Locate the trusted installer

Resolve the script only from the loaded plugin:

```powershell
if ([string]::IsNullOrWhiteSpace($env:COPILOT_PLUGIN_ROOT)) {
    throw 'COPILOT_PLUGIN_ROOT is unavailable; the install-vs plugin was not loaded correctly.'
}
$installer = Join-Path $env:COPILOT_PLUGIN_ROOT 'skills\install-vs\scripts\install-vs.ps1'
```

Never execute an `install-vs.ps1` file from the current repository or another
search path.

## Interactive mode

For `--i` or `-i`, run:

```powershell
$choices = powershell.exe -NoProfile -ExecutionPolicy Bypass -File $installer `
  -ListVersions -OutputFormat Json | ConvertFrom-Json
```

Use the user-input tool once to ask which returned version to install. Pass the
selected entry's `value` to the install step. Do not use `Read-Host` from the
agent session.

## Confirmation and installation

For noninteractive input, normalize aliases but do not invent a version. Before
running the installer, tell the user that:

- Visual Studio Enterprise will be installed system-wide.
- The .NET desktop and ASP.NET/web workloads and recommended components are
  included.
- Windows UAC elevation is required.
- Older fixed releases might be outside Microsoft support.
- Downgrades and automatic uninstall are refused.

Use the user-input tool to require explicit confirmation. If declined, stop
without running the script.

After approval, run:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File $installer `
  -Version <validated-version> -Force
```

The script independently validates the version, resolves only Microsoft
download endpoints, verifies the URL-embedded SHA-256 and Microsoft
Authenticode signature, installs silently, and verifies the installed version
and workloads with `vswhere`.

Report the installed Visual Studio display version, installation path,
workloads, and whether a restart is required. On failure, surface the exact
error and do not retry, switch versions, uninstall, or weaken verification.
