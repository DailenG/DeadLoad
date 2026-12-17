# Releasing DeadLoad

How DeadLoad is versioned and released. The decision behind it is ARCHITECTURE D31.

## 1. Versioning

- SemVer 2.0. The **only** hand-edited version is `ModuleVersion` in
  `src/engine/DeadLoad/DeadLoad.psd1`. The Chocolatey nuspec, the tray's assembly and file version,
  the setup EXE version resource and the Group Policy template `revision` (Major.Minor) are derived from
  it by `build/Build.ps1` or checked against it by `tests/Version.Tests.ps1`. A build or test fails
  on any mismatch.
- The diagnostic probe (`tools/Measure-AutodeskFootprint.ps1`) keeps its own version
  (`$script:ProbeVersion`) and ships inside every product release, also inside the diagnostic EXE
  `DeadLoad-Diagnostic-<version>.exe`, which carries the product version.
- The winget manifest (`build/New-DeadLoadWingetManifest.ps1`) takes its version from
  `ModuleVersion` and its sha256 from the release's setup EXE; `tests/Winget.Tests.ps1` checks its
  switches and exit codes against the setup's.
- Tags are `vX.Y.Z`, annotated, created by the maintainer only. No prerelease suffixes: the setup EXE and the
  tray version cannot carry them; a preview is stated in the release title.
- A released version is never rebuilt. Any fix is a new patch number.

### What is public API

Exported cmdlets and their parameters; category ids; setting names, registry value names and their
meaning; Group Policy policy names; event ids; the fields of `last-run.json`, run reports and status
files; the user-action command line and its JSON; setup EXE arguments and Chocolatey package parameters.

### What bumps what

| Change | 0.x | From 1.0 |
|---|---|---|
| Bug fix, text fix, path correction inside an existing category | patch | patch |
| New category (ships off unless decided otherwise), setting, policy, cmdlet, report field | minor | minor |
| A default that deletes more | minor, listed under Changed | minor, listed under Changed |
| Removed or renamed public API, changed meaning of a setting | minor | major |

A new policy means a new template revision and a `supportedOn` entry for that version, so an
administrator sees which engine version honors it. A renamed setting stays readable for one minor
release and logs event 3002 when the old name is used.

JSON `SchemaVersion` integers: additive fields need no bump; a removed, renamed or re-meant field
bumps the schema, and readers refuse an unknown major. The tray of version N must keep working
against the engine of version N+1 (an old tray keeps running during an upgrade).

## 2. Changelog

