# Contributing to DeadLoad

Thank you for helping. DeadLoad deletes files as SYSTEM on other people's workstations, so the
rules below are strict on purpose. [AGENTS.md](AGENTS.md) is the authoritative short list; this
guide explains it for people.

## Before you change anything

Read [PRD.md](PRD.md), [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md),
[docs/MEASUREMENTS.md](docs/MEASUREMENTS.md) and [docs/PLAN.md](docs/PLAN.md). ARCHITECTURE
section 2 is the decision record: to change a decision, change it there with its rationale first,
then the code that depends on it.

## Setup

- Windows 10 21H2 or later, or Windows 11.
- Windows PowerShell 5.1 and PowerShell 7 (`pwsh`). Every change must work on both.
- Pester 5 in each host. Each host has its own module path, so install it twice:

  ```powershell
  # In Windows PowerShell 5.1, then again in PowerShell 7
  Install-Module -Name Pester -RequiredVersion 5.7.1 -Scope CurrentUser -Force -SkipPublisherCheck
  ```

- Node.js 22 or later for the site tests.
- To build the tray: the .NET SDK. To pack: Chocolatey. Neither is needed for the tests
  (the build test runs `build\Build.ps1 -NoSign -SkipTray -StageOnly`).

## Running tests

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\Invoke-Tests.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\Invoke-Tests.ps1 -Path tests\Engine.Safety.Tests.ps1
node --test tests/site/*.test.mjs
```

`Invoke-Tests.ps1` runs Pester under both hosts and exits 0 only when both pass. CI runs the
same commands on every push and pull request to `main`.

Tests build their own sandbox under `%TEMP%` and remove it. Profiles, running processes and free
space come from private functions so tests can mock them. The safety tests in docs/PLAN.md
phase 1 are mandatory: never skip or weaken one.

## Building

```powershell
pwsh -NoProfile -File build\Build.ps1 -NoSign -SkipTray -StageOnly
```

Drop `-SkipTray` to build the tray (needs the .NET SDK) and `-StageOnly` to make the Chocolatey
package. Signing credentials stay in the environment; never print or commit one.

## Safety rules

- Never traverse or delete a reparse point.
- Never use `Remove-Item -Recurse` or `Get-ChildItem -Recurse` on a target. Delete files by full
  path after re-checking; remove directories only when empty.
- Never touch user data.
- No network during a run and no HTTP anywhere in the engine. Only a configured Copy or Move
  destination may be a UNC path.
- Targets ship in the signed package; nothing is downloaded at runtime.
- Every path is graded in docs/MEASUREMENTS.md, and only measured (M) paths ship enabled.
- Probe output is private: raw JSON stays in `measurements/raw/` (gitignored); results are
  recorded in MEASUREMENTS.md by anonymous host label.

## Vendor-neutral

No company, client or person-specific names, hosts, URLs, feed addresses, share paths or Group
Policy values in code, docs, tests, fixtures or commit messages. Everything is named plain
`DeadLoad`.

## Code style

- 7-bit ASCII only in every file: no em or en dashes, curly quotes, non-breaking spaces or
  ellipsis glyphs.
- No `&&` or `||`. Run scripts with `-File`, never inline `-Command`.
- Advanced functions with `[CmdletBinding()]`; state changes behind `SupportsShouldProcess`.
- Prose goes to `Write-Verbose`, `Write-Information` or the log file; the output stream carries
  only the result object.
- In Windows PowerShell 5.1, `$PSScriptRoot` is empty in `param()` defaults of a script started
  with `-File`; resolve such defaults in the script body.
- Comments explain why, not what.
- American English in code, docs and UI text.

## Commits and pull requests

- Atomic: one concern per commit.
- Imperative subject line; the body explains why.
- No co-author lines.
- Fill in the pull request checklist.

### Definition of done

1. Pester green on Windows PowerShell 5.1 and PowerShell 7 in CI; the tray builds; safety tests
   untouched or strengthened, never weakened.
2. ASCII only, vendor-neutral, one concern per commit with its own docs.
3. A new or changed setting: settings catalog, policy templates and site catalog regenerated; the
   version-bump class noted (docs/RELEASING.md).
4. A behavior or default change: a decision row added or superseded in ARCHITECTURE section 2.
5. New Autodesk paths graded in docs/MEASUREMENTS.md.
6. A CHANGELOG line under `## [Unreleased]` in user terms; user or admin docs updated.
7. The issue linked and closed.

## Issues, milestones and triage

Work is tracked as issues in release milestones ([ROADMAP.md](ROADMAP.md)). Every new issue gets
`needs-triage`. Weekly triage sets type, `area:*`, priority (`P0`, `P1`, `P2`) and a milestone or
Later; `needs-info` with no reply in 14 days is closed; a diagnostic gets `needs-measurement` and
closes with the MEASUREMENTS.md commit that grades it.

## Feedback and diagnostics

AutoCAD, Civil 3D and other product data help decide what DeadLoad can clean. Use the
"AutoCAD / Civil 3D feedback" issue form and attach the share-safe zip from
`Measure-AutodeskFootprint.ps1 -Diagnostic` (from the latest release on the
[Releases page](https://github.com/DailenG/DeadLoad/releases), or `tools\` in a clone). Report
security issues as described in [SECURITY.md](SECURITY.md).

## Contribution terms

DeadLoad is MIT licensed, and contributions are accepted under the same license (inbound =
outbound). Sign off every commit (`git commit -s`) to certify the
[Developer Certificate of Origin](https://developercertificate.org/): you wrote the change or
have the right to submit it under the MIT License. DeadLoad is not affiliated with Autodesk; do
not submit Autodesk code, binaries or documentation text.
