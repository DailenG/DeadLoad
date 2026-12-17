<#
.SYNOPSIS
Installs, upgrades, repairs or uninstalls DeadLoad.

.DESCRIPTION
DeadLoad-<version>-Setup.exe: the setup EXE. build/Build.ps1 zips the PSAppDeployToolkit package
(packaging/setup with the toolkit, the payload and the install module), puts it in this script as
base64 and compiles the script with ps2exe into a console x64 EXE that requires administrator
rights. At run time it:
  1. relaunches from a temporary copy when it runs from %ProgramFiles%\DeadLoad\setup (the copy
     the Apps and features commands run): an uninstall must be able to remove that folder, and an
     install to replace the copy, and a running EXE can do neither to itself;
  2. creates a new extraction folder whose ACL allows only SYSTEM and Administrators BEFORE it
     writes anything into it (under %SystemRoot%\Temp as SYSTEM, else %TEMP%). DeadLoad runs as
     SYSTEM, and standard users can add files and folders to %SystemRoot%\Temp: a folder they can
     write to could have its scripts swapped between extraction and execution;
  3. extracts the package there, runs Invoke-AppDeployToolkit.ps1 with Windows PowerShell
     (-NonInteractive -File; Invoke-AppDeployToolkit.exe would end console runs with a blocking
     "Press any key" prompt) and DEADLOAD_SETUP_EXE set to its own path;
  4. deletes the folder and returns the toolkit's exit code unchanged, 3010 and 1641 included (a
     relaunched copy returns its child's code the same way).

Deploy mode when -DeployMode is not given: Silent when running as SYSTEM, with redirected input or
output (RMM agents) or in a console shared with a shell; Interactive, with the console hidden,
when it owns its console (double-clicked). PSADT's own Auto mode cannot tell these apart.

.PARAMETER DeploymentType
Install (default), Uninstall or Repair.

.PARAMETER DeployMode
Auto, Interactive, NonInteractive or Silent.

.PARAMETER ReportOnly
1 sets the local ReportOnly value (plan and report, delete nothing); 0 removes it. Absent: an
interactive first install asks, anything else leaves the local value alone.

.PARAMETER NoTray
Do not start the tray now or at sign-in. Without it, an install or repair starts the tray for the
signed-in user (never elevated; a double-click also opens the DeadLoad window). Remembered: a later
install, upgrade or repair without it keeps it (HKLM\SOFTWARE\DeadLoad\Setup).

.PARAMETER InstallAdmxLocally
Copy the policy templates into %SystemRoot%\PolicyDefinitions. Remembered like -NoTray.

.PARAMETER ResetOptions
Forget the remembered -NoTray and -InstallAdmxLocally (and -ReportOnly choice): only the arguments
of this run apply, and are remembered.

.PARAMETER PurgeData
Uninstall only: also remove reports, logs, local settings and each user's DeadLoad folder and
tray preferences.

.NOTES
Exit codes: 0 success; 3010 success, restart required; 1641 success, a step's installer started a
restart (DeadLoad never does); 1602 the user deferred or cancelled; 1618 a dialog timed out; 60001
the deployment failed and was rolled back; 60008 the toolkit or the package failed to load; 87 an
argument was not understood; 69001 the setup could not extract or start its package.
Logs: %SystemRoot%\Logs\Software. Every code, with what to do: docs/admin/DEPLOYMENT.md.
#>
param
(
    [string]$DeploymentType,
    [string]$DeployMode,
    [string]$ReportOnly,
    [switch]$NoTray,
    [switch]$InstallAdmxLocally,
    [switch]$PurgeData,
    [switch]$ResetOptions,
    [switch]$SuppressRebootPassThru,
    [switch]$TerminalServerMode,
    [switch]$DisableLogging
)

$payloadBase64 = '__DEADLOAD_SETUP_PAYLOAD__'