`CHANGELOG.md` follows [Keep a Changelog 1.1](https://keepachangelog.com/en/1.1.0/):
`## [Unreleased]`, then `## [X.Y.Z] - YYYY-MM-DD` with Added, Changed, Deprecated, Removed, Fixed and
Security. Lines are in user terms; decision ids and design-slice names stay in commit bodies. Every
change that users or administrators can notice adds a line under Unreleased in the same commit. The
release workflow uses the version's section as the GitHub Release text. Probe changes get a line
"Diagnostic probe X.Y.Z: ...".

## 3. Release checklist

The same list is the Release issue form; open one per release.

1. Every issue of the milestone is closed or moved; no decision is still Proposed from before the
   previous release.
2. CI is green on the commit to release.
3. Bump `ModuleVersion` and the nuspec `<version>` together (the build refuses a mismatch; the tray
   project carries no version, the build stamps it); regenerate the policy templates
   (`build/New-DeadLoadAdmx.ps1`) and the site catalog (`build/Export-DeadLoadSettingsCatalog.ps1`);
   `tests/Version.Tests.ps1` checks the rest. A setting, policy or category added in this release
   carries `Since = '<Major.Minor>'` in `Data/Settings.psd1` or `Data/Defaults.psd1`, which becomes
   its `supportedOn` in the templates.
4. CHANGELOG: rename Unreleased to `[X.Y.Z] - date` and add a new empty Unreleased; update the
   supported-version lines in SECURITY.md (and SUPPORT.md once it exists) and the README and
   website status and install text: the website republishes from the release, so the release
   commit must already describe the release.
5. Commit "Release X.Y.Z"; `git tag -a vX.Y.Z -m "DeadLoad X.Y.Z"`; push the commit and the tag.
6. The `release` workflow waits for approval in the `release` environment. Approve it, then check the
   draft release: every asset present, `SHA256SUMS.txt` matches, every signature Valid and
   timestamped; export the signer certificate from a signed file and attach it as
   `DeadLoad-<version>-signer.cer`.
7. Run the Windows Sandbox acceptance (`tests/Sandbox`) on the draft's assets and attach `summary.txt`
   to the release.
8. If the policy templates changed: load them in the Group Policy editor (gpedit or GPMC).
9. Publish the release. The website republishes from it. Push the Chocolatey package to any private
   feeds; from 0.3.0, open the winget pull request (section 5).
10. Smoke-install from the public download link on a clean VM; move ROADMAP "Now".

## 4. Signing

Release builds are Authenticode-signed with Azure Trusted Signing through the maintainer's
`code-signing-kit` PowerShell module (`Invoke-TrustedSigning`). In GitHub Actions this runs only in
`.github/workflows/release.yml`, job environment `release` (limited to `v*` tags, maintainer
approval required). The environment holds:

| Kind | Name |
|---|---|
| Variables | `DEADLOAD_SIGN_ACCOUNT`, `DEADLOAD_SIGN_ENDPOINT`, `DEADLOAD_SIGN_PROFILE` |
| Secrets | `AZURE_TENANT_ID`, `AZURE_CLIENT_ID`, `AZURE_CLIENT_SECRET` (signing service principal), `CODE_SIGNING_KIT_SSH_KEY` (read-only deploy key on the kit repository) |

When any value is missing the workflow builds with `-NoSign` and the draft release title says
UNSIGNED. The build loads the kit only if it exports the kit's commands, so Microsoft's public
module of the same name never takes its place.

On the maintainer's workstation: import the kit module (or set `DEADLOAD_SIGN_KIT` to a kit
checkout), tag the release commit, then `pwsh -File build\Build.ps1 -Release`. `-Release` refuses a
dirty tree or a HEAD not tagged `v<ModuleVersion>`, stamps the commit into the tray and
`build.json`, signs once, requires a timestamp on every signature, and writes `out\release\` (the
setup EXE `DeadLoad-<version>-Setup.exe`, the diagnostic EXE `DeadLoad-Diagnostic-<version>.exe`,
the Chocolatey package `deadload.<version>.nupkg`, `DeadLoad-PolicyTemplates-<version>.zip`, the probe
`Measure-AutodeskFootprint.ps1`, the winget manifest `DeadLoad.DeadLoad.yaml`,
`DeadLoad.DeadLoad.installer.yaml` and `DeadLoad.DeadLoad.locale.en-US.yaml`, `SHA256SUMS.txt`,
and `UNSIGNED.txt` when unsigned). The diagnostic EXE is signed and checked like the setup EXE (same
kit, a timestamp required, the same signer subject as every other file); at run time it refuses a
probe that is not signed by its own signer, so an unsigned release would ship a diagnostic that
refuses to run. `-AllowUnsignedDiagnostic` (development builds only) is refused with `-Release`.
Building the setup and diagnostic EXEs needs ps2exe and PSAppDeployToolkit at the versions and
hashes in `build/setup.lock.psd1`, downloaded on the first build (network access). Without signing
configuration the build says
`UNSIGNED development build`; unsigned builds are for test machines only.

Trusted Signing certificates are short-lived (a new one daily), so every signature must carry a
timestamp (the build checks it). Export the signer certificate from a signed file of the release
and attach it to the draft (checklist step 6) so organizations that run PowerShell under
`AllSigned` can trust that release's publisher; otherwise keep `RemoteSigned`. See
docs/OPERATIONS.md section 8.

## 5. winget

The package is `DeadLoad.DeadLoad` (ARCHITECTURE D42). Every release carries its manifest as three
assets, written by `build/New-DeadLoadWingetManifest.ps1` with the setup EXE's release URL and
sha256 (schema 1.28.0, the version the winget-pkgs pull request template asks for; check that
template before each submission and move `$manifestVersion` in the script when it changes). Only
the owner submits, after the release is published (the installer URL must download):

1. Download the three `DeadLoad.DeadLoad*.yaml` assets of the published release into a folder
   and check them against `SHA256SUMS.txt`.
2. `winget validate --manifest <folder>` must say "Manifest validation succeeded".
3. On a disposable VM (never a workstation), `winget settings --enable LocalManifestFiles` from
   an elevated prompt, then `winget install --manifest <folder>`: expect the UAC prompt, a silent
   install with progress, exit 0, and DeadLoad in Apps and features; `winget list DeadLoad`
   finds it by its product code. `winget uninstall DeadLoad.DeadLoad` must remove it.
4. Fork https://github.com/microsoft/winget-pkgs, copy the files to
   `manifests/d/DeadLoad/DeadLoad/<version>/`, commit only that folder, and open a pull request
   titled `New package: DeadLoad.DeadLoad version <version>` (`Update: DeadLoad.DeadLoad to
   <version>` after the first). Tick the template's checklist (CLA, one manifest, validated,
   tested) and answer the validation bot. Microsoft's pipeline downloads and scans the EXE; a
   SmartScreen or antivirus finding blocks the merge, so submit only signed releases.
5. A release that is never published or is withdrawn gets no winget pull request; a merged
   version that turns out broken is removed with a pull request deleting its folder.

To make the manifest of an already published release (for example 0.2.0, released before the
generator existed), from the release's `SHA256SUMS.txt`:

```powershell
pwsh -NoProfile -File build\New-DeadLoadWingetManifest.ps1 -Version 0.2.0 -Sha256Sums .\SHA256SUMS.txt -OutputPath out\winget\0.2.0
winget validate --manifest out\winget\0.2.0
```
