# DeadLoad: Architecture and Decision Record

Status: draft 0.1, 2026-11-03. Companion to [../PRD.md](../PRD.md). Path facts referenced here
are graded in [MEASUREMENTS.md](MEASUREMENTS.md); nothing marked CANDIDATE ships enabled until
it is MEASURED.

## 1. Overview

```mermaid
flowchart LR
  subgraph Package["Chocolatey package 'deadload' (signed)"]
    Engine["engine\\DeadLoad module<br/>+ Data\\Defaults.psd1"]
    Entry["engine\\Start-DeadLoad.ps1<br/>engine\\Invoke-DeadLoadUserAction.ps1"]
    Tray["tray\\DeadLoadTray.exe"]
    Admx["policy\\DeadLoad.admx/.adml"]
  end
  GPO["HKLM/HKCU\\SOFTWARE\\Policies\\DeadLoad"] --> Engine
  Local["HKLM\\SOFTWARE\\DeadLoad"] --> Engine
  Tasks["Tasks \\DeadLoad\\<br/>Maintenance, PressureCheck, OnDemand"] -->|SYSTEM| Entry --> Engine
  Engine --> Report["ProgramData\\DeadLoad<br/>last-run.json, runs\\, logs\\"]
  Engine --> EventLog["Application log<br/>source DeadLoad"]
  Tray -->|reads| Report
  Tray -->|starts| Tasks
  Tray -->|user context| Entry
  RMM["RMM"] -->|monitors| EventLog
  RMM -->|reads| Report
```

## 2. Decisions

Status: **Accepted** (owner approved), **Proposed** (default the build proceeds with; owner may
override; stays Proposed for at most one release), **Open** (needs the owner before the phase that
uses it), **Superseded** (replaced by the decision named). A past row's substance is never edited; it
is superseded by a new row. Dates are when the status was set.

