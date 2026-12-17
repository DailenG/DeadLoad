# DeadLoad operations

How to build, sign, install, upgrade, configure, monitor and remove DeadLoad. Design and
rationale: [ARCHITECTURE.md](ARCHITECTURE.md) sections 10 to 13. Requirements: PRD FR-21 to FR-23.

## 1. Build

```powershell
pwsh -NoProfile -File build\Build.ps1 [-Configuration Release] [-OutputPath out] [-NoSign] [-SkipTray] [-StageOnly] [-AllowUnsignedDiagnostic]
```

| Step | What happens |
|---|---|
| Tray | `dotnet build src\tray\DeadLoadTray.csproj -c <Configuration>` into `out\tray`. Missing project or SDK fails the build unless `-SkipTray`. |
| Policy | `build\New-DeadLoadAdmx.ps1` writes the templates straight into the stage (the committed `policy\` copy is used only when the generator is absent). |
| Stage | `out\stage\engine\DeadLoad\`, `engine\Start-DeadLoad.ps1`, `engine\Invoke-DeadLoadUserAction.ps1`, `tray\DeadLoadTray.exe` (+ `.config`, any `.dll`), `policy\`, `tools\Measure-AutodeskFootprint.ps1`. An entry script that does not exist yet is a warning and is named in the summary. `-StageOnly` stops here. |
| Pack copy | `out\pack` = the nuspec, `packaging\chocolatey\tools\`, `packaging\shared\DeadLoad.Install.psm1` and the stage as `tools\payload\`. A `<name>.exe.ignore` marker is written beside every exe so Chocolatey does not put the tray on PATH. The repository is never modified. |
| Sign | Every `.ps1`, `.psm1`, `.psd1`, `.exe` and `.dll` under `out\pack\tools` (payload and Chocolatey scripts) is signed, then verified twice; see section 8. |
| Diagnostic | `build\DeadLoadSetup.psm1` puts the probe as signed in the package (with its sha256) into `packaging\diagnostic\DeadLoad-Diagnostic.ps1` and compiles `out\DeadLoad-Diagnostic-<version>.exe` with the same pinned ps2exe, then signs and verifies it and checks its version resource, `asInvoker` manifest and x64 image. The EXE is added to the payload as `tools\DeadLoad-Diagnostic.exe` (with its `.exe.ignore` marker) before the Chocolatey package and the setup are made. Unsigned, it refuses to run (section 10); `-AllowUnsignedDiagnostic` builds one that runs unsigned for test machines (refused with `-Release`). |
| Pack | `choco pack` into `out\` when `choco` is on PATH. |
| Setup | `build\DeadLoadSetup.psm1` stages the PSAppDeployToolkit package (`packaging\setup`, the pinned toolkit, the signed payload and install module), zips it into the wrapper `packaging\setup\DeadLoad-Setup.ps1`, compiles `out\DeadLoad-<version>-Setup.exe` with ps2exe, signs and verifies it, and checks its version resource, `requireAdministrator` manifest and x64 image. Pins (toolkit and ps2exe versions and sha256) are in `build\setup.lock.psd1`; both are downloaded into `build\cache` (or `DEADLOAD_BUILD_CACHE`) on the first build, which needs the network. |

The nuspec version must equal `ModuleVersion` in `src\engine\DeadLoad\DeadLoad.psd1`; the build
refuses a mismatch (bump both together). The build ends with a summary line (version, signed
yes/no, file count, package path) and returns the same facts as an object, including `Setup`, the
setup EXE path, and `Diagnostic`, the diagnostic EXE path.

## 2. Install

Two packages run the same install steps (`packaging\shared\DeadLoad.Install.psm1`):

- **Setup EXE** (`DeadLoad-<version>-Setup.exe`, from the Releases page). Double-clicked: Windows
  asks for administrator rights, then the setup closes the DeadLoad tray if it runs (60-second
  countdown), asks how DeadLoad should start ("Report only (recommended)" or "Clean up on
  schedule"; a closed or timed-out dialog means report-only), installs, starts the tray again and
  says which mode is set. Run from a shell, a script, an RMM agent or as SYSTEM it is silent and
  returns an exit code (section 3):

  ```powershell
  .\DeadLoad-0.2.0-Setup.exe -ReportOnly 1
  ```

  It also adds DeadLoad to Apps and features and keeps a copy of itself in
  `%ProgramFiles%\DeadLoad\setup` for uninstall and repair. Log:
  `%SystemRoot%\Logs\Software\DeadLoad_<version>_PSAppDeployToolkit_<Install|Repair|Uninstall>.log`.
- **Chocolatey package**:

  ```powershell
  choco install deadload --source <folder or feed> -y [--params "'/NoTray /ReportOnly'"]
  ```

  Chocolatey keeps its own record, so this path adds no Apps and features entry (it updates an
  existing one). The setup EXE over a Chocolatey install upgrades it in place; any uninstall, either
  way, removes the entry.
- **winget** (from 0.3.0, once the release's manifest is accepted into the community repository;
  ARCHITECTURE D42): `winget install DeadLoad.DeadLoad` runs the same setup EXE with
  `-DeployMode NonInteractive` (progress, no questions; `--silent` uses `-DeployMode Silent`,
  `--interactive` the setup's own dialogs). winget asks for administrator rights; the setup's exit
  codes (section 3) are mapped to winget's messages. `winget upgrade` and `winget repair` run the
  newer setup and `-DeploymentType Repair`.

Both run elevated under Windows PowerShell 5.1 (64-bit; a 32-bit host is refused because it would
write the wrong registry view and Program Files). In order, every step idempotent:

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
   `%SystemRoot%\PolicyDefinitions`; their SHA-256 is recorded in `HKLM\SOFTWARE\DeadLoad`
   `PolicyTemplates` so the uninstall removes exactly these copies (section 5).
8. Tasks: the installed module's `Sync-DeadLoadSchedule -Register -InstallPath <dir>` creates or
   replaces `\DeadLoad\Maintenance`, `PressureCheck` and `OnDemand` (all SYSTEM).

No step restarts the machine or interrupts a signed-in user.

Afterwards the tray starts for the signed-in user, without administrator rights: double-clicking
the setup also opens the DeadLoad window; RMM, Intune, script and Chocolatey installs start the
icon only. If nobody is signed in, the tray starts at the next sign-in. `-NoTray` / `/NoTray`
prevents both. The all-users Start menu entries "DeadLoad" (opens the window) and "DeadLoad
diagnostic" (creates a diagnostic zip as the signed-in user, without an elevation prompt; section
10) are created or repaired. The last line, in the console, the Chocolatey output and the PSADT
log, states whether DeadLoad runs in report-only mode or cleans up on its schedule, and whether
Group Policy decides it.

## 3. Parameters and exit codes

| Setup EXE | Chocolatey | Install / upgrade | Uninstall |
|---|---|---|---|
| `-NoTray` | `/NoTray` | Do not start the tray at sign-in; removes an existing Run value. | - |
| `-ReportOnly 1` / `-ReportOnly 0` | `/ReportOnly` / `/ReportOnly:0` | 1 sets local `ReportOnly` = 1: the scheduled runs scan, plan and report, and delete nothing (a user's own "Clean my temp files" and reviewed Clean still work; see section 11). 0 (Chocolatey also `/ReportOnly:false`) removes the local value, so runs act again unless policy sets report-only. Without the parameter an existing value is left as it is; an interactive setup install asks instead. | - |
| `-InstallAdmxLocally` | `/InstallAdmxLocally` | Copies the templates into the local PolicyDefinitions folder. | - |
| `-PurgeData` | `/PurgeData` | Ignored (a message says so). | Also removes `%ProgramData%\DeadLoad`, the whole `HKLM\SOFTWARE\DeadLoad` key, every user's `%LOCALAPPDATA%\DeadLoad` and the tray's per-user values of the users signed in (section 5). |

The setup EXE also takes `-DeploymentType Install|Uninstall|Repair` (default Install; Repair
reinstalls the same version and never asks the report-only question) and
`-DeployMode Auto|Interactive|NonInteractive|Silent`. Without `-DeployMode` it is silent when run
as SYSTEM, with redirected input or output, or from an existing console, and interactive when
double-clicked. PSAppDeployToolkit's `-SuppressRebootPassThru`, `-TerminalServerMode` and
`-DisableLogging` pass through.

| Setup exit code | Meaning |
|---|---|
| 0 | Success |
| 3010 | Success; a restart is required |
| 1602 | The user deferred or cancelled |
| 1618 | A dialog timed out |
| 60001 | Deployment failed (see the log) |
| 60008 | The toolkit or the package failed to load |
| 87 | Unknown or invalid argument (checked before anything is extracted) |
| 69001 | The setup could not create its protected folder or extract its package |

Chocolatey: an unknown parameter is a warning, not a failure; a parameter with an unreadable value
(`/ReportOnly:maybe`) fails the run. Parameters are not remembered between runs: pass them again on
every upgrade (or use `choco feature enable -n useRememberedArgumentsForUpgrades`).

## 4. Upgrade

Run the newer setup EXE (interactively or silently, as in section 2), or:

```powershell
choco upgrade deadload --source <folder or feed> -y [--params "'/NoTray'"]
```

The same install steps run again: the payload is swapped in, the ACL and registry values
re-applied and the tasks replaced from the effective schedule. Reports, logs and local settings
(report-only included, unless `-ReportOnly` is passed) are kept. A silent upgrade never stops a
running tray; an interactive one closes it and starts it again with the window. The Start menu
entries are repaired, and the weekly Maintenance run also puts them back if they were removed or
changed (its log says `Start menu shortcut: DeadLoad <state>; DeadLoad diagnostic <state>`).

## 5. Uninstall

Apps and features > DeadLoad > Uninstall, or silently:

```powershell
& "$env:ProgramFiles\DeadLoad\setup\DeadLoad-Setup.exe" -DeploymentType Uninstall -DeployMode Silent [-PurgeData]
choco uninstall deadload -y [--params "'/PurgeData'"]
```

In order (ARCHITECTURE D43, D44):

1. The three tasks and the `\DeadLoad\` task folder (through the installed module), then the tray
   Run value and both Start menu entries, so nothing starts DeadLoad again.
2. Every running tray, in every user's session, is asked to exit and closes itself within a
   second or two (icon and window gone, as after its own Exit). A tray that does not leave within
   10 seconds (one started before 0.3.0, typically the old tray a silent upgrade left running) is
   stopped, but only when it runs from this install folder. The output says how many ran, exited
   and were stopped. A tray that somehow survives exits on its own within about 15 seconds of
   its engine disappearing.
3. The event source, and the local policy templates `/InstallAdmxLocally` copied: `DeadLoad.admx`
   and each `<language>\DeadLoad.adml` in `%SystemRoot%\PolicyDefinitions`, only when the file is
   byte for byte the copy DeadLoad installed (the package's copy, or one recorded at install). A
   template you replaced (for example a newer version kept to manage other computers) stays, and
   so do its language files; other products' templates, the language folders and a domain's
   central store are never touched. Each template found is listed with `Removed` or `Kept`.
4. `%ProgramFiles%\DeadLoad` and the Apps and features entry. A file still in use is moved aside
   (`DeadLoad-<id>.dlold` in the temporary folder) and deleted at the next restart; if it cannot
   even be moved, it stays in the folder and the next restart deletes it and the folders above it
   (Windows' `PendingFileRenameOperations`). The engine's manifest and the scripts that start it
   are deleted first, and the tasks and Run value are already gone, so nothing left can run. No
   restart is forced: the uninstall succeeds and says what waits for the restart (an interactive
   setup uninstall shows it in its last window). The installed setup copy, which is running
   during its own uninstall, goes the same way: it restarts from a protected temporary copy, and
   the original is moved aside and deleted at the next restart.
5. `HKLM\SOFTWARE\DeadLoad` loses `Version`, `InstallPath` and `PolicyTemplates`; the key goes only
   when nothing else is in it, or with purge. `HKLM\SOFTWARE\Policies\DeadLoad` and
   `HKCU\SOFTWARE\Policies\DeadLoad` belong to Group Policy and are never touched.
6. Without purge, `%ProgramData%\DeadLoad` (reports and logs), local settings and each user's
   `%LOCALAPPDATA%\DeadLoad` are kept, and the last lines of the output say so. With purge they
   go too (below).

### What DeadLoad keeps per user

Each user who has used the tray or the DeadLoad window has a folder `%LOCALAPPDATA%\DeadLoad`
(`C:\Users\<name>\AppData\Local\DeadLoad`), written only by that user's own processes: the tray and
the user actions it starts (`engine\Invoke-DeadLoadUserAction.ps1`, running as the user). It holds:

| File | Written by | Contents |
|---|---|---|
| `analysis.json` | Analyze (the window's review) | Every file and folder the review found, with its **full path** (user name included), size and time. Private to the user: never copied to `%ProgramData%`, run reports or support zips. |
| `last-cleanup.json` | Clean (the window) | What the reviewed cleanup deleted or skipped, with **full paths**. |
| `last-user-action.json`, `runs\<runId>.json`, `logs\deadload-YYYYMMDD.log` | Each user action ("Clean my temp files", Analyze, Clean) | Its result, report and log, with paths shown as profile aliases (`{UserProfile}\...`), not user names. |
| `configuration.json` | The window's Settings page | The effective settings and their sources, as the window last read them. |
| `tray-state.json` | The tray | When it last warned about low disk space, the last run it has seen, and whether the first-run notice was shown. |

The tray also keeps one value in the user's registry, `HKCU\SOFTWARE\DeadLoad\Tray`
`FirstRunDismissed` (the first-run card was closed). Nothing here is read by the SYSTEM runs.

A plain uninstall leaves these in place (a reinstall picks them up) and says so. Uninstall with
`-PurgeData` / `/PurgeData` to remove them:

- The folder is removed from **every local profile** (the profile list in the registry, local,
  domain and Entra accounts). Because the folder belongs to the user and the uninstall runs as
  SYSTEM, the delete goes through the engine's safe tree (the same handle-checked deletes as the
  cleanup runs): when the profile folder, `AppData`, `Local`, the `DeadLoad` folder or anything in
  it is a junction or symbolic link, that profile's folder is left completely alone and reported
  `Refused`. A file the signed-in user has open is skipped (`Partial`); delete the rest by hand
  after they sign out. Folders are removed only when empty.
- The `FirstRunDismissed` value (and the then empty keys) is removed for **users who are signed
  in**, whose registry is loaded. The registry of a user who is not signed in is not loaded (that
  would lock it against their next sign-in), so that one value stays for them; it holds nothing
  personal.
- The output names profiles by SID only, never by user name.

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
domain, use `/InstallAdmxLocally` and the Local Group Policy Editor; uninstalling removes those
local copies again (section 5), but never a central store.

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
- The diagnostic EXE checks signatures itself at run time (section 10): a signed EXE runs its
  probe only when both carry the same valid signer. An unsigned build therefore makes a
  diagnostic EXE that refuses to run, unless built with `-AllowUnsignedDiagnostic`.

## 9. Install test procedure (disposable VM only)

Never on a production machine. Use a VM with a snapshot, Windows 10 or 11, 64-bit, Chocolatey
installed, a standard user account and an administrator account. Build with signing for the last
pass; unsigned builds are fine for the earlier ones. Record results in the pilot notes.

**Automated in Windows Sandbox**: `pwsh -File tests\Sandbox\Start-DeadLoadSandboxTest.ps1
-LegacyMsi <path to get-freespace.msi 1.3.5.0>` (after `build\Build.ps1`) builds an upgrade
package and setup EXE one patch above the current version from a copy of the working tree, opens
Windows Sandbox (close any open sandbox first: a second launch reconnects to it and never runs the
new one) and runs steps 2 to 10 there: the legacy MSI goes in through a Chocolatey package as
deployments commonly did, then DeadLoad, with a throwaway standard user. It then covers the setup
EXE: silent install with `-ReportOnly 1`, upgrade with the tray running, repair, uninstall through
the Apps and features quiet command, reinstall with `-ReportOnly 0` and purge, and a Chocolatey
install upgraded by the setup. Every install, repair and Maintenance run checks both Start menu
entries, and every uninstall their removal, that no tray is left running (the standard user's
tray is running during the uninstalls and must exit when asked), that the local policy templates
are gone and, with purge, that no profile has a `DeadLoad` folder left. A last cycle uninstalls
with purge while a file of the install is held open and a junction is planted in the standard
user's `DeadLoad` folder: only the held file may remain, queued for the restart, and that
profile's folder and the junction's target must be untouched. After the upgrade the standard
user runs the diagnostic EXE copied to their Downloads with a `Zone.Identifier` stream
`ZoneId=3` (as a browser download; started directly, so SmartScreen's prompt is not part of the
run), the "DeadLoad diagnostic" Start menu entry, and, with `-NoSign`, a strict copy built without
`-AllowUnsignedDiagnostic` that must refuse (with `-NoSign` the upgrade build uses that switch so
its diagnostic runs). Without `-LegacyMsi` step 2 uses a stand-in folder. Results land in
`out\sandbox\<stamp>\out\summary.txt` and `results.json`. Not covered there: the setup's dialogs,
the tray's icon, menu and notifications, and opening the templates in `gpedit.msc`. Those stay
manual.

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
8. **Uninstall** with the standard user signed in and their tray running:
   `choco uninstall deadload -y`. The tray exits by itself (the output says `1 exited when asked`);
   tasks, the task folder, the Run value, the event source, `%ProgramFiles%\DeadLoad` and the
   templates step 7 put in `%SystemRoot%\PolicyDefinitions` are gone; `%ProgramData%\DeadLoad` and
   the users' `%LOCALAPPDATA%\DeadLoad` remain; a policy key set beforehand under
   `HKLM\SOFTWARE\Policies\DeadLoad` remains.
9. **Purge**: reinstall, then `choco uninstall deadload -y --params "'/PurgeData'"`.
   `%ProgramData%\DeadLoad`, `HKLM\SOFTWARE\DeadLoad`, every `C:\Users\*\AppData\Local\DeadLoad`
   and the signed-in user's `HKCU\SOFTWARE\DeadLoad` are gone.
10. **Signed pass**: with a signed package, set `Set-ExecutionPolicy AllSigned -Scope
    LocalMachine`, repeat steps 3 to 5, then revert the snapshot.

## 10. Diagnostic for users

**Without DeadLoad**: download `DeadLoad-Diagnostic-<version>.exe` from the latest release
(`https://github.com/DailenG/DeadLoad/releases/latest`) and double-click it. No administrator rights
and no PowerShell command are needed. It shows what it does, takes about two minutes, says where
the zip is (the Desktop, or Downloads when there is no Desktop folder), opens that folder with the
zip selected and waits for Enter. It changes nothing on the computer and sends nothing.
`DeadLoad-Diagnostic-<version>.exe -Destination <folder>` saves the zip elsewhere. From a script,
start it without redirecting its input, or give it an empty one (`< NUL` in cmd): like every
ps2exe program (the setup EXE too) it reads a redirected standard input to its end before it
starts, so an input pipe nobody closes keeps it waiting.
**With DeadLoad installed**: Start menu > **DeadLoad diagnostic** runs the same EXE
(`%ProgramFiles%\DeadLoad\tools\DeadLoad-Diagnostic.exe`) as the signed-in user, without an
elevation prompt.

How the EXE protects the user (ARCHITECTURE D41): it writes the signed probe into a new folder in
the user's own `%TEMP%`, keeps it open so it cannot change, and runs it only when its sha256 is the
one recorded at build time and the probe and the EXE carry the same valid signer. Otherwise it
prints `Refused: ...` and runs nothing. It always deletes its folder. Exit codes:

| Diagnostic exit code | Meaning |
|---|---|
| 0 | The zip was written |
| 1 | The diagnostic failed (nothing was changed) |
| 2 | Refused: the probe changed (checksum) or the signatures do not match or are not valid |
| 87 | Unknown argument, or the `-Destination` folder does not exist |
| 69001 | The probe could not be written to `%TEMP%` |

It runs the probe with Windows PowerShell and `-ExecutionPolicy Bypass`. A machine or user
execution policy set by Group Policy overrides that: under `AllSigned` the probe runs only when
the release's signer certificate is in Trusted Publishers (section 8), like the rest of DeadLoad.
SmartScreen may show "Windows protected your PC" for a newly published release until the signer
has reputation; the publisher shown there is the release's signer.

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

- **The script itself**, for administrators and RMM scripts (the EXE above runs this): from the
  folder holding it (download
  `https://github.com/DailenG/DeadLoad/releases/latest/download/Measure-AutodeskFootprint.ps1`,
  the copy attached to every release from 0.2.0 on, or use the installed copy):
  `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Measure-AutodeskFootprint.ps1 -Diagnostic`.
  Users attach the zip to the "AutoCAD / Civil 3D feedback" issue form or email it to whoever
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
an administrator changes settings in the DeadLoad window or with the engine's cmdlets (D28). Both
write the local layer `HKLM\SOFTWARE\DeadLoad` only, never `HKLM\SOFTWARE\Policies\DeadLoad`.

### From the DeadLoad window

Settings in the DeadLoad window changes the common settings without PowerShell: Mode (off, report
only, clean up on schedule), the schedule (days, maintenance time, daily disk check time, time
budget, idle and battery conditions), the disk pressure floor and target, which categories run
(AutoCAD MOVEBAK with its folders included; `revit.collabcache` and `revit.oldversions` stay
cmdlet or policy only) and the tray notifications. Save Changes asks for administrator approval
once (the signed-in administrator, or another administrator's credentials) and runs
`Invoke-DeadLoadUserAction.ps1 -Action ApplySettings` elevated: the same checks, local layer,
event 1004 per change and immediate task update as the cmdlets below. The changes travel on that
command line, so nothing a standard user can edit changes what the administrator approved. Values
Group Policy sets are shown locked and are refused if sent. The outcome of each change is shown
on the page and kept in `%ProgramData%\DeadLoad\settings` for a day. Every other setting: the
cmdlets below.

The first time a user opens the window, a welcome card on the Cleanup page says what DeadLoad does
and which mode it is in, and offers "Switch to Clean": the same Save (one approval, event 1004)
with only the mode. The card is dismissed per user (`HKCU\SOFTWARE\DeadLoad\Tray`
`FirstRunDismissed`); it shows the mode as locked when Group Policy sets it.

**Turn the window's editor off.** `Tray\AllowChangeSettings` = 0 (Group Policy "Allow changing
settings in the DeadLoad window", machine or user, or locally) makes the Settings page read-only:
every value is still shown with its source, there is no Save, the welcome card does not offer
"Switch to Clean", and the elevated save refuses every change even if started by hand (exit 2,
ARCHITECTURE D40). The window can never change this setting itself, so a local 0 stays until an
administrator runs `Set-DeadLoadSetting -Name Tray\AllowChangeSettings -Value 1` (or
`Reset-DeadLoadSetting`) or the policy is removed. The cmdlets below keep working for elevated
administrators whatever the value.

### With the cmdlets

Run them from an elevated PowerShell (Windows PowerShell 5.1 or PowerShell 7); without
administrator rights they stop with an error and write nothing. `-WhatIf` previews a change
without rights or writes.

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

**Report-only and the users' own cleanup.** `ReportOnly` = 1 (local or policy) stops the scheduled
and requested SYSTEM runs from changing anything. It does not stop a signed-in user from deleting
their own old temp files ("Clean my temp files") or the items they reviewed in the DeadLoad window:
those runs act only in the user's own profile, with the user's own rights. To turn those off too, set
`Tray\AllowCleanTemp` = 0 (ARCHITECTURE D39).

**Policy wins.** When Group Policy sets the same setting, the local value is still saved, but a
warning says policy wins and shows the effective value; the local value applies only once the
policy is removed. Tray settings also follow user policy for the signed-in user. Check the result
with `Get-DeadLoadConfiguration -Trace`.

Every change writes event 1004 (Application log, source `DeadLoad`) with the setting name, the
old and new value, the Windows account and the command that made it. A value that did not change
writes no event.

The Chocolatey package has one shortcut: `/ReportOnly:0` removes the local `ReportOnly` value
(section 3).
