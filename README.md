# NVIDIA Driver Updater

<p align="left">
  <img src="assets/icon-preview.png" alt="NVIDIA Driver Updater icon" width="72" />
</p>

A minimal, zero-dependency Windows desktop app for checking, safely clean-installing, and verifying NVIDIA GPU drivers while preserving your settings.

Works on any Windows 10/11 PC (desktop or laptop) with an NVIDIA GPU.

## Features

- **Automatic GPU detection**: Queries WMI and NVIDIA's official lookup API to detect your exact desktop or laptop GPU and driver track (Game Ready or Studio).
- **Safety gates**:
  - Configurable **soak period** (default 14 days) so brand-new buggy releases are skipped unless you explicitly override them.
  - Configurable **version blocklist** (e.g. drivers with known issues).
  - **Authenticode signature verification** (`O=NVIDIA Corporation`) before anything runs.
  - **NVDisplay.Container idle disk-write check** in Verify to catch SSD write-loop regressions.
  - **Windhawk ShadowPlay mod auto-detection**: if the `shadowplay-do-not-disable` Windhawk mod is installed, automatically preflights `nvd3dumx.dll` before installing and verifies the live patch afterwards.
- **One-click Update / Install flow**:
  - Downloads and verifies the installer, snapshots your current settings (display layout, ShadowPlay registry, NVIDIA App settings, optional audio/custom hooks), creates a Windows Restore Point + HKLM/DRS backup, runs a clean install (`-s -clean -noreboot -noeula`) in a single UAC prompt, and restores your settings.
  - Never reboots your PC automatically.
- **Portable per-PC configs**:
  - Import, export, edit, or auto-detect `config.json` directly from the app (`Config...`).
  - Optional support for NVIDIA Profile Inspector `.nip` merge imports, custom preflight/verify scripts, and monitor color/output checklists.

## Install

Requirements: Windows 10/11 x64 (uses built-in .NET Framework 4.x and PowerShell, no extra SDKs needed). 7-Zip is optional (only needed if you exclude installer components or run package preflight scripts).

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
```

This compiles `NvDriverUpdater.exe` and installs it to `%LOCALAPPDATA%\NvDriverUpdater` with Start Menu and Desktop shortcuts.

## Portable Mode

Create an empty file named `portable.txt` next to `NvDriverUpdater.exe` to store `config.json`, `state.json`, `snapshots\`, and `work\` inside a local `data\` folder instead of `%LOCALAPPDATA%\NvDriverUpdater`.

## Optional: ShadowPlay Protected-Content Fix (Windhawk)

If you use the Windhawk [`shadowplay-do-not-disable`](https://github.com/leumasme) mod to stop NVIDIA Instant Replay from shutting off on protected content or capture-excluded windows:

- **Auto-detected:** When `checks.autoDetectShadowplayMod` is `true` (the default), the app automatically detects if `shadowplay-do-not-disable` is installed in Windhawk.
- **Pre-install preflight:** Before installing a new driver, it inspects `nvd3dumx.dll` inside the downloaded NVIDIA package (requires 7-Zip) and warns you if the mod's byte-patch pattern no longer matches.
- **Post-install verify:** During **Verify**, it checks that the Windhawk service is running, the mod DLL is loaded in `nvcontainer.exe`, and the live memory patch is active.
- **Not using it?** If the mod isn't installed, this check is skipped automatically (or set `"autoDetectShadowplayMod": false` in `config.json`).

## Configuration

On first launch, `config.json` is auto-generated for your PC. See [config.example.json](config.example.json) for all available fields.