function ConvertTo-DLSetupArgumentList
{
    # The deployment script's arguments, validated here so a typo fails before anything is
    # extracted. Values come from fixed sets, so none needs quoting on the command line.
    param
    (
        [string]$DeploymentType,
        [string]$DeployMode,
        [string]$ReportOnly,
        [bool]$NoTray,
        [bool]$InstallAdmxLocally,
        [bool]$PurgeData,
        [bool]$ResetOptions,
        [bool]$SuppressRebootPassThru,
        [bool]$TerminalServerMode,
        [bool]$DisableLogging
    )

    $sets = @(
        @('DeploymentType', $DeploymentType, @('Install', 'Uninstall', 'Repair')),
        @('DeployMode', $DeployMode, @('Auto', 'Interactive', 'NonInteractive', 'Silent')),
        @('ReportOnly', $ReportOnly, @('1', '0'))
    )
    $list = New-Object 'System.Collections.Generic.List[string]'
    foreach ($set in $sets)
    {
        if (-not $set[1]) { continue }
        $value = $set[2] | Where-Object { $_ -eq $set[1] } | Select-Object -First 1
        if (-not $value) { throw (New-Object System.ArgumentException ('-{0} must be one of {1}; got {2}.' -f $set[0], ($set[2] -join ', '), $set[1])) }
        $list.Add('-' + $set[0])
        $list.Add($value)
    }
    $switches = [ordered]@{
        NoTray = $NoTray; InstallAdmxLocally = $InstallAdmxLocally; PurgeData = $PurgeData; ResetOptions = $ResetOptions
        SuppressRebootPassThru = $SuppressRebootPassThru; TerminalServerMode = $TerminalServerMode; DisableLogging = $DisableLogging
    }
    foreach ($name in $switches.Keys) { if ($switches[$name]) { $list.Add('-' + $name) } }
    return $list.ToArray()
}

function Resolve-DLSetupDeployMode
{
    # A given -DeployMode is kept. Otherwise silent for SYSTEM, redirected I/O and a console
    # shared with a shell (more than one process attached), interactive when this process is
    # alone in its console (double-clicked, or started from Apps and features). A console of its
    # own is hidden unless the run is silent: the dialogs are the interface then.
    param ([string]$DeployMode, [bool]$IsSystem, [bool]$IsRedirected, [int]$ConsoleProcessCount)

    $ownsConsole = (-not $IsSystem) -and (-not $IsRedirected) -and ($ConsoleProcessCount -eq 1)
    $mode = $DeployMode
    if (-not $mode)
    {
        $mode = 'Silent'
        if ($ownsConsole) { $mode = 'Interactive' }
    }
    return [pscustomobject]@{ DeployMode = $mode; HideConsole = ($ownsConsole -and $mode -ne 'Silent') }
}

