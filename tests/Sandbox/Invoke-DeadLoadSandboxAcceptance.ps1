<#
    .SYNOPSIS
        Phase 3 install acceptance (docs/OPERATIONS.md section 9) inside Windows Sandbox.

    .DESCRIPTION
        Runs as the sandbox's administrator at logon (Start-DeadLoadSandboxTest.ps1 writes the
        .wsb). It installs Chocolatey offline, seeds aged test files and legacy Get-FreeSpace
        leftovers, then installs, runs, tests as a standard user, tests AllSigned, upgrades with
        the tray running, applies package parameters, uninstalls and purges. Then the same for
        the setup EXE (DeadLoad-<version>-Setup.exe), run as a shell or RMM agent would run it:
        install with -ReportOnly 1, upgrade with the tray running, repair from the installed
        copy, an interactive repair, uninstall through the QuietUninstallString, reinstall and
        uninstall -PurgeData, and a Chocolatey install upgraded by the setup and then removed by
        Chocolatey. Along the way: the tray each install starts for the signed-in user (never
        elevated; a window only after an interactive run), the tray's --open hand-off, and the
        Start menu shortcuts ("DeadLoad" and "DeadLoad diagnostic") each install, repair and
        Maintenance run puts back, and the diagnostic EXE (D41) run by a standard user from a
        browser download, from an unsigned strict build (it must refuse) and from the Start menu.
        The deployment contract (docs/admin/DEPLOYMENT.md, D45 and D46), with both packages:
        remembered options on upgrades without arguments, a later local ReportOnly change kept,
        forced-failure installs and upgrades (test hook DEADLOAD_TEST_INSTALL_HOOK) that roll back,
        a forced 3010 passed through as the exit code with no restart, and the detection script
        (64-bit and 32-bit PowerShell) after install, upgrade, repair, failure and uninstall.
        Every uninstall (D43, D44) must end with no tray running (the standard user's tray runs
        during them and must leave when asked), the local policy templates gone, and with purge
        no profile's DeadLoad folder left; a last cycle holds a file of the install open and
        plants a junction in the standard user's DeadLoad folder (UninstallEdgeCases).
        Every check is one row in results.json; summary.txt counts them; DONE marks the end.

        It changes the machine it runs on in every way a real install does, plus a local test
        account and machine execution policy: it refuses to run anywhere but Windows Sandbox.

    .PARAMETER InputPath
        Read-only folder with the packages, chocolatey.nupkg and the standard-user script.

    .PARAMETER OutputPath
        Writable folder mapped to the host for the results.
#>
[CmdletBinding()]
param
(
    [Parameter(Mandatory)] [string]$InstallVersion,
    [Parameter(Mandatory)] [string]$UpgradeVersion,
    [string]$InputPath = 'C:\DeadLoadTest\in',
    [string]$OutputPath = 'C:\DeadLoadTest\out'
)

$ErrorActionPreference = 'Stop'
if ($env:USERNAME -ne 'WDAGUtilityAccount')
{
    throw 'This script installs software and changes machine policy: it runs only inside Windows Sandbox.'
}

New-Item -ItemType Directory -Path $OutputPath -Force | Out-Null
Start-Transcript -LiteralPath (Join-Path $OutputPath 'transcript.txt') -Force | Out-Null

$script:checks = New-Object 'System.Collections.Generic.List[object]'
$installDir = Join-Path $env:ProgramFiles 'DeadLoad'
$dataDir = Join-Path $env:ProgramData 'DeadLoad'
$choco = Join-Path $env:ProgramData 'chocolatey\bin\choco.exe'
$publicDir = 'C:\Users\Public\DeadLoadTest'

function Add-Check
{
    param ([string]$Step, [string]$Check, [bool]$Pass, [string]$Actual)
    $row = [pscustomobject]@{ Step = $Step; Check = $Check; Pass = $Pass; Actual = $Actual }
    $script:checks.Add($row)
    $mark = 'FAIL'
    if ($Pass) { $mark = 'pass' }
    Write-Host ('[{0}] {1}: {2} ({3})' -f $mark, $Step, $Check, $Actual)
}

function Invoke-Step
{
    param ([string]$Step, [scriptblock]$Body)
    Write-Host ('=== {0} ===' -f $Step)
    try { & $Body }
    catch { Add-Check -Step $Step -Check 'step completed without error' -Pass $false -Actual ('{0} at {1}' -f $_.Exception.Message, $_.InvocationInfo.PositionMessage) }
}

function Invoke-Choco
{
    param ([string]$Name, [string[]]$Arguments)
    $output = & $choco @Arguments 2>&1 | Out-String
    $exit = $LASTEXITCODE
    Set-Content -LiteralPath (Join-Path $OutputPath ('choco-{0}.log' -f $Name)) -Value $output -Encoding UTF8
    return [pscustomobject]@{ Exit = $exit; Output = $output }
}

function Set-AgedFile
{
    param ([string]$Path, [double]$AgeDays, [int]$Bytes = 4096)
    $parent = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    [IO.File]::WriteAllBytes($Path, (New-Object byte[] $Bytes))
    $stamp = (Get-Date).AddDays(-$AgeDays)
    [IO.File]::SetCreationTime($Path, $stamp); [IO.File]::SetLastWriteTime($Path, $stamp); [IO.File]::SetLastAccessTime($Path, $stamp)
}

function Set-AgedFolder
{
    param ([string]$Path, [double]$AgeDays)
    $stamp = (Get-Date).AddDays(-$AgeDays)
    [IO.Directory]::SetCreationTime($Path, $stamp); [IO.Directory]::SetLastWriteTime($Path, $stamp); [IO.Directory]::SetLastAccessTime($Path, $stamp)
}

function Get-LastRun
{
    $path = Join-Path $dataDir 'last-run.json'
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    return (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json)
}

function Wait-Task
{
    # Waits for a run of \DeadLoad\<Name> that started at or after $Since to finish.
    param ([string]$Name, [datetime]$Since, [int]$TimeoutSeconds = 900)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do
    {
        Start-Sleep -Seconds 5
        $info = Get-ScheduledTaskInfo -TaskPath '\DeadLoad\' -TaskName $Name
        $state = (Get-ScheduledTask -TaskPath '\DeadLoad\' -TaskName $Name).State
        if ($info.LastRunTime -ge $Since.AddSeconds(-2) -and [string]$state -ne 'Running') { return $info }
    } while ((Get-Date) -lt $deadline)
    throw ('{0} did not finish within {1} s.' -f $Name, $TimeoutSeconds)
}

function Wait-OnDemand
{
    param ([datetime]$Since, [int]$TimeoutSeconds = 900)
    return (Wait-Task -Name 'OnDemand' -Since $Since -TimeoutSeconds $TimeoutSeconds)
}

function Invoke-OnDemand
{
    param ([string]$Step)
    $since = Get-Date
    Start-ScheduledTask -TaskPath '\DeadLoad\' -TaskName 'OnDemand'
    $info = Wait-OnDemand -Since $since
    $last = Get-LastRun
    $events = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'DeadLoad'; StartTime = $since.AddSeconds(-2) } -ErrorAction SilentlyContinue)
    return [pscustomobject]@{ Since = $since; Info = $info; Last = $last; EventIds = @($events | ForEach-Object { $_.Id } | Sort-Object -Unique) }
}

function Get-InstalledSignatureFailures
{
    $extensions = @('.ps1', '.psm1', '.psd1', '.exe', '.dll')
    return @(Get-ChildItem -LiteralPath $installDir -Recurse -File |
        Where-Object { $extensions -contains $_.Extension.ToLowerInvariant() } |
        Where-Object { (Get-AuthenticodeSignature -FilePath $_.FullName).Status -ne 'Valid' } |
        ForEach-Object { $_.FullName.Substring($installDir.Length + 1) })
}

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class DLSandboxToken
{
    [DllImport("kernel32.dll", SetLastError = true)] private static extern IntPtr OpenProcess(uint access, bool inherit, int processId);
    [DllImport("advapi32.dll", SetLastError = true)] private static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);
    [DllImport("advapi32.dll", SetLastError = true)] private static extern bool GetTokenInformation(IntPtr token, int infoClass, out int value, int length, out int returned);
    [DllImport("kernel32.dll")] private static extern bool CloseHandle(IntPtr handle);

    // TokenElevation (20): 1 elevated. TokenElevationType (18): 1 default, 2 full, 3 limited.
    // Negative: the token could not be read.
    public static int Query(int processId, int infoClass)
    {
        IntPtr process = OpenProcess(0x1000, false, processId);
        if (process == IntPtr.Zero) { return -1; }
        IntPtr token;
        if (!OpenProcessToken(process, 0x8, out token)) { CloseHandle(process); return -2; }
        int value;
        int returned;
        bool ok = GetTokenInformation(token, infoClass, out value, 4, out returned);
        CloseHandle(token);
        CloseHandle(process);
        return ok ? value : -3;
    }
}
'@

$trayExe = Join-Path $installDir 'tray\DeadLoadTray.exe'
$shortcutPath = Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::CommonPrograms)) 'DeadLoad.lnk'
$diagnosticShortcutPath = Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::CommonPrograms)) 'DeadLoad diagnostic.lnk'
$diagnosticExe = Join-Path $installDir 'tools\DeadLoad-Diagnostic.exe'

function Get-TrayProcess
{
    # Every DeadLoadTray with its account, session, elevation and visible window.
    return @(Get-Process -Name 'DeadLoadTray' -IncludeUserName -ErrorAction SilentlyContinue | ForEach-Object {
            $_.Refresh()
            [pscustomobject]@{
                Id = $_.Id; UserName = $_.UserName; SessionId = $_.SessionId
                Elevated = [DLSandboxToken]::Query($_.Id, 20); ElevationType = [DLSandboxToken]::Query($_.Id, 18)
                Window = ($_.MainWindowHandle -ne [IntPtr]::Zero); Title = $_.MainWindowTitle
            }
        })
}

function Format-Tray
{
    param ([object[]]$Tray)
    if ($Tray.Count -eq 0) { return 'no tray process' }
    return (($Tray | ForEach-Object { 'pid {0} {1} session {2} elevated {3} type {4} window {5} "{6}"' -f $_.Id, $_.UserName, $_.SessionId, $_.Elevated, $_.ElevationType, $_.Window, $_.Title }) -join '; ')
}

function Wait-Tray
{
    # Waits until a tray runs (and, with -Window, shows its window); returns the processes.
    param ([switch]$Window, [int]$TimeoutSeconds = 30)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do
    {
        # @(): Windows PowerShell 5.1 gives a single [pscustomobject] no Count.
        $tray = @(Get-TrayProcess)
        if ($tray.Count -gt 0 -and (-not $Window -or @($tray | Where-Object { $_.Window }).Count -gt 0)) { break }
        Start-Sleep -Seconds 1
    } while ((Get-Date) -lt $deadline)
    # A window that would appear late must not be missed by a "no window" check either.
    if (-not $Window) { Start-Sleep -Seconds 3; $tray = @(Get-TrayProcess) }
    return , $tray
}

function Stop-Tray
{
    Get-Process -Name 'DeadLoadTray' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    for ($i = 0; $i -lt 20 -and @(Get-Process -Name 'DeadLoadTray' -ErrorAction SilentlyContinue).Count -gt 0; $i++) { Start-Sleep -Milliseconds 500 }
}

function Test-TrayStarted
{
    # The tray an install started: one process, the signed-in user's (the owner of the shell),
    # started by Task Scheduler rather than by the elevated installer, with the user's own token
    # (not elevated where UAC is on; Windows Sandbox runs with UAC off, where the shell itself
    # is elevated and no limited token exists), with its window only when -Window.
    param ([string]$Step, [switch]$Window, [int]$TimeoutSeconds = 30)
    $tray = @(Wait-Tray -Window:$Window -TimeoutSeconds $TimeoutSeconds)
    $shell = @(Get-Process -Name 'explorer' -IncludeUserName -ErrorAction SilentlyContinue | Select-Object -First 1)
    $user = $null
    $shellElevated = $null
    if ($shell.Count -gt 0)
    {
        $user = $shell[0].UserName
        $shellElevated = [DLSandboxToken]::Query($shell[0].Id, 20)
    }
    $lua = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' -ErrorAction SilentlyContinue).EnableLUA
    $mine = @($tray | Where-Object { $_.UserName -eq $user })
    $parent = 'none'
    $byScheduler = $false
    if ($mine.Count -eq 1)
    {
        $parentId = (Get-CimInstance -ClassName Win32_Process -Filter ('ProcessId = {0}' -f $mine[0].Id)).ParentProcessId
        $parentProcess = Get-CimInstance -ClassName Win32_Process -Filter ('ProcessId = {0}' -f $parentId)
        $parent = 'exited'
        if ($parentProcess) { $parent = '{0} {1} (pid {2})' -f $parentProcess.Name, $parentProcess.CommandLine, $parentId }
        # The Task Scheduler service's own process, whatever svchost group hosts it.
        $byScheduler = $parentId -eq (Get-CimInstance -ClassName Win32_Service -Filter "Name = 'Schedule'").ProcessId
    }
    Add-Check -Step $Step -Check 'tray started for the signed-in user, one process' -Pass ($tray.Count -eq 1 -and $mine.Count -eq 1) -Actual ('user {0}; {1}' -f $user, (Format-Tray $tray))
    $limited = $mine.Count -eq 1 -and $mine[0].ElevationType -ne 2 -and $mine[0].Elevated -eq $shellElevated -and ($lua -eq 0 -or $mine[0].Elevated -eq 0)
    Add-Check -Step $Step -Check 'tray runs with the user''s own token, started by Task Scheduler (never the installer''s)' -Pass ($limited -and $byScheduler) -Actual ('EnableLUA {0}; shell elevated {1}; {2}; parent {3}' -f $lua, $shellElevated, (Format-Tray $mine), $parent)
    if ($Window) { Add-Check -Step $Step -Check 'DeadLoad window open' -Pass ($mine.Count -eq 1 -and $mine[0].Window -and $mine[0].Title -like 'DeadLoad*') -Actual (Format-Tray $tray) }
    else { Add-Check -Step $Step -Check 'no DeadLoad window open (icon only)' -Pass ($tray.Count -gt 0 -and @($tray | Where-Object { $_.Window }).Count -eq 0) -Actual (Format-Tray $tray) }
}

function Start-UserTray
{
    # The standard user's tray in this (the only) session, as a signed-in user's would run.
    Stop-Tray
    Start-Process -FilePath $trayExe -Credential $script:userCredential -LoadUserProfile -WorkingDirectory $publicDir
    $tray = @(Wait-Tray -TimeoutSeconds 30)
    return $tray.Count
}

function Test-NoTray
{
    param ([string]$Step, [string]$Check = 'no DeadLoadTray running after the uninstall')
    $tray = @(Get-TrayProcess)
    Add-Check -Step $Step -Check $Check -Pass ($tray.Count -eq 0) -Actual (Format-Tray $tray)
}

function Get-ProfilePath
{
    param ([string]$Name)
    $sid = (Get-LocalUser -Name $Name).SID.Value
    return [string](Get-ItemProperty -LiteralPath ('HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\{0}' -f $sid)).ProfileImagePath
}

function Get-UserDataFolders
{
    # Every profile's %LOCALAPPDATA%\DeadLoad that exists.
    return @(Get-ChildItem -LiteralPath (Split-Path -Path $env:USERPROFILE -Parent) -Directory -Force -ErrorAction SilentlyContinue | ForEach-Object {
            $folder = Join-Path $_.FullName 'AppData\Local\DeadLoad'
            if (Test-Path -LiteralPath $folder) { $folder }
        })
}

