<#
.SYNOPSIS
Installs, upgrades, repairs or uninstalls DeadLoad: the deployment script of the setup EXE
(DeadLoad-<version>-Setup.exe), a PSAppDeployToolkit 4.1.8 package.

.DESCRIPTION
The install and uninstall sequences are not here: they are Install-DLProduct and
Uninstall-DLProduct in SupportFiles\DeadLoad.Install.psm1, the module the Chocolatey package runs
too, so both packages behave the same. This script adds what only the setup does: dialogs in an
interactive run, closing the tray before its files are replaced, and the Apps and features entry
with the setup's own copy.

The setup EXE (packaging/setup/DeadLoad-Setup.ps1) extracts this package, sets DEADLOAD_SETUP_EXE
to its own path and runs this script with Windows PowerShell. It always passes -DeployMode: Silent
for SYSTEM, redirected input or output and shared consoles (RMM agents, scripts, shells),
Interactive when double-clicked.

After an install or repair (unless -NoTray) the tray is started for the user signed in at the
console, never elevated (Start-DLTrayForUser in the install module): an interactive run also
opens the DeadLoad window (a running tray opens its own); a silent run starts the icon only and
does nothing more when the tray already runs. With nobody signed in nothing is started; the Run
value starts the tray at the next sign-in. The last line of every install says whether DeadLoad
runs report-only or cleans up on its schedule, and whether Group Policy decides it.

Interactive runs (and only those):
  - Install and Repair close a running DeadLoadTray through the close-programs dialog (60 second
    countdown) before files are replaced.
  - Install without -ReportOnly asks how DeadLoad should start; report-only is the recommended
    choice and the one taken when the question times out (D29: interactive installs choose
    report-only during 0.x).
Silent installs never stop the tray (a running tray keeps the old image until the user signs in
again, as with Chocolatey) and, without -ReportOnly, leave the local ReportOnly value as it is.
Every uninstall, silent or not, asks each running tray (every session) to exit by itself, and
an interactive one says when files in use are deleted at the next restart (D43).

.PARAMETER DeploymentType
Install (default), Uninstall or Repair (installs the same payload again, without the question).

