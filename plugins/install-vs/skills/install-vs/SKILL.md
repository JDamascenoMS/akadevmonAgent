---
name: install-vs
description: >
  Install Visual Studio Enterprise on the current Windows x64 machine.
  Defaults to the latest public stable release, accepts Visual Studio 2026 or
  2022 aliases and Microsoft-published 18.x or 17.x fixed versions, and offers
  interactive selection through /install-vs --i. Installs the .NET desktop and
  ASP.NET/web workloads, verifies Microsoft download integrity and
  Authenticode signatures, elevates through UAC, and validates the result with
  vswhere. USE FOR: installing or updating Visual Studio Enterprise for .NET
  development. DO NOT USE FOR: Visual Studio Code, Build Tools, Community,
  Professional, preview channels, non-Windows hosts, ARM64/x86, unattended
  downgrade, uninstall, or arbitrary workload selection.
license: MIT
---

# Install Visual Studio Enterprise

Use `scripts/install-vs.ps1` to install a public Visual Studio Enterprise
release on the current Windows x64 machine.

## Invocation

The plugin exposes:

```text
/install-vs
/install-vs latest
/install-vs 2026
/install-vs 2022
/install-vs 18.9
/install-vs 18.9.2
/install-vs 17.14.39
/install-vs --i
```

No argument means the latest stable Visual Studio release. `--i` lists recent
Microsoft-published Visual Studio 2026 and 2022 releases and asks the user to
choose one.

## Installed product

- Visual Studio Enterprise, system-wide.
- `Microsoft.VisualStudio.Workload.ManagedDesktop`.
- `Microsoft.VisualStudio.Workload.NetWeb`.
- Recommended components for both workloads.

Edition and workload selection are intentionally fixed. Do not add arbitrary
installer arguments from user input.

## Version rules

- `latest`: current latest Visual Studio stable channel.
- `2026` or `18`: latest Visual Studio 2026 stable channel.
- `2022` or `17`: latest Visual Studio 2022 Current channel.
- `18.x` or `17.x`: newest fixed release with that minor version.
- `18.x.y` or `17.x.y`: that exact release, if Microsoft Learn lists an
  Enterprise bootstrapper for it.

Exact fixed releases can be outside Microsoft support. The script never
downgrades an existing instance. If a newer instance of the same product line
exists, it stops and instructs the user to manage rollback or uninstall
manually through Visual Studio Installer.

## Safety and verification

The script:

1. Rejects non-Windows and non-x64 hosts.
2. Accepts only the documented version grammar.
3. Resolves evergreen channel metadata or fixed releases from Microsoft Learn.
4. Allows only HTTPS downloads from
   `download.visualstudio.microsoft.com`.
5. Requires the download URL to contain a SHA-256 path segment and verifies the
   downloaded file against it.
6. Requires a valid Microsoft Corporation Authenticode signature.
7. Requires the bootstrapper product version to match the selected release.
8. Requests UAC elevation and installs silently with no automatic restart.
9. Targets an existing instance explicitly for update, then uses the signed
   installed `setup.exe` to add missing workloads.
10. Polls `vswhere` for up to four hours after installer operations that return
    asynchronously.
11. Verifies the exact product version and required workloads with `vswhere`.
12. Removes the temporary bootstrapper after installation.

Never bypass these checks, change edition/workloads, accept an alternate URL,
or automatically retry.

## Direct script usage

Latest stable:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File `
  "$env:COPILOT_PLUGIN_ROOT\skills\install-vs\scripts\install-vs.ps1"
```

Specific release:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File `
  "$env:COPILOT_PLUGIN_ROOT\skills\install-vs\scripts\install-vs.ps1" `
  -Version 18.9.2
```

Interactive console mode:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File `
  "$env:COPILOT_PLUGIN_ROOT\skills\install-vs\scripts\install-vs.ps1" `
  -Interactive
```

The slash command handles `--i` through the agent's user-input tool instead of
using console input.
