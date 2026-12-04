# DeadLoad: Product Requirements

Status: revised 2026-12-04 (standalone and small-office users, local settings, installer, release
criteria); applies to 0.2.0 onward. Maintainer: Dailen Gunter. Release plan: [ROADMAP.md](ROADMAP.md).

> In structural engineering the dead load is the permanent weight a structure carries.
> DeadLoad removes the dead load Autodesk products leave on engineering workstations,
> and keeps the records worth keeping.

## 1. Problem

Revit and AutoCAD accumulate gigabytes of per-user journals, crash dumps, web and graphics
caches, autosave leftovers, installer extracts and crash reports. The previous answer was a
weekly script run by an RMM that deleted the entire contents of each target folder with no
age check, fetched its deletion list at runtime from an unauthenticated URL, ran as SYSTEM
without reparse-point protection, and destroyed Revit journals that were later needed to
answer a model-integrity question. Its code review is summarized in
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md), section "Inherited defects".

## 2. Users

| User | Needs |
|---|---|
| Standalone engineer (local admin of their own PC, no domain, no management tools) | A double-click installer; a window to choose report-only or clean, the schedule and which categories; to see what happened; a diagnostic to send for help; never lose work |
| Small office admin (a few PCs, workgroup or Intune) | The same installer with silent options; settings by script without Group Policy; a short admin guide |
| Engineer / designer (standard user, no admin) | Enough free disk for Revit and AutoCAD; never lose models, drawings, or unsynchronized cloud work; a way to free space and send logs to support without calling IT |
| IT / MSP technician | One package to deploy; Group Policy to tune; an RMM-readable status; no scripts to babysit |
| Support / BIM manager | Revit journals kept long enough to answer "who did what to this model" |

1.0 serves them in this order: standalone engineer, small office admin, IT / MSP, contributors.
Deployment-specific values (feed URLs, Group Policy values, share paths) live only in each
organization's own configuration, never in this repository.

## 3. Goals

1. Reclaim disk space used by Autodesk Revit and AutoCAD data on Windows workstations, safely,
   unattended, as SYSTEM.
2. Treat Revit journals as records: keep, compress, and sacrifice only under disk pressure.
3. Retention modeled on log-management systems (logrotate, Windows event log retention,
   Elastic/Graylog index lifecycle): age, count, size, share-of-free-space, free-space floor and
   target, protected minimums, and per-rule actions.
4. No RMM dependency: own scheduled tasks; RMM only deploys and monitors.
5. Every setting manageable by Group Policy, with local configuration and shipped defaults as
   fallbacks, and the effective value and its source always visible. Machines without Group Policy
   change the local configuration through a supported command and the DeadLoad window; policy
   always wins.
6. A per-user tray app for self-service, with no admin rights.
7. Distributed as one signed per-machine MSI that every channel consumes (download, winget, Intune,
   RMM, Group Policy software installation, a Chocolatey package wrapping it); all code
   Authenticode-signed and timestamped.

## 4. Non-goals

- A general-purpose disk cleaner (Windows Storage Sense covers Windows itself).
- Cleaning network shares, or touching models, drawings, families, project files, Revit local
  copies and backups, `.bak` drawing backups beside drawings, or Desktop Connector workspaces.
  The one exception is opt-in: `.bak` files in an AutoCAD MOVEBAK backup folder, by policy
  (ARCHITECTURE D27).
- Downloading deletion lists or anything else at runtime.
- Uploading anything off the machine, except an explicitly configured copy/move destination
  (for example the optional central journal archive).
- macOS, Linux, or non-Autodesk applications (custom targets aside).

## 5. Functional requirements

### 5.1 Engine

| ID | Requirement |
|---|---|
| FR-1 | Category-driven cleanup. Built-in categories with stable IDs ship in the signed package (initial set in ARCHITECTURE section 7). |
| FR-2 | Policy may add custom targets only under an allowlist of roots; anything else is rejected and logged. |
| FR-3 | Per-category retention, any combination of: age with basis (created, modified, accessed, newest of); keep newest N; max total size; max share of free space or of disk size; a free-space floor that activates the rule and a target that stops it. |
| FR-4 | Protection that no other rule overrides: minimum age, protected newest K, protected file patterns, protected paths. |
| FR-5 | Actions per rule: delete, compress into an archive, copy, or move to a destination. |
| FR-6 | Disk pressure: below a floor, process pressure tiers in order, oldest first, until a target is reached; report when the target is not reachable. |
| FR-7 | Every decision is logged with the rule that caused it. |
| FR-8 | Report-only mode and `-WhatIf` produce the full plan and change nothing. |
| FR-9 | Revit journals: compress after N days into monthly archives, verify the archive entry before deleting the original, keep a protected minimum, expire archives by age, give up archives and then journals only under pressure. |
| FR-10 | Optional management of Revit's own journal cleanup (`Revit.ini` `[Backups]` `JournalShelfCapacity` / `JournalShelfLife`) so Revit does not delete what DeadLoad is told to keep. |

### 5.2 Safety (as SYSTEM)

