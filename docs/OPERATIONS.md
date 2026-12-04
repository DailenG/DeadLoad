# DeadLoad operations

How to build, sign, install, upgrade, configure, monitor and remove DeadLoad. Design and
rationale: [ARCHITECTURE.md](ARCHITECTURE.md) sections 10 to 13. Requirements: PRD FR-21 to FR-23.

## 1. Build

```powershell
pwsh -NoProfile -File build\Build.ps1 [-Configuration Release] [-OutputPath out] [-NoSign] [-SkipTray] [-StageOnly]
```

| Step | What happens |
|---|---|
| Tray | `dotnet build src\tray\DeadLoadTray.csproj -c <Configuration>` into `out\tray`. Missing project or SDK fails the build unless `-SkipTray`. |
| Policy | `build\New-DeadLoadAdmx.ps1` writes the templates straight into the stage (the committed `policy\` copy is used only when the generator is absent). |
| Stage | `out\stage\engine\DeadLoad\`, `engine\Start-DeadLoad.ps1`, `engine\Invoke-DeadLoadUserAction.ps1`, `tray\DeadLoadTray.exe` (+ `.config`, any `.dll`), `policy\`, `tools\Measure-AutodeskFootprint.ps1`. An entry script that does not exist yet is a warning and is named in the summary. `-StageOnly` stops here. |
| Pack copy | `out\pack` = the nuspec, `packaging\chocolatey\tools\` and the stage as `tools\payload\`. A `<name>.exe.ignore` marker is written beside every exe so Chocolatey does not put the tray on PATH. The repository is never modified. |
| Sign | Every `.ps1`, `.psm1`, `.psd1`, `.exe` and `.dll` under `out\pack\tools` (payload and Chocolatey scripts) is signed, then verified twice; see section 8. |
| Pack | `choco pack` into `out\` when `choco` is on PATH. |

The nuspec version must equal `ModuleVersion` in `src\engine\DeadLoad\DeadLoad.psd1`; the build
refuses a mismatch (bump both together). The build ends with a summary line (version, signed
yes/no, file count, package path) and returns the same facts as an object.

## 2. Install

```powershell
choco install deadload --source <folder or feed> -y [--params "'/NoTray /ReportOnly'"]
```

Chocolatey runs `tools\chocolateyInstall.ps1` elevated under Windows PowerShell 5.1 (64-bit; a
32-bit host is refused because it would write the wrong registry view and Program Files). In
order, every step idempotent:

1. Legacy retirement (FR-23): if the Get-FreeSpace MSI `{DCD33BCE-C996-4E9B-9044-B77CCCB33EAD}`
   has an uninstall entry (64-bit or WOW6432Node view), `msiexec.exe /x {GUID} /qn /norestart`
   runs with a verbose log in `%TEMP%\DeadLoad-legacy-msi-uninstall.log`. Exit 0 and 1605 are
   success; 3010 is success with a warning and no restart; anything else fails the install.
   When Get-FreeSpace came through a Chocolatey package, Chocolatey's record of it is dropped
   next with `choco uninstall <id> -n --skip-autouninstaller -y` (no package script runs; the
   MSI is already gone), so `choco upgrade all` cannot reinstall it. The package is found by
   what it is, since deployments used their own ids: id `get-freespace` (or `getfreespace`,
   `get_freespace`, `get.freespace`), nuspec title `Get-FreeSpace`, or a package script naming
   the ProductCode or `get-freespace.msi`. A failure here is a warning, not a failed install.
   `%ProgramFiles%\Get-FreeSpace` and `%ProgramFiles(x86)%\Get-FreeSpace` are removed when
   present, refused (and kept, with a warning) if the folder or any subfolder is a reparse
   point. Root-folder scheduled tasks whose name contains `FreeSpace` are removed only when an
   action runs a `Get-FreeSpace` script.
2. Program files: `engine`, `tray`, `policy` and `tools` are copied to `%ProgramFiles%\DeadLoad` as
   `<folder>.new-<id>` siblings and swapped in by rename, so a task never sees a half-copied
   engine. A running tray does not block this: Windows renames the tray folder while its exe
   runs (measured), the tray keeps running from `tray.old-<id>`, the install warns that the old
   copy was kept, and the next install removes it. Only if the rename itself fails is the folder
   updated file by file, the in-use file renamed `*.dlold-<id>` and removed by the next install.
   Nothing else in the folder is touched.
3. `%ProgramData%\DeadLoad` is created or re-secured: inheritance broken, SYSTEM and
   Administrators full control, Users read and execute, owner Administrators (by SID). Its
   content is never touched.
4. Event source `DeadLoad` in the Application log is registered if missing.
5. `HKLM\SOFTWARE\DeadLoad`: `Version` and `InstallPath` (REG_SZ); `ReportOnly` = 1 (REG_DWORD)
   with `/ReportOnly`, removed with `/ReportOnly:0`.
6. Tray: `HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Run` value `DeadLoadTray` = the quoted
   exe path, unless `/NoTray` (which removes the value). A running tray is never stopped.
7. `/InstallAdmxLocally`: `DeadLoad.admx` and `en-US\DeadLoad.adml` into
   `%SystemRoot%\PolicyDefinitions`.
8. Tasks: the installed module's `Sync-DeadLoadSchedule -Register -InstallPath <dir>` creates or
   replaces `\DeadLoad\Maintenance`, `PressureCheck` and `OnDemand` (all SYSTEM).

No step restarts the machine or interrupts a signed-in user.

## 3. Package parameters

| Parameter | Install / upgrade | Uninstall |
|---|---|---|
| `/NoTray` | Do not start the tray at sign-in; removes an existing Run value. | - |
| `/ReportOnly` | Sets local `ReportOnly` = 1: scan, plan and report, delete nothing. `/ReportOnly:0` (or `/ReportOnly:false`) removes the local value, so runs act again unless policy sets report-only. Without the parameter an existing value is left as it is. | - |
| `/InstallAdmxLocally` | Copies the templates into the local PolicyDefinitions folder. | - |
| `/PurgeData` | Ignored (a message says so). | Also removes `%ProgramData%\DeadLoad` and the whole `HKLM\SOFTWARE\DeadLoad` key. |

An unknown parameter is a warning, not a failure; a parameter with an unreadable value
(`/ReportOnly:maybe`) fails the run. Parameters are not remembered between runs: pass them again
on every upgrade (or use `choco feature enable -n useRememberedArgumentsForUpgrades`).

## 4. Upgrade

```powershell
choco upgrade deadload --source <folder or feed> -y [--params "'/NoTray'"]
```

The same install script runs again: the payload is swapped in, the ACL and registry values
re-applied and the tasks replaced from the effective schedule. Reports, logs and local settings
are kept.

## 5. Uninstall

```powershell
choco uninstall deadload -y [--params "'/PurgeData'"]
```

Removes the three tasks and the `\DeadLoad\` task folder (through the installed module), the
tray Run value, the event source and `%ProgramFiles%\DeadLoad`. `HKLM\SOFTWARE\DeadLoad` loses
`Version` and `InstallPath`; the key goes only when nothing else is in it, or with `/PurgeData`.
`%ProgramData%\DeadLoad` (reports and logs) is kept unless `/PurgeData`.
`HKLM\SOFTWARE\Policies\DeadLoad` belongs to Group Policy and is never touched. If a user still
has the tray running, its folder cannot be fully removed; the uninstall warns and the leftover can
be deleted after the user signs out.

## 6. Group Policy templates

The package carries the templates in `%ProgramFiles%\DeadLoad\policy\`. In a domain, copy them to
the central store once per version, from any machine with the package installed:

```powershell
$store = '\\<your domain>\SYSVOL\<your domain>\Policies\PolicyDefinitions'
Copy-Item -LiteralPath "$env:ProgramFiles\DeadLoad\policy\DeadLoad.admx" -Destination $store
Copy-Item -LiteralPath "$env:ProgramFiles\DeadLoad\policy\en-US\DeadLoad.adml" -Destination (Join-Path $store 'en-US')
```

The settings appear under Computer (and, for tray settings, User) Configuration, Administrative
Templates, DeadLoad. Policy values live in `HKLM\SOFTWARE\Policies\DeadLoad` (tray:
`HKCU\SOFTWARE\Policies\DeadLoad\Tray`) and win over local values, which win over the shipped
defaults. `Get-DeadLoadConfiguration -Trace` shows each effective value and its source. Without a
domain, use `/InstallAdmxLocally` and the Local Group Policy Editor.

## 7. Monitoring

Application log, source `DeadLoad`:

| ID | Level | Meaning |
|---|---|---|
| 1000 | Info | Run started (mode, version, report-only) |
| 1001 | Info / Warning / Error | Run summary; the message ends with the summary JSON |
| 1002 | Info | Category result |
| 1003 | Info | Effective configuration with sources |
| 1004 | Info | A local setting changed (section 11): name, old and new value, the Windows account and the command |
| 2000 | Warning | Disk pressure entered (free, floor) |
| 2001 | Info | Pressure target reached |
| 2002 | Warning | Pressure target not reachable |
| 3000 | Error | Run error |
| 3001 | Warning | Items skipped (reparse, locked, process, changed) |
| 3002 | Warning | Configuration value or custom target rejected |
| 3003 | Error | Integrity check failed; run refused |
| 3004 | Error | Previous run did not finish (task time limit, restart or crash): its run id, mode, start time and log path |
| 4000 | Info | OnDemand run requested |
| 4001 | Info | User temp cleanup (tray) |
| 4002 | Info | Support bundle created (tray) |
| 4003 | Info | User cleanup review (tray Clean): result, categories, deleted, skipped, freed bytes |

`%ProgramData%\DeadLoad` holds the run reports (`Result` is Success, Partial, Failed, Skipped or
Disabled; times are ISO 8601 UTC):

| File | Holds |
|---|---|
| `last-maintenance.json` | The latest weekly Maintenance run. Alert when `Result` is not Success or Partial, or `EndTime` is older than the maintenance interval plus a day. |
| `last-pressurecheck.json` | The latest PressureCheck (daily and on low-disk events). `Skipped`, "Free space above the floor", is the normal result. |
| `last-ondemand.json` | The latest OnDemand run (started by a user or an administrator). |
| `last-run.json` | The latest run of any mode, unchanged (the tray reads it). |
| `runs\<runId>.json` | Every run, kept for `LogRetentionDays`. |
| `logs\deadload-YYYYMMDD.log` | The detail, written line by line while the run goes. |

One engine run at a time: a run that starts while another holds the run lock ends at once as
`Skipped`, reason "Another run is in progress" (event 1001, Information), and writes only its own
`runs\<runId>.json`; the per-mode files keep the result of the run in progress. A lock held by an
account other than SYSTEM or an administrator fails the run instead (event 3000, exit code 1).

A run stopped before its end leaves `runs\<runId>.started` and its log up to that point. The next
run raises event 3004 and writes that run's mode file with `Result` Failed, `Reason` "Run did not
finish; ..." and an empty `EndTime`, so an older success does not hide it. Each task stops a run
at `TimeBudgetMinutes` plus 15 minutes; the engine stops itself at the budget first (result
Partial, `Budget.TimeExhausted`), during the scan as well as between items.

An RMM monitor should alert on 1001 at Error, 2002, 3000, 3003 and 3004, and on
`last-maintenance.json` older than the maintenance interval or not Success/Partial.
`Get-DeadLoadStatus` reads `last-run.json` on the machine.

## 8. Signing

Every script, module, data file and binary in the package is Authenticode-signed (FR-22); a
signed engine refuses to run when a file changed after signing (event 3003).

- The build uses the `TrustedSigning` PowerShell module when it is installed and
  `Test-TrustedSigningConfiguration` returns nothing. Credentials come only from the environment
  variables that module reads; the build never reads, prints or passes one, and none belongs in
  this repository.
- Each file is signed with `Invoke-TrustedSigning -Path <file>`, then verified with
  `Test-TrustedSigningSignature` and `Get-AuthenticodeSignature` (Status `Valid`); every file must
  carry the same signer subject. Any failure fails the build.
- Without the module, without a complete configuration, or with `-NoSign`, the build prints
  `UNSIGNED development build` and carries on. An unsigned package is for a test VM only: it does
  not meet FR-22 and does not run under an `AllSigned` execution policy.
- `AllSigned` also requires the signing certificate in the machine's **Trusted Publishers**
  store; otherwise PowerShell asks whether to trust the publisher, which a scheduled task cannot
  answer, and module import fails with "AuthorizationManager check failed". Deploy the
  certificate to Trusted Publishers by Group Policy (Public Key Policies) before switching
  workstations to `AllSigned`. Under `RemoteSigned` or `Bypass` no store change is needed; the
  engine still refuses a signed module whose data files were changed (event 3003).
- Verify a built package by hand from PowerShell (not Git Bash, which mangles signtool flags):
  `Get-ChildItem out\pack\tools -Recurse -Include *.ps1,*.psm1,*.psd1,*.exe,*.dll | Get-AuthenticodeSignature`.

## 9. Install test procedure (disposable VM only)

Never on a production machine. Use a VM with a snapshot, Windows 10 or 11, 64-bit, Chocolatey
installed, a standard user account and an administrator account. Build with signing for the last
pass; unsigned builds are fine for the earlier ones. Record results in the pilot notes.

**Automated in Windows Sandbox**: `pwsh -File tests\Sandbox\Start-DeadLoadSandboxTest.ps1
-LegacyMsi <path to get-freespace.msi 1.3.5.0>` (after `build\Build.ps1`) builds an upgrade
package one patch above HEAD, opens Windows Sandbox (close any open sandbox first: a second
launch reconnects to it and never runs the new one) and runs steps 2 to 10 there: the legacy
MSI goes in through a Chocolatey package as deployments commonly did, then DeadLoad, with a
throwaway standard user. Without `-LegacyMsi` step 2 uses a stand-in folder. Results land in
`out\sandbox\<stamp>\out\summary.txt` and `results.json`. Not covered there: the tray's icon,
menu and notifications, and opening the templates in `gpedit.msc`. Those stay manual.

1. **Snapshot** the clean VM. Copy `out\deadload.<version>.nupkg` to a local folder.
2. **Legacy**: install the Get-FreeSpace 1.3.5.0 MSI, confirm its uninstall entry, folder and
   task exist.
3. **Install**: `choco install deadload --source <folder> -y`. Expect exit 0 and no restart
   prompt. Check:
   - the MSI entry, `%ProgramFiles%\Get-FreeSpace` and the legacy task are gone;
   - `%ProgramFiles%\DeadLoad\engine|tray|policy` exist and no `*.new-*`/`*.old-*` siblings;
   - `schtasks /Query /TN \DeadLoad\ /FO LIST /V` lists three tasks running as SYSTEM;
   - `icacls %ProgramData%\DeadLoad` shows exactly SYSTEM (F), Administrators (F), Users (RX),
     not inherited;
   - `[System.Diagnostics.EventLog]::SourceExists('DeadLoad')` is True;
   - `HKLM\SOFTWARE\DeadLoad` has `Version` and `InstallPath`; the Run value `DeadLoadTray` is
     the quoted exe path.
4. **Run**: `schtasks /Run /TN \DeadLoad\OnDemand`; events 1000 and 1001 appear;
   `last-run.json` exists.
5. **Standard user**: sign in as the standard user. The tray starts. `schtasks /Run /TN
   \DeadLoad\OnDemand` succeeds; `schtasks /Change /TN \DeadLoad\OnDemand /DISABLE` is denied;
   `last-run.json` is readable and writing to `%ProgramData%\DeadLoad` is denied.
6. **Upgrade with the tray running**: bump the version, rebuild, `choco upgrade deadload -y`
   while the standard user is signed in. Expect success, the tray not stopped, a `Replaced`
   line for `tray` with an `Old copy kept at ...tray.old-<id>` warning (or, if the rename fails,
   `InPlace` and a `*.dlold-*` file), and the leftover gone after the next upgrade.
7. **Parameters**, one at a time, each from the snapshot or by re-running `choco upgrade
   deadload -y --force --params "'/X'"`:
   - `/NoTray`: the Run value is removed;
   - `/ReportOnly`: `ReportOnly` = 1 and a run deletes nothing (summary `ReportOnly` true);
     then `/ReportOnly:0`: the value is gone and a run acts again;
   - `/InstallAdmxLocally`: the templates are in `%SystemRoot%\PolicyDefinitions` and open in
     `gpedit.msc`.
8. **Uninstall**: `choco uninstall deadload -y`. Tasks, the task folder, the Run value, the event
   source and `%ProgramFiles%\DeadLoad` are gone; `%ProgramData%\DeadLoad` remains; a policy key
   set beforehand under `HKLM\SOFTWARE\Policies\DeadLoad` remains.
9. **Purge**: reinstall, then `choco uninstall deadload -y --params "'/PurgeData'"`.
   `%ProgramData%\DeadLoad` and `HKLM\SOFTWARE\DeadLoad` are gone.
10. **Signed pass**: with a signed package, set `Set-ExecutionPolicy AllSigned -Scope
    LocalMachine`, repeat steps 3 to 5, then revert the snapshot.

## 10. Diagnostic for users

`tools\Measure-AutodeskFootprint.ps1 -Diagnostic` collects a share-safe picture of a user's
Autodesk disk footprint: folder sizes, file counts, ages and file-type counts for the user's
Revit, AutoCAD and Civil 3D folders and the machine-wide Autodesk locations it can read,
installed Autodesk products and versions, running Autodesk processes, Revit.ini journal, cache
and folder settings (with a count-only summary of `.rvt` files and `*_backup` folders in the
"Default path for user files" unless that is Documents, Desktop, OneDrive or a Desktop Connector
workspace), and each AutoCAD release's MOVEBAK folder (`AcetMoveBak`) with a count, size and age
summary of its `.bak` files. It runs as a normal user (no admin), reads only, never uses the
network and finishes in about 90 seconds.

It writes `DeadLoad-diagnostic-<yyyyMMdd-HHmmss>.zip` to the user's Desktop (`-Destination`
changes the folder) with `footprint.json` and `README.txt`, and prints the zip path. Share-safe
means: no computer, domain or user name, no SID, no file names, paths tokenized
(`{UserProfile}`, `{LocalAppData}`, ...), and every folder name that is not standard Autodesk or
Windows structure (projects, hubs, models, people) replaced by `{h:xxxxxxxx}`, an HMAC with a key
made up for that run and discarded. README.txt explains this to the user.

- **A user runs it** from the folder holding the script (download
  `https://github.com/DailenG/DeadLoad/releases/latest/download/Measure-AutodeskFootprint.ps1`,
  the copy attached to the latest release from 0.2.0 on, or use the installed copy):
  `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Measure-AutodeskFootprint.ps1 -Diagnostic`.
  They attach the zip to the "AutoCAD / Civil 3D feedback" issue form or email it to whoever
  deployed DeadLoad.
