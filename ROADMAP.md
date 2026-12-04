# DeadLoad roadmap

Where DeadLoad is going, release by release. Work is tracked as GitHub issues in
[milestones](https://github.com/DailenG/DeadLoad/milestones); this page is the summary and is updated
with every release (see [docs/RELEASING.md](docs/RELEASING.md)). Versions follow the policy in
RELEASING.md: SemVer, one version source, no prerelease suffixes, a released version is never rebuilt.

## Who 1.0 is for

1. **Standalone user**: one engineer on their own PC (local admin), no domain, no management tools.
   Needs a double-click installer, a window to set mode, schedule and categories, and a diagnostic
   button.
2. **Small office admin**: a few PCs, workgroup or Intune. Needs the same installer with silent
   options, a settings command for scripts, and a short admin guide.
3. **MSP / IT**: RMM, Intune, Group Policy, private Chocolatey feeds. Needs the installer plus the
   Chocolatey package, a deployment guide, a health check and monitoring.
4. **Contributors**: one version source, CI that builds everything, a release checklist.

## Now: 0.2.0 "Releasable foundation"

Tracked in [milestone 0.2.0](https://github.com/DailenG/DeadLoad/milestone/1).

The first identifiable, signed, upgradeable release, for admins, Chocolatey users and early
standalone testers.

- Signed setup EXE (`DeadLoad-<version>-Setup.exe`, PSAppDeployToolkit inside): double-click to
  install with prompts (report-only pre-selected), or run silently from an RMM, Intune or a script;
  Apps and features entry; the Chocolatey package runs the same install code.
- One version source (`ModuleVersion`); everything else derived and tested.
- Release pipeline: tag `vX.Y.Z` builds, signs (Azure Trusted Signing) and drafts a GitHub Release
  with the setup EXE, the Chocolatey package, the policy templates zip, the signed diagnostic probe
  and checksums.
- Engine safety: privileged file operations by handle (no junction swap between check and act),
  journal archives replaced atomically, one engine run at a time.
- Settings without regedit: `Set-DeadLoadSetting`, `Reset-DeadLoadSetting`,
  `Enable-/Disable-DeadLoadCategory`; schedule changes apply at once; report-only can be turned off.
- MIT license; docs that describe only what ships; the website publishes on release.

Exit: signed `v0.2.0` assets with valid timestamped signatures; junction-swap, interrupted-archive and
concurrent-run tests pass on Windows PowerShell 5.1 and PowerShell 7; sandbox acceptance of the setup
EXE and the Chocolatey package re-run on the signed release.

## Next: 0.3.0 "Installable preview"

Tracked in [milestone 0.3.0](https://github.com/DailenG/DeadLoad/milestone/2).

The build a standalone user can be sent with nothing else: one link, double-click, change settings in
the window.

- Start menu "DeadLoad" and "DeadLoad diagnostic"; winget manifest for the setup EXE.
- Settings editor in the DeadLoad window (one administrator prompt, values set by Group Policy shown
  locked): mode, schedule, which categories (AutoCAD categories including MOVEBAK can be turned on
  here), disk pressure, notifications.
- First-run card (report-only by default during 0.x, "Switch to Clean" one click away); report-only
  visible everywhere.
- Diagnostic as a signed EXE for people without DeadLoad; Help and feedback menu.
- User guide; winget.

Exit: a person who is not the maintainer installs, changes settings, creates a diagnostic and
uninstalls on a clean Windows 11 PC using only the user guide.

## Then: 0.4.0 "Public preview hardening"

Tracked in [milestone 0.4.0](https://github.com/DailenG/DeadLoad/milestone/3).

Deploy, monitor and support DeadLoad on many PCs; collect outside installs.

- `Test-DeadLoadHealth` (exit-code contract for RMM and Intune remediation), `Repair-DeadLoad`,
  per-mode status files, interrupted-run detection, time budget matched to the task limit.
- Admin guide: deployment (Intune Win32, RMM, Group Policy software installation), policy,
  monitoring.
- Open acceptance items: Group Policy templates in gpedit/GPMC, Narrator and high contrast, a second
  monitor at another DPI, standard-user Analyze/Clean live, low-disk notification, Windows 10 22H2.
- Per-user notification preference.

## 1.0.0 "Stable"

Tracked in [milestone 1.0.0](https://github.com/DailenG/DeadLoad/milestone/4).

Stable public contracts (cmdlets, setting names, category ids, events, report fields, setup EXE arguments).

Exit: at least 5 outside standalone installs from the preview; zero safety bugs (data loss,
privilege, protected-path deletion) in the last 4 weeks; no open P0 or P1 issue; tested Windows and
Revit/AutoCAD versions published in SUPPORT.md.

## Later

- Defaults re-tuned from preview data; categories graded from diagnostics (Civil 3D, AutoCAD
  graphics cache, MOVEBAK folder, Revit local copies).
- Chocolatey Community Repository listing.
- Policy generator output for a single PC (a `Set-DeadLoadSetting` script).

## Not planned for 1.0

- MSIX, any in-app network call, auto-updater or telemetry.
- A UI for every one of the roughly 300 catalog settings (the window covers the common ones; the
  rest use the cmdlet or Group Policy).
- Central journal archive to a share (ARCHITECTURE D11).
- ARM64 and 32-bit Windows, Windows Server as a supported target, languages other than English.