.PARAMETER DeployMode
Auto, Interactive, NonInteractive or Silent (PSADT's deploy modes).

.PARAMETER ReportOnly
1 sets HKLM\SOFTWARE\DeadLoad ReportOnly = 1 (plan and report, delete nothing); 0 removes that local
value (runs act again unless policy says otherwise). Absent: an interactive install asks, any other
run leaves an administrator's local value alone.

.PARAMETER NoTray
Do not start the tray at sign-in (removes the Run value on upgrade) and do not start it now.

.PARAMETER InstallAdmxLocally
Copy the ADMX and ADML into %SystemRoot%\PolicyDefinitions.

.PARAMETER PurgeData
Uninstall only: also remove %ProgramData%\DeadLoad, every local setting, each user's
%LOCALAPPDATA%\DeadLoad and the tray's per-user values of the users signed in (D44).

.PARAMETER SuppressRebootPassThru
PSADT: suppresses the 3010 return code.

.PARAMETER TerminalServerMode
PSADT: changes to user install mode and back for Remote Desktop Session Hosts.

.PARAMETER DisableLogging
PSADT: disables logging to file.

.NOTES
Exit codes: 0 success; 3010 success, restart required; 1602 the user deferred or cancelled; 1618
a dialog timed out; 60001 the deployment failed (see the log); 60008 the toolkit or the package
failed to load. Logs: %SystemRoot%\Logs\Software. Runs under Windows PowerShell 5.1.

.LINK
https://github.com/DailenG/DeadLoad
#>

[CmdletBinding()]
param
(
    [Parameter(Mandatory = $false)]
    [ValidateSet('Install', 'Uninstall', 'Repair')]
    [System.String]$DeploymentType,

    [Parameter(Mandatory = $false)]
    [ValidateSet('Auto', 'Interactive', 'NonInteractive', 'Silent')]
    [System.String]$DeployMode,

    # A string, not a switch: absent (leave the local value alone) must differ from 0 (remove it).
    [Parameter(Mandatory = $false)]
    [ValidateSet('1', '0')]
    [System.String]$ReportOnly,

    [Parameter(Mandatory = $false)]
    [System.Management.Automation.SwitchParameter]$NoTray,

    [Parameter(Mandatory = $false)]
    [System.Management.Automation.SwitchParameter]$InstallAdmxLocally,

    [Parameter(Mandatory = $false)]
    [System.Management.Automation.SwitchParameter]$PurgeData,

    [Parameter(Mandatory = $false)]
    [System.Management.Automation.SwitchParameter]$SuppressRebootPassThru,

    [Parameter(Mandatory = $false)]
    [System.Management.Automation.SwitchParameter]$TerminalServerMode,

    [Parameter(Mandatory = $false)]
    [System.Management.Automation.SwitchParameter]$DisableLogging
)


##================================================
## MARK: Variables
##================================================

# The shared install module and the payload version; a package without them cannot run.
try
{
    Import-Module -Name (Join-Path $PSScriptRoot 'SupportFiles\DeadLoad.Install.psm1') -Force -ErrorAction Stop
    $productVersion = [System.String](Get-DLManifestData -Path (Join-Path $PSScriptRoot 'Files\engine\DeadLoad\DeadLoad.psd1')).ModuleVersion
}
catch
{
    $Host.UI.WriteErrorLine("The DeadLoad package is incomplete (SupportFiles\DeadLoad.Install.psm1 or Files\engine): $_")
    exit 60008
}

$adtSession = @{
    AppVendor = 'DeadLoad'
    AppName = 'DeadLoad'
    AppVersion = $productVersion
    AppArch = 'x64'
    AppLang = 'EN'
    AppRevision = '01'
    AppSuccessExitCodes = @(0)
    AppRebootExitCodes = @(1641, 3010)
    # Empty on purpose: the tray is closed only in interactive runs (Close-DLTray), never by the
    # silent ones, which PSADT would otherwise do for every listed process.
    AppProcessesToClose = @()
    AppScriptVersion = $productVersion
    AppScriptAuthor = 'DeadLoad'
    RequireAdmin = $true

    InstallName = "DeadLoad_$productVersion"
    InstallTitle = "DeadLoad $productVersion"

    DeployAppScriptFriendlyName = $MyInvocation.MyCommand.Name
    DeployAppScriptParameters = $PSBoundParameters
    DeployAppScriptVersion = '4.1.8'
}

$trayProcessName = 'DeadLoadTray'
$installPath = Join-Path $env:ProgramFiles 'DeadLoad'


function Get-DLSetupOptions
{
    # The setup's arguments as the shared module's options (Get-DLPackageOptions), so ReportOnly
    # keeps the Chocolatey semantics: 1 sets, 0 removes, absent leaves the local value alone.
    param ([System.String]$ReportOnlyChoice)

    $parameters = @{ NoTray = [System.Boolean]$NoTray; InstallAdmxLocally = [System.Boolean]$InstallAdmxLocally; PurgeData = [System.Boolean]$PurgeData }
    if ($ReportOnlyChoice) { $parameters.ReportOnly = $ReportOnlyChoice }
    return (Get-DLPackageOptions -Parameters $parameters)
}

function Invoke-DLLogged
{
    # Runs a shared-module step with its host lines and warnings written to the PSADT log; the
    # step's result object is returned.
    param ([Parameter(Mandatory = $true)] [System.Management.Automation.ScriptBlock]$Step)

    & $Step 6>&1 3>&1 | & {
        process
        {
            if ($_ -is [System.Management.Automation.InformationRecord]) { Write-ADTLogEntry -Message ([System.String]$_.MessageData) }
            elseif ($_ -is [System.Management.Automation.WarningRecord]) { Write-ADTLogEntry -Message $_.Message -Severity 2 }
            else { $_ }
        }
    }
}

function Test-DLInteractive
{
    return (-not $adtSession.IsNonInteractive())
}

function Close-DLTray
{
    # Interactive only: the close-programs dialog closes the tray in every session after a
    # countdown, so its files can be replaced. Install-DLProduct starts it again afterwards.
    if (-not (Test-DLInteractive)) { return }
    if (@(Get-Process -Name $trayProcessName -ErrorAction SilentlyContinue).Count -gt 0)
    {
        Show-ADTInstallationWelcome -CloseProcesses @{ Name = $trayProcessName; Description = 'DeadLoad tray' } -CloseProcessesCountdown 60 -AllowMove
    }
}

function Read-DLReportOnlyChoice
{
    # Interactive installs without -ReportOnly ask how DeadLoad should start. Report only is
    # the right-hand (primary) button and the answer when the question times out or is closed.
    $cleanUp = 'Clean up on schedule'
    $message = "How should DeadLoad start on this computer?`n`n" +
        "Report only (recommended): DeadLoad measures what it would clean and writes reports, and deletes nothing. You can turn on cleanup later in the DeadLoad settings or by Group Policy.`n`n" +
        'Clean up on schedule: DeadLoad deletes old Autodesk caches, logs and leftovers on its schedule, following its retention rules.'
    $answer = Show-ADTInstallationPrompt -Title "DeadLoad $productVersion" -Message $message -ButtonLeftText $cleanUp -ButtonRightText 'Report only (recommended)' -Timeout 600 -NoExitOnTimeout -AllowMove
    Write-ADTLogEntry -Message "Start mode question answered: [$answer]."
    if ([System.String]$answer -eq $cleanUp) { return '0' }
    return '1'
}

function Install-DLSetupProduct
{
    # Install and Repair: the shared install, plus the tray handling and the setup copy.
    param ([System.Boolean]$Ask)

    $adtSession.InstallPhase = "Pre-$($adtSession.DeploymentType)"
    $choice = $ReportOnly
    if ($Ask -and -not $choice -and (Test-DLInteractive)) { $choice = Read-DLReportOnlyChoice }
    $options = Get-DLSetupOptions -ReportOnlyChoice $choice
    Close-DLTray
    Show-ADTInstallationProgress -StatusMessage "Installing DeadLoad $productVersion..."

    $adtSession.InstallPhase = $adtSession.DeploymentType
    $setupExe = $env:DEADLOAD_SETUP_EXE
    if ($setupExe -and -not (Test-Path -LiteralPath $setupExe -PathType Leaf))
    {
        throw "DEADLOAD_SETUP_EXE names a file that does not exist: $setupExe"
    }
    if (-not $setupExe)
    {
        Write-ADTLogEntry -Message 'Not started by the setup EXE (DEADLOAD_SETUP_EXE is not set): no setup copy and no Apps and features entry.' -Severity 2
    }
    # Double-clicked: the user sees the DeadLoad window; RMM, Intune and shells: the icon only.
    $startTray = 'Icon'
    if (Test-DLInteractive) { $startTray = 'Window' }
    $result = Invoke-DLLogged -Step { Install-DLProduct -Payload $adtSession.DirFiles -Options $options -InstallPath $installPath -SetupExe $setupExe -StartTray $startTray -Confirm:$false }

    $adtSession.InstallPhase = "Post-$($adtSession.DeploymentType)"
    # The last line of the log and of the console says how DeadLoad now runs, so an unattended
    # install that ends in cleanup mode is visible; an interactive run shows the same sentence.
    $message = "DeadLoad $productVersion is installed and $($result.Mode)."
    Write-ADTLogEntry -Message $message
    if (Test-DLInteractive)
    {
        # Waits for OK (or closes itself after two minutes): a prompt left open after the setup
        # exits (-NoWait) runs the toolkit's dialog process from the extraction folder, which
        # then cannot be deleted.
        Show-ADTInstallationPrompt -Title "DeadLoad $productVersion" -Message $message -ButtonRightText 'OK' -Timeout 120 -NoExitOnTimeout
    }
}

function Install-ADTDeployment
{
    [CmdletBinding()]
    param
    (
    )

    Install-DLSetupProduct -Ask $true
}

function Repair-ADTDeployment
{
    [CmdletBinding()]
    param
    (
    )

    Install-DLSetupProduct -Ask $false
}

function Uninstall-ADTDeployment
{
    [CmdletBinding()]
    param
    (
    )

    $adtSession.InstallPhase = "Pre-$($adtSession.DeploymentType)"
    # No close-programs dialog: Uninstall-DLProduct asks every running tray, in every session,
    # to exit by itself (D43), which a countdown would only delay.
    Show-ADTInstallationProgress -StatusMessage 'Removing DeadLoad...'

    $adtSession.InstallPhase = $adtSession.DeploymentType
    $options = Get-DLSetupOptions -ReportOnlyChoice $null
    $result = Invoke-DLLogged -Step { Uninstall-DLProduct -Options $options -InstallPath $installPath -Confirm:$false }

    $adtSession.InstallPhase = "Post-$($adtSession.DeploymentType)"
    if ($result -and $result.PendingRestart)
    {
        $message = "DeadLoad is removed. A few of its files were in use; Windows deletes them and the folder $installPath at the next restart. Nothing starts from them in the meantime."
        Write-ADTLogEntry -Message $message
        if (Test-DLInteractive) { Show-ADTInstallationPrompt -Title 'DeadLoad' -Message $message -ButtonRightText 'OK' -Timeout 120 -NoExitOnTimeout }
    }
}


##================================================
## MARK: Initialization
##================================================

$ErrorActionPreference = [System.Management.Automation.ActionPreference]::Stop
$ProgressPreference = [System.Management.Automation.ActionPreference]::SilentlyContinue
Set-StrictMode -Version 1

try
{
    # Only the toolkit shipped in the package, never one from PSModulePath: the package pins it.
    Get-ChildItem -LiteralPath "$PSScriptRoot\PSAppDeployToolkit" -Recurse -File | Unblock-File -ErrorAction Ignore
    Import-Module -FullyQualifiedName @{ ModuleName = "$PSScriptRoot\PSAppDeployToolkit\PSAppDeployToolkit.psd1"; Guid = '8c3c366b-8606-4576-9f2d-4051144f7ca2'; ModuleVersion = '4.1.8' } -Force

    # DeadLoad's own parameters are not Open-ADTSession parameters.
    $iadtParams = Get-ADTBoundParametersAndDefaultValues -Invocation $MyInvocation -Exclude ReportOnly, NoTray, InstallAdmxLocally, PurgeData
    $adtSession = Remove-ADTHashtableNullOrEmptyValues -Hashtable $adtSession
    $adtSession = Open-ADTSession @adtSession @iadtParams -PassThru
}
catch
{
    $Host.UI.WriteErrorLine((Out-String -InputObject $_ -Width ([System.Int32]::MaxValue)))
    exit 60008
}


##================================================
## MARK: Invocation
##================================================

try
{
    & "$($adtSession.DeploymentType)-ADTDeployment"
    Close-ADTSession
}
catch
{
    $mainErrorMessage = "An unhandled error within [$($MyInvocation.MyCommand.Name)] has occurred.`n$(Resolve-ADTErrorRecord -ErrorRecord $_)"
    Write-ADTLogEntry -Message $mainErrorMessage -Severity 3
    Close-ADTSession -ExitCode 60001
}
