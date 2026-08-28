# Install Visual Studio

Agency plugin for installing a selected public Visual Studio Enterprise release
on Windows x64.

## Command

```text
/install-vs [version]
/install-vs --i
```

With no argument, `/install-vs` installs the latest stable Visual Studio
release. The command accepts `2026`, `2022`, `18`, `17`, a major/minor value
such as `18.9`, or an exact Microsoft-published release such as `18.9.2`.
`--i` provides an interactive version picker.

The installer includes the .NET desktop and ASP.NET/web workloads with
recommended components. It installs Visual Studio Enterprise system-wide and
requires UAC approval.

## Safety

- Microsoft download hosts only.
- URL-embedded SHA-256 and Authenticode validation before execution.
- Exact bootstrapper and installed-version verification.
- Explicit update/modify targeting for an existing Visual Studio instance.
- Completion polling after asynchronous Visual Studio Installer operations.
- No arbitrary workloads or installer arguments.
- No automatic downgrade, uninstall, restart, or retry.

## Test

The tests do not install or modify Visual Studio:

```powershell
Invoke-Pester .\tests\install-vs.Tests.ps1
```

## Support

- Contact: [v-jdamasceno@microsoft.com](mailto:v-jdamasceno@microsoft.com)
