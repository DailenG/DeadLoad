# Deploying DeadLoad

One page for administrators who deploy DeadLoad to many computers: with Intune, an RMM tool,
scripts, Chocolatey or winget. What each install step does, monitoring and settings are in
[OPERATIONS.md](../OPERATIONS.md); the design decisions behind this page are ARCHITECTURE
[D29](../ARCHITECTURE.md#2-decisions) (the setup EXE), D45 (remembered options) and D46 (rollback,
restart codes and the detection rule).

Replace `<version>` with the version you deploy, for example the one in the release's file name.

## Packages

| Package | File | Use it for |
|---|---|---|
| Setup EXE | `DeadLoad-<version>-Setup.exe` (Releases page) | Intune Win32 apps, RMM tools, scripts, a double-click on one PC |
| Chocolatey | `deadload.<version>.nupkg` (same release; push it to your own feed) | Fleets already managed with Chocolatey |
| winget | `DeadLoad.DeadLoad` (once the manifest is accepted into the community repository) | Users and administrators who use winget |

All three run the same install steps. Every install, upgrade and repair needs administrator rights
(SYSTEM or an elevated administrator) and a 64-bit Windows 10 21H2 or later. No package ever
restarts the computer.

## Commands

### Setup EXE

Run from SYSTEM, an RMM agent, a script or an existing console, the setup is silent without being
told; `-DeployMode Silent` makes that explicit and is what the examples use.

| Task | Command |
|---|---|
| Install | `DeadLoad-<version>-Setup.exe -DeployMode Silent` |
| Install in report-only mode | `DeadLoad-<version>-Setup.exe -DeployMode Silent -ReportOnly 1` |
| Upgrade | the newer `DeadLoad-<version>-Setup.exe -DeployMode Silent` (remembered options apply) |
| Repair | `DeadLoad-<version>-Setup.exe -DeploymentType Repair -DeployMode Silent` |
| Uninstall | `DeadLoad-<version>-Setup.exe -DeploymentType Uninstall -DeployMode Silent` |
| Uninstall with the installed copy | `"%ProgramFiles%\DeadLoad\setup\DeadLoad-Setup.exe" -DeploymentType Uninstall -DeployMode Silent` (the `QuietUninstallString` of the Apps and features entry) |
| Uninstall and remove reports, logs, local settings and every user's DeadLoad folder | add `-PurgeData` to either uninstall command |

From PowerShell, start it with `&` or `Start-Process -Wait` and read `$LASTEXITCODE` or the
process exit code. Log: `%SystemRoot%\Logs\Software\DeadLoad_<version>_PSAppDeployToolkit_<Install|Repair|Uninstall>.log`.

### Chocolatey