| # | Decision | Status | Rationale |
|---|---|---|---|
| D1 | New open-source repository `DeadLoad`. Vendors the good parts of Get-FreeSpace 2.0 with credit; Get-FreeSpace stays as it is. | Accepted | v3 diverges in every layer; a fork would carry a dead list-fetch design. |
| D2 | Names: product, module, event source, registry key, task folder and folders are all plain **DeadLoad** with no vendor parent: module `DeadLoad`; Chocolatey ID `deadload`; ADMX `DeadLoad.admx`, namespace `DeadLoad.Policies`, prefix `deadload`; event source `DeadLoad`; task folder `\DeadLoad\`; install `%ProgramFiles%\DeadLoad`; data `%ProgramData%\DeadLoad`; policy `HKLM\SOFTWARE\Policies\DeadLoad`. | Accepted | Vendor-neutral open-source product; deployment-specific values live only in GPO and the deploying organization's feed. |
| D3 | License **MIT**. Relicensed from GPL-3.0 on 2026-12-04, before the first release. The reused Get-FreeSpace code is credited (section 15). | Accepted (2026-12-04) | The owner is the sole author of every DeadLoad and Get-FreeSpace commit, so relicensing needs no one else's consent; MIT lets organizations deploy, wrap and redistribute without license review. Relicensing later would need every contributor's consent. |
| D4 | Signing: release builds are Authenticode-signed with the maintainer's Azure Trusted Signing certificate through the PowerShell `TrustedSigning` module (`Invoke-TrustedSigning`, `Test-TrustedSigningSignature`). `build/Build.ps1` signs only when that module and its environment are present; otherwise it produces an unsigned development build and says so. Credentials stay in the environment, never in the repo. | Accepted (2026-12-04) | Proven on the maintainer's build workstation. Organizations that require their own certificate can re-sign the staged payload before packing. |
| D5 | Tray: C# WinForms on .NET Framework 4.8, single exe, built with the .NET SDK pinned in `global.json` (10; .NET 8 reached end of support) as an SDK-style project targeting `net48`. | Accepted (2026-12-04) | Present on every Windows 10/11 machine, no runtime to deploy, signs cleanly, no console flicker. Rejected: PowerShell-hosted NotifyIcon (slow start, flicker, hard to keep alive); .NET 8 (runtime deployment or a large self-contained exe). |
| D6 | Engine host for scheduled tasks: Windows PowerShell 5.1 (`%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File`). Module also supports PowerShell 7. | Accepted (2026-12-04) | 5.1 is present everywhere; `-NoProfile` avoids broken machine-wide profiles seen in the field. Signed files run under AllSigned too. |
| D7 | CollaborationCache: **disabled** by default. When enabled: pressure-only, unit = project folder (`<hub>\<project>`), 90 days untouched, never while the user runs a guarded process, honors a relocated cache (`Revit.ini` `[CloudModelCache] CacheLocation`). | Accepted (2026-12-04) | Autodesk: clearing it destroys saved-but-unsynchronized changes; the hub folder is the wrong unit. |
| D8 | `C:\Autodesk` installer extracts: **disabled** by default. When enabled: folder unit, 90 days, pressure-only, never `Network License Manager`, never a folder referenced by an installed product's `InstallSource`. | Accepted (2026-12-04) | Autodesk: deletable after install but "recommended" to keep; updates and reinstall may need it. |
| D9 | PacCache: no routine rule (Autodesk says it self-manages via `DiskCacheLimitGB`, default 10); pressure-only, keep `Logs\` and `*.json`. | Accepted (2026-12-04) | Follows Autodesk guidance; reclaimable under real pressure. |
| D10 | Default numbers: section 7. Pressure floor is the larger of **30 GB** and **5 %**, target the larger of **45 GB** and **8 %** (was 20 GB / 15 % and 30 GB / 20 %). Temp ages stay at 7 days with a 24-hour minimum; web cache 14 days; CER 30 days keeping the newest 5; ODIS logs 90 days keeping the newest 5; journal archives 180 days. | Accepted from measurements (2026-11-03), re-tuned after the pilot | Seven measured workstations have 475 to 930 GB system drives. A 15 %/20 % floor and target would mean 71 to 140 GB and 95 to 186 GB: two hosts (49 and 30 GB free) would sit permanently in pressure with targets no category can reach (measured reclaimable space per host: about 1 to 15 GB, mostly PacCache, temp and CER). 30 GB / 45 GB tracks what a Revit year install needs and keeps 2002 ("target not reachable") meaningful. Temp and cache ages cannot be re-tuned from this sample: the previous weekly wipe capped them at 7 days (MEASUREMENTS section 2). |
| D11 | Central journal archive (copy closed journals to a UNC path): designed (Copy action, section 9), **off** by default. Not in 1.0; revisit after 1.0. | Accepted (not in 1.0, 2026-12-04) | Privacy decision (journals record user actions and model names), share ACL and server retention belong to each deploying organization. |
| D12 | Official channels: GitHub Releases carry every artifact (from 0.3.0 the MSI; the Chocolatey package; the policy templates zip; the signed diagnostic probe; checksums); winget from 0.3.0; organizations push the release's Chocolatey package to their own feeds (feed URLs never in this repo); the Chocolatey Community Repository only after 1.0. | Accepted (2026-12-04) | One build, many channels; each extra channel adds per-release work, so only the ones the audiences need. |
| D13 | Retention evaluation order: protect, then routine (age, count, size, share), then pressure tiers until the target is met. All configured limits of a rule combine with OR (any limit selects an item, logrotate semantics); protection always wins. | Accepted (2026-12-04) | Predictable, explainable per item, matches log-management practice. |
| D14 | Targets are code: shipped in `Data\Defaults.psd1`, Authenticode-signed; the engine verifies the data file has the same signer as the module when the module is signed. No runtime download. | Accepted (2026-12-04) | Fixes the inherited remote-list defect (section 13). |
| D15 | Schedule is policy-driven: the engine re-applies task triggers from the effective schedule settings at the end of each Maintenance and PressureCheck run (SYSTEM owns the tasks). | Accepted; partly superseded by D28 (2026-12-04) | GPO cannot edit task triggers directly; avoids a GPP scheduled-task dependency. |
| D16 | Revit `Journals` folders also hold backup RVT/RFA copies from saves to network locations (Autodesk). Protected patterns (`*.rvt`, `*.rfa`, ...) therefore apply in the journal categories. | Accepted | Autodesk documents those copies as recovery data. |
| D17 | Revit 2026+ replaced `CefCache` with `WebBrowserControl` (WebView2). Both are members of `revit.webcache`, both under `{LocalAppData}` (never `{AppData}`). | Accepted (measured 2026-11-03) | 2023 to 2025 folders hold `CefCache` only, every 2026 folder `WebBrowserControl` only, on six hosts; no Roaming copy anywhere. |
| D18 | Revit's own journal cleanup is active and prunes to 10: every Revit year folder with history holds exactly 10 (once 11) journals with consecutive session numbers far above 10 (for example 160 to 169), oldest 32 days to 6 years old, on five hosts; no `Revit.ini` sets the keys, so the defaults (more than 10 journals: delete those older than 10 days) apply. DeadLoad therefore ships `revit.ini.journalshelf` **on**, raising only `JournalShelfLife` to at least **14** days and leaving `JournalShelfCapacity` at Revit's 10, and `revit.journals` compresses after 3 days with **no** protected-newest count (D19). | Accepted (measured 2026-11-03) | Journals compressed weekly after 3 days are at most about 10 days old while raw, so a 14-day shelf life means Revit never deletes one DeadLoad still has to archive. Keeping the capacity at 10 keeps Revit's own cap for users DeadLoad cannot touch (a profile whose owner never closes Revit is skipped by the process guard): their journals stay bounded at about 10 per year instead of growing without limit. The ini is written only while that user runs no guarded process (Revit rewrites it on exit). |
| D19 | `revit.journals` protection is age only (48 hours); the "keep newest N" protection applies to deletion under pressure (`PressureKeepNewest` 20), not to compression. | Accepted | Compression is lossless and verified before the original goes. Protecting the newest 20 from compression kept them raw past Revit's 10-day shelf life, where Revit deletes them (D18). |
| D20 | `user.temp` is not process-guarded as a whole (a user who never closes Revit still gets temp cleanup), but while the profile's owner runs a guarded process its files matching `*revit*` or `*acad*` are protected (`GuardedPatterns`). | Accepted | One host held 7.4 GB of a running Revit session's temp files in `{Temp}`; a session left open for over a week would otherwise expose them to the 7-day rule. |
| D21 | Desktop Connector is not a guarded process. | Accepted (measured 2026-11-03) | `DesktopConnector.Applications.Tray.exe` ran for the signed-in user on all seven hosts, so guarding on it would exempt every signed-in user from every guarded category. Its workspace is a protected path and is never entered, which is the protection SR-2 intended. |
| D22 | Risk tiers are data. Every category in `Data\Defaults.psd1` carries `Risk` (`Routine`, `Review`, `Restricted`) beside its `Id`, with the user-facing `DisplayName` and `Description`; `RiskTiers` holds the one-sentence meaning of each tier. The ADMX explain text and the user's cleanup review both read them (one source). **Routine**: files programs recreate or no longer need (temp, Windows temp, CER crash reports, installer logs, AutoCAD error logs); offered and selected by default. **Review**: caches whose removal costs a rebuild or a download (Revit web and content caches, AutoCAD graphics cache); offered unselected. **Restricted**: records, recovery data, cloud model data, settings and installation sources (journals and journal archives, `revit.ini.journalshelf`, collaboration cache, old Revit versions, AutoCAD automatic saves, installer extracts); never offered in the review, only the scheduled runs act on them. A definition with no tier counts as Restricted; a policy custom target is Review; a machine-wide category and any category whose effective routine action is not Delete (or None, D24) are not offered either. Per-category reasons: section 7. | Accepted (design slice 3, 2026-11-04) | Design system risk taxonomy; IMPLEMENTATION-PLAN UI-4. Recovery data (`*.sv$`) and anything Autodesk documents as records or unsynchronized work must never sit one click from deletion, while a rebuildable cache is the user's informed choice. |
| D23 | Clean deletes only what was reviewed. `Invoke-DeadLoadAnalysis` (Analyze) runs a report-only User run and writes the item list to `%LOCALAPPDATA%\DeadLoad\analysis.json`; `Invoke-DeadLoadCleanup` (Clean) runs the engine again over the named categories with `-ReviewedItem` and deletes only the intersection: items the fresh plan selects AND the analysis lists with the same size and write time (a fingerprint). Everything else is untouched: an item added since Analyze is not deleted (inside a folder item too: only the reviewed files of the folder are deleted); an item changed, used again, locked or now protected is skipped and reported with its reason. Deletion goes through the existing planner, protection and `Remove-DLFile` primitive; there is no second deletion path. A request naming a Restricted, machine-wide, disabled, unknown or unavailable category, or a missing or different (`-AnalysisId`) analysis, is refused as a whole and nothing is deleted. Because the fresh plan is the bound, an edited analysis file cannot widen a cleanup. `Tray.AllowCleanTemp` gates Analyze and Clean as it gates CleanTemp. | Accepted (design slice 3, 2026-11-04) | IMPLEMENTATION-PLAN UI-3; the user consents to a reviewed list, not to whatever matches a rule at the moment Clean runs. |
| D24 | Review run semantics (User mode with `-Category`): deletion only; a pressure-only category (`RoutineAction None`, PacCache D9) is offered at its `PressureAgeDays` (the age it is given up under pressure) with the Newest basis; `Tray.CleanTempMinAgeDays` raises a non-zero `AgeDays` and is applied as protection (`MinAgeHours` at least that many days), so no rule can select a newer item; `ActivateBelow*`, budgets, guards and protections apply as in any run; no pressure phase; current profile only. | Accepted (design slice 3, 2026-11-04) | The user's own request should not wait for pressure, but must not reach past what an administrator would give up under pressure. |
| D25 | Restricted categories never take part in any user-started cleanup: not in the review (D22) and not in "Clean my temp files" (`CleanTemp`, User mode without `-Category`). The engine skips a Restricted (or untiered) category in every User run whatever its `UserAction` flag, and `autocad.recovery` no longer carries `UserAction`, so `CleanTemp` runs `user.temp` only by default. | Accepted (owner, 2026-11-04) | Recovery data and records are never one click from deletion, from any entry point. |
| D26 | `analysis.json` and `last-cleanup.json` hold the user's own full paths (the review must show them) and live only in the user's own `%LOCALAPPDATA%\DeadLoad`. The per-item plan (`Invoke-DeadLoad -IncludePlan`) is added to the returned summary only after the run report and events are written, so `runs\<runId>.json`, `last-user-action.json` and the event log keep the profile aliases (section 10). | Accepted (design slice 3, 2026-11-04) | Reports that may be collected centrally never carry user names; the user's own review file is theirs. |
| D27 | `autocad.movebak`: AutoCAD drawing backups (`*.bak`) in the folder the MOVEBAK command sends them to, deleted when not modified for 30 days. **Off** by default, **Restricted**, not process-guarded, no pressure rule. Only `*.bak` directly in each folder (not recursive); `*.bak` is lifted from the protected patterns in this category and nowhere else, every other protection (protected paths such as Documents, Desktop and OneDrive, reparse checks, the re-checking delete primitive) applies. Folders come from two sources: the category's `Folders` setting (semicolon-separated `{Token}\...` templates or local fixed-drive paths; network paths, wildcards and `..` rejected with 3002), and, with `ReadUserSetting` (default 1), each signed-in user's `AcetMoveBak` value (`HKU\<SID>\Software\Autodesk\AutoCAD\R<n>\<product>\FixedProfile\General`, expanded against that user's profile). A folder from `AcetMoveBak` is used only when it lies inside that user's own profile (skip reason `OutsideProfile` otherwise). Folders read from a loaded hive are remembered per SID in `%ProgramData%\DeadLoad\state\movebak.json` (as `{UserProfile}\...` templates) and used while the user is signed out; a hive is never loaded. A folder named for every profile is one group. | Accepted (owner, 2026-12-04) | Requested for a deployment that uses MOVEBAK to keep backups out of OneDrive-synchronized folders, where they piled up. A backup is the previous saved version of a drawing (recovery data), hence off and Restricted. `AcetMoveBak` is user-writable, so trusting it outside the profile would let a standard user point a SYSTEM deletion of `*.bak` at another user's or a shared folder; an administrator lists such folders instead. Not guarded: the selected files are unchanged for 30 days, AutoCAD only replaces a backup when its drawing is saved, and the delete primitive skips anything changed or locked at action time, while a guard would exempt users who never close AutoCAD. Remembered folders cover the many weekly runs that start after a reboot with nobody signed in. |
| D28 | Local settings writer. An administrator of the machine changes any catalog setting in the local layer (`HKLM\SOFTWARE\DeadLoad`) with `Set-DeadLoadSetting` / `Reset-DeadLoadSetting` (and `Enable-/Disable-DeadLoadCategory`), and the common settings from the DeadLoad window after one elevation prompt. Values validated by the same catalog as policy; a value policy sets is shown locked and the writer warns. Schedule writes re-apply the task triggers at once; every change logs event 1004. The window may turn on the AutoCAD categories (MOVEBAK included) with a confirmation quoting the description; `revit.collabcache` and `revit.oldversions` stay cmdlet or policy only. Supersedes the "policy only" reading of D15; D15's re-apply at the end of a run stays as drift repair. | Accepted (2026-12-04) | Standalone and small-office machines have no Group Policy; regedit is not a product. Policy still wins, so managed fleets are unaffected. |
| D29 | Primary package: one signed setup EXE, `DeadLoad-<version>-Setup.exe`. It is a PSAppDeployToolkit (PSADT) 4.1.8 package that runs DeadLoad's own install module, compiled with ps2exe into a single console x64 EXE that requires administrator rights; PSADT is pinned by sha256, fetched at build time and shipped unmodified. Double-click: UAC, then PSADT dialogs (close the tray, report-only pre-selected during 0.x, then the tray started and the DeadLoad window opened for the signed-in user). SYSTEM, an RMM agent or a shell: silent, with PSADT's exit code; the tray icon is started for the signed-in user; the last line states the effective mode. Arguments `-DeploymentType Install\|Uninstall\|Repair`, `-DeployMode`, `-ReportOnly 1\|0`, `-NoTray`, `-InstallAdmxLocally`, `-PurgeData`; silent installs run live unless `-ReportOnly 1`. The setup writes the Apps and features entry and keeps a copy of itself for uninstall. The Chocolatey package runs the same install module. | Accepted (2026-12-04), revised the same day: was a WiX MSI | One file a standalone user double-clicks and an RMM, Intune (Win32 app), winget or script runs silently, using the install code the Windows Sandbox acceptance already proves instead of a second implementation in MSI custom actions; PSADT supplies the close-apps, prompt and logging behavior administrators know. Group Policy software installation needs an MSI and is not covered. MSIX cannot write HKLM, register an event source or create SYSTEM tasks. |
| D30 | Per-user notification preference in `HKCU\SOFTWARE\DeadLoad\Tray`, below both policies, read by the tray only; the engine never reads HKCU (SR-8 unchanged). | Accepted (2026-12-04) | A user can silence notifications without exiting the tray; nothing a user writes reaches a SYSTEM decision. |
| D31 | Versioning and compatibility: SemVer, `ModuleVersion` the only hand-edited version, everything else derived or tested; public API, bump rules, schema rules and the release checklist in docs/RELEASING.md. No prerelease suffixes; a released version is never rebuilt. | Accepted (2026-12-04) | One 0.1.0 named two different signed builds; nothing tied a package to its code. |
| D32 | Privileged file operations in user-writable trees act on handles, not paths: the parent chain is held open against replacement and checked for reparse points by handle, and the delete or write goes through that handle after its final path is verified under the group root. Any failed check is a skip, never an action. | Accepted (2026-12-04) | A standard user can start a SYSTEM run (OnDemand) and could swap a folder for a junction between a path check and a path-based action. |
| D33 | Events 1004 (a local setting changed: name, old and new value, who) and 3004 (the previous run did not finish: its run id and start time). One engine run at a time per machine; a second exits Skipped. | Accepted (2026-12-04) | Local writes need an audit trail; a killed run must leave a trace; overlapping runs could act on the same items. |
| D34 | Release signing runs in GitHub Actions: the `release` workflow, on a `v*` tag, in the `release` environment (limited to `v*` tags, maintainer approval required), signs through the maintainer's `code-signing-kit` module with a signing service principal and a read-only deploy key held as environment secrets. The workstation signs with the same `build/Build.ps1` as a fallback. Extends D4. | Accepted (2026-12-04) | Same pattern as the maintainer's other signed projects; a release no longer depends on one workstation, and every published artifact is built from a tagged, clean commit. |
| D35 | Task time limit = `TimeBudgetMinutes` + 15 minutes on all three tasks; the budget is part of the schedule fingerprint, and a plain Sync also maintains OnDemand. The engine checks the budget during the scan as well as between items. | Accepted (2026-12-04) | The budget allows 1 to 600 minutes, but the tasks killed runs at 60 or 30 minutes with no report. The engine, not Task Scheduler, should end a run, so it ends Partial with its report. Rejected: capping the budget at the task limit. Tradeoff: a bad policy can keep a SYSTEM run going for up to 10 h 15 min. |
| D36 | Monitoring files: additive `last-maintenance.json`, `last-pressurecheck.json` and `last-ondemand.json` beside the unchanged `last-run.json`; a run that did not finish is recorded as Failed in its mode's file. | Accepted (2026-12-04) | The daily PressureCheck overwrote the weekly result within a day. Rejected: a `last-run.json` schema 2 with a per-mode section, which breaks the tray and RMM parsers. |
| D37 | Run lock scopes (refines D33): one lock shared by all machine modes; a per-user lock for User runs that is not exclusive with machine runs. A lock held by an owner other than SYSTEM, Administrators or the caller fails the run. Each non-default data root gets its own lock name. | Accepted (2026-12-04) | User runs delete only, in their own profile, with their own rights, re-checking every item (SR-3), and write their own data root; an overlap costs at most a Missing skip. Locking across would let a user suppress SYSTEM runs or make Clean report Skipped. Failing on a foreign owner turns a silent shutdown by a standard user into an alert. |
| D38 | The SYSTEM Maintenance run repairs the all-users Start menu shortcut `DeadLoad.lnk` when DeadLoad is installed (`InstallPath` set and the tray exe present): recreated when missing or when its target, arguments or icon differ, in report-only mode too, never under `-WhatIf`; the result goes to the run log and is never fatal; reparse points are refused (section 8). | Accepted (2026-12-08) | The shortcut is the users' only visible way into DeadLoad, and profile cleaners, users or other tools can remove it between installs. It is product upkeep, not cleanup, so report-only does not suppress it. The folder is writable only by administrators and SYSTEM, so no user-writable path is involved. The tray cannot repair it: it runs as the user. |
| D39 | The `ReportOnly` setting (policy or local) governs the machine modes only: Maintenance, PressureCheck and OnDemand plan and change nothing while it is 1. A User run, the signed-in user's own request ("Clean my temp files" and the window's reviewed Clean), acts in report-only mode too; only `-ReportOnly` (Analyze, which is always measure-only) or `-WhatIf` makes it plan only, and the run log says when machine report-only was set. `Tray.AllowCleanTemp` stays the one switch that stops users cleaning their own files (FR-18), and `General.Enabled` 0 still stops every run. A User run acts only on categories of the user's own profile (`Scope` User): the review refuses any other (`MachineScope`), and "Clean my temp files" skips a machine-scope definition whatever its `UserAction` flag. `analysis.json` `reportOnly` is therefore always false. Supersedes the report-only clause of ENGINE-UI-CONTRACT.md (Clean disabled and `Result` `ReportOnly` under policy report-only) and of UI-20. | Accepted (2026-12-17) | Report-only exists so an administrator can pilot the scheduled SYSTEM cleanup without deleting anything. Applied to the user's own request it made the user's Clean button and "Clean my temp files" silently do nothing ("Freed 0 bytes") on every default 0.x install, with no way out for a standard user. A User run deletes only in the user's own profile, with the user's own rights, after the same protections and re-checks (SR-3, D23 to D25), so it needs no administrator pilot; an organization that does not want users to delete their own temp files sets `AllowCleanTemp` 0. Rejected: a separate "user report-only" setting (one more switch for the same intent as `AllowCleanTemp`). |
| D40 | `Tray\AllowChangeSettings` (Bool, default 1, machine or user policy like every tray setting, or local): 0 turns the DeadLoad window's settings editor off. The Settings page shows every value read-only with the source-aware reason, has no Save, and the first-run card offers no "Switch to Clean"; the elevated `-Action ApplySettings` refuses the whole request (`Refused`, exit 2, nothing applied, the reason in the result file), so a window opened earlier or the command line started by hand cannot save either. The setting is not in the window's own list, so the window can never change it: a local 0 is cleared only by an administrator with `Set-`/`Reset-DeadLoadSetting` or by policy. `Set-DeadLoadSetting`, `Reset-DeadLoadSetting`, `Enable-` and `Disable-DeadLoadCategory` in an elevated session stay ungated. Supersedes D28's "not gated by tray policy" for the window's Save (UI-26's Configuration read stays ungated). | Accepted (2026-12-17) | FR-18 names the settings editor among the actions policy gates (issue 26). Organizations that manage DeadLoad centrally want users not even to be offered an approval prompt for machine settings; a standalone user keeps the default (on). Gating the cmdlets too would add nothing: an elevated administrator can change the registry directly. The elevated save checks the setting itself because the window runs as the user and is not trusted. Rejected: hiding the Settings page (users still need to read the mode and schedule). |
| D41 | Diagnostic for people without DeadLoad: `DeadLoad-Diagnostic-<version>.exe`, compiled by the setup's pinned ps2exe (no new toolchain) from `packaging/diagnostic/DeadLoad-Diagnostic.ps1` with the signed probe and its sha256 embedded: a console x64 EXE with an `asInvoker` manifest, signed and timestamped like every other file, a release asset in `SHA256SUMS.txt`. It extracts the probe into a new folder in the user's own `%TEMP%`, holds it open read-only with write and delete sharing denied, and runs it only when the sha256 matches, its own signature is Valid and the probe's is Valid with the same signer subject (subject, not thumbprint: the signing certificates rotate daily); otherwise it exits 2 and runs nothing. An unsigned build refuses too, unless built with `Build.ps1 -AllowUnsignedDiagnostic` (development only, refused with `-Release`, announced on every run). It runs `Measure-AutodeskFootprint.ps1 -Diagnostic` with Windows PowerShell (`-ExecutionPolicy Bypass -File`) as the user, writes the zip to the Desktop (Downloads without one), says where it is and how to send it, and deletes its folder. The setup and the Chocolatey package install the same EXE as `<InstallDir>\tools\DeadLoad-Diagnostic.exe`, and the all-users Start menu entry "DeadLoad diagnostic" starts it, created, repaired and removed with "DeadLoad" by the same code and triggers (extends D38). | Accepted (2026-12-17) | `-ExecutionPolicy Bypass -File` instructions were the main support friction (#30); a signed EXE runs by double-click, and SmartScreen reputation follows the signer. The signer check keeps a modified copy from running a script under DeadLoad's name; the sha256 and the held handle keep the checked file the one that runs. Installing it gives installed users a diagnostic that needs neither the tray nor elevation, through one code path the sandbox tests. Rejected: a shortcut to `powershell.exe -File` the probe (the console closes before the user reads the zip path); running the probe as an in-process script block (it would sidestep an execution policy an organization set on purpose); a separate C# launcher (a second toolchain). |
| D42 | winget package `DeadLoad.DeadLoad` for the setup EXE (D12 channel): a multi-file manifest, schema 1.28.0, generated by `build/New-DeadLoadWingetManifest.ps1` from `ModuleVersion`, the release asset URL and its sha256. Installer type `exe`, scope `machine`, `ElevationRequirement: elevationRequired` (the EXE's manifest is `requireAdministrator`), switches `-DeployMode Silent` / `NonInteractive` (winget's default silent-with-progress) / `Interactive`, repair `-DeploymentType Repair`, `ExpectedReturnCodes` for every non-zero exit code the setup documents, `ProductCode` and `AppsAndFeaturesEntries` matching the Apps and features key `DeadLoad`. `Build.ps1 -Release` writes the three files into the release assets (covered by `SHA256SUMS.txt`); the owner opens the winget-pkgs pull request after publishing. The diagnostic EXE is not a winget package. | Accepted (2026-12-17) | A manifest derived from the same version, asset and exit-code documentation as the release cannot drift from it (tests compare them); a hand-written one would. Submission stays a maintainer step: it publishes under the project's name to a third-party repository. |
| D43 | Uninstall leaves no running tray and no half-removed engine. Order: tasks; Run value and Start menu entries; every running tray; event source and local policy templates (D44); setup copy and program folder; Apps and features entry and local values; data with PurgeData. Trays: the tray (`src/tray/InstallWatch.cs`) creates a manual-reset event `Local\DeadLoadTray.Exit` in its session, owner full access, SYSTEM and Administrators only `EVENT_MODIFY_STATE` and `SYNCHRONIZE`; the uninstall sets `Session\<id>\DeadLoadTray.Exit` for each session with a `DeadLoadTray` and waits 10 s; the tray hides its icon, closes its window and ends as after its own Exit item. Only a tray of this install (by executable path) still running after that (one from before 0.3.0, or a hung one) is stopped; a `DeadLoadTray` from any other path is never stopped. The tray also leaves on its own when its engine's module manifest is missing at two checks at least 2 s apart (checked every 15 s and when its menu opens), armed only when the engine was there at start. Program folder (`Remove-DLInstallTree`): walked first and refused whole on any reparse point; the engine's manifest, module and two entry scripts are deleted first; a file that cannot be deleted is renamed into the temporary folder (same volume) as `DeadLoad-<id>.dlold`, or, when even that fails, left in place, and either way queued with `MoveFileEx(MOVEFILE_DELAY_UNTIL_REBOOT)`, followed by the folders it keeps, deepest first; folders go only when empty. The uninstall still succeeds (exit 0, no forced restart) and says which files wait for the restart; an interactive setup uninstall shows that in a final prompt and no longer shows the close-programs dialog. | Accepted (2026-12-17) | Issue 22. A tray left running after an uninstall held its exe, so the folder stayed half deleted and the icon dangled with actions that can only fail. Asking first keeps the rule that SYSTEM never kills a user's process without a graceful path; stopping only this install's trays after the grace period covers trays that cannot be asked (they started before the event existed, typically the old image a silent upgrade left running). The event's DACL lets an uninstall as SYSTEM or as an elevated administrator ask, and no other user. The engine check covers trays the event cannot reach (a tray started while the uninstall ran); two misses 2 s apart ride out an upgrade's two-rename folder swap. Deleting the entry points first and queueing whatever is in use means what remains cannot be started and the next restart finishes the job without a RunOnce script that would itself need a surviving file. Rejected: killing trays at once (interrupts a user mid-review); a file-system watcher (holds a handle on the folder being deleted); failing the uninstall on a locked file (leaves tasks and entries pointing at a half-removed engine). |
| D44 | Uninstall removes what DeadLoad put outside its folders. Local policy templates: `DeadLoad.admx` and `<language>\DeadLoad.adml` in `%SystemRoot%\PolicyDefinitions` are removed only when their SHA-256 matches the installed package's copy or one recorded at install (`HKLM\SOFTWARE\DeadLoad` `PolicyTemplates`, REG_MULTI_SZ `<sha256> <relative path>`, added to by each `/InstallAdmxLocally` install, removed by every uninstall); the language files go only when the ADMX goes; anything else stays (another product's files, a DeadLoad template an administrator replaced); language folders and the central store are never touched. With PurgeData: every local profile's `%LOCALAPPDATA%\DeadLoad` (ProfileList, local, domain and Entra accounts) is removed through the engine's SafeTree (D32), anchored at the profile folder: listed first and refused whole when the profile folder, `AppData`, `Local`, the folder or anything below it is a reparse point; each file deleted by handle; a file in use skipped and reported; folders removed only when empty. In each loaded user hive (signed-in users) `SOFTWARE\DeadLoad\Tray` `FirstRunDismissed` is deleted and the keys only when then empty, refusing a key that is a registry link; hives of users who are not signed in are not loaded, so their one DWORD stays. Without PurgeData the per-user folders stay and the uninstall says so; host lines name profiles by SID only. | Accepted (2026-12-17) | Issue 22 (privacy: `analysis.json` and `last-cleanup.json` list full paths of the user's files, D26). Matching by hash, not by name, is what makes removing files from a Windows folder safe: a template DeadLoad did not write is never DeadLoad's to delete, and the record keeps an older copy recognizable after an upgrade that did not copy the templates again. An ADMX without its language file makes the Group Policy editor report an error, so the language files follow the ADMX. The per-user folder is user-writable and deleted as SYSTEM: SafeTree's held, handle-checked chain is the engine's existing answer to a folder swapped for a link mid-delete. Loading a signed-out user's hive would lock it against that user's next sign-in and break the profile if the uninstall were interrupted. |
| D45 | Remembered install options and their precedence. Install, upgrade and repair, from the setup EXE and the Chocolatey package alike (`Install-DLProduct`), remember `NoTray` and `InstallAdmxLocally` (REG_DWORD 0 or 1) under `HKLM\SOFTWARE\DeadLoad\Setup`, plus `ReportOnly` only when the administrator chose it (an argument, or the answer to the interactive first-install question). A run that does not pass `NoTray` or `InstallAdmxLocally` applies the remembered value; a given argument wins and is remembered (Chocolatey `/NoTray:false` turns one off); `-ResetOptions` / `/ResetOptions` forgets the record, so only the run's arguments apply. An upgrade from a version that remembered nothing infers them from what that install left (no tray Run value: `NoTray`; `DeadLoad.admx` in the local PolicyDefinitions: `InstallAdmxLocally`). `ReportOnly` precedence: Group Policy, then an explicit argument in this run (written to the local value), then the local value `HKLM\SOFTWARE\DeadLoad\ReportOnly` as it is, then the shipped default. A remembered `ReportOnly` is never applied again, and the interactive setup asks the report-only question on a first install only (an interactive upgrade keeps the local value, like a silent one). Uninstall removes the record (`Remove-DLSetupOptions`). | Accepted (2026-12-17) | Managed fleets upgrade with the same command line or with none (Intune supersedence, RMM policies, `winget upgrade`, `choco upgrade all`), and every upgrade turned the tray back on and stopped refreshing local templates on computers installed with `NoTray` or `InstallAdmxLocally` (issue 14). After the install the local `ReportOnly` is the setting the DeadLoad window and `Set-`/`Reset-DeadLoadSetting` change (D28, D39); re-applying a remembered value, or the first-install question timing out to report-only during an upgrade, would silently undo such a change, which is what report-only exists to let administrators make. The record still shows what the deployment chose. Rejected: Chocolatey's `useRememberedArgumentsForUpgrades` alone (off by default, and the setup EXE has nothing like it); `-NoTray:$false` style switches on the setup EXE (PowerShell callers turn `$false` into text the EXE cannot bind); re-applying the remembered `ReportOnly` when the local value is missing (it would undo `Reset-DeadLoadSetting`). |
| D46 | Install rollback, restart codes and the detection rule. `Install-DLProduct` snapshots, before it changes anything after the legacy retirement, what an install changes (the Start menu shortcuts and local policy templates by content, the `Version`, `InstallPath` and `ReportOnly` local values, the tray Run value, the remembered options, the Apps and features entry, whether the event source, data folder and install folder existed) and keeps each replaced program folder as `<name>.old-<id>` (an in-place update copies it there first) and a different setup copy as `setup.old-<id>` until every step succeeded. When a step fails it restores all of them, newest first: folders renamed back, the tasks registered again by the restored engine (a first install: removed by the new engine before its files go), the event source, data folder and install folder removed when the run created them; then the error is thrown again, so the setup exits 60001 and Chocolatey fails the package (and restores its own package folder). Not undone: the legacy Get-FreeSpace retirement. 3010 or 1641 reported by a step (Windows Installer removing the legacy MSI) is returned as `RestartExitCode`: the setup sets it as the PSADT session's exit code (both are `AppRebootExitCodes`, so the setup EXE returns it unchanged, unless `-SuppressRebootPassThru`) and the Chocolatey script passes it to `Set-PowerShellExitCode`; nothing ever starts a restart. Detection rule: the engine manifest `%ProgramFiles%\DeadLoad\engine\DeadLoad\DeadLoad.psd1` exists and the Apps and features `DisplayVersion` (a Chocolatey install: `HKLM\SOFTWARE\DeadLoad` `Version`) is at least the deployed version; `packaging/detection/Test-DeadLoadInstalled.ps1` implements it. Tests only: `DEADLOAD_TEST_INSTALL_HOOK=<version>:Fail\|3010\|1641` in the installer's environment makes the install of exactly that version fail after its last step or report that restart code. | Accepted (2026-12-17) | A fleet upgrade that failed half way left new files with old tasks, or an Apps and features entry with a version that was not installed, and the previous version could stop working; Intune and RMM detection then reported the wrong state (issue 14). The folders are already swapped by rename, so keeping the old one until the end makes the file rollback a rename, not a copy; the tasks follow the engine (D15), so the restored engine registers its own. Uninstall removes the entry, the `Version` value and the engine, so the rule is false after an uninstall, which a key-exists rule is not (local settings keep `HKLM\SOFTWARE\DeadLoad`). The hook is the only way to fail a real install on purpose in Windows Sandbox; its version match keeps a leftover value from touching any other install. Rejected: an MSI transaction (D29 replaced the MSI); copying the whole install folder aside first (slow, twice the disk space); rolling back the legacy retirement (it never needs to come back). |

## 3. Repository layout

```
DeadLoad/
  PRD.md  README.md  AGENTS.md  CHANGELOG.md  LICENSE
  docs/       ARCHITECTURE.md  PLAN.md  MEASUREMENTS.md  (later: CONFIGURATION.md, OPERATIONS.md, PILOT.md)
  tools/      Measure-AutodeskFootprint.ps1     read-only field probe
  src/engine/ DeadLoad/ (DeadLoad.psd1, DeadLoad.psm1, Public/, Private/, Data/Defaults.psd1)
              Start-DeadLoad.ps1                task entry point (-Mode)
              Invoke-DeadLoadUserAction.ps1     tray entry point (-Action)
  src/tray/   DeadLoadTray.csproj, *.cs
  policy/     DeadLoad.admx, en-US/DeadLoad.adml (generated from the settings catalog)
  packaging/chocolatey/ deadload.nuspec, tools/chocolateyInstall.ps1, chocolateyUninstall.ps1, tasks/*.xml
  packaging/setup/      Invoke-AppDeployToolkit.ps1 (PSADT deployment script), DeadLoad-Setup.ps1 (EXE wrapper), Config/
  packaging/diagnostic/ DeadLoad-Diagnostic.ps1 (diagnostic EXE wrapper, D41)
  packaging/shared/     DeadLoad.Install.psm1 (install steps both packages run)
  build/      Build.ps1 (tray build, ADMX generation, stage, sign, verify, pack, setup), New-DeadLoadAdmx.ps1,
              DeadLoadSetup.psm1 and setup.lock.psd1 (setup and diagnostic EXE build, pinned toolkit and ps2exe),
              New-DeadLoadWingetManifest.ps1 (winget manifest of the setup EXE, D42)
  tests/      *.Tests.ps1 (Pester 5+), TestHelpers.psm1, Invoke-Tests.ps1 (runs 5.1 and 7)
  measurements/raw/   gitignored probe output
```

Installed layout:

```
%ProgramFiles%\DeadLoad\engine\DeadLoad\...        module
%ProgramFiles%\DeadLoad\engine\Start-DeadLoad.ps1
%ProgramFiles%\DeadLoad\engine\Invoke-DeadLoadUserAction.ps1
%ProgramFiles%\DeadLoad\tray\DeadLoadTray.exe
%ProgramFiles%\DeadLoad\policy\DeadLoad.admx, en-US\DeadLoad.adml
%ProgramFiles%\DeadLoad\tools\Measure-AutodeskFootprint.ps1   read-only probe; -Diagnostic writes the share-safe zip
%ProgramFiles%\DeadLoad\tools\DeadLoad-Diagnostic.exe         the diagnostic EXE (D41), started by the Start menu entry "DeadLoad diagnostic"
%ProgramData%\DeadLoad\  last-run.json  runs\<runId>.json  logs\deadload-YYYYMMDD.log
                         state\movebak.json   remembered MOVEBAK folders per SID (D27)
%LOCALAPPDATA%\DeadLoad\ last-user-action.json  runs\<runId>.json  logs\   (tray / user-context actions)
                         analysis.json  last-cleanup.json   (cleanup review, D23, D26)
                         configuration.json   (the window's settings read)  tray-state.json   (tray)
                         kept on uninstall unless PurgeData (D44)
```

`%ProgramData%\DeadLoad` is created by the installer with a protected ACL: SYSTEM and
Administrators full control, Users read. The engine never reads configuration or state from a
user-writable path (SR-8).

## 4. Engine

Public commands (module `DeadLoad`):

| Command | Purpose |
|---|---|
| `Invoke-DeadLoad -Mode Maintenance\|PressureCheck\|OnDemand\|User [-ReportOnly] [-Category <id[]>] [-WhatIf]` | One run. Returns exactly one `DeadLoad.RunSummary` object. Test-only parameters `-Configuration` and `-DataRoot` inject config and redirect state. |
| `Invoke-DeadLoad ... -Mode User -Category <id[]> [-IncludePlan] [-ReviewedItem <hashtable>]` | The user's cleanup review run (D22 to D24). `-IncludePlan` adds the per-item `Plan` to the returned summary only (D26). |
| `Invoke-DeadLoadAnalysis [-Path <file>]` | Analyze (D23): report-only review of the current profile; writes and returns `analysis.json` (docs/design/ENGINE-UI-CONTRACT.md). |
| `Invoke-DeadLoadCleanup -Category <id[]> [-AnalysisPath <file>] [-AnalysisId <id>]` | Clean (D23): deletes the reviewed intersection; writes and returns `last-cleanup.json`. |
| `Get-DeadLoadConfiguration [-Trace]` | Effective configuration; `-Trace` returns one row per setting with `Name`, `Value`, `Source` (`Policy`, `Local`, `Default`). |
| `Get-DeadLoadStatus` | Free space, pressure state, last run summary (reads `last-run.json`; does not scan). |
| `Export-DeadLoadSupportBundle [-Days 7] [-Destination <dir>]` | Current user: zip journals, worker logs, dumps, AutoCAD error logs and CER reports from the last N days, plus `diagnostic.json` (the share-safe footprint from the installed probe; a warning when it cannot be added). Read-shares open files. Returns the zip `FileInfo`. |
| `Sync-DeadLoadSchedule` | Re-applies task triggers from the effective schedule settings (D15). |
| `Invoke-DeadLoadUserAction.ps1 -Action ApplySettings -Changes <base64 JSON> -OutputPath <file>` | The window's Save (D28): elevated; applies the window's settings through `Set-`/`Reset-DeadLoadSetting` (event 1004 each, one task re-apply), rejects settings outside the window's list, set by policy or invalid, and the whole request when `Tray.AllowChangeSettings` is 0 (D40); result file per change; exit 0/2/1 (contract section 11). |
| `Set-DeadLoadSetting -Name <name> -Value <v>` / `Reset-DeadLoadSetting -Name <name[]>` | Write or remove one local value in `HKLM\SOFTWARE\DeadLoad`, validated by the settings catalog; never the Policies key; warns when policy wins; schedule settings and `TimeBudgetMinutes` re-apply the tasks; event 1004 per change (D28). Returns `Name, OldValue, NewValue, EffectiveValue, EffectiveSource`. |
| `Get-DeadLoadCategory [-Id <id[]>]` | Categories with `Id, DisplayName, Risk, Enabled, EnabledSource`. |
| `Enable-DeadLoadCategory -Id <id[]>` / `Disable-DeadLoadCategory -Id <id[]>` | `Categories\<id>\Enabled` = 1 / 0 through `Set-DeadLoadSetting`. |

Modes:

| Mode | Runs as | Does |
|---|---|---|
| Maintenance | SYSTEM | Routine rules for every enabled category, then pressure tiers if below the floor. |
| PressureCheck | SYSTEM | Exits quickly unless below the floor; then pressure tiers until the target. |
| OnDemand | SYSTEM | The policy-defined `OnDemandMode` (default Maintenance). Takes no input from the user. |
| User | current user | Current profile only, categories of the user's own profile with `UserAction = $true` that are not Restricted (`user.temp`; D25), age floor `Tray.CleanTempMinAgeDays`. With `-Category`: the cleanup review (D22 to D24), only Routine and Review categories of the user's own profile that delete. Not governed by the machine's `ReportOnly` setting (D39). |

Internal pipeline: resolve config, enumerate profiles (`ProfileList`, SIDs `S-1-5-21-*` and
`S-1-12-1-*`), resolve roots, scan, plan (protect, routine, pressure), act, report. The plan
carries the exact item objects it measured; actions operate on those items only.

## 5. Configuration

Precedence per setting: machine policy `HKLM\SOFTWARE\Policies\DeadLoad` > local
`HKLM\SOFTWARE\DeadLoad` > `Data\Defaults.psd1`. Tray settings: machine policy > user policy
(`HKCU\SOFTWARE\Policies\DeadLoad\Tray`) > local > defaults. Invalid values (wrong type, out
of range) are ignored with event 3002 and the next source wins.

Registry layout (policy and local share it):

```
...\DeadLoad                 Enabled, ReportOnly, TimeBudgetMinutes, MaxDeleteMBPerRun,
                             MaxItemsPerRun, UseLastAccess (0 never, 1 auto), LogRetentionDays,
                             OnDemandMode (Maintenance|PressureCheck)
...\DeadLoad\Pressure        FloorPercent, FloorGB, TargetPercent, TargetGB
...\DeadLoad\Schedule        MaintenanceDays (e.g. "Sunday"), MaintenanceTime ("03:00"),
                             PressureCheckTime, RunOnlyIfIdle, AllowOnBattery
...\DeadLoad\Categories\<id> Enabled,
                             AgeDays, AgeBasis (Created|Modified|Accessed|Newest), KeepNewest,
                             MaxTotalMB, MaxSharePercent, ShareBase (Free|Disk), LimitScope
                             (Group|User|Machine), RoutineAction (None|Delete|Compress|Copy|Move),
                             Destination, ActivateBelowGB, ActivateBelowPercent,
                             MinAgeHours, ProtectNewest,
                             PressureEnabled, PressureTier, PressureAction, PressureAgeDays,
                             PressureKeepNewest; per category only: ShelfCapacity,
                             ShelfLifeDays (revit.ini.journalshelf), Folders,
                             ReadUserSetting (autocad.movebak, D27)
...\DeadLoad\CustomTargets   one value per target: name = id, data =
                             "Path=<template>;Include=*.log;Unit=File;AgeDays=30;Action=Delete"
...\DeadLoad\Tray            ShowTray, AllowCleanTemp, AllowRequestCleanup, AllowCollectLogs,
                             AllowChangeSettings, LowDiskNotifications, NotifyBelowGB, NotifyBelowPercent,
                             NotifyOnCompletion, SupportShare, CollectDays, CleanTempMinAgeDays
```

A value of 0 for a limit means "not set". The settings catalog (names, types, ranges, ADMX
category, display text) lives in one data file the config reader and the ADMX generator both
use, so the ADMX cannot drift from the engine.

Custom targets: path templates expand tokens (`{LocalAppData}`, `{AppData}`, `{Temp}`,
`{UserProfile}`, `{WindowsTemp}`, `{ProgramData}`, `{SystemDrive}`), may not contain `..`, and
must resolve under an allowed root: `{LocalAppData}`, `{Temp}`, `{WindowsTemp}`,
`{SystemDrive}\Autodesk`, `{ProgramData}\Autodesk`. Protected paths and patterns still apply.
Rejected targets are logged (3002) and skipped.

## 6. Retention model

Terms: a **category** has one or more **roots** (templates with wildcards). Each resolved root
directory is a **group** (for example one user's Revit 2026 journals). A group contains
**items**: files (`Unit = File`), immediate child folders (`Unit = Folder`, judged by the newest
activity anywhere inside), or the root itself (`Unit = Root`).

Activity of an item uses the rule's `AgeBasis`: Created, Modified, Accessed, or Newest (max of
the three). Last access counts only when NTFS records it (`NtfsDisableLastAccessUpdate` bit 0)
and `UseLastAccess` allows it; otherwise Accessed falls back to Modified and the fallback is
logged. When last access is the only reason an item was kept, the decision says so.

Evaluation per run:

1. **Protect.** An item is protected if any holds: activity newer than `MinAgeHours`; among
   the newest `ProtectNewest` of its group; matches a protected pattern or lies under a
   protected path; is a reparse point; its profile runs a guarded process; it is locked.
   Protected items are never acted on, in any phase.
2. **Routine** (Maintenance, OnDemand, User; skipped if `ActivateBelow*` is set and free space
   is above it). An unprotected item is selected if any configured limit selects it:
   - age: activity older than `AgeDays`;
   - count: rank (newest first) at or beyond `KeepNewest`;
   - size: cumulative size (newest first) beyond `MaxTotalMB`;
   - share: cumulative size beyond `MaxSharePercent` of free space (or disk size, `ShareBase`).
   Count, size and share are computed per `LimitScope`: Group (per user per product version),
   User, or Machine. Selected items get `RoutineAction`.
3. **Pressure** (any mode except User). If free space on the system volume is below the floor
   (`FloorGB` or `FloorPercent`, whichever is larger in bytes), gather unprotected items of
   categories with `PressureEnabled`, eligible when older than `PressureAgeDays` and beyond
   `PressureKeepNewest`; order by `PressureTier` ascending, then oldest first; apply
   `PressureAction` one item at a time, re-reading free space, until the target (`TargetGB` or
   `TargetPercent`, larger) is reached. If eligible items run out first, raise 2002.
   Items on other volumes are not pressure candidates.
4. **Budgets.** Time, bytes and item limits stop the run cleanly at any point (partial result).

Every item decision (kept or acted, and why) goes to the run log; the summary carries counts.

## 7. Built-in categories (initial defaults)

Evidence: M = measured on a workstation, D = Autodesk documentation, C = candidate only (see
MEASUREMENTS.md, hosts A to G measured 2026-11-03). Ship rule: a category ships **enabled** only
when its paths are M; an M category may still ship off for the reason given.

| ID | Scope | Risk (D22) | Root(s) | Unit | Protect | Routine | Pressure (tier: action, age, keep) | Default | Evidence |
|---|---|---|---|---|---|---|---|---|---|
| `revit.journals` | User | Restricted | `{LocalAppData}\Autodesk\Revit\Autodesk Revit *\Journals` (top level only) | File | 48 h (D19) | Compress after 3 d (Modified) into `Archive\journals-YYYY-MM.zip` | 5: Delete, 2 d, keep newest 20 | On | M (2015 to 2026) |
| `revit.journals.archive` | User | Restricted | `...\Journals\Archive\*.zip` | File | newest 1 | Delete after 180 d | 1: Delete, 30 d | On | design (created by DeadLoad) |
| `revit.webcache` | User | Review | `...\Autodesk Revit *\CefCache`, `...\Autodesk Revit *\WebBrowserControl` | File | 24 h | Delete after 14 d (Newest) | 2: Delete, 3 d | On | M (CefCache 2023 to 2025, WebBrowserControl 2026) |
| `revit.paccache` | User | Review | `{LocalAppData}\Autodesk\Revit\PacCache` (keep `Logs\`, `*.json`) | File | 24 h | none (D9) | 3: Delete, 7 d | On | M |
| `revit.collabcache` | User | Restricted | `{LocalAppData}\Autodesk\Revit\Autodesk Revit *\CollaborationCache\*` (hub folders; items are project folders) | Folder (project) | 90 d | none | 6: Delete, 90 d | Off (D7) | M (2023 to 2026) |
| `revit.oldversions` | User | Restricted | `{LocalAppData}\Autodesk\Revit\Autodesk Revit <year>` for years not installed (excl. `CollaborationCache\`) | Root | 30 d | Delete after 90 d | 2: Delete, 30 d | Off | M: measured folders hold only journals, dumps and model backups; `revit.journals` already treats those journals as records (compress, archive, expire), and a whole-folder delete is the owner's records decision |
| `revit.ini.journalshelf` | User | Restricted | `{AppData}\Autodesk\Revit\Autodesk Revit *\Revit.ini` `[Backups]` | setting | guarded | Raise `JournalShelfLife` to at least 14 d, `JournalShelfCapacity` to at least 10 | n/a | On (D18) | M (path, absence of keys, pruning), D (semantics) |
| `autocad.graphicscache` | User | Review | `{LocalAppData}\Autodesk\AutoCAD *\R*\*\GraphicsCache`, `{LocalAppData}\Autodesk\C3D *\*\GraphicsCache` | File | 24 h | Delete after 30 d | 2: Delete, 7 d | Off | M (parent folder; at most 34 MB of `*.acdsgccache` per user and year), D (folder name): too small to justify a default rule |
| `autocad.recovery` | User | Restricted | `{Temp}` top level: `*.sv$`, `*.ac$` | File | 72 h | Delete after 30 d | 2: Delete, 7 d | Off | D (`*.sv$` none found; `*.ac$` found, 0 bytes) |
| `autocad.errorlogs` | User | Routine | `{Temp}` and `{LocalAppData}\CrashDumps`: `acad*.err`, `acadstk*.dmp`, `acad*.dmp` | File | 24 h | Delete after 30 d | 2: Delete, 7 d | Off | D (none found; `CrashDumps` is capped at 10 dumps by Windows Error Reporting) |
| `autocad.movebak` | User | Restricted | `*.bak` directly in each MOVEBAK folder: the `Folders` setting and each user's own `AcetMoveBak` inside their profile (D27) | File | 24 h | Delete after 30 d (Modified) | none | Off (D27) | F (`AcetMoveBak` registry value), D (MOVEBAK command); not yet measured |
| `autodesk.cer` | User | Routine | `{LocalAppData}\Autodesk\CER` (items: the `<hash>` crash-signature folders) | Folder | 24 h, newest 5 | Delete after 30 d (Newest) | 2: Delete, 7 d | On | M (up to 329 MB per profile) |
| `autodesk.installlogs` | User | Routine | `{LocalAppData}\Autodesk\ODIS`: `*.log`, `*.log.*` (excluding `IHT\`) | File | 24 h, newest 5 | Delete after 90 d (Modified) | 2: Delete, 30 d | On | M (up to 365 MB per profile, mostly over 90 d) |
| `autodesk.installers` | Machine | Restricted | `{SystemDrive}\Autodesk\*` (never `Network License Manager`, never an `InstallSource`) | Folder | 90 d | none | 4: Delete, 90 d | Off (D8) | M (`WI`, `Access`; 1 to 3 `InstallSource` references per host) |
| `user.temp` | User | Routine | `{Temp}` (excluding patterns owned by `autocad.*`) | File | 24 h; `*revit*`, `*acad*` while the owner runs a guarded process (D20) | Delete after 7 d | 2: Delete, 1 d | On | M |
| `windows.temp` | Machine | Routine | `{WindowsTemp}` | File | 24 h | Delete after 7 d | 2: Delete, 1 d | On | M |

Risk (D22), per category: `user.temp`, `windows.temp`, `autodesk.cer`, `autodesk.installlogs` and
`autocad.errorlogs` are **Routine**: leftovers and diagnostics nothing reads again once they are
past their age, with the newest crash reports and installer logs protected. `revit.webcache`,
`revit.paccache` and `autocad.graphicscache` are **Review**: caches the product rebuilds or
downloads again, so removing them costs time on the next start or open (and a download for
PacCache). **Restricted**: `revit.journals` and `revit.journals.archive` (support records that
can hold model backups, D16, compressed and expired by the scheduled runs), `revit.ini.journalshelf`
(a setting change, not files), `revit.collabcache` (can hold saved but unsynchronized cloud work,
D7), `revit.oldversions` (a records decision, see its row), `autocad.recovery` (automatic saves
that recover a drawing after a crash), `autocad.movebak` (the previous saved version of each
drawing, D27) and `autodesk.installers` (updates, repairs and reinstalls may need them, D8; also
machine-wide). `windows.temp` is Routine but machine-wide, so it is never in a user's review
either.

Machine defaults (D10): floor 5 % or 30 GB, target 8 % or 45 GB (larger of each pair, in
bytes); time budget 20 min; no byte cap; 100,000 items per run; Maintenance weekly Sunday 03:00
with "start when available"; PressureCheck daily 12:30 plus System event 2013 (low disk).

Protected patterns (all categories except `revit.collabcache`, and `*.bak` except in
`autocad.movebak`, D27): `*.rvt *.rfa *.rte *.rft *.dwg *.dwt *.dws *.dxf *.bak *.nwd *.nwf
*.nwc *.ifc *.pdf`. Protected paths (never entered):
`{UserProfile}\DC`, `{UserProfile}\ACCDocs`, `{UserProfile}\BIM 360`, `{UserProfile}\Documents`,
`{UserProfile}\Desktop`, `{UserProfile}\OneDrive*`, and any Desktop Connector `WorkspaceLocation`
from `HKLM`/`HKCU\SOFTWARE\Autodesk\Desktop Connector Advanced Settings`.

Guarded processes (per profile owner): `Revit`, `RevitWorker`, `acad`, `AcCoreConsole`,
`Roamer`, `dwgviewr` (D21). Machine-scope installer category is also guarded by `AdODIS*`,
`AdskAccess*`, `Setup`, `Installer` run by any owner.

## 8. Safety model

- **Reparse points.** Enumeration is manual and non-recursive (`DirectoryInfo` per folder, explicit
  stack). Every entry is checked for `FileAttributes.ReparsePoint` before use; reparse points are
  skipped and reported (3001), never followed, never deleted. Before a root is used, every path
  component from the profile directory (or volume root) down to the root is checked the same
  way; one reparse component disqualifies the root.
- **Privileged acts by handle (D32).** Every delete, write, rename and folder creation inside a
  group goes through `SafeTree` (`Private/NativeFileSystem.ps1`, compiled with `Add-Type` at module
  load). It opens each folder from the group's anchor (the profile folder, or the volume root for
  machine paths) down to the target, each name relative to the held folder above it, never
  following a reparse point; checks each folder by handle (not a reparse point, a folder, its real
  location directly under its held parent); and holds the chain without delete sharing until the
  act ends, so no folder in it can be renamed, deleted or replaced. The target is opened relative
  to its held folder and checked again by handle against the scan (size, write and create times,
  attributes; one name only when its content is read), then acted on through that handle: files
  are deleted with a POSIX disposition (classic as a fallback), folders are removed only when the
  file system reports them empty, new files are created with create-new, replacements are a rename
  by handle. The path checks before this (exists, not a reparse point, unchanged, exclusive open,
  else `Locked`) remain a first filter that names the reason. Any refusal at handle time is a skip
  (`Reparse`, `Changed`, `Missing`, `Locked`, `OutsideAnchor`), never an act. Directories are
  removed only when empty, deepest first; `Remove-Item -Recurse` is never used. Copy and Move
  destinations are admin-configured and created by path: a destination must not be user-writable.
- **Process guard.** Owner SIDs of running processes (`Win32_Process.GetOwnerSid`) are mapped to
  profiles. A profile whose owner runs a guarded process is skipped for guarded categories; the
  check is refreshed before each group is acted on.
- **Budgets** stop the run between items, never mid-item.
- **No network.** The engine contains no HTTP client calls. Copy and Move are the only operations
  that may touch a UNC path, and only the configured destination.
- **Integrity.** When the module manifest is signed, `Data\Defaults.psd1` and the settings catalog
  must carry a valid signature from the same certificate, else the run fails with 3003.

## 9. Actions

| Action | Behavior |
|---|---|
| Delete | Section 8 primitive. Freed bytes are measured from confirmed deletions. |
| Compress | Copy the month's archive (`ArchivePath` template, default `{Root}\Archive\journals-{yyyy}-{MM}.zip` by item month) to `<archive>.deadload.tmp` beside it, add the entry there (a timestamp suffix on a name collision), flush it to disk, reread it and compare entry length and SHA-256 with the source, then rename the temp file over the archive by handle in one atomic step. Only then delete the source, through the handle that has held it exclusively since the check. An interrupted run leaves the old or the new archive, never a damaged one; a leftover temp file is removed by the next compress, and a journal whose deletion was interrupted is archived again under a timestamped name. Freed bytes = source size minus archive growth. Uses `System.IO.Compression` (available on 5.1). |
| Copy | Copy to `Destination` (tokens `{Computer}`, `{User}`, `{Category}`, `{Version}`, relative path preserved), reading the source by handle (a file with more than one name is refused); verify length and SHA-256; source kept. Idempotent: an identical destination file is a no-op. |
| Move | Copy, verify, then the Delete primitive on the source. |

## 10. Monitoring contract

Event log: Application, source `DeadLoad` (registered by the installer; if absent, the engine
logs to file only and the summary says so).

| ID | Level | Meaning |
|---|---|---|
| 1000 | Info | Run started (mode, version, report-only) |
| 1001 | Info / Warning / Error | Run summary; message ends with the summary JSON |
| 1002 | Info | Category result |
| 1003 | Info | Effective configuration with sources |
| 1004 | Info | Local setting changed: name, old and new value, Windows account, command (D33) |
| 2000 | Warning | Disk pressure entered (free, floor) |
| 2001 | Info | Pressure target reached |
| 2002 | Warning | Pressure target not reachable (eligible items exhausted) |
| 3000 | Error | Run error |
| 3001 | Warning | Items skipped (aggregated per run: reparse, locked, process, changed) |
| 3002 | Warning | Configuration value or custom target rejected |
| 3003 | Error | Integrity check failed; run refused |
| 3004 | Error | Previous run did not finish (task time limit, restart or crash): run id, mode, start time, log path |
| 4000 | Info | OnDemand run requested |
| 4001 | Info | User temp cleanup (tray) |
| 4002 | Info | Support bundle created (tray) |
| 4003 | Info | User cleanup review (tray Clean): result, categories, deleted, skipped, freed bytes |

`last-run.json` (also returned as the run summary object):

```
SchemaVersion, Product, Version, RunId, Computer, Mode, StartTime, EndTime (ISO 8601 UTC),
DurationSeconds, ReportOnly, WhatIf, Result (Success|Partial|Failed|Skipped|Disabled), Reason,
Volume { Drive, SizeBytes, FreeBytesBefore, FreeBytesAfter, FloorBytes, TargetBytes,
         PressureBefore, PressureAfter, TargetReached },
Budget { TimeExhausted, BytesExhausted, ItemsExhausted },
Totals { ScannedCount, ScannedBytes, ProtectedCount, CandidateCount, CandidateBytes,
         DeletedCount, CompressedCount, CopiedCount, MovedCount, FreedBytes, SkippedCount,
         FailedCount },
Categories [ { Id, Enabled, Groups, ScannedCount, ScannedBytes, ProtectedCount,
               CandidateCount, CandidateBytes, ActedCount, FreedBytes, SkippedCount,
               FailedCount } ],
Skips [ { Path, Category, Reason, Detail } ]        (first 200),
Failures [ { Path, Category, Message } ]            (first 200),
Configuration [ { Name, Value, Source } ],
LogPath
```

Paths in the report are tokenized per profile alias where they contain a user name.

Report files under the data root (`%ProgramData%\DeadLoad`; a User run uses `%LOCALAPPDATA%\DeadLoad`):

- `last-run.json`: the latest machine run of any mode (contract unchanged).
- `last-maintenance.json`, `last-pressurecheck.json`, `last-ondemand.json`: the latest run of each
  machine mode, same schema, named by the requested mode (an OnDemand run of Maintenance writes
  `last-ondemand.json`) (D36).
- `last-user-action.json`: the latest User run (unchanged).
- `runs\<runId>.json`: every run. `runs\<runId>.started`: present only while that run is in progress.
- `logs\deadload-YYYYMMDD.log`: appended and flushed line by line during the run.

Run lock (D33, D37): machine modes take `Global\DeadLoad.Engine`, a User run
`Global\DeadLoad.User.<SID>`; the lock grants SYSTEM, Administrators and its creator only. It is
taken before the configuration is read and released after the report is written, and a run never
waits for it. A run that finds it held ends Skipped, reason `Another run is in progress`, writes
only `runs\<runId>.json` (LogPath empty) and leaves every other file to the holder. A lock abandoned
by a killed holder is taken and logged. A lock held by any other owner fails the run (3000). A
non-default data root (test seam) has its own lock name.

Unfinished runs: with the lock held, every `runs\*.started` but the run's own belongs to a run that
ended without its report. The run raises 3004 for each and writes a record to `runs\<runId>.json`
and, for a machine mode, to `last-<mode>.json`: the summary schema with Result `Failed`, Reason
starting `Run did not finish`, EndTime, DurationSeconds, Volume, Budget and Totals null, and empty
lists. The marker is then deleted, so each interruption is reported once.

## 11. Scheduler

Tasks in `\DeadLoad\`, all running as SYSTEM, highest privileges, action
`powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "<install>\engine\Start-DeadLoad.ps1" -Mode <mode>`:

| Task | Triggers | Settings |
|---|---|---|
| Maintenance | Weekly per policy; start when available | Stop after `TimeBudgetMinutes` + 15 min; no battery start unless allowed; optional idle condition |
| PressureCheck | Daily per policy; System log event 2013 (low disk) | Stop after `TimeBudgetMinutes` + 15 min |
| OnDemand | none | Stop after `TimeBudgetMinutes` + 15 min; security descriptor grants Authenticated Users read and execute (start), not write |

The time budget is part of the schedule fingerprint, so `Sync-DeadLoadSchedule` re-registers all
three tasks when it changes (D35).

Tasks are registered through the Task Scheduler COM API (`Schedule.Service`), which accepts the
security descriptor; XML templates live in the package.

## 12. Tray

`DeadLoadTray.exe`, per user, non-elevated, started from `HKLM\...\Run` unless `ShowTray` is
off. Reads `%ProgramData%\DeadLoad\last-run.json` and tray policy; polls free space every
10 minutes. It exits by itself when an uninstall sets its session's exit event, or when its
engine is gone from the install folder (D43).

| Action | Mechanism |
|---|---|
| Open DeadLoad (bold default item; double-click on the icon) | The DeadLoad window (`src/tray/Ui`): Cleanup, Details, History, Settings, About; one instance; notes and QA in `docs/design/UI-NOTES.md`. Cleanup starts with the first-run card until the user dismisses it (`HKCU\SOFTWARE\DeadLoad\Tray` `FirstRunDismissed`, D30's per-user key, never machine-wide): what DeadLoad does, the mode and its source, and "Switch to Clean" through the Settings save (locked with the reason when policy sets the mode or D40 turns changes off). Its "This computer" card shows the mode and source, the next maintenance and disk check (computed from the effective schedule), free space against the pressure floor and target, and the last machine run (FR-15); the window reads the configuration once with `-Action Configuration` (user context) and falls back to the registry mode and `last-run.json` |
| Clean my temp files | `powershell.exe ... -File engine\Invoke-DeadLoadUserAction.ps1 -Action CleanTemp`; JSON result on stdout |
| Request a cleanup | Starts `\DeadLoad\OnDemand` via `Schedule.Service` (menu and the window's "This computer" card share the watch for the finished run) |
| Collect my logs for support | `-Action CollectLogs`; zip to Desktop or `SupportShare`; shows the path |
| Analyze, Review, Clean (DeadLoad window) | `-Action Analyze`, then `-Action Clean -Categories <ids> -AnalysisId <id>`; contract in `docs/design/ENGINE-UI-CONTRACT.md`; gated by `AllowCleanTemp` (D23) |
| Settings page (DeadLoad window) | Reads `-Action Configuration` (values, sources, the window's editable list and the categories; contract section 10); Save runs `-Action ApplySettings` elevated after one UAC prompt, changes on the command line, result in `%ProgramData%\DeadLoad\settings` (section 11); policy-set values locked; read-only, without Save, when `Tray.AllowChangeSettings` is 0 (D40) |
| Help and feedback (submenu; the About page lists the same links) | Opens in the browser on click only: the GitHub issue forms `bug-report.yml`, `feature-request.yml`, `question.yml`, the security policy (private reporting), the website, the release notes |
| Open my journals folder | Newest `%LOCALAPPDATA%\Autodesk\Revit\Autodesk Revit <year>\Journals` |
| View last report | The DeadLoad window's Details page: `last-run.json` per category, the user's `last-cleanup.json`, raw JSON on request |

Notifications: low disk (below `NotifyBelowGB`/`Percent`, at most every 4 h), cleanup completed
(when `last-run.json` changes and `NotifyOnCompletion`), and once per user after install until the
first-run card is dismissed ("DeadLoad is set up", with the mode). While the scheduled runs are
report-only (machine policy, then local, then default, as the engine resolves `Enabled` and
`ReportOnly`), the tooltip's first line says "DeadLoad (report only)" (or "(off)") and every
notification ends with "Report-only mode: the scheduled cleanup deletes nothing." unless it says so
already; a report-only run's completion names what a cleanup would have removed
(`Totals.CandidateBytes`), never "freed nothing".

## 13. Packaging

Both packages run one install module, `DeadLoad.Install.psm1`, so install, upgrade and uninstall
behave the same whichever way DeadLoad arrives:

- Install and upgrade: copy the payload to `%ProgramFiles%\DeadLoad`; create
  `%ProgramData%\DeadLoad` with the protected ACL; register the event source; register or
  replace the three tasks; set the Run key for the tray; write `HKLM\SOFTWARE\DeadLoad`
  `Version` and `InstallPath`; apply the parameters; retire legacy (uninstall MSI
  `{DCD33BCE-C996-4E9B-9044-B77CCCB33EAD}`, upgrade code `{21C13EEE-E023-4C8E-BC5B-048D2B669921}`,
  remove `%ProgramFiles%\Get-FreeSpace` remnants).
- Options (D45): `NoTray` and `InstallAdmxLocally` are remembered in `HKLM\SOFTWARE\DeadLoad\Setup`
  (with a `ReportOnly` the administrator chose) and apply to a later install, upgrade or repair
  that does not pass them; a remembered `ReportOnly` is never applied again.
- Rollback (D46): a failure in any step after the legacy retirement restores the previous
  version (folders kept as `<name>.old-<id>` until the end, tasks re-registered by the restored
  engine, registry values, Apps and features entry, setup copy, shortcuts); a first install
  removes what it added. Restart codes 3010 and 1641 from a step become the package exit code.
- Uninstall (D43, D44): remove tasks, Run key and Start menu entries; ask every running tray to
  exit (stop only this install's trays that do not); remove the event source, DeadLoad's own
  local policy templates (by hash) and the program folder, files in use moved aside or left for
  the next restart to delete, never half an engine; keep logs, archives, local settings and each
  user's `%LOCALAPPDATA%\DeadLoad` unless purge is asked for, which also removes those folders in
  every profile (reparse points refused) and the tray's per-user values of signed-in users.
- Scripts are invoked with `-File`, never inline `-Command`.
- Every `.ps1`, `.psm1`, `.psd1` and `.exe` is signed and verified before packing.

Setup EXE `DeadLoad-<version>-Setup.exe` (D29, the primary package):

- A PSADT 4.1.8 package (deployment script `packaging/setup/Invoke-AppDeployToolkit.ps1`, the
  pinned toolkit, the staged payload and the install module), zipped into a ps2exe wrapper: a
  console x64 EXE with a `requireAdministrator` manifest, signed like every other file.
- The wrapper extracts into a new folder whose ACL allows only SYSTEM and Administrators before
  anything is written to it (`%SystemRoot%\Temp` lets standard users add files to subfolders),
  runs the deployment script with Windows PowerShell and returns its exit code.
- Deploy mode when none is given: silent for SYSTEM, redirected input or output, or a shared
  console (RMM agents, scripts, shells); interactive when double-clicked.
- Arguments: `-DeploymentType Install|Uninstall|Repair` (Repair reinstalls the same version and
  never asks), `-DeployMode Auto|Interactive|NonInteractive|Silent`,
  `-ReportOnly 1|0` (1 sets local `ReportOnly=1`, 0 removes it, absent leaves it alone; an
  interactive first install without it asks, report-only pre-selected, and a closed or timed-out
  dialog means report-only; D45), `-NoTray`, `-InstallAdmxLocally`, `-ResetOptions` (forget the
  remembered options, D45), `-PurgeData` (uninstall). An unknown argument exits 87 before anything
  is extracted; a failed protected folder or extraction exits 69001; otherwise PSADT's exit codes
  (0, 3010, 1641, 1602, 1618, 60001, 60008), returned unchanged. The codes are documented once in
  docs/admin/DEPLOYMENT.md; the wrapper's and the deployment script's help and the winget manifest
  list the same set (tests).
- Detection rule (D46): engine manifest present and Apps and features `DisplayVersion` (or, for a
  Chocolatey install, `HKLM\SOFTWARE\DeadLoad` `Version`) at least the deployed version;
  `packaging/detection/Test-DeadLoadInstalled.ps1` implements it.
- Apps and features entry `HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\DeadLoad`; the
  setup keeps a copy of itself in `%ProgramFiles%\DeadLoad\setup` for its uninstall and repair
  commands. Run from there, it restarts from a protected temporary copy; the uninstall moves the
  running original aside and deletes it at the next restart.
- Pins in `build/setup.lock.psd1`: PSADT 4.1.8 module zip and ps2exe 1.0.18, each by sha256. PSADT
  ships unmodified (its own signatures, `COPYING.Lesser` included); see THIRD-PARTY-NOTICES.md.
- Logs: PSADT's, in `%SystemRoot%\Logs\Software`.
- Install, upgrade and repair start the tray for the user signed in at the console (or the single
  active session), never elevated, through a one-time scheduled task (logon type Interactive, run
  level Limited, deleted once it has started). The window opens only for interactive setup runs;
  a running tray is asked to open its own (`--open`). Nobody signed in: nothing is started; the
  Run value covers the next sign-in. PSADT's Start-ADTProcessAsUser needs SeTcbPrivilege (SYSTEM
  only) and Explorer's ShellExecute works only from the user's own process, so neither covers both
  SYSTEM and an elevated administrator.
- Both packages create or repair the all-users Start menu shortcuts `DeadLoad.lnk` (tray `--open`,
  its icon) and `DeadLoad diagnostic.lnk` (`tools\DeadLoad-Diagnostic.exe`, D41), written under a
  temporary name and renamed into place; reparse points are refused. Uninstall removes both. The
  Maintenance run repairs them too (D38).
- The last install line states report-only, cleanup or off, and the source of that setting.

Diagnostic EXE `DeadLoad-Diagnostic-<version>.exe` (D41): the signed probe inside a ps2exe console
x64 EXE that runs `asInvoker`; it checks the probe's sha256 and that the probe and the EXE carry
the same valid signer before running it as the user. A release asset for people without
DeadLoad, and installed by both packages as `tools\DeadLoad-Diagnostic.exe`.

winget (D42): `build/New-DeadLoadWingetManifest.ps1` writes the manifest of the setup EXE
(`DeadLoad.DeadLoad`, schema 1.28.0) into the release assets; docs/RELEASING.md has the submission
steps.

Chocolatey package `deadload` (version = engine version): `chocolateyInstall.ps1` and
`chocolateyUninstall.ps1` call the install module; parameters `/NoTray`, `/ReportOnly` (sets local
`ReportOnly=1`; `/ReportOnly:0` removes it), `/InstallAdmxLocally`, `/ResetOptions`, `/PurgeData`;
remembered like the setup's (D45), and a restart code from the install becomes the package exit
code (`Set-PowerShellExitCode`). Chocolatey keeps
its own record, so this path creates no Apps and features entry (it updates the version and size
of an existing one); running the setup EXE over a Chocolatey install upgrades it in place, and any
uninstall removes the entry.

## 14. Inherited defects and their fixes

From the code review of Get-FreeSpace 2.0 (client fork at `1d39215`):

| Defect | Fix in DeadLoad |
|---|---|
| Remote, unauthenticated deletion list run as SYSTEM | D14: targets ship signed; policy adds only under allowlisted roots |
| Reparse points traversed | Section 8 |
| CollaborationCache deleted weekly; hub folder judged as the unit | D7 |
| No running-process guard | Section 8, per profile |
| Log prose on the output stream | Prose via `Write-Verbose`/`Write-Information`; output is one object |
| Version folder pattern `*Revit*202*` misses 2019 and 2030+ | Roots match `Autodesk Revit *`; version parsed with `(\d{4})` |
| Profiles from `C:\Users\*` | `ProfileList` |
| PacCache and Windows Temp at retain 0 | D9; minimum ages in section 7 |
| `C:\Autodesk` at retain 0 | D8 |
| Last access inflated by scanners | Policy `UseLastAccess`; decision log names last access when it is the only reason |
| No budgets, no re-check at delete time | Sections 6 and 8 |

## 15. Reused from Get-FreeSpace 2.0 (credit: Dailen Gunter)

- The plan carries the exact items it measured (`Get-FSTargetPlan` -> `Remove-FSPlanItem`).
- Freed bytes are measured from confirmed deletions, not estimated.
- `SupportsShouldProcess` / `-WhatIf` on every state-changing function.
- `Test-FSLastAccessTracking` (bit 0 of `NtfsDisableLastAccessUpdate`).
- Activity as the newest of write, create and (when tracked) access.
- Pester suite on 5.1 and 7, sandbox-per-test pattern.
