<#
    .SYNOPSIS
        Chocolatey install and upgrade script for DeadLoad (FR-21, FR-23).

    .DESCRIPTION
        Runs elevated under Windows PowerShell 5.1 through choco. The install sequence lives in
        DeadLoad.Install.psm1 (Install-DLProduct), shared with the setup EXE, so both packages
        install and upgrade the same way; every step is idempotent and an upgrade re-runs it.
        Package parameters:
            /NoTray              do not start the tray at sign-in (removes the Run value on upgrade)
                                 and do not start it now
            /ReportOnly          set HKLM\SOFTWARE\DeadLoad ReportOnly = 1 (plan and report, delete nothing);
                                 /ReportOnly:0 removes that local value (runs act again unless policy says otherwise)
            /InstallAdmxLocally  copy the ADMX/ADML into %SystemRoot%\PolicyDefinitions
            /PurgeData           uninstall only; ignored here
        After the install the tray icon is started for the user signed in at the console, never
        elevated (no window; nothing when it already runs or nobody is signed in), and the last
        line says whether DeadLoad runs report-only or cleans up on its schedule. The all-users
        Start menu shortcut "DeadLoad" is created or repaired.
        Chocolatey keeps its own record, so this path writes no Apps and features entry (an
        existing one from the setup EXE only gets the new version). Never touches
        %ProgramData%\DeadLoad content or HKLM\SOFTWARE\Policies\DeadLoad.
#>

$ErrorActionPreference = 'Stop'
$toolsDir = Split-Path -Parent $MyInvocation.MyCommand.Definition
Import-Module (Join-Path $toolsDir 'DeadLoad.Install.psm1') -Force

$packageParameters = @{}
if (Get-Command -Name Get-PackageParameters -ErrorAction SilentlyContinue) { $packageParameters = Get-PackageParameters }
$options = Get-DLPackageOptions -Parameters $packageParameters

[void](Install-DLProduct -Payload (Join-Path $toolsDir 'payload') -Options $options -StartTray Icon -Confirm:$false)