| Task | Command |
|---|---|
| Install | `choco install deadload --source <folder or feed> -y` |
| Install in report-only mode | `choco install deadload --source <folder or feed> -y --params "'/ReportOnly'"` |
| Upgrade | `choco upgrade deadload --source <folder or feed> -y` (remembered options apply) |
| Repair | `choco upgrade deadload --source <folder or feed> -y --force` |
| Uninstall | `choco uninstall deadload -y` (add `--params "'/PurgeData'"` to remove reports, logs, local settings and every user's DeadLoad folder) |

### winget

| Task | Command |
|---|---|
| Install | `winget install --id DeadLoad.DeadLoad --exact --silent --accept-package-agreements --accept-source-agreements` |
| Upgrade | `winget upgrade --id DeadLoad.DeadLoad --exact --silent` |
| Repair | `winget repair --id DeadLoad.DeadLoad --exact` |
| Uninstall | `winget uninstall --id DeadLoad.DeadLoad --exact --silent` |

winget runs the same setup EXE (`--silent` is `-DeployMode Silent`; without it
`-DeployMode NonInteractive`, which shows progress but asks nothing) and asks for administrator
rights. For SYSTEM contexts (Intune, RMM) use the setup EXE directly.

## Switches

| Setup EXE | Chocolatey | Remembered | What it does |
|---|---|---|---|
| `-DeploymentType Install\|Repair\|Uninstall` | - | - | Default Install (also upgrades). Repair installs the same version again and never asks a question. |
| `-DeployMode Auto\|Interactive\|NonInteractive\|Silent` | - | - | Default: silent for SYSTEM, redirected input or output and existing consoles; interactive when double-clicked. |
| `-ReportOnly 1` / `-ReportOnly 0` | `/ReportOnly` / `/ReportOnly:0` | the choice is recorded, never applied again | 1 sets the local `ReportOnly` value: the scheduled runs measure and report and delete nothing (users can still clean their own temp files; OPERATIONS.md section 11). 0 removes the local value, so the scheduled runs clean up unless Group Policy sets report-only. Absent: the local value is left as it is (an interactive first install asks). |
| `-NoTray` | `/NoTray` (`/NoTray:false` turns it off) | yes | Do not start the tray now or at sign-in; removes the tray's Run value. |
| `-InstallAdmxLocally` | `/InstallAdmxLocally` (`/InstallAdmxLocally:false`) | yes | Copy the policy templates into `%SystemRoot%\PolicyDefinitions` (each upgrade refreshes them). |
| `-ResetOptions` | `/ResetOptions` | - | Forget the remembered options: only this run's switches apply, and are remembered. |
| `-PurgeData` | `/PurgeData` | - | Uninstall only: also remove `%ProgramData%\DeadLoad`, every local setting in `HKLM\SOFTWARE\DeadLoad`, every user's `%LOCALAPPDATA%\DeadLoad` and the tray's per-user values of signed-in users ([OPERATIONS section 5](../OPERATIONS.md#5-uninstall)). |
| `-SuppressRebootPassThru` | - | - | PSAppDeployToolkit: return 0 instead of 3010 or 1641. |
| `-TerminalServerMode` | - | - | PSAppDeployToolkit: install mode for Remote Desktop Session Hosts. |
| `-DisableLogging` | - | - | PSAppDeployToolkit: no log file. |

An unknown setup argument exits 87 before anything changes. An unknown Chocolatey parameter is a
warning; a value Chocolatey cannot read (`/ReportOnly:maybe`) fails the run.

## Remembered options

Install, upgrade and repair, from the setup EXE and from Chocolatey alike, remember the options in
`HKLM\SOFTWARE\DeadLoad\Setup` (ARCHITECTURE D45):

- `NoTray` and `InstallAdmxLocally` (REG_DWORD 0 or 1), always.
- `ReportOnly` (REG_DWORD), only when you chose it: given as a switch, or answered in the
  interactive first-install question.

A later install, upgrade or repair that does not pass `NoTray` or `InstallAdmxLocally` applies the
remembered value, so the same upgrade command (or none, as with Intune supersedence, `winget
upgrade` or `choco upgrade all`) keeps how each computer was set up. A switch you pass wins and is
remembered. To turn a remembered switch off: Chocolatey `/NoTray:false`; the setup EXE
`-ResetOptions` together with the switches you want. An uninstall removes the record. An upgrade
from 0.2.0, which remembered nothing, keeps what that install left: no tray Run value means
`NoTray`, `DeadLoad.admx` in the local PolicyDefinitions folder means `InstallAdmxLocally`.

`ReportOnly` is different on purpose. After the install the local value
(`HKLM\SOFTWARE\DeadLoad\ReportOnly`) is the setting the DeadLoad window and
`Set-DeadLoadSetting` / `Reset-DeadLoadSetting` change ([OPERATIONS.md](../OPERATIONS.md) section
11), and an upgrade must never undo that change silently. So the remembered `ReportOnly` is only a
record of what the deployment chose; it is never applied again. Precedence, highest first:

1. Group Policy (`HKLM\SOFTWARE\Policies\DeadLoad`).
2. A `-ReportOnly` / `/ReportOnly` switch in this run: written to the local value.
3. The local value as it is now, whoever set it (the first install, the window, a cmdlet).
4. The shipped default (off: DeadLoad cleans up on its schedule).

Pass `-ReportOnly` only when you mean to set it: an upgrade command that repeats `-ReportOnly 1`
puts report-only back on every computer where someone turned it off. To keep a whole fleet in
report-only mode, set it by Group Policy instead.

## Exit codes

The setup EXE (and winget, which maps the same codes):

| Code | Meaning | What to do |
|---|---|---|
| 0 | Success. | Nothing. |
| 3010 | Success; Windows needs a restart to finish (a step reported it, for example the removal of the legacy Get-FreeSpace MSI). DeadLoad itself works without one. | Restart when convenient; nothing was restarted. |
| 1641 | Success; a step's installer reported that it started a restart (DeadLoad never starts one, and passes it on with `/norestart`, so this is not expected). | Expect the computer to restart. |
| 1602 | The user deferred or cancelled (interactive runs only). | Run again. |
| 1618 | A dialog timed out (interactive runs only: the close-the-tray countdown). | Run again; Intune retries it by default. |
| 60001 | The install, upgrade, repair or uninstall failed; an install or upgrade was rolled back, so the previous version (or nothing) is installed as before. | Read the log; run again. |
| 60008 | The toolkit or the package failed to load. | Download the setup again; check that Windows PowerShell 5.1 works. |
| 87 | An argument was not understood; nothing was changed. | Fix the command line. |
| 69001 | The setup could not create its protected folder or extract its package; nothing was changed. | Check free space and `%SystemRoot%\Temp` (SYSTEM) or `%TEMP%`. |

### Chocolatey

- `0`: success. `1` or `-1`: the install, upgrade or uninstall failed; a failed install or upgrade
  was rolled back, and Chocolatey keeps the previous package.
- `3010` and `1641`: success, a restart is required (or was started by a step), passed on from the
  install as the package exit code (Chocolatey feature `usePackageExitCodes`, on by default; with
  it off, choco exits 0). With the feature `exitOnRebootDetected` on, choco stops a run of several
  packages there and returns its own reboot exit code instead (Chocolatey's documentation lists
  them).

## Rollback

When an install, upgrade or repair fails after it started changing the computer, it puts the
computer back as it was (ARCHITECTURE D46): the program folders, the scheduled tasks (registered
again by the previous engine), the Apps and features entry and the setup copy, the Start menu
shortcuts, the tray Run value, the local policy templates, the remembered options and the
`Version`, `InstallPath` and `ReportOnly` values. A first install that fails removes what it added
(also the event source and the data folder it created). The setup exits 60001 and Chocolatey fails
the package. Not undone: the removal of the legacy Get-FreeSpace product, which an upgrade never
needs back.

## Detection rule

DeadLoad `<version>` or later is installed when both hold:

1. `%ProgramFiles%\DeadLoad\engine\DeadLoad\DeadLoad.psd1` exists (its `ModuleVersion` is the
   installed version), and
2. `HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\DeadLoad`, value `DisplayVersion`, is
   `<version>` or later (64-bit registry view). A Chocolatey install has no Apps and features
   entry; for it use `HKLM\SOFTWARE\DeadLoad`, value `Version`, instead.

An uninstall removes the engine, the entry and the `Version` value, and a failed upgrade restores
them to the previous version, so the rule is false after an uninstall and true after an install,
upgrade or repair. Do not detect on the key `HKLM\SOFTWARE\DeadLoad` alone: local settings keep it
after an uninstall.

Ready-to-use script: [packaging/detection/Test-DeadLoadInstalled.ps1](../../packaging/detection/Test-DeadLoadInstalled.ps1).
It checks both parts (the engine's `ModuleVersion` too) and accepts either install record. Detected:
exit 0 and one line on STDOUT. Not detected: exit 1 and nothing on STDOUT. It reads the 64-bit
locations also from a 32-bit PowerShell and changes nothing.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File Test-DeadLoadInstalled.ps1 -MinimumVersion <version>
```

For Intune, which runs a detection script without arguments, set the default of `$MinimumVersion`
at the top of the script to the version in the app.

## Intune (Win32 app)

1. Put `DeadLoad-<version>-Setup.exe` alone in a folder and package it:
   `IntuneWinAppUtil.exe -c <folder> -s DeadLoad-<version>-Setup.exe -o <output folder>`.
2. Program:
   - Install command: `DeadLoad-<version>-Setup.exe -DeployMode Silent` (add `-ReportOnly 1`,
     `-NoTray` or `-InstallAdmxLocally` as you need; see [Remembered options](#remembered-options)
     before you add `-ReportOnly` to an upgrade).
   - Uninstall command: `DeadLoad-<version>-Setup.exe -DeploymentType Uninstall -DeployMode Silent`.
   - Install behavior: **System**. Device restart behavior: **Determine behavior based on return
     codes** (Intune then treats 3010 as a soft and 1641 as a hard restart; choose **No specific
     action** if Intune must never restart a computer).
   - Return codes: keep Intune's defaults (0 Success, 1707 Success, 3010 Soft reboot, 1641 Hard
     reboot, 1618 Retry); every other code, 60001 included, is a failure.
3. Requirements: 64-bit, Windows 10 21H2 or later.
4. Detection: **Use a custom detection script** with `Test-DeadLoadInstalled.ps1` (its
   `$MinimumVersion` set to the version), "Run script as 32-bit process on 64-bit clients" No,
   "Enforce script signature check" No unless you sign the script. Or, without a script, two
   manual rules (both must be true): a **Registry** rule, key
   `HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\DeadLoad`, value
   `DisplayVersion`, Version comparison, Greater than or equal to `<version>`, associated with a
   32-bit app No; and a **File** rule, path `%ProgramFiles%\DeadLoad\engine\DeadLoad`, file
   `DeadLoad.psd1`, File or folder exists.
5. Upgrades: a new app for the new version that supersedes the old one **without** uninstalling it.
   The remembered options apply, and a failed upgrade leaves the previous version working.

## RMM tools (SYSTEM)

Run the setup EXE as SYSTEM with the commands above. It is silent as SYSTEM, extracts into a new
folder under `%SystemRoot%\Temp` that only SYSTEM and Administrators can write, starts the tray
icon for the signed-in user without elevation (unless `-NoTray`), and returns an exit code from
the table above; treat 0, 3010 and 1641 as success. To install only where needed, run the detection
script first and skip the install when it exits 0. Monitoring after the install:
[OPERATIONS.md](../OPERATIONS.md) section 7.

## Group Policy

Group Policy Software Installation deploys Windows Installer packages (`.msi`, with transforms and
patches) only, and DeadLoad ships as a setup EXE and a Chocolatey package (ARCHITECTURE D29), so it
does not apply. Group Policy still configures DeadLoad: the ADMX templates set every setting
(OPERATIONS.md section 6). To install from Group Policy, use one of:

- **Intune, an RMM tool or Chocolatey**, as above, where the computers have one.
- **A computer startup script** (runs as SYSTEM at startup) that installs only when the detection
  rule is false. Put the setup EXE and `Test-DeadLoadInstalled.ps1` on a share that Domain Computers
  can read and only administrators can change, and run the EXE from there (not from a copy in a
  folder users can write to):

  ```powershell
  # Computer startup script: installs or upgrades DeadLoad once; nothing to do when it is current.
  $version = '<version>'
  $share = '\\<server>\<share>\DeadLoad'
  & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $share 'Test-DeadLoadInstalled.ps1') -MinimumVersion $version | Out-Null
  if ($LASTEXITCODE -ne 0)
  {
      & (Join-Path $share ('DeadLoad-{0}-Setup.exe' -f $version)) -DeployMode Silent
  }
  ```

  Set report-only by Group Policy rather than with `-ReportOnly` in the script.
- **A Group Policy Preferences scheduled task** (immediate task, SYSTEM) running the same script.