| ID | Requirement |
|---|---|
| SR-1 | Never traverse or delete a reparse point (junction, symlink, mount point, cloud placeholder), at any depth, including every ancestor of a target root. |
| SR-2 | Skip a profile's Autodesk categories while that user runs Revit, AutoCAD, Navisworks, DWG TrueView or another guarded process (Desktop Connector runs for every signed-in user and is not guarded; its workspace is never entered: ARCHITECTURE D21). |
| SR-3 | Skip locked files; re-check existence, attributes, activity and locks at action time. |
| SR-4 | Per-run budgets: time, bytes, item count. Stop cleanly and report partial results. |
| SR-5 | Never touch user data (section 4). Protected patterns apply in every category except where a category is explicitly a cache of those types (collaboration cache). |
| SR-6 | No network access during a run, except to a configured copy/move destination. No HTTP at all. |
| SR-7 | Refuse to run with a shipped defaults file whose signature does not match the module's signer. |
| SR-8 | Configuration and state are read only from locations standard users cannot write. |

### 5.3 Scheduling and monitoring

| ID | Requirement |
|---|---|
| FR-11 | Scheduled tasks: weekly Maintenance, daily PressureCheck (also triggered by low-disk events), and OnDemand that users may start but not edit. |
| FR-12 | Schedule days and times are set by policy or, without policy, by a machine administrator through the local settings (FR-24); a change applies to the tasks at once. |
| FR-13 | Windows event log source with stable event IDs (ARCHITECTURE section 10). |
| FR-14 | JSON last-run report readable by standard users and by an RMM without running the engine. |
| FR-27 | A health check (`Test-DeadLoadHealth`) with an exit-code contract for RMM and Intune remediation: tasks present, last run recent and not failed, integrity intact. Per-mode status so a daily check never hides a failed weekly run. |

### 5.4 Tray app (per user, no admin)

| ID | Requirement |
|---|---|
| FR-15 | Shows free space, last run time and result, pressure state, the mode (report-only or clean) and the next scheduled cleanup; report-only is visible on every surface. A first-run notice explains what DeadLoad will do. |
| FR-16 | Actions: clean my temp files; request a cleanup (starts OnDemand); collect my Revit/AutoCAD logs for support; create a diagnostic; open my journals folder; view last report; help and feedback. |
| FR-17 | Low-disk and cleanup-completed notifications, policy-controlled; a user may turn their own notifications off below policy (ARCHITECTURE D30). |
| FR-18 | User actions are gated by policy: `AllowCleanTemp` (clean my temp files and the cleanup review), `AllowRequestCleanup`, `AllowCollectLogs`, and `AllowChangeSettings` (the settings editor). Open journals, view report, diagnostic and help are always available. |

### 5.5 Configuration

| ID | Requirement |
|---|---|
| FR-19 | ADMX/ADML covering every setting: machine policy for the engine and tray, user policy for the tray. |
| FR-20 | Precedence: policy > local configuration > shipped defaults. The effective value and its source are logged every run and available on demand. |
| FR-24 | Local settings: a machine administrator changes any catalog setting in the local layer with `Set-DeadLoadSetting` / `Reset-DeadLoadSetting` and turns categories on and off with `Enable-/Disable-DeadLoadCategory`; the common settings (mode, schedule, categories, disk pressure, notifications) also from the DeadLoad window after one elevation prompt. Values policy sets are shown locked. Every change logs event 1004 (ARCHITECTURE D28). |

### 5.6 Packaging

| ID | Requirement |
|---|---|
| FR-21 | One signed per-machine MSI: Apps and features entry, Start menu entries, silent properties `NOTRAY`, `REPORTONLY` (1 on, 0 off), `INSTALLADMXLOCALLY`, `PURGEDATA`, standard exit codes, upgrades without a reboot; a Chocolatey package wraps it (ARCHITECTURE D29). Until the MSI ships (0.3.0), the Chocolatey package provides install, upgrade, uninstall and the same parameters. |
| FR-25 | Every release is identified by one version (ARCHITECTURE D31), built from a tagged commit, signed, and published on GitHub Releases with checksums. |
| FR-26 | A share-safe diagnostic that a user without DeadLoad can run by double-click, and installed users from the Start menu and the tray. |
| FR-22 | All scripts, modules, data files and binaries Authenticode-signed. |
| FR-23 | Retire the legacy Get-FreeSpace 1.3.5.0 MSI and its remnants. |

## 6. Non-functional requirements

| ID | Requirement |
|---|---|
| NFR-1 | Windows 10 21H2+ and Windows 11; Windows PowerShell 5.1 and PowerShell 7 for the engine; .NET Framework 4.8 for the tray. |
| NFR-2 | A routine run finishes within its time budget (default 20 minutes) on a heavy workstation. |
| NFR-3 | The engine's output stream is exactly one summary object. |
| NFR-4 | 7-bit ASCII source, American English in code, docs and UI. |
| NFR-5 | Pester suite green on 5.1 and 7, including the safety tests listed in [docs/PLAN.md](docs/PLAN.md). |
| NFR-6 | Install and uninstall need no reboot. |

## 7. Success measures and release criteria

Release plan and per-milestone exit criteria: [ROADMAP.md](ROADMAP.md).

- 0.3.0: a person who is not the maintainer installs, changes settings, creates a diagnostic and
  uninstalls on a clean Windows 11 PC using only the user guide.
- 1.0.0: at least 5 outside standalone installs from the preview; zero safety bugs (data loss,
  privilege, protected-path deletion) in the last 4 weeks; no open P0 or P1 issue; the tested
  Windows and Revit/AutoCAD versions published.
- Fleets (when deployed by an organization): every workstation reports a successful weekly run;
  monitoring alerts on failure events and stale runs only.

## 8. Decisions

Decisions, with rationale and dates, are in [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md),
section 2. Proposed and Open decisions each have a GitHub issue labeled `decision`.
