# Changelog

All notable changes to DeadLoad are recorded here. The format follows
[Keep a Changelog 1.1](https://keepachangelog.com/en/1.1.0/) and versions follow
[Semantic Versioning](https://semver.org/); what counts as a breaking change is defined in
[docs/RELEASING.md](docs/RELEASING.md).

## [Unreleased]

### Added

- `DeadLoad-Diagnostic-<version>.exe`: a signed diagnostic you double-click, with no administrator
  rights or PowerShell command. It checks its own signature before it runs and saves the zip to
  your Desktop.
- Start menu entry "DeadLoad diagnostic", created, repaired and removed together with "DeadLoad".
- Every release includes a winget manifest for the setup EXE (`winget install DeadLoad.DeadLoad`
  once it is accepted into the winget catalog).
- The first time you open the DeadLoad window, a welcome card explains what DeadLoad does, shows
  which mode it is in and why, and offers "Switch to Clean".
- "This computer" shows the mode and where it comes from, the next maintenance and disk check,
  free space against the disk pressure floor, and the last run.
- A "Help and feedback" menu in the tray, with the same links on the About page, opens the bug,
  feature and question forms, the security policy, the website and the release notes.
- The Group Policy setting "Allow changing settings in the DeadLoad window"
  (`Tray\AllowChangeSettings`) makes the Settings page read-only; the PowerShell cmdlets keep
  working for administrators.
- The setup EXE and the Chocolatey package remember `-NoTray` and `-InstallAdmxLocally` for later
  upgrades and repairs; `-ResetOptions` (`/ResetOptions`) forgets them, and uninstall removes them.
- A failed install or upgrade rolls back: the previous version keeps working, or nothing is left
  after a failed first install, and the setup exits 60001.
- Deployment guide `docs/admin/DEPLOYMENT.md` for Intune, RMM tools, Chocolatey and winget, with
  the detection script `Test-DeadLoadInstalled.ps1`.
- Uninstalling with `/PurgeData` (`-PurgeData`) also removes every user's `%LOCALAPPDATA%\DeadLoad`
  (their cleanup review lists file paths) and the tray's per-user values of signed-in users; a
  profile with a junction or link in the way is left untouched and reported.

### Changed

- In report-only mode, users can still clean their own temp files and the files they review in
  the window; report-only applies to the scheduled cleanup. Set `Tray\AllowCleanTemp` to 0 to
  turn that off.
- Report-only mode now shows in the tray icon's tooltip and in every notification, and
  report-only runs say what a cleanup would have removed instead of "Freed nothing".
- A restart request (3010 or 1641) from an install step is returned as the setup's and
  Chocolatey's exit code; nothing restarts the computer.
- The interactive setup asks the report-only question on a first install only; an upgrade never
  changes a report-only setting made later in the DeadLoad window.
- Uninstall closes the DeadLoad tray in every user's session, and the tray also closes by itself
  when DeadLoad is removed; the interactive uninstall no longer asks to close it.

### Fixed

- Messages no longer say "your administrator" on PCs without Group Policy.
- Uninstall removes the policy templates `/InstallAdmxLocally` copied into
  `%SystemRoot%\PolicyDefinitions`, only when they are DeadLoad's own copies.
- A file in use no longer leaves a half-removed `%ProgramFiles%\DeadLoad`: it is deleted at the
  next restart and the uninstall says so. Reinstalling before that restart keeps the new files.

## [0.2.0] - 2026-12-08

The first release. DeadLoad 0.1.0 was never published.

### Added

- Cleanup engine (PowerShell module `DeadLoad`, Windows PowerShell 5.1 and PowerShell 7), run as
  SYSTEM by three scheduled tasks: weekly Maintenance, a daily disk-pressure check (also started by
  Windows' low-disk event) and OnDemand, which users may start but not change.
- Retention modeled on log management: per category age, count, size and share-of-free-space
  limits, a free-space floor and target with pressure tiers given up oldest first, and protections
  no rule overrides (minimum age, newest kept, protected file types and folders).
- Built-in categories for Revit (journals compressed into verified monthly archives, journal
  archives, web and content caches, collaboration cache, data of uninstalled versions, Revit's own
  journal retention setting), AutoCAD (graphics cache, automatic saves, error logs, MOVEBAK backup
  folders), shared Autodesk components (crash reports, installer logs, installation files) and
  temporary files. Defaults come from measurements on seven workstations; categories not yet
  measured ship turned off.
- AutoCAD MOVEBAK backup folders (off by default): drawing backups not changed for 30 days are
  deleted from the folder AutoCAD's MOVEBAK command uses. Each user's own folder inside their
  profile is found from their AutoCAD settings and remembered while they are signed out; other
  folders are named by policy.
- Safety as SYSTEM: links (junctions, symbolic links, cloud placeholders) are never followed or
  deleted; everything is re-checked before it is touched; files in use, changed or protected are
  skipped and reported; a running Revit, AutoCAD, Navisworks or DWG TrueView protects that user's
  files; time, size and item budgets; report-only mode and `-WhatIf` change nothing.
- Configuration by Group Policy (administrative templates for every setting), local settings and
  shipped defaults, with the effective value and its source always visible.
- Monitoring: Windows event log source `DeadLoad` with stable event ids, `last-run.json`, per-run
  reports and run logs that name the rule behind every decision.
- Tray app with the DeadLoad window: analyze, review and clean your own files (never Restricted
  categories), details, history, settings and about; light, dark and high contrast; keyboard and
  screen reader support. Tray actions: clean my temp files, request a cleanup, collect my logs for
  support, open my journals folder.
- Chocolatey package `deadload` with package parameters `/NoTray`, `/ReportOnly`,
  `/InstallAdmxLocally` and `/PurgeData`; install retires the legacy Get-FreeSpace 1.3.5.0 MSI.
- Diagnostic probe 1.2.0: `Measure-AutodeskFootprint.ps1 -Diagnostic` writes a share-safe zip to
  the Desktop (no computer, user or file names) covering Revit, AutoCAD, Civil 3D and MOVEBAK
  folders; "Collect my logs for support" includes the same summary.
- Website with a policy generator (Group Policy script, `.reg` file or table from a preset).
- Monitoring: per-mode reports `last-maintenance.json`, `last-pressurecheck.json` and
  `last-ondemand.json` beside `last-run.json`, so the daily pressure check never hides the weekly
  result; a run stopped before its end is reported by the next run (event 3004) and recorded as
  Failed.
- One engine run at a time: a run that starts while another is in progress ends at once as
  Skipped with its own report. A user's own cleanup has its own lock and neither blocks nor waits
  for the machine's runs.
- Each policy in the administrative templates states the DeadLoad version that first reads it.
- Releases: signed GitHub Releases built from a version tag (setup EXE, Chocolatey package, policy
  templates zip, diagnostic probe, checksums); one version number for every artifact.
- Single-file installer `DeadLoad-<version>-Setup.exe`, built on PSAppDeployToolkit: double-click
  for a guided setup, or run it silently from RMM tools, Intune or scripts with PSAppDeployToolkit
  exit codes. Arguments `-DeploymentType Install|Uninstall|Repair`, `-DeployMode`,
  `-ReportOnly 1|0`, `-NoTray`, `-InstallAdmxLocally`, `-PurgeData`.
- Interactive installs ask whether DeadLoad starts in report-only mode (recommended) or cleans up
  on its schedule, and close and restart the tray.
- The setup adds DeadLoad to Apps and features, with interactive and quiet uninstall commands.
- Third-party notices for PSAppDeployToolkit (LGPL-3.0) and PS2EXE (MS-PL), which the setup EXE
  contains.
- Project management: roadmap, release checklist and versioning policy, issue forms (bug report,
  AutoCAD / Civil 3D feedback, feature request, question, release checklist), contributing guide,
  security policy with private vulnerability reporting, continuous integration on Windows
  PowerShell 5.1 and PowerShell 7 that also builds and self-tests the tray.
- The README, website, DeadLoad window and Chocolatey package state that DeadLoad is not
  affiliated with Autodesk, name the Autodesk trademarks, and say there is no warranty.
- Contribution terms: contributions are licensed under MIT, with a DCO sign-off.
- `Set-DeadLoadSetting`, `Reset-DeadLoadSetting`, `Get-DeadLoadCategory`,
  `Enable-DeadLoadCategory` and `Disable-DeadLoadCategory` change DeadLoad settings on one machine
  without Group Policy or regedit. Values are checked like policy values, schedule changes reach
  the scheduled tasks at once, and Group Policy still wins (with a warning). Event 1004 records
  every local change: setting, old and new value, and who changed it.
- Chocolatey `/ReportOnly:0` (or `/ReportOnly:false`) removes the local report-only value, so
  leaving report-only needs no regedit.
- The DeadLoad window's Settings page is an editor: mode (off, report only, clean up on
  schedule), schedule, disk pressure, categories and notifications, each with where its value
  comes from. Saving asks for administrator approval once; values set by Group Policy are shown
  locked. Turning on an AutoCAD category (MOVEBAK included) or a Review or Restricted one asks you
  to confirm first, quoting what the category holds.
- When report-only mode is on, the Settings page says so at the top and shows how to leave it.
- A "DeadLoad" Start menu entry for all users opens the DeadLoad window. Every install, upgrade
  and repair puts it back if it is missing or changed, the weekly maintenance run repairs it too,
  and uninstall removes it.
- After an install, upgrade or repair, the tray starts for the signed-in user, never with
  administrator rights. Double-clicking the setup also opens the DeadLoad window; silent installs
  (RMM, Intune, shells) and Chocolatey start only the tray icon. `-NoTray` / `/NoTray` prevents
  this. `DeadLoadTray.exe --open` opens the window, or brings it forward if the tray is running.
- Every install ends by saying whether DeadLoad runs in report-only mode or cleans up on its
  schedule, and whether Group Policy decides it.
- Focus rings in the DeadLoad window appear only when you move with the keyboard.

### Changed

- License: MIT (relicensed from GPL-3.0 before the first release).
- The website is published when a release is published, so it always matches what can be
  installed.
- The run log is written as the run goes, not at the end.
- Each scheduled task's time limit is the time budget plus 15 minutes (was 1 hour, and 30 minutes
  for the pressure check); the engine stops itself at the budget, during the scan too, and ends
  Partial with its report instead of being killed.
- Chocolatey package metadata links the license, project, source, documentation, issues and
  release notes.
- The diagnostic and the Group Policy templates are downloaded from the latest release instead of
  the main branch.
- The README and website describe only released behavior: the MOVEBAK category and its `*.bak`
  exception, what the integrity check covers, which Windows versions are tested, and that Civil 3D
  is not supported yet.
- A release can be tried as an unsigned dry run before tagging.

### Fixed

- `tests\Invoke-Tests.ps1` without `-Path` failed on Windows PowerShell 5.1.
- Tray actions failed on Windows PowerShell 5.1 before they started.
- A what-if run no longer misses running Revit or AutoCAD sessions.
- User-started runs no longer replace the machine's `last-run.json` or write Application events.
- A file skipped in a protected folder now has a plain-language reason in the cleanup review.
- Journal compression no longer rewrites the monthly archive in place: it builds the new archive
  beside the old one, verifies it and swaps it in atomically before deleting the journal, so an
  interrupted run never damages an archive.

### Security

- The engine, running as SYSTEM, acts in user folders through handles: every folder from the
  profile down to the target is held open so it cannot be swapped for a link between the check
  and the act, and each delete, write or rename goes through its own handle. A swap is reported
  as a skip, never acted on.
- Files with more than one name (hard links) are never read into journal archives, copies or
  Revit.ini rewrites.
- A standard user who creates the run lock first cannot silently stop DeadLoad: the run fails
  with an error event instead of reporting Skipped.
- Release signing uses only the maintainer's code-signing kit and requires a timestamp on every
  signature.

[Unreleased]: https://github.com/DailenG/DeadLoad/compare/v0.2.0...HEAD
[0.2.0]: https://github.com/DailenG/DeadLoad/releases/tag/v0.2.0