- **Installed copy**: `%ProgramFiles%\DeadLoad\tools\Measure-AutodeskFootprint.ps1`, signed with
  the rest of the package.
- **Collect my logs for support** (tray) adds the same share-safe footprint for the current user
  as `diagnostic.json` to its support bundle, limited to about 45 seconds. If the probe is missing
  or fails, the bundle is still created and the tray reports `Partial` ("the disk usage summary
  could not be added").
- Without `-Diagnostic`, the probe keeps its field-measurement behavior (all profiles when run
  elevated or as SYSTEM, raw JSON on the output stream); `-ShareSafe` and `-CurrentUserOnly` can
  be added separately.

## 11. Change settings on one machine

Without Group Policy (a standalone machine, Windows Home, a small office) or to tune one machine,
an administrator changes any catalog setting with the engine's cmdlets (D28). They write the local
layer `HKLM\SOFTWARE\DeadLoad` only, never `HKLM\SOFTWARE\Policies\DeadLoad`. Run them from an
elevated PowerShell (Windows PowerShell 5.1 or PowerShell 7); without administrator rights they
stop with an error and write nothing. `-WhatIf` previews a change without rights or writes.

```powershell
Import-Module "$env:ProgramFiles\DeadLoad\engine\DeadLoad\DeadLoad.psd1"
```

| Command | Does |
|---|---|
| `Set-DeadLoadSetting -Name <name> -Value <value>` | Writes one setting. The value is checked against the same catalog the engine reads (type, range, allowed values); an unknown name or an invalid value is an error and nothing is written. |
| `Reset-DeadLoadSetting -Name <name[]>` | Removes local values, so policy or the shipped default applies again. |
| `Get-DeadLoadCategory [-Id <id[]>]` | Lists the categories: `Id`, `DisplayName`, `Risk`, `Enabled` and `EnabledSource` (Policy, Local, Default). Needs no elevation. |
| `Enable-DeadLoadCategory -Id <id[]>` / `Disable-DeadLoadCategory -Id <id[]>` | Sets `Categories\<id>\Enabled` to 1 or 0. An unknown id is an error; a custom target id (`custom.<name>`) is accepted. |

Names are `General\<name>` (or just `<name>`), `Pressure\<name>`, `Schedule\<name>`,
`Tray\<name>` and `Categories\<id>\<name>`, the same names `Get-DeadLoadConfiguration -Trace`
shows; the Group Policy templates describe each one. On/off settings take 0 or 1 (`$true` and
`$false` work too), times `HH:mm`, days comma-separated day names.

Each command returns one row per setting: `Name`, `OldValue` (the local value before, empty when
none), `NewValue`, `EffectiveValue` and `EffectiveSource`. A value that is already set is not
rewritten, so the commands are safe to run again from an Intune remediation or an RMM script.

Examples:

```powershell
# Leave report-only mode (for example after installing with /ReportOnly).
Set-DeadLoadSetting -Name General\ReportOnly -Value 0
# or remove the local value so the shipped default (off) applies:
Reset-DeadLoadSetting -Name General\ReportOnly

# Move the weekly maintenance run to Monday and Thursday at 04:00.
Set-DeadLoadSetting -Name Schedule\MaintenanceDays -Value 'Monday,Thursday'
Set-DeadLoadSetting -Name Schedule\MaintenanceTime -Value '04:00'

# Clean AutoCAD drawing backups (MOVEBAK) kept in a profile folder and on a data drive.
Set-DeadLoadSetting -Name Categories\autocad.movebak\Folders -Value '{UserProfile}\CAD Backups;D:\CAD\Backups'
Enable-DeadLoadCategory -Id autocad.movebak

# What is on, and why.
Get-DeadLoadCategory | Format-Table
```

`Schedule\*` settings and `General\TimeBudgetMinutes` (which sets each task's time limit)
re-apply the scheduled tasks at once on an installed machine, and the command says so; the next
run's own re-apply stays as a repair. Without the tasks (a development copy) the value is only
written.

**Policy wins.** When Group Policy sets the same setting, the local value is still saved, but a
warning says policy wins and shows the effective value; the local value applies only once the
policy is removed. Tray settings also follow user policy for the signed-in user. Check the result
with `Get-DeadLoadConfiguration -Trace`.

Every change writes event 1004 (Application log, source `DeadLoad`) with the setting name, the
old and new value, the Windows account and the command that made it. A value that did not change
writes no event.

The Chocolatey package has one shortcut: `/ReportOnly:0` removes the local `ReportOnly` value
(section 3).