function Test-DLSetupRunsFromInstall
{
    # True when this EXE is the copy in <ProgramFiles>\DeadLoad\setup.
    param ([string]$ExePath, [string]$ProgramFiles)

    $installed = [System.IO.Path]::GetFullPath((Join-Path $ProgramFiles 'DeadLoad\setup')).TrimEnd('\')
    $own = [System.IO.Path]::GetDirectoryName([System.IO.Path]::GetFullPath($ExePath)).TrimEnd('\')
    return [string]::Equals($own, $installed, [System.StringComparison]::OrdinalIgnoreCase)
}

function New-DLSetupFolder
{
    # Creates <Root>\DeadLoad-Setup-<id> with its protected ACL in the same call that creates
    # it (inheritance off; SYSTEM and Administrators full control, nobody else), so no other
    # account can ever add or change a file in it. Refuses a name that already exists and
    # checks the result, rather than trusting a folder someone else made.
    param ([Parameter(Mandatory)] [string]$Root)

    $path = Join-Path $Root ('DeadLoad-Setup-{0}' -f [guid]::NewGuid().ToString('N'))
    if ([System.IO.Directory]::Exists($path) -or [System.IO.File]::Exists($path)) { throw ('{0} already exists.' -f $path) }
    $security = New-Object System.Security.AccessControl.DirectorySecurity
    $security.SetAccessRuleProtection($true, $false)
    foreach ($sid in 'S-1-5-18', 'S-1-5-32-544')
    {
        $identity = New-Object System.Security.Principal.SecurityIdentifier $sid
        $security.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule ($identity, 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow')))
    }
    # The EXE runs on .NET Framework (Directory.CreateDirectory with a DirectorySecurity); the
    # tests also run on PowerShell 7, where the same call is an extension method.
    $extensions = 'System.IO.FileSystemAclExtensions' -as [type]
    if ($extensions -and $extensions.GetMethod('CreateDirectory')) { $folder = $extensions::CreateDirectory($security, $path) }
    else { $folder = [System.IO.Directory]::CreateDirectory($path, $security) }
    if (($folder.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { throw ('{0} is a reparse point.' -f $path) }
    $acl = Get-Acl -LiteralPath $folder.FullName
    $sids = @($acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]) | ForEach-Object { $_.IdentityReference.Value } | Sort-Object -Unique)
    if (-not $acl.AreAccessRulesProtected -or ($sids -join ',') -ne 'S-1-5-18,S-1-5-32-544') { throw ('{0} did not get its protected ACL.' -f $path) }
    return $folder.FullName
}

function Remove-DLSetupFolder
{
    # Deletes an extraction folder: files by full path, then folders deepest first. A link is
    # never entered (none can exist in a protected folder; the rule holds anyway), so the folder
    # holding one stays.
    param ([Parameter(Mandatory)] [string]$Path)

    if (-not [System.IO.Directory]::Exists($Path)) { return }
    $directories = New-Object 'System.Collections.Generic.List[string]'
    $stack = New-Object 'System.Collections.Generic.Stack[System.IO.DirectoryInfo]'
    $stack.Push((New-Object System.IO.DirectoryInfo $Path))
    while ($stack.Count -gt 0)
    {
        $directory = $stack.Pop()
        if (($directory.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
        $directories.Add($directory.FullName)
        foreach ($entry in $directory.GetFileSystemInfos())
        {
            if (($entry.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
            if ($entry -is [System.IO.DirectoryInfo]) { $stack.Push($entry); continue }
            try
            {
                [System.IO.File]::SetAttributes($entry.FullName, [System.IO.FileAttributes]::Normal)
                [System.IO.File]::Delete($entry.FullName)
            }
            catch { Write-Host ('Could not delete {0}: {1}' -f $entry.FullName, $_.Exception.Message) }
        }
    }
    for ($i = $directories.Count - 1; $i -ge 0; $i--)
    {
        try { [System.IO.Directory]::Delete($directories[$i], $false) }
        catch { Write-Host ('Could not delete {0}: {1}' -f $directories[$i], $_.Exception.Message) }
    }
}

function Get-DLWindowsPowerShellModulePath
{
    # The module path the deployment's Windows PowerShell 5.1 child gets. Started from a
    # PowerShell 7 shell, this EXE inherits PowerShell 7's PSModulePath (its own module folders
    # first), and PowerShell 7 only cleans that up for children that are powershell.exe itself.
    # Passed on, it makes 5.1 load PowerShell 7's Microsoft.PowerShell.Security, whose type data
    # clashes with 5.1's ("The member AuditToString is already present"), and the toolkit fails to
    # load (60008). The machine value is what a powershell.exe started from Explorer gets; 5.1 adds
    # the user's own folder itself.
    param ([string]$MachineValue = [System.Environment]::GetEnvironmentVariable('PSModulePath', 'Machine'))

    if ([string]::IsNullOrWhiteSpace($MachineValue))
    {
        return ((Join-Path $env:ProgramFiles 'WindowsPowerShell\Modules') + ';' + (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\Modules'))
    }
    return $MachineValue
}

function Invoke-DLSetupProcess
{
    # Runs a process in this console and returns its exit code. Not Start-Process -Wait: it also
    # waits for descendants, and the tray started for the user outlives the setup. Reading
    # Handle keeps ExitCode available after the wait.
    param ([Parameter(Mandatory)] [string]$FilePath, [string[]]$ArgumentList, [Parameter(Mandatory)] [string]$WorkingDirectory)

    $process = Start-Process -FilePath $FilePath -ArgumentList $ArgumentList -WorkingDirectory $WorkingDirectory -NoNewWindow -PassThru
    $null = $process.Handle
    $process.WaitForExit()
    return $process.ExitCode
}

function Invoke-DLSetupMain
{
    param ([hashtable]$Arguments, [object[]]$Unbound)

    if ($Unbound.Count -gt 0)
    {
        Write-Host ('Unknown argument: {0}. Accepted: -DeploymentType Install|Uninstall|Repair, -DeployMode Auto|Interactive|NonInteractive|Silent, -ReportOnly 1|0, -NoTray, -InstallAdmxLocally, -ResetOptions, -PurgeData.' -f ($Unbound -join ' '))
        return 87
    }
    $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $isSystem = $identity.IsSystem
    $selfPath = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName

    try
    {
        $consoleProcessCount = 2
        $isRedirected = $true
        try
        {
            $isRedirected = [System.Console]::IsInputRedirected -or [System.Console]::IsOutputRedirected
            Add-Type -Namespace DeadLoadSetup -Name Native -MemberDefinition (
                '[DllImport("kernel32.dll")] public static extern uint GetConsoleProcessList(uint[] list, uint count);' +
                '[DllImport("kernel32.dll")] public static extern System.IntPtr GetConsoleWindow();' +
                '[DllImport("user32.dll")] public static extern bool ShowWindow(System.IntPtr hWnd, int nCmdShow);')
            # System.UInt32[], not uint[]: Windows PowerShell 5.1 has no uint type accelerator.
            $consoleProcessCount = [int][DeadLoadSetup.Native]::GetConsoleProcessList((New-Object 'System.UInt32[]' 8), 8)
        }
        catch { Write-Host ('Console detection failed ({0}); running silently.' -f $_.Exception.Message) }
        $mode = Resolve-DLSetupDeployMode -DeployMode $Arguments.DeployMode -IsSystem $isSystem -IsRedirected $isRedirected -ConsoleProcessCount $consoleProcessCount
        $Arguments.DeployMode = $mode.DeployMode
        $argumentList = @(ConvertTo-DLSetupArgumentList @Arguments)
    }
    catch [System.ArgumentException]
    {
        Write-Host $_.Exception.Message
        return 87
    }

    $root = [System.IO.Path]::GetTempPath()
    if ($isSystem) { $root = Join-Path $env:SystemRoot 'Temp' }
    $folder = $null
    try
    {
        try { $folder = New-DLSetupFolder -Root $root }
        catch
        {
            Write-Host ('Cannot create a protected extraction folder in {0}: {1}' -f $root, $_.Exception.Message)
            return 69001
        }

        if ($mode.HideConsole)
        {
            Write-Host 'Setting up DeadLoad. Follow the prompts on screen.'
            [void][DeadLoadSetup.Native]::ShowWindow([DeadLoadSetup.Native]::GetConsoleWindow(), 0)
        }

        if (Test-DLSetupRunsFromInstall -ExePath $selfPath -ProgramFiles $env:ProgramFiles)
        {
            $copy = Join-Path $folder 'DeadLoad-Setup.exe'
            [System.IO.File]::Copy($selfPath, $copy, $false)
            Write-Host ('Running from a temporary copy so {0} can be replaced or removed.' -f $selfPath)
            return (Invoke-DLSetupProcess -FilePath $copy -ArgumentList $argumentList -WorkingDirectory $folder)
        }

        try
        {
            Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
            $stream = New-Object System.IO.MemoryStream (, [System.Convert]::FromBase64String($payloadBase64))
            $archive = New-Object System.IO.Compression.ZipArchive ($stream, [System.IO.Compression.ZipArchiveMode]::Read)
            try { [System.IO.Compression.ZipFileExtensions]::ExtractToDirectory($archive, $folder) }
            finally { $archive.Dispose(); $stream.Dispose() }
        }
        catch
        {
            Write-Host ('Cannot extract the DeadLoad package: {0}' -f $_.Exception.Message)
            return 69001
        }

        [System.Environment]::SetEnvironmentVariable('DEADLOAD_SETUP_EXE', $selfPath, 'Process')
        [System.Environment]::SetEnvironmentVariable('PSModulePath', (Get-DLWindowsPowerShellModulePath), 'Process')
        $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $deployScript = '"{0}"' -f (Join-Path $folder 'Invoke-AppDeployToolkit.ps1')
        Write-Host ('Running Invoke-AppDeployToolkit.ps1 {0}' -f ($argumentList -join ' '))
        $code = Invoke-DLSetupProcess -FilePath $powershell -ArgumentList (@('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $deployScript) + $argumentList) -WorkingDirectory $folder
        Write-Host ('Exit code {0}. Log: {1}' -f $code, (Join-Path $env:SystemRoot 'Logs\Software'))
        return $code
    }
    finally
    {
        # A cleanup failure is reported but never replaces the deployment's exit code.
        if ($folder)
        {
            try { Remove-DLSetupFolder -Path $folder }
            catch { Write-Host ('Could not remove {0}: {1}' -f $folder, $_.Exception.Message) }
        }
    }
}

$setupArguments = @{
    DeploymentType = $DeploymentType; DeployMode = $DeployMode; ReportOnly = $ReportOnly
    NoTray = [bool]$NoTray; InstallAdmxLocally = [bool]$InstallAdmxLocally; PurgeData = [bool]$PurgeData; ResetOptions = [bool]$ResetOptions
    SuppressRebootPassThru = [bool]$SuppressRebootPassThru; TerminalServerMode = [bool]$TerminalServerMode; DisableLogging = [bool]$DisableLogging
}
$exitCode = 69001
try { $exitCode = [int](Invoke-DLSetupMain -Arguments $setupArguments -Unbound @($args) | Select-Object -Last 1) }
catch { Write-Host ('Setup failed: {0}' -f $_.Exception.Message) }
exit $exitCode
