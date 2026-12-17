# <picture><source media="(prefers-color-scheme: dark)" srcset="site/assets/brand/deadload-mark-onDark.svg"><img src="site/assets/brand/deadload-mark.svg" alt="" width="64" height="64" align="absmiddle"></picture> DeadLoad

[![CI](https://github.com/DailenG/DeadLoad/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/DailenG/DeadLoad/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Website](https://img.shields.io/badge/website-daileng.github.io%2FDeadLoad-informational)](https://daileng.github.io/DeadLoad/)

**Remove the Digital Dead Load.** A transparent Windows cleanup utility that helps identify and
remove unnecessary files without putting engineering work at risk.

[Website](https://daileng.github.io/DeadLoad/) |
[Policy generator](https://daileng.github.io/DeadLoad/policy.html) |
[Operations](docs/OPERATIONS.md) |
[Install](#install) |
[Send feedback](#send-feedback)

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="site/assets/screenshots/hero-dark.png">
    <img src="site/assets/screenshots/hero-light.png" alt="The DeadLoad window on its Cleanup page after Analyze Storage: estimated reclaimable space, the local disk capacity bar, and category rows with sizes and risk badges. The status bar reads Sample data." width="800">
  </picture>
</p>

*The DeadLoad window after Analyze Storage (sample data). More states, light and dark: the
website's [Screenshots](https://daileng.github.io/DeadLoad/#screenshots) section.*

> In structural engineering the dead load is the permanent weight a structure carries.
> DeadLoad removes the dead load Autodesk products leave on engineering workstations,
> and keeps the records worth keeping.

DeadLoad manages disk space used by Autodesk Revit and AutoCAD on Windows workstations:
journals, worker logs, crash dumps, web, graphics and accelerator caches, autosave and temp
leftovers, installer extracts and crash reports. It runs unattended as SYSTEM from its own
scheduled tasks, applies log-management style retention (age, count, size, share of free space,
free-space floor and target), treats Revit journals as records, is configured by Group Policy,
and gives each user a tray app for self-service.

**Status: 0.2.0, a preview.** The engine, Group Policy templates, scheduler, tray app, signed
setup EXE and Chocolatey package are built and tested (Pester on Windows PowerShell 5.1 and
PowerShell 7; install, upgrade and uninstall in Windows Sandbox); defaults come from measurements
on seven workstations ([docs/MEASUREMENTS.md](docs/MEASUREMENTS.md)). Settings change in the
DeadLoad window, by command or by Group Policy. Plan and progress: [ROADMAP.md](ROADMAP.md).

## Features

- **Reclaim storage.** Removes temp files, web caches, crash reports and old installer logs past
  their age limits, and compresses Revit journals into monthly archives.
- **Analyze, review, clean.** In the DeadLoad window a user analyzes their own profile, reviews
  every path, size and reason, confirms, and sees what was recovered and what was skipped and
  why. No admin rights; nothing in the window elevates.
- **See what it does.** The first time you open the window, a welcome card explains what DeadLoad
  does, which mode it is in and why, with "Switch to Clean" one click away. "This computer" shows
  the mode, the next maintenance, free space against the disk pressure floor and the last run.
  Report-only mode is shown in the tray icon's tooltip, in every notification and in the window.
- **Risk tiers.** Every category is Routine (selected by default), Review (offered, not selected:
  removing it can mean a rebuild or a download) or Restricted (never cleaned from the window;
  left to the scheduled runs as policy configures).
- **Clear visibility.** Every item decision goes to the run log with the rule behind it.
  Report-only mode plans every category and changes nothing.
- **Configurable by policy.** Every setting has a Group Policy template. Policy wins over local
  settings, which win over the shipped defaults, and each effective value shows its source. The
  [policy generator](https://daileng.github.io/DeadLoad/policy.html) writes a GPO script, a
  `.reg` file or a table from a preset ([docs/RECOMMENDED-POLICY.md](docs/RECOMMENDED-POLICY.md)).
- **Measured results.** The defaults come from measurements on seven engineering workstations.
  Space recovered is counted from confirmed deletions, not estimated.
- **AutoCAD MOVEBAK backups (opt-in).** Where users send drawing backups to one folder with
  AutoCAD's MOVEBAK command, the scheduled runs delete `*.bak` files there that have not changed
  for 30 days. Each user's own folder is found from their AutoCAD settings; policy can name
  others.

## Safety

- **Review before delete.** Report-only mode and `-WhatIf` produce the full plan and change
  nothing; run a pilot in report-only first. In the window, Clean deletes only the reviewed items
  a fresh check still selects; anything new, changed or in use is kept and reported.
- **Restricted categories are never cleaned by users.** Revit journals and the other Restricted
  categories are shown in the window but only the scheduled runs act on them, as policy configures.
- **Protected data types and folders.** Never acted on: `*.rvt *.rfa *.rte *.rft *.dwg *.dwt
  *.dws *.dxf *.bak *.nwd *.nwf *.nwc *.ifc *.pdf` (one exception: `*.bak` in a MOVEBAK backup
  folder, only when policy turns that category on). Never entered: Documents, Desktop, OneDrive,
  and Autodesk Desktop Connector, ACC Docs and BIM 360 workspaces. Reparse points are never
  traversed, and a running Revit, AutoCAD, Navisworks or DWG TrueView guards that user's
  Autodesk categories.
- **Deletion is permanent.** DeadLoad has no quarantine and no undo. Deleted files are not moved
  to the Recycle Bin and cannot be restored by DeadLoad.
- **No warranty.** DeadLoad is provided "as is", without warranty of any kind, under the
  [MIT License](LICENSE). Pilot it in report-only mode before you let it delete.

Civil 3D is not supported yet: it was not measured, and DeadLoad has no Civil 3D rules. If you
use Civil 3D or AutoCAD, the
[diagnostic](#send-feedback) helps change that.

## Install

Download `DeadLoad-<version>-Setup.exe` from the latest release on the
[Releases page](https://github.com/DailenG/DeadLoad/releases) and double-click it, on a test
machine first. Windows asks for administrator rights; the setup then asks whether DeadLoad starts
in **report-only** mode (recommended: it measures and reports, and deletes nothing) or cleans up on
its schedule, installs, and adds DeadLoad to Apps and features. DeadLoad then appears in the
notification area and its window opens; open it any time from the Start menu entry "DeadLoad".
From 0.3.0 the Start menu also has "DeadLoad diagnostic", which creates a diagnostic zip for
support without administrator rights ([Send feedback](#send-feedback)). The installer's last line
says whether DeadLoad is in report-only mode or cleans up on its schedule.

For RMM tools, Intune (Win32 app) or scripts, run it silently; it returns an exit code (commands,
switches, exit codes, the detection rule and Intune settings:
[docs/admin/DEPLOYMENT.md](docs/admin/DEPLOYMENT.md)):

```powershell
.\DeadLoad-0.2.0-Setup.exe -ReportOnly 1
```

Or use the Chocolatey package `deadload.<version>.nupkg` from the same release, from a folder or
your own feed:

```powershell
choco install deadload --source <folder or feed> -y --params "'/ReportOnly'"
```

From 0.3.0, once its manifest is accepted into the winget community repository:
`winget install DeadLoad.DeadLoad` (the same setup EXE; winget asks for administrator rights).

To build both from source instead:

```powershell
git clone https://github.com/DailenG/DeadLoad.git
cd DeadLoad
pwsh -NoProfile -File build\Build.ps1
```

The build needs PowerShell 7, the .NET SDK pinned in `global.json` (for the tray), Chocolatey (to
pack) and network access on the first build (it downloads the pinned PSAppDeployToolkit and
ps2exe for the setup EXE); without signing configured it is an unsigned development build and
says so. DeadLoad is tested on Windows 11 with Windows PowerShell 5.1 and .NET Framework 4.8;
Windows 10 21H2 or later is meant to work, and verifying it is planned. Setup arguments, exit
codes, package parameters and detection for managed deployment:
[docs/admin/DEPLOYMENT.md](docs/admin/DEPLOYMENT.md); what the install does, upgrade, uninstall and
monitoring: [docs/OPERATIONS.md](docs/OPERATIONS.md). Releases and versioning:
[docs/RELEASING.md](docs/RELEASING.md).

Report-only applies to the scheduled cleanup: in report-only mode you can still clean your own
temp files from the tray icon or the DeadLoad window (Analyze, review, Clean), which never touches
another user's files or machine-wide folders. To leave report-only later, open DeadLoad from the tray, go to Settings, choose "Clean up on
schedule" under Mode and select Save Changes (one administrator approval). The same page changes
the schedule, the disk pressure limits, notifications and which categories run, including AutoCAD
MOVEBAK backups: turn on "AutoCAD backup files (MOVEBAK folder)", confirm, and optionally list
extra backup folders (each user's own MOVEBAK folder is found from their AutoCAD settings). From
PowerShell: `Set-DeadLoadSetting -Name General\ReportOnly -Value 0` in an elevated session (or run
the setup again with `-ReportOnly 0`); `Set-DeadLoadSetting`, `Enable-DeadLoadCategory` and
`Get-DeadLoadCategory` cover every setting ([docs/OPERATIONS.md](docs/OPERATIONS.md) section 11).
Group Policy, where used, always wins.

The Group Policy templates (ADMX and ADML) are also a separate download for a central store:
`DeadLoad-PolicyTemplates-<version>.zip` from the latest release on the
[Releases page](https://github.com/DailenG/DeadLoad/releases) (from 0.2.0 on).

## See what it would do

Report-only and `-WhatIf` plan every category and change nothing:

```powershell
Import-Module .\src\engine\DeadLoad\DeadLoad.psd1
Invoke-DeadLoad -Mode Maintenance -ReportOnly -DataRoot $env:TEMP\deadload -NoEventLog
Get-DeadLoadConfiguration -Trace | Where-Object Source -ne 'Default'
```

Run elevated or as SYSTEM to include every profile. The summary object lists per-category
counts; the run log (`<DataRoot>\logs`) names the rule behind every item decision.

## Measure a workstation

`tools/Measure-AutodeskFootprint.ps1` is a read-only probe that inventories the Autodesk
footprint of a machine (sizes, ages, file types, installed products, running processes,
Revit.ini journal and cache settings). It never writes, deletes or follows reparse points, and
redacts profile folder names from its output.

```
powershell.exe -NoProfile -ExecutionPolicy Bypass -File tools\Measure-AutodeskFootprint.ps1 -RootTimeBudgetSeconds 60 -OutFile C:\Windows\Temp\deadload-probe.json
```

## Send feedback

Using AutoCAD or Civil 3D? A diagnostic from your workstation tells us which folders your
products fill and how much, so DeadLoad can support them. It is read-only, needs no admin
rights, makes no network connection, and is share-safe: it records folder types, sizes, ages
and settings, never your computer name, user name, or drawing, model, project or journal file
names.

1. Download `DeadLoad-Diagnostic-<version>.exe` from the
   [latest release](https://github.com/DailenG/DeadLoad/releases/latest) (from 0.3.0 on) and
   double-click it. With DeadLoad installed, open **DeadLoad diagnostic** from the Start menu
   instead. No administrator rights are needed; it checks its own signature before it runs.
2. It takes about two minutes, then writes `DeadLoad-diagnostic-<date>.zip` to your Desktop (or
   Downloads), shows you the file, and says what to do with it. A `README.txt` inside lists what
   it contains.
3. Attach the zip to an [AutoCAD / Civil 3D feedback](https://github.com/DailenG/DeadLoad/issues/new/choose)
   issue, or send it to whoever deployed DeadLoad for you.

Prefer a script? Download [Measure-AutodeskFootprint.ps1](https://github.com/DailenG/DeadLoad/releases/latest/download/Measure-AutodeskFootprint.ps1)
(every release from 0.2.0 on; installed copies have it in `%ProgramFiles%\DeadLoad\tools`) and,
from the folder holding it, run
`powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Measure-AutodeskFootprint.ps1 -Diagnostic`.

With DeadLoad installed, the tray's "Collect my logs for support" adds the same diagnostic to
its zip. Bugs and ideas: [open an issue](https://github.com/DailenG/DeadLoad/issues/new/choose), or
use "Help and feedback" in the tray icon's menu (the same links are on the window's About page).

## Documentation

Read in this order:

1. [ROADMAP.md](ROADMAP.md): who DeadLoad is for and what each release brings.
2. [PRD.md](PRD.md): what and why.
3. [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md): decisions, contracts, retention model, safety.
4. [docs/MEASUREMENTS.md](docs/MEASUREMENTS.md): which Autodesk paths are measured, documented,
   or still candidates.
5. [docs/PLAN.md](docs/PLAN.md): the build phases and their acceptance tests.
6. [docs/OPERATIONS.md](docs/OPERATIONS.md): install, upgrade, uninstall, monitoring.
   [docs/admin/DEPLOYMENT.md](docs/admin/DEPLOYMENT.md): deploying with Intune, an RMM tool,
   scripts, Chocolatey or winget.
7. [docs/RECOMMENDED-POLICY.md](docs/RECOMMENDED-POLICY.md): the recommended configuration.
8. [docs/RELEASING.md](docs/RELEASING.md): versioning and the release checklist.

Contributing: [CONTRIBUTING.md](CONTRIBUTING.md). Security reports: [SECURITY.md](SECURITY.md).

Design: [design system](docs/design/DEADLOAD_DESIGN_SYSTEM.md),
[implementation plan](docs/design/IMPLEMENTATION-PLAN.md),
[engine UI contract](docs/design/ENGINE-UI-CONTRACT.md) and
[window notes](docs/design/UI-NOTES.md).

## Tests

```
powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\Invoke-Tests.ps1
```

Runs the Pester suite (5.0 or later) under Windows PowerShell 5.1 and PowerShell 7. The CI
workflow ([.github/workflows/ci.yml](.github/workflows/ci.yml)) runs it, and the website's tests,
on every push and pull request to `main`.

## Credits

DeadLoad reuses design and code from [Get-FreeSpace](https://github.com/DailenG/get-freespace)
2.0 by Dailen Gunter (per-item retention plans, measured freed bytes, last-access tracking check).

## Legal

Copyright (c) 2026 Dailen Gunter. MIT License: see [LICENSE](LICENSE). DeadLoad is provided "as
is", without warranty of any kind. The setup EXE also contains PSAppDeployToolkit (LGPL-3.0) and
the PS2EXE host (MS-PL), unmodified: see [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).

DeadLoad is not affiliated with, endorsed by or sponsored by Autodesk, Inc. Autodesk, Revit,
AutoCAD, Civil 3D, Navisworks and DWG TrueView are registered trademarks or trademarks of
Autodesk, Inc. in the USA and other countries. They are used here only to name the products
whose files DeadLoad manages.
