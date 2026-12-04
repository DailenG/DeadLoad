# Changelog

## Unreleased

- Product requirements, architecture and decision record, measurement record and phased plan.
- `tools/Measure-AutodeskFootprint.ps1` 1.0.0: read-only inventory of Autodesk Revit, AutoCAD
  and shared component disk usage per profile, never following reparse points.
- Probe 1.1.0: whole-run time budget with a fair share per root, compact JSON and folding of
  small deep folders (output fits RMM consoles that keep about 100 KB), seed `Revit.ini`
  files, `CrashDumps`, Desktop Connector and CER registry settings, journal session numbers
  and age counts, owner-profile tokenizing of process paths, and a final redaction of every
  profile folder name from the output.
- Engine module `DeadLoad` 0.1.0: category-driven retention (protect, routine age/count/size/
  share limits with OR semantics, pressure tiers to a target), reparse-safe enumeration and a
  re-checking deletion primitive, per-profile process guard, verified journal compression into
  monthly archives, Copy/Move actions, budgets, Revit.ini journal shelf management, report
  (`last-run.json`), event log and run log, integrity check of signed data files, support
  bundle export, and the policy > local > default configuration reader with source trace.
- Pester suite for PLAN phase 1 (tests 1.1 to 1.22) on Windows PowerShell 5.1 and PowerShell 7.
- Scheduler: `Start-DeadLoad.ps1` task entry point and `Sync-DeadLoadSchedule` (Maintenance,
  PressureCheck with the low-disk event, OnDemand startable by users), triggers from policy.
- Group Policy templates `policy/DeadLoad.admx` and `en-US/DeadLoad.adml`, generated from the
  settings catalog by `build/New-DeadLoadAdmx.ps1`.
- Tray app `DeadLoadTray.exe` (.NET Framework 4.8) and `Invoke-DeadLoadUserAction.ps1`.
- Chocolatey package `deadload`, `build/Build.ps1` (build, stage, sign, verify, pack), legacy
  Get-FreeSpace 1.3.5 retirement, and `docs/OPERATIONS.md`.
- Windows Sandbox acceptance run of the install procedure (`tests/Sandbox`).
- Legacy retirement also drops Chocolatey's record of a Get-FreeSpace package
  (`choco uninstall <id> -n`), so `choco upgrade all` cannot reinstall it.
- Cleanup review for the DeadLoad window (ARCHITECTURE D22 to D26,
  `docs/design/ENGINE-UI-CONTRACT.md`): a `Risk` tier (Routine, Review, Restricted), display name
  and description per category, shown in the ADMX explain text; `Invoke-DeadLoadAnalysis` and
  `Invoke-DeadLoadCleanup` (user actions `Analyze` and `Clean`, gated by `Tray.AllowCleanTemp`),
  which delete only the reviewed items a fresh plan still selects and report every skip;
  `Invoke-DeadLoad -Category` in User mode, `-IncludePlan` and `-ReviewedItem`. Restricted
  categories never take part in a user-started cleanup, "Clean my temp files" included (D25):
  `autocad.recovery` is no longer a user-action category.
- The DeadLoad window in the tray exe (design slice 4, `docs/design/UI-NOTES.md`): Cleanup
  (Analyze, Review, confirmation, Clean, Complete, and "This computer" with Request a cleanup),
  Details, History, Settings and About; light, dark and high contrast following Windows; per
  monitor DPI; keyboard and screen reader names throughout. "Open DeadLoad" is the bold default
  tray item; "View last report" opens Details (the old report window is gone). New user action
  `-Action Configuration` (contract section 10) for the read-only Settings page. Hidden
  `--render-samples <outdir>` renders every view from embedded samples for design review.
- Site and README show the real DeadLoad window (render harness screenshots, labeled sample data)
  instead of the HTML illustration; the site gains a Screenshots section and the README a header
  with the mark, hero line, screenshot, safety note and install steps.
- Category `autocad.movebak` (ARCHITECTURE D27, off by default, Restricted): deletes AutoCAD
  drawing backups (`*.bak`) not modified for 30 days directly in MOVEBAK backup folders. Folders
  come from the new category settings `Folders` (policy-named `{Token}\...` templates or local
  fixed-drive paths) and `ReadUserSetting` (each signed-in user's `AcetMoveBak`, used only inside
  that user's profile, remembered in `%ProgramData%\DeadLoad\state\movebak.json` for runs while
  the user is signed out). Group Policy templates and the website's policy generator include it.
- Probe 1.2.0 (`tools/Measure-AutodeskFootprint.ps1`): `-Diagnostic` writes a share-safe
  `DeadLoad-diagnostic-<timestamp>.zip` (`footprint.json` and `README.txt`) to the user's Desktop:
  read-only, no admin rights, no network, no computer, user, domain or SID, no drawing, model,
  project or journal file names (other folder names become per-run codes). `-ShareSafe` and
  `-CurrentUserOnly` work on their own. Adds Civil 3D user folders, AutoCAD MOVEBAK folders
  (`AcetMoveBak`, with a `*.bak` summary) and a count-only summary of Revit's "Default path for
  user files"; protected user-data folders are never entered.
- The package installs the probe to `%ProgramFiles%\DeadLoad\tools\` (signed with the rest), and
  "Collect my logs for support" adds the share-safe footprint as `diagnostic.json`, reporting
  Partial when it cannot be added.
- Continuous integration: the Pester suite on Windows PowerShell 5.1 and PowerShell 7 and the
  website's tests run on every push and pull request.
- Issue forms for AutoCAD / Civil 3D feedback and bug reports; CONTRIBUTING.md, SECURITY.md
  (private vulnerability reporting) and a pull request template; the repository links the
  website; the website links feedback.

### Fixed

- Tray actions exited 1 with no result on Windows PowerShell 5.1: the user action script's
  module path default used `$PSScriptRoot`, which 5.1 leaves empty in `param()` defaults.
- User-mode runs no longer replace the machine's `last-run.json` or write Application events.
- A what-if run no longer misses running guarded processes (`Invoke-CimMethod` honored
  `-WhatIf`).
- `tests\Invoke-Tests.ps1` without `-Path` failed on Windows PowerShell 5.1 ("Missing an argument
  for parameter 'Path'"): 5.1 leaves `$PSScriptRoot` empty in `param()` defaults of an advanced
  script.
- A skip in a protected path now has a plain-language reason text in the cleanup review.