function Set-UserData
{
    # What the window's review leaves for a user: analysis.json (it lists file paths).
    param ([string]$ProfilePath)
    $folder = Join-Path $ProfilePath 'AppData\Local\DeadLoad'
    New-Item -ItemType Directory -Path $folder -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $folder 'analysis.json') -Value '{"sandbox":"seed"}' -Encoding ASCII
}

function Test-TemplatesGone
{
    param ([string]$Step)
    $definitions = Join-Path $env:SystemRoot 'PolicyDefinitions'
    $left = @(Get-ChildItem -LiteralPath $definitions -Recurse -Force -File -Filter 'DeadLoad.adm*' -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
    Add-Check -Step $Step -Check 'no DeadLoad template left in PolicyDefinitions' -Pass ($left.Count -eq 0) -Actual ($left -join ', ')
}

function Read-Shortcut
{
    param ([string]$Path = $shortcutPath)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $shell = New-Object -ComObject 'WScript.Shell'
    $link = $shell.CreateShortcut($Path)
    return [pscustomobject]@{ TargetPath = $link.TargetPath; Arguments = $link.Arguments; IconLocation = $link.IconLocation; WorkingDirectory = $link.WorkingDirectory; Description = $link.Description }
}

function Test-Shortcut
{
    param ([string]$Step, [string]$Check = 'Start menu shortcut DeadLoad.lnk: tray exe --open, its icon, tray folder')
    $link = Read-Shortcut
    $ok = $null -ne $link -and $link.TargetPath -eq $trayExe -and $link.Arguments -eq '--open' -and $link.IconLocation -eq ('{0},0' -f $trayExe) -and $link.WorkingDirectory -eq (Join-Path $installDir 'tray')
    $actual = 'absent'
    if ($link) { $actual = 'target {0}; arguments {1}; icon {2}; folder {3}' -f $link.TargetPath, $link.Arguments, $link.IconLocation, $link.WorkingDirectory }
    $leftovers = @(Get-ChildItem -LiteralPath (Split-Path -Path $shortcutPath -Parent) -Filter 'DeadLoad.*.tmp.lnk' -ErrorAction SilentlyContinue).Count
    Add-Check -Step $Step -Check $Check -Pass ($ok -and $leftovers -eq 0) -Actual ('{0}; temporary files {1}' -f $actual, $leftovers)
}

function Test-DiagnosticShortcut
{
    # D41: "DeadLoad diagnostic" starts the installed diagnostic EXE (asInvoker) with no arguments.
    param ([string]$Step, [string]$Check = 'Start menu shortcut "DeadLoad diagnostic": tools\DeadLoad-Diagnostic.exe, its icon, tools folder')
    $link = Read-Shortcut -Path $diagnosticShortcutPath
    $ok = $null -ne $link -and $link.TargetPath -eq $diagnosticExe -and $link.Arguments -eq '' -and $link.IconLocation -eq ('{0},0' -f $diagnosticExe) -and $link.WorkingDirectory -eq (Join-Path $installDir 'tools') -and (Test-Path -LiteralPath $diagnosticExe)
    $actual = 'absent'
    if ($link) { $actual = 'target {0} (exists {1}); arguments "{2}"; icon {3}; folder {4}' -f $link.TargetPath, (Test-Path -LiteralPath $diagnosticExe), $link.Arguments, $link.IconLocation, $link.WorkingDirectory }
    Add-Check -Step $Step -Check $Check -Pass $ok -Actual $actual
}

function Set-WrongShortcut
{
    # A shortcut a user or another tool changed: other arguments and icon.
    param ([string]$Path = $shortcutPath)
    $shell = New-Object -ComObject 'WScript.Shell'
    $link = $shell.CreateShortcut($Path)
    $link.TargetPath = $trayExe
    $link.Arguments = ''
    $link.IconLocation = (Join-Path $env:SystemRoot 'System32\shell32.dll') + ',3'
    $link.Save()
}

function Get-ShortcutLogLine
{
    return @(Get-ChildItem -LiteralPath (Join-Path $dataDir 'logs') -Filter 'deadload-*.log' -ErrorAction SilentlyContinue |
        ForEach-Object { Get-Content -LiteralPath $_.FullName } | Where-Object { $_ -match 'Start menu shortcut' })
}

function Invoke-Maintenance
{
    # Runs \DeadLoad\Maintenance; returns its task result and the shortcut line it logged.
    $before = (Get-ShortcutLogLine).Count
    $since = Get-Date
    Start-ScheduledTask -TaskPath '\DeadLoad\' -TaskName 'Maintenance'
    $info = Wait-Task -Name 'Maintenance' -Since $since
    $lines = @(Get-ShortcutLogLine)
    return [pscustomobject]@{ Info = $info; Line = (($lines | Select-Object -Skip $before) -join ' | ') }
}

function Test-InstalledState
{
    param ([string]$Step, [string]$Version, [bool]$ExpectRunValue = $true, [bool]$TrayRunning = $false)
    foreach ($folder in 'engine', 'tray', 'policy')
    {
        Add-Check -Step $Step -Check ('{0} folder installed' -f $folder) -Pass (Test-Path -LiteralPath (Join-Path $installDir $folder)) -Actual $folder
    }
    # A tray running from the old folder keeps tray.old-<id> until the next install.
    $siblings = @(Get-ChildItem -LiteralPath $installDir -Directory | Where-Object { $_.Name -match '\.(new|old)-' } |
        Where-Object { -not ($TrayRunning -and $_.Name -match '^tray\.old-') } | ForEach-Object { $_.Name })
    Add-Check -Step $Step -Check 'no .new-/.old- folder siblings (other than a running tray''s)' -Pass ($siblings.Count -eq 0) -Actual ($siblings -join ', ')

    $unsigned = Get-InstalledSignatureFailures
    Add-Check -Step $Step -Check 'every installed script and binary has a Valid signature' -Pass ($unsigned.Count -eq 0) -Actual ('{0} not Valid: {1}' -f $unsigned.Count, (($unsigned | Select-Object -First 5) -join ', '))

    $tasks = @(Get-ScheduledTask -TaskPath '\DeadLoad\' -ErrorAction SilentlyContinue)
    $names = @($tasks | ForEach-Object { $_.TaskName } | Sort-Object)
    $system = @($tasks | Where-Object { $_.Principal.UserId -eq 'SYSTEM' -or $_.Principal.UserId -eq 'S-1-5-18' })
    Add-Check -Step $Step -Check 'three tasks in \DeadLoad\ running as SYSTEM' -Pass (($names -join ',') -eq 'Maintenance,OnDemand,PressureCheck' -and $system.Count -eq 3) -Actual ('{0}; SYSTEM {1}' -f ($names -join ','), $system.Count)

    $acl = Get-Acl -LiteralPath $dataDir
    $rules = @($acl.Access | ForEach-Object {
            '{0}={1}{2}' -f $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value, $_.FileSystemRights, $(if ($_.IsInherited) { '(inherited)' } else { '' })
        })
    $sids = @($acl.Access | ForEach-Object { $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value } | Sort-Object -Unique)
    $usersWrite = @($acl.Access | Where-Object {
            $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value -eq 'S-1-5-32-545' -and
            ($_.FileSystemRights -band [Security.AccessControl.FileSystemRights]::Write) -ne 0
        })
    $aclOk = $acl.AreAccessRulesProtected -and (($sids -join ',') -eq 'S-1-5-18,S-1-5-32-544,S-1-5-32-545') -and $usersWrite.Count -eq 0
    Add-Check -Step $Step -Check 'ProgramData\DeadLoad ACL protected: SYSTEM, Administrators full, Users read' -Pass $aclOk -Actual ('protected {0}; owner {1}; {2}' -f $acl.AreAccessRulesProtected, $acl.Owner, ($rules -join '; '))

    $source = [Diagnostics.EventLog]::SourceExists('DeadLoad')
    Add-Check -Step $Step -Check 'event source DeadLoad registered' -Pass $source -Actual $source

    $key = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\DeadLoad' -ErrorAction SilentlyContinue
    $keyVersion = $null; $keyPath = $null
    if ($key) { $keyVersion = $key.Version; $keyPath = $key.InstallPath }
    Add-Check -Step $Step -Check ('HKLM\SOFTWARE\DeadLoad Version {0} and InstallPath' -f $Version) -Pass ($keyVersion -eq $Version -and $keyPath -eq $installDir) -Actual ('Version {0}; InstallPath {1}' -f $keyVersion, $keyPath)

    $run = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' -ErrorAction SilentlyContinue).DeadLoadTray
    $expected = '"{0}"' -f (Join-Path $installDir 'tray\DeadLoadTray.exe')
    if ($ExpectRunValue) { Add-Check -Step $Step -Check 'tray Run value is the quoted exe path' -Pass ($run -eq $expected) -Actual ([string]$run) }
    else { Add-Check -Step $Step -Check 'tray Run value absent' -Pass ($null -eq $run) -Actual ([string]$run) }
}

# Deployment contract (docs/admin/DEPLOYMENT.md, ARCHITECTURE D45 and D46): the detection
# script, the remembered options, the rollback and the restart exit codes.
$detectionScript = Join-Path $InputPath 'Test-DeadLoadInstalled.ps1'
$setupRecordKey = 'HKLM:\SOFTWARE\DeadLoad\Setup'

function Test-Detection
{
    # The documented detection script, from 64-bit PowerShell and from 32-bit PowerShell as
    # Intune runs it by default. Detected: exit 0 and a line on STDOUT; else nothing on STDOUT.
    param ([string]$Step, [string]$Version, [bool]$Expected)
    foreach ($folder in 'System32', 'SysWOW64')
    {
        $exe = Join-Path $env:SystemRoot ('{0}\WindowsPowerShell\v1.0\powershell.exe' -f $folder)
        $ErrorActionPreference = 'Continue'
        $output = (& $exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $detectionScript -MinimumVersion $Version 2>$null | Out-String).Trim()
        $exit = $LASTEXITCODE
        $detected = $exit -eq 0 -and $output -ne ''
        $pass = ($detected -eq $Expected) -and ($Expected -or $output -eq '')
        Add-Check -Step $Step -Check ('detection script ({0}) says {1} for {2}' -f $folder, $(if ($Expected) { 'installed' } else { 'not installed' }), $Version) -Pass $pass -Actual ('exit {0}; "{1}"' -f $exit, $output)
    }
}

function Get-EngineVersion
{
    $manifest = Join-Path $installDir 'engine\DeadLoad\DeadLoad.psd1'
    if (-not (Test-Path -LiteralPath $manifest)) { return 'absent' }
    return [string](Import-PowerShellDataFile -LiteralPath $manifest).ModuleVersion
}

function Get-KeyText
{
    # Every value of a key as text, or 'absent'.
    param ([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return 'absent' }
    $key = Get-Item -LiteralPath $Path
    return ((@($key.GetValueNames()) | Sort-Object | ForEach-Object { '{0}={1}' -f $_, $key.GetValue($_) }) -join ';')
}

function Test-NoRestartStarted
{
    # shutdown /a cancels a pending shutdown; 1116 means none was in progress.
    param ([string]$Step)
    $ErrorActionPreference = 'Continue'
    $null = & (Join-Path $env:SystemRoot 'System32\shutdown.exe') /a 2>&1
    Add-Check -Step $Step -Check 'no restart was started (shutdown /a: none in progress)' -Pass ($LASTEXITCODE -eq 1116) -Actual ('shutdown /a exit {0}' -f $LASTEXITCODE)
}

function Test-PreviousVersionWorks
{
    # After a failed upgrade: the previous version's engine, values, tasks and folders, and an
    # OnDemand run that completes with that version.
    param ([string]$Step, [string]$Version)
    $engine = Get-EngineVersion
    $local = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\DeadLoad' -ErrorAction SilentlyContinue).Version
    Add-Check -Step $Step -Check ('engine and HKLM\SOFTWARE\DeadLoad Version are {0} again' -f $Version) -Pass ($engine -eq $Version -and $local -eq $Version) -Actual ('engine {0}; Version {1}' -f $engine, $local)
    $siblings = @(Get-ChildItem -LiteralPath $installDir -Directory | Where-Object { $_.Name -match '\.(new|old)-' } | ForEach-Object { $_.Name })
    Add-Check -Step $Step -Check 'no .new-/.old- folders left by the rollback' -Pass ($siblings.Count -eq 0) -Actual ($siblings -join ', ')
    $tasks = @(Get-ScheduledTask -TaskPath '\DeadLoad\' -ErrorAction SilentlyContinue)
    $names = @($tasks | ForEach-Object { $_.TaskName } | Sort-Object) -join ','
    $command = @($tasks | ForEach-Object { $_.Actions } | ForEach-Object { $_.Arguments } | Where-Object { $_ -notmatch [regex]::Escape($installDir) })
    Add-Check -Step $Step -Check 'three tasks in \DeadLoad\, running the installed engine' -Pass ($names -eq 'Maintenance,OnDemand,PressureCheck' -and $command.Count -eq 0) -Actual ('{0}; other paths {1}' -f $names, $command.Count)
    Add-Check -Step $Step -Check 'event source DeadLoad still registered' -Pass ([Diagnostics.EventLog]::SourceExists('DeadLoad')) -Actual ''
    $run = Invoke-OnDemand -Step $Step
    Add-Check -Step $Step -Check ('OnDemand completes with {0}: the previous version keeps working' -f $Version) -Pass ($run.Info.LastTaskResult -eq 0 -and $run.Last.Version -eq $Version) -Actual ('LastTaskResult {0}; Version {1}; Result {2}' -f $run.Info.LastTaskResult, $run.Last.Version, $run.Last.Result)
}

# --------------------------------------------------------------------------------------------
$os = Get-CimInstance -ClassName Win32_OperatingSystem
$volume = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='C:'"
Add-Check -Step 'Environment' -Check 'sandbox host' -Pass $true -Actual ('{0} build {1}; PowerShell {2}; 64-bit process {3}; C: {4:N1} GB free of {5:N1} GB' -f $os.Caption, $os.BuildNumber, $PSVersionTable.PSVersion, [Environment]::Is64BitProcess, ($volume.FreeSpace / 1GB), ($volume.Size / 1GB))

Invoke-Step -Step 'Chocolatey' -Body {
    $zip = Join-Path $env:TEMP 'chocolatey.zip'
    $unpacked = Join-Path $env:TEMP 'chocolatey-package'
    Copy-Item -LiteralPath (Join-Path $InputPath 'chocolatey.nupkg') -Destination $zip -Force
    Expand-Archive -LiteralPath $zip -DestinationPath $unpacked -Force
    $installer = Join-Path $unpacked 'tools\chocolateyInstall.ps1'
    & (Join-Path $PSHOME 'powershell.exe') -NoProfile -ExecutionPolicy Bypass -File $installer *> (Join-Path $OutputPath 'chocolatey-bootstrap.log')
    Add-Check -Step 'Chocolatey' -Check 'Chocolatey installed offline' -Pass (Test-Path -LiteralPath $choco) -Actual $choco
}

Invoke-Step -Step 'Seed' -Body {
    $temp = [IO.Path]::GetTempPath()
    for ($i = 1; $i -le 5; $i++) { Set-AgedFile -Path (Join-Path $temp ('dlseed-old-{0}.tmp' -f $i)) -AgeDays 30 }
    Set-AgedFile -Path (Join-Path $temp 'dlseed-young.tmp') -AgeDays 2
    $cer = Join-Path $env:LOCALAPPDATA 'Autodesk\CER'
    for ($i = 1; $i -le 8; $i++)
    {
        $folder = Join-Path $cer ('sig{0:00}' -f $i)
        Set-AgedFile -Path (Join-Path $folder 'report.log') -AgeDays (39 + $i)
        Set-AgedFolder -Path $folder -AgeDays (39 + $i)
    }
    $odis = Join-Path $env:LOCALAPPDATA 'Autodesk\ODIS'
    for ($i = 1; $i -le 8; $i++) { Set-AgedFile -Path (Join-Path $odis ('install-{0}.log' -f $i)) -AgeDays (99 + $i) }
    Set-AgedFile -Path (Join-Path $env:SystemRoot 'Temp\dlseed-machine-old.tmp') -AgeDays 30

    # Legacy Get-FreeSpace: the real 1.3.5.0 MSI when the run folder carries it, else a stand-in
    # folder. Plus a task that runs it (removed) and a FreeSpace-named task that does not (kept).
    $legacy = Join-Path $env:ProgramFiles 'Get-FreeSpace'
    $legacyMsi = Join-Path $InputPath 'get-freespace.msi'
    $script:legacyMsiUsed = Test-Path -LiteralPath $legacyMsi
    if ($script:legacyMsiUsed)
    {
        # As deployments commonly did: a Chocolatey package that wraps the 1.3.5.0 MSI.
        $package = Join-Path $env:TEMP 'legacy-package'
        $tools = Join-Path $package 'tools'
        New-Item -ItemType Directory -Path $tools -Force | Out-Null
        Copy-Item -LiteralPath $legacyMsi -Destination $tools
        $nuspec = '<?xml version="1.0"?><package xmlns="http://schemas.microsoft.com/packaging/2015/06/nuspec.xsd"><metadata><id>get-freespace</id><version>1.3.5</version><title>Get-FreeSpace</title><authors>Dailen</authors><description>Legacy Get-FreeSpace 1.3.5.0 MSI (sandbox test package).</description></metadata></package>'
        Set-Content -LiteralPath (Join-Path $package 'get-freespace.nuspec') -Value $nuspec -Encoding UTF8
        $install = @(
            '$toolsDir = Split-Path -Parent $MyInvocation.MyCommand.Definition'
            'Install-ChocolateyInstallPackage -PackageName ''get-freespace'' -FileType ''msi'' -SilentArgs ''/qn /norestart'' -File (Join-Path $toolsDir ''get-freespace.msi'')'
        )
        Set-Content -LiteralPath (Join-Path $tools 'chocolateyInstall.ps1') -Value $install -Encoding UTF8
        $feed = Join-Path $env:TEMP 'legacy-feed'
        New-Item -ItemType Directory -Path $feed -Force | Out-Null
        $pack = Invoke-Choco -Name 'legacy-pack' -Arguments @('pack', (Join-Path $package 'get-freespace.nuspec'), '--outputdirectory', $feed)
        $legacyInstall = Invoke-Choco -Name 'legacy-install' -Arguments @('install', 'get-freespace', '--source', $feed, '-y', '--no-progress')
        $entry = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\{DCD33BCE-C996-4E9B-9044-B77CCCB33EAD}' -ErrorAction SilentlyContinue
        $exe = Join-Path $legacy 'get-freespace.exe'
        $version = $null
        if ($entry) { $version = $entry.DisplayVersion }
        $record = Test-Path -LiteralPath (Join-Path $env:ProgramData 'chocolatey\lib\get-freespace')
        Add-Check -Step 'Seed' -Check 'legacy Get-FreeSpace 1.3.5.0 installed through its Chocolatey package' -Pass ($pack.Exit -eq 0 -and $legacyInstall.Exit -eq 0 -and $version -eq '1.3.5.0' -and (Test-Path -LiteralPath $exe) -and $record) -Actual ('pack exit {0}; install exit {1}; MSI entry version {2}; exe present {3}; choco record {4}' -f $pack.Exit, $legacyInstall.Exit, $version, (Test-Path -LiteralPath $exe), $record)
        $action = New-ScheduledTaskAction -Execute $exe -Argument '-Force -RetainDays 3 -Quiet'
    }
    else
    {
        Set-AgedFile -Path (Join-Path $legacy 'Get-FreeSpace.ps1') -AgeDays 400
        $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-File "{0}"' -f (Join-Path $legacy 'Get-FreeSpace.ps1'))
    }
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddYears(5)
    Register-ScheduledTask -TaskName 'Get-FreeSpace Cleanup' -TaskPath '\' -Action $action -Trigger $trigger -User 'SYSTEM' -Force | Out-Null
    $other = New-ScheduledTaskAction -Execute 'cmd.exe' -Argument '/c echo FreeSpace report'
    Register-ScheduledTask -TaskName 'FreeSpace Report Unrelated' -TaskPath '\' -Action $other -Trigger $trigger -User 'SYSTEM' -Force | Out-Null
    Add-Check -Step 'Seed' -Check 'aged files and legacy leftovers created' -Pass $true -Actual ('temp, CER 8, ODIS 8, Windows Temp 1, legacy MSI {0}, 2 tasks' -f $script:legacyMsiUsed)
}

Invoke-Step -Step 'Install' -Body {
    $result = Invoke-Choco -Name 'install' -Arguments @('install', 'deadload', '--source', $InputPath, '--version', $InstallVersion, '-y', '--no-progress')
    Add-Check -Step 'Install' -Check ('choco install {0} exit 0, no restart' -f $InstallVersion) -Pass ($result.Exit -eq 0 -and $result.Output -notmatch '(?i)reboot is required|restart required') -Actual ('exit {0}' -f $result.Exit)
    Test-InstalledState -Step 'Install' -Version $InstallVersion
    Test-Shortcut -Step 'Install' -Check 'Chocolatey install creates the Start menu shortcut (tray exe --open, its icon)'
    Test-DiagnosticShortcut -Step 'Install' -Check 'Chocolatey install creates the "DeadLoad diagnostic" Start menu entry'
    Test-TrayStarted -Step 'Install'
    $modeLine = @($result.Output -split "`r?`n" | Where-Object { $_ -match 'installed in .+ and ' }) -join ''
    Add-Check -Step 'Install' -Check 'last line states the mode (no /ReportOnly: cleans up on its schedule, the default)' -Pass ($modeLine -match 'cleans up on its schedule \(the default') -Actual $modeLine
    # The upgrade below starts its own tray as the standard user.
    Stop-Tray
    Add-Check -Step 'Install' -Check 'legacy folder removed' -Pass (-not (Test-Path -LiteralPath (Join-Path $env:ProgramFiles 'Get-FreeSpace'))) -Actual ''
    $legacyTask = Get-ScheduledTask -TaskPath '\' -TaskName 'Get-FreeSpace Cleanup' -ErrorAction SilentlyContinue
    $otherTask = Get-ScheduledTask -TaskPath '\' -TaskName 'FreeSpace Report Unrelated' -ErrorAction SilentlyContinue
    Add-Check -Step 'Install' -Check 'legacy task removed, unrelated FreeSpace task kept' -Pass ($null -eq $legacyTask -and $null -ne $otherTask) -Actual ('legacy present {0}; unrelated present {1}' -f ($null -ne $legacyTask), ($null -ne $otherTask))
    if ($script:legacyMsiUsed)
    {
        $entry = Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\{DCD33BCE-C996-4E9B-9044-B77CCCB33EAD}'
        Add-Check -Step 'Install' -Check 'legacy MSI uninstalled (uninstall entry gone)' -Pass (-not $entry) -Actual ('entry present {0}' -f $entry)
        $record = Test-Path -LiteralPath (Join-Path $env:ProgramData 'chocolatey\lib\get-freespace')
        $listed = @((& $choco list --limit-output) | Where-Object { $_ -like 'get-freespace|*' })
        $lines = ($result.Output -split "`r?`n" | Where-Object { $_ -match 'Legacy' }) -join '; '
        Add-Check -Step 'Install' -Check 'legacy Chocolatey record removed (choco list no longer shows it)' -Pass (-not $record -and $listed.Count -eq 0) -Actual ('lib folder {0}; listed {1}; {2}' -f $record, ($listed -join ','), $lines)
        Copy-Item -LiteralPath (Join-Path $env:TEMP 'DeadLoad-legacy-msi-uninstall.log') -Destination $OutputPath -ErrorAction SilentlyContinue
    }
}

Invoke-Step -Step 'Run' -Body {
    $run = Invoke-OnDemand -Step 'Run'
    Add-Check -Step 'Run' -Check 'OnDemand task result 0' -Pass ($run.Info.LastTaskResult -eq 0) -Actual ('LastTaskResult {0}' -f $run.Info.LastTaskResult)
    Add-Check -Step 'Run' -Check 'events 1000 and 1001 written' -Pass (($run.EventIds -contains 1000) -and ($run.EventIds -contains 1001)) -Actual ($run.EventIds -join ',')
    $resultText = 'none'
    if ($run.Last) { $resultText = '{0} {1}; version {2}; mode {3}; freed {4}' -f $run.Last.Result, $run.Last.Reason, $run.Last.Version, $run.Last.Mode, $run.Last.Totals.FreedBytes }
    Add-Check -Step 'Run' -Check 'last-run.json Success' -Pass ($null -ne $run.Last -and $run.Last.Result -eq 'Success') -Actual $resultText
    $temp = [IO.Path]::GetTempPath()
    $oldLeft = @(1..5 | Where-Object { Test-Path -LiteralPath (Join-Path $temp ('dlseed-old-{0}.tmp' -f $_)) }).Count
    Add-Check -Step 'Run' -Check 'user temp: 30-day files removed, 2-day file kept' -Pass ($oldLeft -eq 0 -and (Test-Path -LiteralPath (Join-Path $temp 'dlseed-young.tmp'))) -Actual ('old left {0}' -f $oldLeft)
    $cerLeft = @(Get-ChildItem -LiteralPath (Join-Path $env:LOCALAPPDATA 'Autodesk\CER') -Directory -ErrorAction SilentlyContinue | ForEach-Object { $_.Name } | Sort-Object)
    Add-Check -Step 'Run' -Check 'CER keeps the newest 5 of 8 old folders' -Pass (($cerLeft -join ',') -eq 'sig01,sig02,sig03,sig04,sig05') -Actual ($cerLeft -join ',')
    $odisLeft = @(Get-ChildItem -LiteralPath (Join-Path $env:LOCALAPPDATA 'Autodesk\ODIS') -File -ErrorAction SilentlyContinue).Count
    Add-Check -Step 'Run' -Check 'ODIS logs keep the newest 5 of 8 old logs' -Pass ($odisLeft -eq 5) -Actual ('{0} left' -f $odisLeft)
    Add-Check -Step 'Run' -Check 'Windows Temp 30-day file removed' -Pass (-not (Test-Path -LiteralPath (Join-Path $env:SystemRoot 'Temp\dlseed-machine-old.tmp'))) -Actual ''
    $script:firstRunId = $run.Last.RunId
}

Invoke-Step -Step 'StandardUser' -Body {
    New-Item -ItemType Directory -Path $publicDir -Force | Out-Null
    & icacls.exe $publicDir /grant '*S-1-5-32-545:(OI)(CI)M' | Out-Null
    $script:userScript = Join-Path $publicDir 'Invoke-DeadLoadSandboxStandardUser.ps1'
    Copy-Item -LiteralPath (Join-Path $InputPath 'Invoke-DeadLoadSandboxStandardUser.ps1') -Destination $script:userScript -Force

    # A throwaway local account; the password lives only in this process and this sandbox.
    $alphabet = [char[]]'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789'
    $plain = (-join (1..20 | ForEach-Object { $alphabet | Get-Random })) + '#7a'
    $secure = ConvertTo-SecureString -String $plain -AsPlainText -Force
    $plain = $null
    New-LocalUser -Name 'dltest' -Password $secure -AccountNeverExpires -PasswordNeverExpires -Description 'DeadLoad sandbox test' | Out-Null
    Add-LocalGroupMember -SID 'S-1-5-32-545' -Member 'dltest'
    $script:userCredential = New-Object Management.Automation.PSCredential ('{0}\dltest' -f $env:COMPUTERNAME), $secure

    # D39: the standard user's own temp cleanup runs while the machine is in report-only mode;
    # the setting is put back once the step ends (later steps expect the install's mode).
    $localKey = 'HKLM:\SOFTWARE\DeadLoad'
    $trayPolicyKey = 'HKLM:\SOFTWARE\Policies\DeadLoad\Tray'
    $previousReportOnly = (Get-ItemProperty -LiteralPath $localKey -ErrorAction SilentlyContinue).ReportOnly
    New-ItemProperty -LiteralPath $localKey -Name 'ReportOnly' -Value 1 -PropertyType DWord -Force | Out-Null
    try
    {
        $since = Get-Date
        $out = Join-Path $publicDir 'standard-user.json'
        $arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -OutFile "{1}"' -f $script:userScript, $out
        Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList $arguments -Credential $script:userCredential -LoadUserProfile -WorkingDirectory $publicDir -Wait -WindowStyle Hidden
        if (-not (Test-Path -LiteralPath $out)) { throw 'The standard-user script wrote no results.' }
        # Assign first: on Windows PowerShell 5.1 ConvertFrom-Json emits a JSON array as ONE object,
        # so @(... | ConvertFrom-Json) is a one-element array holding every row.
        $rows = Get-Content -LiteralPath $out -Raw | ConvertFrom-Json
        foreach ($row in $rows) { Add-Check -Step 'StandardUser' -Check $row.Check -Pass ([bool]$row.Pass) -Actual $row.Actual }
        Copy-Item -LiteralPath (Join-Path $publicDir 'tray-self-test.txt') -Destination $OutputPath -ErrorAction SilentlyContinue

        $info = Wait-OnDemand -Since $since
        $last = Get-LastRun
        Add-Check -Step 'StandardUser' -Check 'the run the standard user started completed as SYSTEM' -Pass ($info.LastTaskResult -eq 0 -and $last.RunId -ne $script:firstRunId -and $last.Result -eq 'Success') -Actual ('LastTaskResult {0}; RunId {1}; Result {2}' -f $info.LastTaskResult, $last.RunId, $last.Result)
        Add-Check -Step 'StandardUser' -Check 'that SYSTEM run was report-only and deleted nothing (machine ReportOnly = 1)' -Pass ($last.ReportOnly -eq $true -and [int64]$last.Totals.DeletedCount -eq 0 -and [int64]$last.Totals.FreedBytes -eq 0) -Actual ('ReportOnly {0}; DeletedCount {1}; FreedBytes {2}' -f $last.ReportOnly, $last.Totals.DeletedCount, $last.Totals.FreedBytes)

        # AllowCleanTemp = 0 by policy still turns the user's own cleanup off (FR-18).
        New-Item -Path $trayPolicyKey -Force | Out-Null
        New-ItemProperty -LiteralPath $trayPolicyKey -Name 'AllowCleanTemp' -Value 0 -PropertyType DWord -Force | Out-Null
        $offOut = Join-Path $publicDir 'standard-user-cleantemp-off.json'
        $arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -OutFile "{1}" -Phase CleanTempOff' -f $script:userScript, $offOut
        Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList $arguments -Credential $script:userCredential -LoadUserProfile -WorkingDirectory $publicDir -Wait -WindowStyle Hidden
        if (-not (Test-Path -LiteralPath $offOut)) { throw 'The standard-user script wrote no results for the AllowCleanTemp phase.' }
        $rows = Get-Content -LiteralPath $offOut -Raw | ConvertFrom-Json
        foreach ($row in $rows) { Add-Check -Step 'StandardUser' -Check $row.Check -Pass ([bool]$row.Pass) -Actual $row.Actual }
    }
    finally
    {
        Remove-ItemProperty -LiteralPath $trayPolicyKey -Name 'AllowCleanTemp' -ErrorAction SilentlyContinue
        if ($null -eq $previousReportOnly) { Remove-ItemProperty -LiteralPath $localKey -Name 'ReportOnly' -ErrorAction SilentlyContinue }
        else { New-ItemProperty -LiteralPath $localKey -Name 'ReportOnly' -Value $previousReportOnly -PropertyType DWord -Force | Out-Null }
    }
}

Invoke-Step -Step 'AllSigned' -Body {
    $policyKey = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\PowerShell'
    New-Item -Path $policyKey -Force | Out-Null
    New-ItemProperty -LiteralPath $policyKey -Name 'EnableScripts' -Value 1 -PropertyType DWord -Force | Out-Null
    New-ItemProperty -LiteralPath $policyKey -Name 'ExecutionPolicy' -Value 'AllSigned' -PropertyType String -Force | Out-Null
    try
    {
        $before = (Get-LastRun).RunId
        $untrusted = Invoke-OnDemand -Step 'AllSigned'
        $after = (Get-LastRun).RunId
        Add-Check -Step 'AllSigned' -Check 'publisher not trusted: the run is refused (documented prerequisite)' -Pass ($after -eq $before -and $untrusted.Info.LastTaskResult -ne 0) -Actual ('LastTaskResult {0}; new run {1}' -f $untrusted.Info.LastTaskResult, ($after -ne $before))

        $certificate = (Get-AuthenticodeSignature -FilePath (Join-Path $installDir 'engine\Start-DeadLoad.ps1')).SignerCertificate
        $store = New-Object Security.Cryptography.X509Certificates.X509Store 'TrustedPublisher', 'LocalMachine'
        $store.Open('ReadWrite'); $store.Add($certificate); $store.Close()
        $trusted = Invoke-OnDemand -Step 'AllSigned'
        Add-Check -Step 'AllSigned' -Check 'publisher trusted: OnDemand succeeds under machine policy AllSigned' -Pass ($trusted.Info.LastTaskResult -eq 0 -and $trusted.Last.RunId -ne $before -and $trusted.Last.Result -eq 'Success') -Actual ('LastTaskResult {0}; Result {1}' -f $trusted.Info.LastTaskResult, $trusted.Last.Result)
    }
    finally
    {
        Remove-Item -LiteralPath $policyKey -Recurse -Force
    }
}

Invoke-Step -Step 'ChocoFailedUpgrade' -Body {
    # D46: an upgrade that fails after every step (test hook) rolls back; choco fails the package
    # and keeps the previous one.
    $ErrorActionPreference = 'Continue'
    $env:DEADLOAD_TEST_INSTALL_HOOK = '{0}:Fail' -f $UpgradeVersion
    try { $result = Invoke-Choco -Name 'failed-upgrade' -Arguments @('upgrade', 'deadload', '--source', $InputPath, '--version', $UpgradeVersion, '-y', '--no-progress') }
    finally { $env:DEADLOAD_TEST_INSTALL_HOOK = $null }
    Add-Check -Step 'ChocoFailedUpgrade' -Check 'choco upgrade with a forced failure exits non-zero and says it rolled back' -Pass ($result.Exit -ne 0 -and $result.Output -match 'Rolled back') -Actual ('exit {0}; {1}' -f $result.Exit, (($result.Output -split "`r?`n" | Where-Object { $_ -match 'Rolled back|forced failure' }) -join ' | '))
    $listed = @((& $choco list --limit-output) | Where-Object { $_ -like 'deadload|*' })
    Add-Check -Step 'ChocoFailedUpgrade' -Check ('Chocolatey still lists deadload {0}' -f $InstallVersion) -Pass (($listed -join ',') -eq ('deadload|{0}' -f $InstallVersion)) -Actual ($listed -join ',')
    Test-PreviousVersionWorks -Step 'ChocoFailedUpgrade' -Version $InstallVersion
    Test-Detection -Step 'ChocoFailedUpgrade' -Version $InstallVersion -Expected $true
    Test-Detection -Step 'ChocoFailedUpgrade' -Version $UpgradeVersion -Expected $false
}

Invoke-Step -Step 'Upgrade' -Body {
    $tray = Join-Path $installDir 'tray\DeadLoadTray.exe'
    Start-Process -FilePath $tray -Credential $script:userCredential -LoadUserProfile -WorkingDirectory $publicDir
    Start-Sleep -Seconds 8
    $before = @(Get-Process -Name 'DeadLoadTray' -ErrorAction SilentlyContinue)
    Add-Check -Step 'Upgrade' -Check 'tray running as the standard user before upgrade' -Pass ($before.Count -eq 1) -Actual ('{0} process(es)' -f $before.Count)
    $runsBefore = @(Get-ChildItem -LiteralPath (Join-Path $dataDir 'runs') -File).Count

    $result = Invoke-Choco -Name 'upgrade' -Arguments @('upgrade', 'deadload', '--source', $InputPath, '--version', $UpgradeVersion, '-y', '--no-progress')
    Add-Check -Step 'Upgrade' -Check ('choco upgrade to {0} exit 0' -f $UpgradeVersion) -Pass ($result.Exit -eq 0) -Actual ('exit {0}' -f $result.Exit)
    $modes = ($result.Output -split "`r?`n" | Where-Object { $_ -match '^(engine|tray|policy): ' }) -join '; '
    $after = @(Get-Process -Name 'DeadLoadTray' -ErrorAction SilentlyContinue)
    $samePid = $before.Count -eq 1 -and $after.Count -eq 1 -and $before[0].Id -eq $after[0].Id
    Add-Check -Step 'Upgrade' -Check 'running tray not stopped' -Pass $samePid -Actual ('before {0}; after {1}' -f (($before | ForEach-Object { $_.Id }) -join ','), (($after | ForEach-Object { $_.Id }) -join ','))
    $aside = @(Get-ChildItem -LiteralPath (Join-Path $installDir 'tray') -File | Where-Object { $_.Name -match '\.dlold-' })
    $oldFolders = @(Get-ChildItem -LiteralPath $installDir -Directory | Where-Object { $_.Name -match '^tray\.old-' })
    $swapped = ($modes -match 'tray: Replaced' -and $oldFolders.Count -eq 1) -or ($modes -match 'tray: InPlace' -and $aside.Count -ge 1)
    Add-Check -Step 'Upgrade' -Check 'new tray installed beside the running one (old folder or *.dlold-* kept)' -Pass $swapped -Actual ('{0}; tray.old folders {1}; dlold files {2}' -f $modes, $oldFolders.Count, $aside.Count)
    Test-InstalledState -Step 'Upgrade' -Version $UpgradeVersion -TrayRunning $true
    $runsAfter = @(Get-ChildItem -LiteralPath (Join-Path $dataDir 'runs') -File).Count
    Add-Check -Step 'Upgrade' -Check 'reports kept across upgrade' -Pass ($runsAfter -ge $runsBefore -and $runsBefore -gt 0) -Actual ('runs before {0}, after {1}' -f $runsBefore, $runsAfter)
    $run = Invoke-OnDemand -Step 'Upgrade'
    Add-Check -Step 'Upgrade' -Check ('OnDemand after upgrade reports version {0}' -f $UpgradeVersion) -Pass ($run.Info.LastTaskResult -eq 0 -and $run.Last.Version -eq $UpgradeVersion) -Actual ('LastTaskResult {0}; Version {1}; Result {2}' -f $run.Info.LastTaskResult, $run.Last.Version, $run.Last.Result)
    foreach ($process in $after) { Stop-Process -Id $process.Id -Force }
}

Invoke-Step -Step 'StandardUserDiagnostic' -Body {
    # D41, after the upgrade: the upgrade build's diagnostic EXE is installed and is the one in
    # the run folder (with -NoSign a development build, beside a strict copy that must refuse).
    $folder = Join-Path $publicDir 'diagnostic'
    New-Item -ItemType Directory -Path $folder -Force | Out-Null
    foreach ($name in 'DeadLoad-Diagnostic.exe', 'DeadLoad-Diagnostic-strict.exe')
    {
        $source = Join-Path $InputPath $name
        if (Test-Path -LiteralPath $source) { Copy-Item -LiteralPath $source -Destination $folder -Force }
    }
    Copy-Item -LiteralPath (Join-Path $InputPath 'Invoke-DeadLoadSandboxStandardUser.ps1') -Destination $script:userScript -Force
    $out = Join-Path $publicDir 'standard-user-diagnostic.json'
    $arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -OutFile "{1}" -DiagnosticFolder "{2}"' -f $script:userScript, $out, $folder
    Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList $arguments -Credential $script:userCredential -LoadUserProfile -WorkingDirectory $publicDir -Wait -WindowStyle Hidden
    if (-not (Test-Path -LiteralPath $out)) { throw 'The standard-user diagnostic script wrote no results.' }
    $rows = Get-Content -LiteralPath $out -Raw | ConvertFrom-Json
    foreach ($row in $rows) { Add-Check -Step 'StandardUserDiagnostic' -Check $row.Check -Pass ([bool]$row.Pass) -Actual $row.Actual }
    Copy-Item -Path (Join-Path $publicDir 'diagnostic-*.txt') -Destination $OutputPath -ErrorAction SilentlyContinue
}

Invoke-Step -Step 'Parameters' -Body {
    $result = Invoke-Choco -Name 'parameters' -Arguments @('upgrade', 'deadload', '--source', $InputPath, '--version', $UpgradeVersion, '-y', '--force', '--no-progress', '--params', "'/NoTray /ReportOnly /InstallAdmxLocally'")
    Add-Check -Step 'Parameters' -Check 'choco upgrade --force with /NoTray /ReportOnly /InstallAdmxLocally exit 0' -Pass ($result.Exit -eq 0) -Actual ('exit {0}' -f $result.Exit)
    Test-InstalledState -Step 'Parameters' -Version $UpgradeVersion -ExpectRunValue $false
    $aside = @(Get-ChildItem -LiteralPath (Join-Path $installDir 'tray') -File | Where-Object { $_.Name -match '\.dlold-' })
    $oldFolders = @(Get-ChildItem -LiteralPath $installDir -Directory | Where-Object { $_.Name -match '\.old-' })
    Add-Check -Step 'Parameters' -Check 'leftovers of the running-tray upgrade removed by the next install' -Pass ($aside.Count -eq 0 -and $oldFolders.Count -eq 0) -Actual ('dlold files {0}; old folders {1}' -f $aside.Count, $oldFolders.Count)
    $reportOnly = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\DeadLoad' -ErrorAction SilentlyContinue).ReportOnly
    Add-Check -Step 'Parameters' -Check 'ReportOnly = 1' -Pass ($reportOnly -eq 1) -Actual ([string]$reportOnly)
    $definitions = Join-Path $env:SystemRoot 'PolicyDefinitions'
    $admx = (Test-Path -LiteralPath (Join-Path $definitions 'DeadLoad.admx')) -and (Test-Path -LiteralPath (Join-Path $definitions 'en-US\DeadLoad.adml'))
    Add-Check -Step 'Parameters' -Check 'templates in PolicyDefinitions' -Pass $admx -Actual $admx

    Set-AgedFile -Path (Join-Path $env:SystemRoot 'Temp\dlseed-reportonly.tmp') -AgeDays 30
    $run = Invoke-OnDemand -Step 'Parameters'
    $kept = Test-Path -LiteralPath (Join-Path $env:SystemRoot 'Temp\dlseed-reportonly.tmp')
    Add-Check -Step 'Parameters' -Check 'report-only run deletes nothing' -Pass ($run.Last.ReportOnly -eq $true -and $kept) -Actual ('summary ReportOnly {0}; seeded file kept {1}; Result {2}' -f $run.Last.ReportOnly, $kept, $run.Last.Result)

    $records = Join-Path $OutputPath 'programdata'
    New-Item -ItemType Directory -Path $records -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $dataDir 'last-run.json') -Destination $records
    Copy-Item -Path (Join-Path $dataDir 'logs\*') -Destination $records -ErrorAction SilentlyContinue
}

Invoke-Step -Step 'ChocoRemembered' -Body {
    # D45: the Parameters step installed with /NoTray /ReportOnly /InstallAdmxLocally; an upgrade
    # without parameters keeps NoTray and InstallAdmxLocally, and keeps a ReportOnly value changed
    # after the install (as the DeadLoad window writes it) instead of the remembered choice.
    $ErrorActionPreference = 'Continue'
    $record = Get-KeyText -Path $setupRecordKey
    Add-Check -Step 'ChocoRemembered' -Check 'options remembered: InstallAdmxLocally=1, NoTray=1, ReportOnly=1' -Pass ($record -eq 'InstallAdmxLocally=1;NoTray=1;ReportOnly=1') -Actual $record
    New-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\DeadLoad' -Name 'ReportOnly' -Value 0 -PropertyType DWord -Force | Out-Null
    $admx = Join-Path $env:SystemRoot 'PolicyDefinitions\DeadLoad.admx'
    Remove-Item -LiteralPath $admx -Force
    $result = Invoke-Choco -Name 'remembered' -Arguments @('upgrade', 'deadload', '--source', $InputPath, '--version', $UpgradeVersion, '-y', '--force', '--no-progress')
    Add-Check -Step 'ChocoRemembered' -Check 'choco upgrade --force without parameters exit 0' -Pass ($result.Exit -eq 0) -Actual ('exit {0}' -f $result.Exit)
    $run = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' -ErrorAction SilentlyContinue).DeadLoadTray
    Add-Check -Step 'ChocoRemembered' -Check 'remembered NoTray: tray Run value still absent' -Pass ($null -eq $run) -Actual ([string]$run)
    Add-Check -Step 'ChocoRemembered' -Check 'remembered InstallAdmxLocally: the removed local DeadLoad.admx is back' -Pass (Test-Path -LiteralPath $admx) -Actual $admx
    $reportOnly = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\DeadLoad').ReportOnly
    Add-Check -Step 'ChocoRemembered' -Check 'the later local ReportOnly = 0 is kept (the remembered 1 is not applied again)' -Pass ($reportOnly -eq 0) -Actual ([string]$reportOnly)
    Add-Check -Step 'ChocoRemembered' -Check 'record unchanged' -Pass ((Get-KeyText -Path $setupRecordKey) -eq $record) -Actual (Get-KeyText -Path $setupRecordKey)
    # The following steps expect the report-only mode the Parameters step set.
    New-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\DeadLoad' -Name 'ReportOnly' -Value 1 -PropertyType DWord -Force | Out-Null

    # A restart code from the install (test hook) becomes choco's exit code; nothing restarts.
    $env:DEADLOAD_TEST_INSTALL_HOOK = '{0}:3010' -f $UpgradeVersion
    try { $restart = Invoke-Choco -Name 'restart-required' -Arguments @('upgrade', 'deadload', '--source', $InputPath, '--version', $UpgradeVersion, '-y', '--force', '--no-progress') }
    finally { $env:DEADLOAD_TEST_INSTALL_HOOK = $null }
    $listed = @((& $choco list --limit-output) | Where-Object { $_ -like 'deadload|*' })
    Add-Check -Step 'ChocoRemembered' -Check 'a 3010 from the install: choco exits 3010 and keeps the package' -Pass ($restart.Exit -eq 3010 -and ($listed -join ',') -eq ('deadload|{0}' -f $UpgradeVersion)) -Actual ('exit {0}; listed {1}' -f $restart.Exit, ($listed -join ','))
    Test-NoRestartStarted -Step 'ChocoRemembered'
}

Invoke-Step -Step 'WindowSettings' -Body {
    # The DeadLoad window's Save (ENGINE-UI-CONTRACT.md section 11) as its elevated side runs:
    # this account is an administrator, so the action runs straight from this elevated shell
    # with the command line the tray builds. One request mixes valid changes with one outside
    # the window's list, one Group Policy sets, and one invalid value.
    $userAction = Join-Path $installDir 'engine\Invoke-DeadLoadUserAction.ps1'
    $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $resultFolder = Join-Path $dataDir 'settings'
    $policyKey = 'HKLM:\SOFTWARE\Policies\DeadLoad\Pressure'
    $invokeApply = {
        param ([object[]]$Changes)
        $json = ConvertTo-Json -InputObject $Changes -Compress
        $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
        $file = Join-Path $resultFolder ('apply-{0}.json' -f [guid]::NewGuid().ToString('N'))
        $arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Action ApplySettings -Changes {1} -OutputPath "{2}"' -f $userAction, $encoded, $file
        $process = Start-Process -FilePath $powershell -ArgumentList $arguments -Wait -PassThru -WindowStyle Hidden
        $document = $null
        if (Test-Path -LiteralPath $file) { $document = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json }
        return [pscustomobject]@{ Exit = $process.ExitCode; Document = $document; File = $file }
    }
    $rowOf = { param($Document, [string]$Name) @($Document.changes | Where-Object { $_.name -eq $Name })[0] }

    New-Item -Path $policyKey -Force | Out-Null
    New-ItemProperty -LiteralPath $policyKey -Name 'FloorGB' -Value 50 -PropertyType DWord -Force | Out-Null
    try
    {
        $since = Get-Date
        $run = & $invokeApply @(
            @{ name = 'General\ReportOnly'; value = '0' }
            @{ name = 'Schedule\MaintenanceTime'; value = '04:30' }
            @{ name = 'Schedule\MaintenanceDays'; value = 'Monday,Thursday' }
            @{ name = 'Categories\autocad.movebak\Enabled'; value = '1' }
            @{ name = 'Categories\autocad.movebak\Folders'; value = '{UserProfile}\CAD Backups' }
            @{ name = 'Categories\revit.collabcache\Enabled'; value = '1' }
            @{ name = 'General\MaxItemsPerRun'; value = '5' }
            @{ name = 'Pressure\FloorGB'; value = '40' }
            @{ name = 'Schedule\PressureCheckTime'; value = '25:00' }
        )
        $doc = $run.Document
        Add-Check -Step 'WindowSettings' -Check 'ApplySettings with rejected changes exits 2 (Partial) and writes its result file' -Pass ($run.Exit -eq 2 -and $null -ne $doc -and $doc.result -eq 'Partial' -and $doc.appliedCount -eq 5 -and $doc.rejectedCount -eq 4) -Actual ('exit {0}; {1}' -f $run.Exit, $(if ($doc) { '{0}: {1}' -f $doc.result, $doc.message } else { 'no result file' }))
        $applied = @($doc.changes | Where-Object { $_.status -eq 'Applied' } | ForEach-Object { $_.name }) -join ','
        Add-Check -Step 'WindowSettings' -Check 'the five valid changes applied' -Pass ($applied -eq 'General\ReportOnly,Schedule\MaintenanceTime,Schedule\MaintenanceDays,Categories\autocad.movebak\Enabled,Categories\autocad.movebak\Folders') -Actual $applied
        $collab = & $rowOf $doc 'Categories\revit.collabcache\Enabled'
        $maxItems = & $rowOf $doc 'General\MaxItemsPerRun'
        Add-Check -Step 'WindowSettings' -Check 'settings outside the window list rejected (revit.collabcache, MaxItemsPerRun)' -Pass ($collab.status -eq 'Rejected' -and $collab.error -match 'Group Policy or Set-DeadLoadSetting' -and $maxItems.status -eq 'Rejected') -Actual ('{0}; {1}' -f $collab.error, $maxItems.error)
        $floor = & $rowOf $doc 'Pressure\FloorGB'
        Add-Check -Step 'WindowSettings' -Check 'a setting Group Policy sets rejected' -Pass ($floor.status -eq 'Rejected' -and $floor.error -match 'Set by Group Policy' -and $floor.effectiveSource -eq 'Policy') -Actual $floor.error
        $invalid = & $rowOf $doc 'Schedule\PressureCheckTime'
        Add-Check -Step 'WindowSettings' -Check 'an invalid value rejected' -Pass ($invalid.status -eq 'Rejected' -and $invalid.error -match 'HH:mm') -Actual $invalid.error

        $local = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\DeadLoad' -ErrorAction SilentlyContinue
        $schedule = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\DeadLoad\Schedule' -ErrorAction SilentlyContinue
        $movebak = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\DeadLoad\Categories\autocad.movebak' -ErrorAction SilentlyContinue
        $collabKey = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\DeadLoad\Categories\revit.collabcache' -ErrorAction SilentlyContinue
        $pressure = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\DeadLoad\Pressure' -ErrorAction SilentlyContinue
        $written = $local.ReportOnly -eq 0 -and $schedule.MaintenanceTime -eq '04:30' -and $schedule.MaintenanceDays -eq 'Monday,Thursday' -and $movebak.Enabled -eq 1 -and $movebak.Folders -eq '{UserProfile}\CAD Backups'
        $notWritten = ($null -eq $collabKey -or $null -eq $collabKey.PSObject.Properties['Enabled']) -and ($null -eq $local.PSObject.Properties['MaxItemsPerRun']) -and ($null -eq $pressure -or $null -eq $pressure.PSObject.Properties['FloorGB']) -and ($null -eq $schedule.PSObject.Properties['PressureCheckTime'])
        Add-Check -Step 'WindowSettings' -Check 'registry: valid values written to HKLM\SOFTWARE\DeadLoad, rejected ones not' -Pass ($written -and $notWritten) -Actual ('ReportOnly {0}; MaintenanceTime {1}; Days {2}; movebak {3} "{4}"; rejected absent {5}' -f $local.ReportOnly, $schedule.MaintenanceTime, $schedule.MaintenanceDays, $movebak.Enabled, $movebak.Folders, $notWritten)

        $events = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'DeadLoad'; Id = 1004; StartTime = $since.AddSeconds(-2) } -ErrorAction SilentlyContinue)
        Add-Check -Step 'WindowSettings' -Check 'event 1004 once per applied change' -Pass ($events.Count -eq 5) -Actual ('{0} event(s)' -f $events.Count)

        $trigger = @((Get-ScheduledTask -TaskPath '\DeadLoad\' -TaskName 'Maintenance').Triggers)[0]
        Add-Check -Step 'WindowSettings' -Check 'Maintenance task trigger moved to 04:30 Monday and Thursday at once' -Pass ([string]$trigger.StartBoundary -match 'T04:30' -and [int]$trigger.DaysOfWeek -eq 18 -and $doc.schedule.ok -eq $true) -Actual ('StartBoundary {0}; DaysOfWeek {1}; {2}' -f $trigger.StartBoundary, $trigger.DaysOfWeek, $doc.schedule.message)

        $users = @((Get-Acl -LiteralPath $run.File).Access | Where-Object { $_.IdentityReference.Value -match 'Users$' -and $_.AccessControlType -eq 'Allow' })
        $usersWrite = @($users | Where-Object { ($_.FileSystemRights -band [Security.AccessControl.FileSystemRights]'Write, Delete, ChangePermissions, TakeOwnership') -ne 0 }).Count
        Add-Check -Step 'WindowSettings' -Check 'result file readable by Users, not writable' -Pass ($users.Count -gt 0 -and $usersWrite -eq 0) -Actual (($users | ForEach-Object { '{0}: {1}' -f $_.IdentityReference, $_.FileSystemRights }) -join '; ')

        # Resets put the machine back as the Parameters step left it (report-only, shipped
        # schedule, MOVEBAK off) for the steps that follow, and prove the reset path.
        $reset = & $invokeApply @(
            @{ name = 'General\ReportOnly'; value = '1' }
            @{ name = 'Schedule\MaintenanceTime'; reset = $true }
            @{ name = 'Schedule\MaintenanceDays'; reset = $true }
            @{ name = 'Categories\autocad.movebak\Enabled'; reset = $true }
            @{ name = 'Categories\autocad.movebak\Folders'; reset = $true }
        )
        $schedule = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\DeadLoad\Schedule' -ErrorAction SilentlyContinue
        $movebak = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\DeadLoad\Categories\autocad.movebak' -ErrorAction SilentlyContinue
        $trigger = @((Get-ScheduledTask -TaskPath '\DeadLoad\' -TaskName 'Maintenance').Triggers)[0]
        $removed = ($null -eq $schedule -or ($null -eq $schedule.PSObject.Properties['MaintenanceTime'] -and $null -eq $schedule.PSObject.Properties['MaintenanceDays'])) -and ($null -eq $movebak -or $null -eq $movebak.PSObject.Properties['Enabled'])
        Add-Check -Step 'WindowSettings' -Check 'resets remove the local values and the task returns to the default Sunday 03:00' -Pass ($reset.Exit -eq 0 -and $reset.Document.result -eq 'Success' -and $removed -and [string]$trigger.StartBoundary -match 'T03:00' -and [int]$trigger.DaysOfWeek -eq 1 -and (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\DeadLoad').ReportOnly -eq 1) -Actual ('exit {0}; {1}; StartBoundary {2}; DaysOfWeek {3}' -f $reset.Exit, $reset.Document.message, $trigger.StartBoundary, $trigger.DaysOfWeek)
        Copy-Item -LiteralPath $run.File, $reset.File -Destination $OutputPath -ErrorAction SilentlyContinue
    }
    finally
    {
        Remove-Item -LiteralPath $policyKey -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Invoke-Step -Step 'Uninstall' -Body {
    New-Item -Path 'HKLM:\SOFTWARE\Policies\DeadLoad' -Force | Out-Null
    New-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Policies\DeadLoad' -Name 'SandboxMarker' -Value 1 -PropertyType DWord -Force | Out-Null
    # Another product's templates beside DeadLoad's (copied in by the Parameters step).
    $definitions = Join-Path $env:SystemRoot 'PolicyDefinitions'
    $otherTemplates = @((Join-Path $definitions 'DLSandboxOther.admx'), (Join-Path $definitions 'en-US\DLSandboxOther.adml'))
    foreach ($path in $otherTemplates) { Set-Content -LiteralPath $path -Value '<!-- another product -->' -Encoding ASCII }
    $userFolders = @(Get-UserDataFolders)
    $running = Start-UserTray
    Add-Check -Step 'Uninstall' -Check 'the standard user''s tray runs before the uninstall' -Pass ($running -eq 1) -Actual ('{0} process(es)' -f $running)

    $result = Invoke-Choco -Name 'uninstall' -Arguments @('uninstall', 'deadload', '-y', '--no-progress')
    Add-Check -Step 'Uninstall' -Check 'choco uninstall exit 0' -Pass ($result.Exit -eq 0) -Actual ('exit {0}' -f $result.Exit)
    $trayLine = @($result.Output -split "`r?`n" | Where-Object { $_ -match '^Tray: ' }) -join ''
    Add-Check -Step 'Uninstall' -Check 'the running tray left when asked (not stopped)' -Pass ($trayLine -match '1 running; 1 exited when asked, 0 stopped, 0 still running') -Actual $trayLine
    Test-NoTray -Step 'Uninstall'
    Test-TemplatesGone -Step 'Uninstall'
    $othersKept = @($otherTemplates | Where-Object { Test-Path -LiteralPath $_ }).Count -eq 2
    Add-Check -Step 'Uninstall' -Check 'another product''s templates kept' -Pass $othersKept -Actual ''
    foreach ($path in $otherTemplates) { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
    $kept = @($userFolders | Where-Object { Test-Path -LiteralPath $_ })
    $said = $result.Output -match 'LOCALAPPDATA%\\DeadLoad kept'
    Add-Check -Step 'Uninstall' -Check 'per-user DeadLoad folders kept without PurgeData, and the output says so' -Pass ($userFolders.Count -gt 0 -and $kept.Count -eq $userFolders.Count -and $said) -Actual ('{0} of {1} kept; said {2}' -f $kept.Count, $userFolders.Count, $said)
    $tasks = @(Get-ScheduledTask -TaskPath '\DeadLoad\' -ErrorAction SilentlyContinue)
    $service = New-Object -ComObject 'Schedule.Service'; $service.Connect()
    $folderGone = $false
    try { [void]$service.GetFolder('\DeadLoad') } catch { $folderGone = $true }
    Add-Check -Step 'Uninstall' -Check 'tasks and task folder removed' -Pass ($tasks.Count -eq 0 -and $folderGone) -Actual ('tasks {0}; folder gone {1}' -f $tasks.Count, $folderGone)
    $run = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' -ErrorAction SilentlyContinue).DeadLoadTray
    Add-Check -Step 'Uninstall' -Check 'Run value absent' -Pass ($null -eq $run) -Actual ([string]$run)
    Add-Check -Step 'Uninstall' -Check 'Start menu shortcut removed' -Pass (-not (Test-Path -LiteralPath $shortcutPath)) -Actual $shortcutPath
    Add-Check -Step 'Uninstall' -Check '"DeadLoad diagnostic" Start menu entry removed' -Pass (-not (Test-Path -LiteralPath $diagnosticShortcutPath)) -Actual $diagnosticShortcutPath
    $source = [Diagnostics.EventLog]::SourceExists('DeadLoad')
    Add-Check -Step 'Uninstall' -Check 'event source removed' -Pass (-not $source) -Actual $source
    Add-Check -Step 'Uninstall' -Check 'Program Files\DeadLoad removed' -Pass (-not (Test-Path -LiteralPath $installDir)) -Actual ''
    Add-Check -Step 'Uninstall' -Check 'ProgramData\DeadLoad kept' -Pass (Test-Path -LiteralPath (Join-Path $dataDir 'last-run.json')) -Actual ''
    Add-Check -Step 'Uninstall' -Check 'policy key untouched' -Pass ((Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Policies\DeadLoad' -ErrorAction SilentlyContinue).SandboxMarker -eq 1) -Actual ''
    $key = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\DeadLoad' -ErrorAction SilentlyContinue
    $leftover = 'key absent'
    if ($key) { $leftover = 'Version {0}; InstallPath {1}; ReportOnly {2}' -f $key.Version, $key.InstallPath, $key.ReportOnly }
    Add-Check -Step 'Uninstall' -Check 'Version and InstallPath removed (ReportOnly may stay)' -Pass ($null -eq $key -or ($null -eq $key.Version -and $null -eq $key.InstallPath)) -Actual $leftover
}

Invoke-Step -Step 'ChocoUninstallDetection' -Body {
    # After the Chocolatey uninstall: the remembered options are gone and the detection rule is
    # false, though HKLM\SOFTWARE\DeadLoad (local ReportOnly) stays.
    Add-Check -Step 'ChocoUninstallDetection' -Check 'uninstall removed HKLM\SOFTWARE\DeadLoad\Setup' -Pass (-not (Test-Path -LiteralPath $setupRecordKey)) -Actual (Get-KeyText -Path $setupRecordKey)
    Test-Detection -Step 'ChocoUninstallDetection' -Version $UpgradeVersion -Expected $false
}

Invoke-Step -Step 'Purge' -Body {
    $install = Invoke-Choco -Name 'reinstall' -Arguments @('install', 'deadload', '--source', $InputPath, '--version', $UpgradeVersion, '-y', '--no-progress')
    Add-Check -Step 'Purge' -Check 'reinstall exit 0' -Pass ($install.Exit -eq 0) -Actual ('exit {0}' -f $install.Exit)
    # The tray the reinstall started stays running: the purge must close it. The signed-in
    # user's own data, and the per-user value the tray keeps in their (loaded) hive.
    Set-UserData -ProfilePath $env:USERPROFILE
    New-Item -Path 'HKCU:\SOFTWARE\DeadLoad\Tray' -Force | Out-Null
    New-ItemProperty -LiteralPath 'HKCU:\SOFTWARE\DeadLoad\Tray' -Name 'FirstRunDismissed' -Value 1 -PropertyType DWord -Force | Out-Null
    $before = @(Get-UserDataFolders)
    $result = Invoke-Choco -Name 'purge' -Arguments @('uninstall', 'deadload', '-y', '--no-progress', '--params', "'/PurgeData'")
    Add-Check -Step 'Purge' -Check 'uninstall /PurgeData exit 0' -Pass ($result.Exit -eq 0) -Actual ('exit {0}' -f $result.Exit)
    Test-NoTray -Step 'Purge'
    Add-Check -Step 'Purge' -Check 'Program Files\DeadLoad removed with the tray running before' -Pass (-not (Test-Path -LiteralPath $installDir)) -Actual ''
    $left = @(Get-UserDataFolders)
    Add-Check -Step 'Purge' -Check 'no per-user DeadLoad folder left in any profile' -Pass ($before.Count -ge 2 -and $left.Count -eq 0) -Actual ('before {0}; left {1}' -f ($before -join ', '), ($left -join ', '))
    Add-Check -Step 'Purge' -Check 'the signed-in user''s HKCU\SOFTWARE\DeadLoad removed' -Pass (-not (Test-Path -LiteralPath 'HKCU:\SOFTWARE\DeadLoad')) -Actual ''
    $names = @($result.Output -split "`r?`n" | Where-Object { $_ -match '^Per-user data of ' })
    $private = @($names | Where-Object { $_ -match [regex]::Escape($env:USERNAME) -or $_ -match 'dltest' })
    Add-Check -Step 'Purge' -Check 'per-user lines name profiles by SID only' -Pass ($names.Count -ge 2 -and $private.Count -eq 0) -Actual ($names -join ' | ')
    Add-Check -Step 'Purge' -Check 'ProgramData\DeadLoad removed' -Pass (-not (Test-Path -LiteralPath $dataDir)) -Actual ''
    Add-Check -Step 'Purge' -Check 'HKLM\SOFTWARE\DeadLoad removed' -Pass (-not (Test-Path -LiteralPath 'HKLM:\SOFTWARE\DeadLoad')) -Actual ''
    Add-Check -Step 'Purge' -Check 'policy key still untouched' -Pass (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Policies\DeadLoad') -Actual ''
}

# --------------------------------------------------------------------------------------------
# Setup EXE. Started from this (redirected) shell, it chooses the silent mode by itself.
$setupInstall = Join-Path $InputPath ('DeadLoad-{0}-Setup.exe' -f $InstallVersion)
$setupUpgrade = Join-Path $InputPath ('DeadLoad-{0}-Setup.exe' -f $UpgradeVersion)
$uninstallKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\DeadLoad'
$setupCopy = Join-Path $installDir 'setup\DeadLoad-Setup.exe'

function Invoke-Setup
{
    param ([string]$Name, [string]$FilePath, [string[]]$Arguments = @())
    # PSADT writes errors to stderr; under Stop, Windows PowerShell would turn them into a throw.
    $ErrorActionPreference = 'Continue'
    $output = & $FilePath @Arguments 2>&1 | Out-String
    $exit = $LASTEXITCODE
    Set-Content -LiteralPath (Join-Path $OutputPath ('setup-{0}.log' -f $Name)) -Value $output -Encoding UTF8
    return [pscustomobject]@{ Exit = $exit; Output = $output }
}

function Get-ExtractionFolders
{
    # Extraction folders and temporary copies left behind; the setup deletes its own.
    return @(foreach ($root in [IO.Path]::GetTempPath(), (Join-Path $env:SystemRoot 'Temp'))
        {
            Get-ChildItem -LiteralPath $root -Directory -Filter 'DeadLoad-Setup-*' -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName }
        })
}

function Test-SetupEntry
{
    param ([string]$Step, [string]$Version, [string]$Exe)
    $entry = Get-ItemProperty -LiteralPath $uninstallKey -ErrorAction SilentlyContinue
    Add-Check -Step $Step -Check 'Apps and features entry HKLM\...\Uninstall\DeadLoad present' -Pass ($null -ne $entry) -Actual ''
    if (-not $entry) { return }
    $quoted = '"{0}"' -f $setupCopy
    $expected = [ordered]@{
        DisplayName = 'DeadLoad'; DisplayVersion = $Version; Publisher = 'DeadLoad'; InstallLocation = $installDir
        DisplayIcon = (Join-Path $installDir 'tray\DeadLoadTray.exe'); URLInfoAbout = 'https://github.com/DailenG/DeadLoad'
        NoModify = '1'; NoRepair = '1'
        UninstallString = ('{0} -DeploymentType Uninstall -DeployMode Interactive' -f $quoted)
        QuietUninstallString = ('{0} -DeploymentType Uninstall -DeployMode Silent' -f $quoted)
    }
    $wrong = @(foreach ($name in $expected.Keys) { if ([string]$entry.$name -ne $expected[$name]) { '{0}={1}' -f $name, $entry.$name } })
    Add-Check -Step $Step -Check ('Apps and features values (version {0}, quoted uninstall commands, NoModify, NoRepair)' -f $Version) -Pass ($wrong.Count -eq 0) -Actual ($wrong -join '; ')
    Add-Check -Step $Step -Check 'EstimatedSize above 0 KB' -Pass ([int]$entry.EstimatedSize -gt 0) -Actual ([string]$entry.EstimatedSize)
    $wow = Test-Path -LiteralPath 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\DeadLoad'
    Add-Check -Step $Step -Check 'no entry in the 32-bit registry view' -Pass (-not $wow) -Actual ('WOW6432Node entry {0}' -f $wow)
    $same = (Test-Path -LiteralPath $setupCopy) -and ((Get-FileHash -LiteralPath $setupCopy).Hash -eq (Get-FileHash -LiteralPath $Exe).Hash)
    Add-Check -Step $Step -Check 'setup copy in Program Files\DeadLoad\setup is the EXE that ran' -Pass $same -Actual $setupCopy
}

Invoke-Step -Step 'SetupInstall' -Body {
    $signature = (Get-AuthenticodeSignature -FilePath $setupInstall).Status
    Add-Check -Step 'SetupInstall' -Check 'setup EXE has a Valid signature' -Pass ($signature -eq 'Valid') -Actual ([string]$signature)
    $bad = Invoke-Setup -Name 'bad-argument' -FilePath $setupInstall -Arguments @('-ReportOnly', '2')
    Add-Check -Step 'SetupInstall' -Check 'an invalid argument exits 87 before installing anything' -Pass ($bad.Exit -eq 87 -and -not (Test-Path -LiteralPath $installDir)) -Actual ('exit {0}' -f $bad.Exit)

    $result = Invoke-Setup -Name 'install' -FilePath $setupInstall -Arguments @('-ReportOnly', '1')
    Add-Check -Step 'SetupInstall' -Check ('setup {0} -ReportOnly 1 from a shell exits 0' -f $InstallVersion) -Pass ($result.Exit -eq 0) -Actual ('exit {0}' -f $result.Exit)
    Add-Check -Step 'SetupInstall' -Check 'a shell run chooses -DeployMode Silent' -Pass ($result.Output -match '-DeployMode Silent') -Actual (($result.Output -split "`r?`n" | Where-Object { $_ -match 'Running Invoke-AppDeployToolkit' }) -join '')
    Test-InstalledState -Step 'SetupInstall' -Version $InstallVersion
    Test-Shortcut -Step 'SetupInstall'
    Test-DiagnosticShortcut -Step 'SetupInstall'
    Test-TrayStarted -Step 'SetupInstall'
    $expected = 'DeadLoad {0} is installed and runs in report-only mode: it measures and reports, and deletes nothing (set on this computer' -f $InstallVersion
    $log = @(Get-ChildItem -LiteralPath (Join-Path $env:SystemRoot 'Logs\Software') -File -Filter 'DeadLoad*Install*' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime | Select-Object -Last 1)
    $logText = ''
    if ($log.Count -gt 0) { $logText = Get-Content -LiteralPath $log[0].FullName -Raw }
    Add-Check -Step 'SetupInstall' -Check 'silent install states report-only mode on the console and in the log' -Pass ($result.Output.Contains($expected) -and $logText.Contains($expected)) -Actual ('console {0}; log {1}' -f $result.Output.Contains($expected), $logText.Contains($expected))
    # The upgrade below starts its own tray as the standard user.
    Stop-Tray
    $reportOnly = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\DeadLoad' -ErrorAction SilentlyContinue).ReportOnly
    Add-Check -Step 'SetupInstall' -Check 'ReportOnly = 1' -Pass ($reportOnly -eq 1) -Actual ([string]$reportOnly)
    Test-SetupEntry -Step 'SetupInstall' -Version $InstallVersion -Exe $setupInstall
    $left = Get-ExtractionFolders
    Add-Check -Step 'SetupInstall' -Check 'extraction folder deleted' -Pass ($left.Count -eq 0) -Actual ($left -join ', ')
    $logs = @(Get-ChildItem -LiteralPath (Join-Path $env:SystemRoot 'Logs\Software') -File -Filter 'DeadLoad*' -ErrorAction SilentlyContinue)
    Add-Check -Step 'SetupInstall' -Check 'PSADT log in %SystemRoot%\Logs\Software' -Pass ($logs.Count -gt 0) -Actual (($logs | ForEach-Object { $_.Name }) -join ', ')
    $run = Invoke-OnDemand -Step 'SetupInstall'
    Add-Check -Step 'SetupInstall' -Check 'OnDemand runs report-only with the installed version' -Pass ($run.Info.LastTaskResult -eq 0 -and $run.Last.Version -eq $InstallVersion -and $run.Last.ReportOnly -eq $true) -Actual ('LastTaskResult {0}; Version {1}; ReportOnly {2}; Result {3}' -f $run.Info.LastTaskResult, $run.Last.Version, $run.Last.ReportOnly, $run.Last.Result)
}

Invoke-Step -Step 'SetupUpgrade' -Body {
    $tray = Join-Path $installDir 'tray\DeadLoadTray.exe'
    Start-Process -FilePath $tray -Credential $script:userCredential -LoadUserProfile -WorkingDirectory $publicDir
    Start-Sleep -Seconds 8
    $before = @(Get-Process -Name 'DeadLoadTray' -ErrorAction SilentlyContinue)
    Add-Check -Step 'SetupUpgrade' -Check 'tray running as the standard user before upgrade' -Pass ($before.Count -eq 1) -Actual ('{0} process(es)' -f $before.Count)

    $result = Invoke-Setup -Name 'upgrade' -FilePath $setupUpgrade
    Add-Check -Step 'SetupUpgrade' -Check ('setup {0} (no arguments) exits 0' -f $UpgradeVersion) -Pass ($result.Exit -eq 0) -Actual ('exit {0}' -f $result.Exit)
    $after = @(Get-Process -Name 'DeadLoadTray' -ErrorAction SilentlyContinue)
    $samePid = $before.Count -eq 1 -and $after.Count -eq 1 -and $before[0].Id -eq $after[0].Id
    Add-Check -Step 'SetupUpgrade' -Check 'silent run does not stop the running tray' -Pass $samePid -Actual ('before {0}; after {1}' -f (($before | ForEach-Object { $_.Id }) -join ','), (($after | ForEach-Object { $_.Id }) -join ','))
    Test-InstalledState -Step 'SetupUpgrade' -Version $UpgradeVersion -TrayRunning $true
    $reportOnly = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\DeadLoad' -ErrorAction SilentlyContinue).ReportOnly
    Add-Check -Step 'SetupUpgrade' -Check 'local ReportOnly left alone without -ReportOnly' -Pass ($reportOnly -eq 1) -Actual ([string]$reportOnly)
    Test-SetupEntry -Step 'SetupUpgrade' -Version $UpgradeVersion -Exe $setupUpgrade
    foreach ($process in $after) { Stop-Process -Id $process.Id -Force }

    # Repair from the installed copy: it must relaunch from a temporary copy, since it cannot
    # replace itself, and leave the identical copy in place. It puts back deleted shortcuts.
    Remove-Item -LiteralPath $shortcutPath, $diagnosticShortcutPath -Force
    $repair = Invoke-Setup -Name 'repair' -FilePath $setupCopy -Arguments @('-DeploymentType', 'Repair')
    Add-Check -Step 'SetupUpgrade' -Check 'Repair from the installed copy exits 0 through a temporary copy' -Pass ($repair.Exit -eq 0 -and $repair.Output -match 'temporary copy') -Actual ('exit {0}' -f $repair.Exit)
    Test-SetupEntry -Step 'SetupUpgrade' -Version $UpgradeVersion -Exe $setupUpgrade
    Test-Shortcut -Step 'SetupUpgrade' -Check 'silent repair recreates the deleted Start menu shortcut'
    Test-DiagnosticShortcut -Step 'SetupUpgrade' -Check 'silent repair recreates the deleted "DeadLoad diagnostic" Start menu entry'
    Test-TrayStarted -Step 'SetupUpgrade'
    Stop-Tray
    $left = Get-ExtractionFolders
    Add-Check -Step 'SetupUpgrade' -Check 'extraction folders and temporary copy deleted' -Pass ($left.Count -eq 0) -Actual ($left -join ', ')
}

Invoke-Step -Step 'Maintenance' -Body {
    # D38: the SYSTEM Maintenance run (report-only here) puts back changed or deleted shortcuts,
    # both entries.
    Set-WrongShortcut
    Set-WrongShortcut -Path $diagnosticShortcutPath
    $run = Invoke-Maintenance
    Add-Check -Step 'Maintenance' -Check 'Maintenance task result 0' -Pass ($run.Info.LastTaskResult -eq 0) -Actual ('LastTaskResult {0}' -f $run.Info.LastTaskResult)
    Test-Shortcut -Step 'Maintenance' -Check 'Maintenance repairs a shortcut with other arguments and icon'
    Test-DiagnosticShortcut -Step 'Maintenance' -Check 'Maintenance repairs a "DeadLoad diagnostic" entry with another target and icon'
    Add-Check -Step 'Maintenance' -Check 'run log: Start menu shortcut: DeadLoad Repaired; DeadLoad diagnostic Repaired' -Pass ($run.Line -match 'Start menu shortcut: DeadLoad Repaired; DeadLoad diagnostic Repaired') -Actual $run.Line
    Remove-Item -LiteralPath $shortcutPath, $diagnosticShortcutPath -Force
    $run = Invoke-Maintenance
    Test-Shortcut -Step 'Maintenance' -Check 'Maintenance recreates a deleted shortcut'
    Test-DiagnosticShortcut -Step 'Maintenance' -Check 'Maintenance recreates a deleted "DeadLoad diagnostic" entry'
    Add-Check -Step 'Maintenance' -Check 'run log: Start menu shortcut: DeadLoad Created; DeadLoad diagnostic Created' -Pass ($run.Line -match 'Start menu shortcut: DeadLoad Created; DeadLoad diagnostic Created') -Actual $run.Line
    $run = Invoke-Maintenance
    Add-Check -Step 'Maintenance' -Check 'run log: Start menu shortcut: DeadLoad Current; DeadLoad diagnostic Current (left alone)' -Pass ($run.Line -match 'Start menu shortcut: DeadLoad Current; DeadLoad diagnostic Current') -Actual $run.Line
}

Invoke-Step -Step 'SetupInteractive' -Body {
    # As a double-click after UAC runs it, answered by its arguments: Repair never asks, and
    # with no tray running there is nothing to close. The final prompt closes itself after two
    # minutes; the window must be open while it shows.
    Stop-Tray
    $log = Join-Path $OutputPath 'setup-interactive.log'
    $process = Start-Process -FilePath $setupCopy -ArgumentList '-DeploymentType Repair -DeployMode Interactive' -RedirectStandardOutput $log -WindowStyle Hidden -PassThru
    $null = $process.Handle
    Test-TrayStarted -Step 'SetupInteractive' -Window -TimeoutSeconds 300
    $exited = $process.WaitForExit(600000)
    $exit = $null
    if ($exited) { $exit = $process.ExitCode }
    Add-Check -Step 'SetupInteractive' -Check 'interactive repair exits 0' -Pass ($exited -and $exit -eq 0) -Actual ('exited {0}; exit {1}' -f $exited, $exit)
    $text = Get-Content -LiteralPath $log -Raw -ErrorAction SilentlyContinue
    Add-Check -Step 'SetupInteractive' -Check 'interactive run states the mode too' -Pass ([string]$text -match 'is installed and runs in report-only mode') -Actual (@([string]$text -split "`r?`n" | Where-Object { $_ -match 'is installed and' }) -join '')
    $left = Get-ExtractionFolders
    Add-Check -Step 'SetupInteractive' -Check 'extraction folders and temporary copy deleted after the final prompt' -Pass ($left.Count -eq 0) -Actual ($left -join ', ')
    Stop-Tray

    # The tray's --open hand-off: a second start asks the running tray to open its window.
    $first = Start-Process -FilePath $trayExe -PassThru
    $tray = @(Wait-Tray)
    Add-Check -Step 'SetupInteractive' -Check 'tray started with no argument shows no window' -Pass ($tray.Count -eq 1 -and -not $tray[0].Window) -Actual (Format-Tray $tray)
    $second = Start-Process -FilePath $trayExe -ArgumentList '--open' -PassThru
    $handedOff = $second.WaitForExit(15000)
    $tray = @(Wait-Tray -Window)
    Add-Check -Step 'SetupInteractive' -Check 'a second start with --open exits and the running tray opens its window' -Pass ($handedOff -and $tray.Count -eq 1 -and $tray[0].Id -eq $first.Id -and $tray[0].Window) -Actual ('second exited {0}; first pid {1}; {2}' -f $handedOff, $first.Id, (Format-Tray $tray))
    Stop-Tray
}

Invoke-Step -Step 'SetupQuietUninstall' -Body {
    $quiet = [string](Get-ItemProperty -LiteralPath $uninstallKey -ErrorAction Stop).QuietUninstallString
    $running = Start-UserTray
    Add-Check -Step 'SetupQuietUninstall' -Check 'the standard user''s tray runs before the uninstall' -Pass ($running -eq 1) -Actual ('{0} process(es)' -f $running)
    $log = Join-Path $OutputPath 'setup-quiet-uninstall.log'
    # As an RMM tool runs it: the registry string through cmd.exe.
    $process = Start-Process -FilePath $env:ComSpec -ArgumentList ('/d /s /c "{0}"' -f $quiet) -RedirectStandardOutput $log -NoNewWindow -Wait -PassThru
    $output = Get-Content -LiteralPath $log -Raw
    Add-Check -Step 'SetupQuietUninstall' -Check 'QuietUninstallString exits 0 through a temporary copy' -Pass ($process.ExitCode -eq 0 -and $output -match 'temporary copy') -Actual ('exit {0}; {1}' -f $process.ExitCode, $quiet)
    $pending = @((Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -ErrorAction SilentlyContinue).PendingFileRenameOperations | Where-Object { $_ -match 'DeadLoad-Setup-[0-9a-f]{32}\.dlold' })
    Add-Check -Step 'SetupQuietUninstall' -Check 'the running setup copy is moved aside and queued for deletion at restart' -Pass ($pending.Count -ge 1) -Actual ($pending -join ', ')
    Add-Check -Step 'SetupQuietUninstall' -Check 'Apps and features entry removed' -Pass (-not (Test-Path -LiteralPath $uninstallKey)) -Actual ''
    Test-NoTray -Step 'SetupQuietUninstall' -Check 'the standard user''s tray exited during the uninstall'
    $tasks = @(Get-ScheduledTask -TaskPath '\DeadLoad\' -ErrorAction SilentlyContinue)
    Add-Check -Step 'SetupQuietUninstall' -Check 'tasks removed' -Pass ($tasks.Count -eq 0) -Actual ('{0} task(s)' -f $tasks.Count)
    $remaining = @()
    if (Test-Path -LiteralPath $installDir) { $remaining = @(Get-ChildItem -LiteralPath $installDir -Recurse -Force | ForEach-Object { $_.FullName }) }
    Add-Check -Step 'SetupQuietUninstall' -Check 'Program Files\DeadLoad removed, the running setup copy included' -Pass (-not (Test-Path -LiteralPath $installDir)) -Actual ($remaining -join ', ')
    $run = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' -ErrorAction SilentlyContinue).DeadLoadTray
    Add-Check -Step 'SetupQuietUninstall' -Check 'Run value absent' -Pass ($null -eq $run) -Actual ([string]$run)
    Add-Check -Step 'SetupQuietUninstall' -Check 'Start menu shortcut removed' -Pass (-not (Test-Path -LiteralPath $shortcutPath)) -Actual $shortcutPath
    Add-Check -Step 'SetupQuietUninstall' -Check '"DeadLoad diagnostic" Start menu entry removed' -Pass (-not (Test-Path -LiteralPath $diagnosticShortcutPath)) -Actual $diagnosticShortcutPath
    $source = [Diagnostics.EventLog]::SourceExists('DeadLoad')
    Add-Check -Step 'SetupQuietUninstall' -Check 'event source removed' -Pass (-not $source) -Actual $source
    Add-Check -Step 'SetupQuietUninstall' -Check 'ProgramData\DeadLoad kept' -Pass (Test-Path -LiteralPath (Join-Path $dataDir 'last-run.json')) -Actual ''
    $key = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\DeadLoad' -ErrorAction SilentlyContinue
    $kept = $null -ne $key -and $null -eq $key.Version -and $null -eq $key.InstallPath -and $key.ReportOnly -eq 1
    Add-Check -Step 'SetupQuietUninstall' -Check 'Version and InstallPath removed, local ReportOnly kept' -Pass $kept -Actual $(if ($key) { 'Version {0}; InstallPath {1}; ReportOnly {2}' -f $key.Version, $key.InstallPath, $key.ReportOnly } else { 'key absent' })
    $left = Get-ExtractionFolders
    Add-Check -Step 'SetupQuietUninstall' -Check 'extraction folders and temporary copy deleted' -Pass ($left.Count -eq 0) -Actual ($left -join ', ')
}

Invoke-Step -Step 'SetupPurge' -Body {
    $install = Invoke-Setup -Name 'reinstall' -FilePath $setupUpgrade -Arguments @('-ReportOnly', '0', '-InstallAdmxLocally')
    Add-Check -Step 'SetupPurge' -Check 'reinstall with -ReportOnly 0 -InstallAdmxLocally exits 0' -Pass ($install.Exit -eq 0) -Actual ('exit {0}' -f $install.Exit)
    $modeLine = @($install.Output -split "`r?`n" | Where-Object { $_ -match 'is installed and' }) -join ''
    Add-Check -Step 'SetupPurge' -Check 'silent install with -ReportOnly 0 states that DeadLoad cleans up on its schedule' -Pass ($modeLine -match 'is installed and cleans up on its schedule') -Actual $modeLine
    $definitions = Join-Path $env:SystemRoot 'PolicyDefinitions'
    $admx = (Test-Path -LiteralPath (Join-Path $definitions 'DeadLoad.admx')) -and (Test-Path -LiteralPath (Join-Path $definitions 'en-US\DeadLoad.adml'))
    Add-Check -Step 'SetupPurge' -Check '-InstallAdmxLocally put the templates in PolicyDefinitions' -Pass $admx -Actual $admx
    # The tray the reinstall started keeps running; both users have per-user data.
    Set-UserData -ProfilePath $env:USERPROFILE
    Set-UserData -ProfilePath (Get-ProfilePath -Name 'dltest')
    $userFolders = @(Get-UserDataFolders)
    $names = @((Get-Item -LiteralPath 'HKLM:\SOFTWARE\DeadLoad' -ErrorAction SilentlyContinue).GetValueNames())
    Add-Check -Step 'SetupPurge' -Check '-ReportOnly 0 removed the local ReportOnly value' -Pass ($names -notcontains 'ReportOnly') -Actual ($names -join ',')
    $result = Invoke-Setup -Name 'purge' -FilePath $setupCopy -Arguments @('-DeploymentType', 'Uninstall', '-PurgeData')
    Add-Check -Step 'SetupPurge' -Check 'installed copy -DeploymentType Uninstall -PurgeData exits 0' -Pass ($result.Exit -eq 0) -Actual ('exit {0}' -f $result.Exit)
    Add-Check -Step 'SetupPurge' -Check 'ProgramData\DeadLoad removed' -Pass (-not (Test-Path -LiteralPath $dataDir)) -Actual ''
    Add-Check -Step 'SetupPurge' -Check 'HKLM\SOFTWARE\DeadLoad removed' -Pass (-not (Test-Path -LiteralPath 'HKLM:\SOFTWARE\DeadLoad')) -Actual ''
    Add-Check -Step 'SetupPurge' -Check 'Program Files\DeadLoad and the Apps and features entry removed' -Pass (-not (Test-Path -LiteralPath $installDir) -and -not (Test-Path -LiteralPath $uninstallKey)) -Actual ''
    Test-NoTray -Step 'SetupPurge'
    Test-TemplatesGone -Step 'SetupPurge'
    $left = @(Get-UserDataFolders)
    Add-Check -Step 'SetupPurge' -Check 'no per-user DeadLoad folder left in any profile' -Pass ($userFolders.Count -ge 2 -and $left.Count -eq 0) -Actual ('before {0}; left {1}' -f ($userFolders -join ', '), ($left -join ', '))
    Add-Check -Step 'SetupPurge' -Check 'policy key still untouched' -Pass (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Policies\DeadLoad') -Actual ''
}

Invoke-Step -Step 'Coexist' -Body {
    $chocoInstall = Invoke-Choco -Name 'coexist-install' -Arguments @('install', 'deadload', '--source', $InputPath, '--version', $InstallVersion, '-y', '--no-progress')
    Add-Check -Step 'Coexist' -Check ('choco install {0} exit 0' -f $InstallVersion) -Pass ($chocoInstall.Exit -eq 0) -Actual ('exit {0}' -f $chocoInstall.Exit)
    Add-Check -Step 'Coexist' -Check 'Chocolatey writes no Apps and features entry' -Pass (-not (Test-Path -LiteralPath $uninstallKey)) -Actual ''
    Test-Shortcut -Step 'Coexist' -Check 'Chocolatey install creates the Start menu shortcut'
    Test-DiagnosticShortcut -Step 'Coexist' -Check 'Chocolatey install creates the "DeadLoad diagnostic" Start menu entry'
    $setup = Invoke-Setup -Name 'coexist-setup' -FilePath $setupUpgrade
    Add-Check -Step 'Coexist' -Check ('setup {0} over the Chocolatey install exits 0' -f $UpgradeVersion) -Pass ($setup.Exit -eq 0) -Actual ('exit {0}' -f $setup.Exit)
    Test-InstalledState -Step 'Coexist' -Version $UpgradeVersion
    Test-SetupEntry -Step 'Coexist' -Version $UpgradeVersion -Exe $setupUpgrade
    Stop-Tray
    $remove = Invoke-Choco -Name 'coexist-uninstall' -Arguments @('uninstall', 'deadload', '-y', '--no-progress')
    Add-Check -Step 'Coexist' -Check 'choco uninstall exit 0' -Pass ($remove.Exit -eq 0) -Actual ('exit {0}' -f $remove.Exit)
    Add-Check -Step 'Coexist' -Check 'choco uninstall also removes the setup''s entry and copy' -Pass (-not (Test-Path -LiteralPath $uninstallKey) -and -not (Test-Path -LiteralPath $installDir)) -Actual ''
    Add-Check -Step 'Coexist' -Check 'choco uninstall removes the Start menu shortcut' -Pass (-not (Test-Path -LiteralPath $shortcutPath)) -Actual $shortcutPath
    Add-Check -Step 'Coexist' -Check 'choco uninstall removes the "DeadLoad diagnostic" Start menu entry' -Pass (-not (Test-Path -LiteralPath $diagnosticShortcutPath)) -Actual $diagnosticShortcutPath
}

# Setup EXE deployment contract, on a computer without DeadLoad (Coexist removed it).
Invoke-Step -Step 'SetupFailedFirstInstall' -Body {
    # D46: a first install that fails after every step removes what it added and exits 60001.
    $env:DEADLOAD_TEST_INSTALL_HOOK = '{0}:Fail' -f $InstallVersion
    try { $result = Invoke-Setup -Name 'failed-first-install' -FilePath $setupInstall -Arguments @('-NoTray', '-InstallAdmxLocally') }
    finally { $env:DEADLOAD_TEST_INSTALL_HOOK = $null }
    Add-Check -Step 'SetupFailedFirstInstall' -Check 'a forced failure exits 60001' -Pass ($result.Exit -eq 60001) -Actual ('exit {0}' -f $result.Exit)
    $tasks = @(Get-ScheduledTask -TaskPath '\DeadLoad\' -ErrorAction SilentlyContinue)
    $version = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\DeadLoad' -ErrorAction SilentlyContinue).Version
    $run = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' -ErrorAction SilentlyContinue).DeadLoadTray
    $left = @(
        if (Test-Path -LiteralPath $installDir) { 'Program Files\DeadLoad' }
        if (Test-Path -LiteralPath $uninstallKey) { 'Apps and features entry' }
        if ($tasks.Count -gt 0) { '{0} task(s)' -f $tasks.Count }
        if ($version) { 'Version ' + $version }
        if (Test-Path -LiteralPath $setupRecordKey) { 'remembered options' }
        if ($run) { 'tray Run value' }
        if (Test-Path -LiteralPath $shortcutPath) { 'DeadLoad.lnk' }
        if (Test-Path -LiteralPath $diagnosticShortcutPath) { 'DeadLoad diagnostic.lnk' }
        if ([Diagnostics.EventLog]::SourceExists('DeadLoad')) { 'event source' }
    )
    Add-Check -Step 'SetupFailedFirstInstall' -Check 'nothing of the failed install is left' -Pass ($left.Count -eq 0) -Actual ($left -join ', ')
    Test-Detection -Step 'SetupFailedFirstInstall' -Version $InstallVersion -Expected $false
}

Invoke-Step -Step 'SetupRemembered' -Body {
    # As an uninstall that met a file in use leaves it: a delete at the next restart, in place
    # under the install folder. The install cancels it and keeps every other queued operation.
    $sessionManager = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager'
    # A missing value reads as $null; empty strings (the delete targets) must stay.
    $pendingBefore = @((Get-Item -LiteralPath $sessionManager).GetValue('PendingFileRenameOperations') | Where-Object { $null -ne $_ })
    $queued = '\??\{0}' -f (Join-Path $installDir 'engine\Start-DeadLoad.ps1')
    New-ItemProperty -LiteralPath $sessionManager -Name 'PendingFileRenameOperations' -Value ([string[]]($pendingBefore + @($queued, ''))) -PropertyType MultiString -Force | Out-Null
    $result = Invoke-Setup -Name 'remembered-install' -FilePath $setupInstall -Arguments @('-NoTray', '-InstallAdmxLocally')
    Add-Check -Step 'SetupRemembered' -Check ('setup {0} -NoTray -InstallAdmxLocally exits 0' -f $InstallVersion) -Pass ($result.Exit -eq 0) -Actual ('exit {0}' -f $result.Exit)
    $pendingAfter = @((Get-Item -LiteralPath $sessionManager).GetValue('PendingFileRenameOperations') | Where-Object { $null -ne $_ })
    Add-Check -Step 'SetupRemembered' -Check 'the delete queued under the install folder is cancelled, every other queued operation kept' -Pass (($pendingAfter -join '|') -eq ($pendingBefore -join '|')) -Actual ('before {0} entries, after {1}; {2}' -f $pendingBefore.Count, $pendingAfter.Count, (($result.Output -split "`r?`n" | Where-Object { $_ -match 'next restart' }) -join ''))
    $record = Get-KeyText -Path $setupRecordKey
    Add-Check -Step 'SetupRemembered' -Check 'remembered: InstallAdmxLocally=1, NoTray=1, no ReportOnly (not chosen)' -Pass ($record -eq 'InstallAdmxLocally=1;NoTray=1') -Actual $record
    # Wait-Tray hands back its list as one object, which @() would wrap: count the processes.
    Start-Sleep -Seconds 10
    $tray = @(Get-TrayProcess)
    Add-Check -Step 'SetupRemembered' -Check '-NoTray: no tray started' -Pass ($tray.Count -eq 0) -Actual (Format-Tray $tray)
    Test-Detection -Step 'SetupRemembered' -Version $InstallVersion -Expected $true
    Test-Detection -Step 'SetupRemembered' -Version $UpgradeVersion -Expected $false
}

Invoke-Step -Step 'SetupFailedUpgrade' -Body {
    # D46: an upgrade that fails after every step leaves the previous version working, with its
    # Apps and features entry, setup copy, shortcuts and remembered options.
    $record = Get-KeyText -Path $setupRecordKey
    $entry = Get-KeyText -Path $uninstallKey
    $env:DEADLOAD_TEST_INSTALL_HOOK = '{0}:Fail' -f $UpgradeVersion
    try { $result = Invoke-Setup -Name 'failed-upgrade' -FilePath $setupUpgrade }
    finally { $env:DEADLOAD_TEST_INSTALL_HOOK = $null }
    Add-Check -Step 'SetupFailedUpgrade' -Check 'a forced failure exits 60001' -Pass ($result.Exit -eq 60001) -Actual ('exit {0}' -f $result.Exit)
    Test-PreviousVersionWorks -Step 'SetupFailedUpgrade' -Version $InstallVersion
    Add-Check -Step 'SetupFailedUpgrade' -Check 'Apps and features entry as before the upgrade' -Pass ((Get-KeyText -Path $uninstallKey) -eq $entry) -Actual (Get-KeyText -Path $uninstallKey)
    Test-SetupEntry -Step 'SetupFailedUpgrade' -Version $InstallVersion -Exe $setupInstall
    Add-Check -Step 'SetupFailedUpgrade' -Check 'remembered options as before' -Pass ((Get-KeyText -Path $setupRecordKey) -eq $record) -Actual (Get-KeyText -Path $setupRecordKey)
    $run = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' -ErrorAction SilentlyContinue).DeadLoadTray
    Add-Check -Step 'SetupFailedUpgrade' -Check 'tray Run value still absent' -Pass ($null -eq $run) -Actual ([string]$run)
    Test-Shortcut -Step 'SetupFailedUpgrade' -Check 'Start menu shortcut kept'
    Test-DiagnosticShortcut -Step 'SetupFailedUpgrade' -Check '"DeadLoad diagnostic" Start menu entry kept'
    Test-Detection -Step 'SetupFailedUpgrade' -Version $InstallVersion -Expected $true
    Test-Detection -Step 'SetupFailedUpgrade' -Version $UpgradeVersion -Expected $false
}

Invoke-Step -Step 'SetupRememberedUpgrade' -Body {
    # D45: an upgrade without arguments keeps -NoTray and -InstallAdmxLocally.
    $admx = Join-Path $env:SystemRoot 'PolicyDefinitions\DeadLoad.admx'
    Remove-Item -LiteralPath $admx -Force -ErrorAction SilentlyContinue
    $result = Invoke-Setup -Name 'remembered-upgrade' -FilePath $setupUpgrade
    Add-Check -Step 'SetupRememberedUpgrade' -Check ('setup {0} without arguments exits 0' -f $UpgradeVersion) -Pass ($result.Exit -eq 0) -Actual ('exit {0}' -f $result.Exit)
    $run = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' -ErrorAction SilentlyContinue).DeadLoadTray
    Add-Check -Step 'SetupRememberedUpgrade' -Check 'remembered NoTray: tray Run value still absent' -Pass ($null -eq $run) -Actual ([string]$run)
    # Wait-Tray hands back its list as one object, which @() would wrap: count the processes.
    Start-Sleep -Seconds 10
    $tray = @(Get-TrayProcess)
    Add-Check -Step 'SetupRememberedUpgrade' -Check 'remembered NoTray: no tray started' -Pass ($tray.Count -eq 0) -Actual (Format-Tray $tray)
    Add-Check -Step 'SetupRememberedUpgrade' -Check 'remembered InstallAdmxLocally: the removed local DeadLoad.admx is back' -Pass (Test-Path -LiteralPath $admx) -Actual $admx
    Add-Check -Step 'SetupRememberedUpgrade' -Check 'log names the remembered options' -Pass ($result.Output -match 'NoTray: True, remembered' -and $result.Output -match 'InstallAdmxLocally: True, remembered') -Actual (($result.Output -split "`r?`n" | Where-Object { $_ -match 'remembered' }) -join ' | ')
    Test-SetupEntry -Step 'SetupRememberedUpgrade' -Version $UpgradeVersion -Exe $setupUpgrade
    Add-Check -Step 'SetupRememberedUpgrade' -Check ('engine {0}' -f $UpgradeVersion) -Pass ((Get-EngineVersion) -eq $UpgradeVersion) -Actual (Get-EngineVersion)
    Test-Detection -Step 'SetupRememberedUpgrade' -Version $UpgradeVersion -Expected $true
}

Invoke-Step -Step 'SetupRestartRequired' -Body {
    # A 3010 from the install (test hook) is the setup's exit code, from the installed copy too;
    # nothing restarts. The repair keeps the remembered options.
    $env:DEADLOAD_TEST_INSTALL_HOOK = '{0}:3010' -f $UpgradeVersion
    try { $result = Invoke-Setup -Name 'restart-required' -FilePath $setupCopy -Arguments @('-DeploymentType', 'Repair') }
    finally { $env:DEADLOAD_TEST_INSTALL_HOOK = $null }
    Add-Check -Step 'SetupRestartRequired' -Check 'repair with a 3010 from the install exits 3010' -Pass ($result.Exit -eq 3010) -Actual ('exit {0}' -f $result.Exit)
    Add-Check -Step 'SetupRestartRequired' -Check 'the last line asks for a restart when convenient' -Pass ($result.Output -match 'Restart the computer when convenient') -Actual (($result.Output -split "`r?`n" | Where-Object { $_ -match 'is installed and' }) -join '')
    Test-NoRestartStarted -Step 'SetupRestartRequired'
    $run = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' -ErrorAction SilentlyContinue).DeadLoadTray
    Add-Check -Step 'SetupRestartRequired' -Check 'repair keeps the remembered NoTray' -Pass ($null -eq $run) -Actual ([string]$run)
    Test-Detection -Step 'SetupRestartRequired' -Version $UpgradeVersion -Expected $true
}

Invoke-Step -Step 'SetupResetOptions' -Body {
    $result = Invoke-Setup -Name 'reset-options' -FilePath $setupCopy -Arguments @('-DeploymentType', 'Repair', '-ResetOptions')
    Add-Check -Step 'SetupResetOptions' -Check 'repair -ResetOptions exits 0' -Pass ($result.Exit -eq 0) -Actual ('exit {0}' -f $result.Exit)
    $record = Get-KeyText -Path $setupRecordKey
    Add-Check -Step 'SetupResetOptions' -Check 'remembered options reset: InstallAdmxLocally=0, NoTray=0' -Pass ($record -eq 'InstallAdmxLocally=0;NoTray=0') -Actual $record
    $run = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' -ErrorAction SilentlyContinue).DeadLoadTray
    Add-Check -Step 'SetupResetOptions' -Check 'tray Run value back' -Pass ($run -eq ('"{0}"' -f $trayExe)) -Actual ([string]$run)
    Test-TrayStarted -Step 'SetupResetOptions'
    Stop-Tray
}

Invoke-Step -Step 'SetupUninstallDetection' -Body {
    $quiet = [string](Get-ItemProperty -LiteralPath $uninstallKey -ErrorAction Stop).QuietUninstallString
    $process = Start-Process -FilePath $env:ComSpec -ArgumentList ('/d /s /c "{0}"' -f $quiet) -NoNewWindow -Wait -PassThru
    Add-Check -Step 'SetupUninstallDetection' -Check 'QuietUninstallString exits 0' -Pass ($process.ExitCode -eq 0) -Actual ('exit {0}' -f $process.ExitCode)
    Add-Check -Step 'SetupUninstallDetection' -Check 'uninstall removed HKLM\SOFTWARE\DeadLoad\Setup and the Apps and features entry' -Pass (-not (Test-Path -LiteralPath $setupRecordKey) -and -not (Test-Path -LiteralPath $uninstallKey)) -Actual ('record {0}; entry {1}' -f (Get-KeyText -Path $setupRecordKey), (Get-KeyText -Path $uninstallKey))
    Test-Detection -Step 'SetupUninstallDetection' -Version $UpgradeVersion -Expected $false
}

Invoke-Step -Step 'UninstallEdgeCases' -Body {
    # D43 and D44 together: a file of the install held open (it cannot be deleted or moved), a
    # junction planted in the standard user's DeadLoad folder, the tray running, purge.
    $install = Invoke-Choco -Name 'edge-install' -Arguments @('install', 'deadload', '--source', $InputPath, '--version', $UpgradeVersion, '-y', '--no-progress')
    Add-Check -Step 'UninstallEdgeCases' -Check 'choco install exit 0' -Pass ($install.Exit -eq 0) -Actual ('exit {0}' -f $install.Exit)
    $running = Start-UserTray
    $dltest = Get-ProfilePath -Name 'dltest'
    $userRoot = Join-Path $dltest 'AppData\Local\DeadLoad'
    Set-UserData -ProfilePath $dltest
    Set-UserData -ProfilePath $env:USERPROFILE
    $canary = Join-Path $publicDir 'canary'
    New-Item -ItemType Directory -Path $canary -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $canary 'keep.txt') -Value 'must survive' -Encoding ASCII
    New-Item -ItemType Directory -Path (Join-Path $userRoot 'logs') -Force | Out-Null
    $link = Join-Path $userRoot 'logs\link'
    New-Item -ItemType Junction -Path $link -Value $canary | Out-Null
    # The user's tray may still write its own tray-state.json: compare what is there, not sizes.
    $userBefore = @(Get-ChildItem -LiteralPath $userRoot -Recurse -Force -File -Attributes !ReparsePoint -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
    $held = Join-Path $installDir 'tools\Measure-AutodeskFootprint.ps1'
    $stream = [IO.File]::Open($held, 'Open', 'Read', 'Read')
    try
    {
        $result = Invoke-Choco -Name 'edge-purge' -Arguments @('uninstall', 'deadload', '-y', '--no-progress', '--params', "'/PurgeData'")
    }
    finally { $stream.Dispose() }
    Add-Check -Step 'UninstallEdgeCases' -Check 'uninstall /PurgeData with a file in use exits 0' -Pass ($result.Exit -eq 0) -Actual ('exit {0}' -f $result.Exit)
    Add-Check -Step 'UninstallEdgeCases' -Check 'the standard user''s tray ran before the uninstall' -Pass ($running -eq 1) -Actual ('{0} process(es)' -f $running)
    Test-NoTray -Step 'UninstallEdgeCases'
    $left = @(Get-ChildItem -LiteralPath $installDir -Recurse -Force -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
    Add-Check -Step 'UninstallEdgeCases' -Check 'only the file in use is left in Program Files\DeadLoad' -Pass (($left -join ',') -eq $held) -Actual ($left -join ', ')
    # Entries are \??\<path>, which newer Windows prefixes with *1.
    $pending = @((Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -ErrorAction SilentlyContinue).PendingFileRenameOperations | ForEach-Object { [string]$_ -replace '^\*\d+', '' })
    $queued = ($pending -contains ('\??\' + $held)) -and ($pending -contains ('\??\' + $installDir))
    Add-Check -Step 'UninstallEdgeCases' -Check 'the file in use and the folder are queued for deletion at restart' -Pass $queued -Actual (@($pending | Where-Object { $_ -match 'DeadLoad' }) -join ', ')
    $entryPoints = @('engine\DeadLoad\DeadLoad.psd1', 'engine\Start-DeadLoad.ps1', 'engine\Invoke-DeadLoadUserAction.ps1') | Where-Object { Test-Path -LiteralPath (Join-Path $installDir $_) }
    Add-Check -Step 'UninstallEdgeCases' -Check 'no engine entry point left' -Pass (@($entryPoints).Count -eq 0) -Actual (@($entryPoints) -join ', ')
    $tasks = @(Get-ScheduledTask -TaskPath '\DeadLoad\' -ErrorAction SilentlyContinue)
    $run = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' -ErrorAction SilentlyContinue).DeadLoadTray
    Add-Check -Step 'UninstallEdgeCases' -Check 'tasks and Run value removed all the same' -Pass ($tasks.Count -eq 0 -and $null -eq $run) -Actual ('tasks {0}; Run {1}' -f $tasks.Count, $run)
    Add-Check -Step 'UninstallEdgeCases' -Check 'the output says what waits for the restart' -Pass ($result.Output -match 'files in use stay until the next restart') -Actual ''
    $refused = @($result.Output -split "`r?`n" | Where-Object { $_ -match '^Per-user data of .*folder Refused' })
    Add-Check -Step 'UninstallEdgeCases' -Check 'the profile with a planted junction is refused' -Pass ($refused.Count -eq 1) -Actual ($refused -join ' | ')
    $deleted = @($userBefore | Where-Object { -not (Test-Path -LiteralPath $_) })
    Add-Check -Step 'UninstallEdgeCases' -Check 'that profile''s DeadLoad folder is untouched' -Pass ($userBefore.Count -ge 1 -and $deleted.Count -eq 0 -and (Test-Path -LiteralPath $link)) -Actual ('{0} file(s) before; deleted: {1}' -f $userBefore.Count, ($deleted -join ', '))
    Add-Check -Step 'UninstallEdgeCases' -Check 'the junction''s target is untouched' -Pass ((Get-Content -LiteralPath (Join-Path $canary 'keep.txt') -Raw).Trim() -eq 'must survive') -Actual ''
    Add-Check -Step 'UninstallEdgeCases' -Check 'the other profile''s DeadLoad folder removed' -Pass (-not (Test-Path -LiteralPath (Join-Path $env:LOCALAPPDATA 'DeadLoad'))) -Actual ''

    # Leave the sandbox as a restart would: the junction itself (never its target), then the rest.
    [IO.Directory]::Delete($link, $false)
    foreach ($path in @(Get-ChildItem -LiteralPath $userRoot -Recurse -Force -File | ForEach-Object { $_.FullName })) { Remove-Item -LiteralPath $path -Force }
    if (Test-Path -LiteralPath $installDir) { Remove-Item -LiteralPath $held -Force -ErrorAction SilentlyContinue }
}

$psadtLogs = Join-Path $OutputPath 'psadt-logs'
New-Item -ItemType Directory -Path $psadtLogs -Force | Out-Null
Copy-Item -Path (Join-Path $env:SystemRoot 'Logs\Software\DeadLoad*') -Destination $psadtLogs -ErrorAction SilentlyContinue

Copy-Item -LiteralPath (Join-Path $env:ProgramData 'chocolatey\logs\chocolatey.log') -Destination $OutputPath -ErrorAction SilentlyContinue
$script:checks | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $OutputPath 'results.json') -Encoding UTF8
$failed = @($script:checks | Where-Object { -not $_.Pass })
$summary = @('DeadLoad sandbox acceptance: {0} checks, {1} passed, {2} failed' -f $script:checks.Count, ($script:checks.Count - $failed.Count), $failed.Count)
foreach ($row in $failed) { $summary += ('FAIL {0}: {1} ({2})' -f $row.Step, $row.Check, $row.Actual) }
Set-Content -LiteralPath (Join-Path $OutputPath 'summary.txt') -Value $summary -Encoding UTF8
Stop-Transcript | Out-Null
Set-Content -LiteralPath (Join-Path $OutputPath 'DONE') -Value (Get-Date).ToString('o') -Encoding ASCII
