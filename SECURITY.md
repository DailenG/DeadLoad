# Security Policy

## Reporting a vulnerability

Please report security issues privately through GitHub private vulnerability reporting:
open the repository's **Security** tab and choose **Report a vulnerability**
(https://github.com/DailenG/DeadLoad/security/advisories/new). Do not open a public issue,
pull request or discussion for a suspected vulnerability.

Include the affected version or commit, the configuration or policy values involved, and the
steps to reproduce. Remove anything you consider private (user, computer or domain names,
project or file names, server or share paths). You should get a first response within a week.

## Scope

The DeadLoad engine runs as SYSTEM from a scheduled task and deletes files in every user
profile, so these are in scope and especially welcome:

- Path traversal: a target, custom target, policy value or file name that leads a deletion
  outside its allowed folder.
- Reparse points: a junction, symbolic link or mount point that is traversed or deleted, or a
  race between the re-check and the delete.
- Privilege issues: anything that lets a standard user make the SYSTEM task delete, move or
  copy a file they could not touch themselves, or run code as SYSTEM (including through the
  tray's user actions, the support bundle, the log or result files, or the install scripts).
- Deletion of user data, or any network access during a run.
- Package integrity: anything that loads code or targets that did not ship in the package.

Out of scope: findings that need administrator rights to begin with, and issues in Autodesk
products themselves.

## Supported versions

DeadLoad is pre-1.0: only the latest release on the
[Releases page](https://github.com/DailenG/DeadLoad/releases) gets security fixes, and a fix ships
as a new release. Until the first release, only the `main` branch is supported. Report through
private vulnerability reporting as described above.
