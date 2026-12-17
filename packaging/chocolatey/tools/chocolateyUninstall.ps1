<#
    .SYNOPSIS
        Chocolatey uninstall script for DeadLoad (FR-21).

    .DESCRIPTION
        The uninstall sequence lives in DeadLoad.Install.psm1 (Uninstall-DLProduct), shared with
        the setup EXE: it removes the scheduled tasks, the tray Run value and the Start menu
        shortcuts, asks every running tray to exit, removes the event source, DeadLoad's own
        copies of the local policy templates (/InstallAdmxLocally), the program folder (files in
        use are deleted at the next restart), an Apps and features entry the setup EXE wrote, and
        the package's local registry values. %ProgramData%\DeadLoad (reports, logs), any other
        local settings and each user's %LOCALAPPDATA%\DeadLoad stay unless /PurgeData is given.
        HKLM\SOFTWARE\Policies\DeadLoad belongs to Group Policy and is never touched
        (ARCHITECTURE D43, D44).
#>

$ErrorActionPreference = 'Stop'
$toolsDir = Split-Path -Parent $MyInvocation.MyCommand.Definition
Import-Module (Join-Path $toolsDir 'DeadLoad.Install.psm1') -Force

$packageParameters = @{}
if (Get-Command -Name Get-PackageParameters -ErrorAction SilentlyContinue) { $packageParameters = Get-PackageParameters }
$options = Get-DLPackageOptions -Parameters $packageParameters

[void](Uninstall-DLProduct -Options $options -Confirm:$false)
