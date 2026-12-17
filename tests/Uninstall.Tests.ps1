#Requires -Version 5.1
# Issue 22, ARCHITECTURE D43 and D44: what the uninstall leaves behind. Local policy templates
# (only DeadLoad's own copies go), the install folder with a file in use (no half-removed
# engine), running trays (asked to exit, stopped only when they do not), and with PurgeData each
# profile's %LOCALAPPDATA%\DeadLoad and the tray's per-user values (reparse points refused).
# Everything runs against %TEMP% sandboxes, an HKCU test key and processes the tests start.

BeforeAll {
    $script:RepoRoot = Split-Path -Path $PSScriptRoot -Parent
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    Import-Module (Join-Path $script:RepoRoot 'packaging\shared\DeadLoad.Install.psm1') -Force
    # The per-user purge acts through the engine's SafeTree, as the uninstall does after
    # importing the installed engine.
    . (Join-Path $script:RepoRoot 'src\engine\DeadLoad\Private\NativeFileSystem.ps1')
    # The tray's own trigger, compiled from the source the tray builds.
    if (-not ('DeadLoad.Tray.InstallWatch' -as [type])) { Add-Type -Path (Join-Path $script:RepoRoot 'src\tray\InstallWatch.cs') }

    function script:New-DLFakeProcess
    {
        # A running image named DeadLoadTray.exe: a copy of cmd.exe waiting on its hidden console.
        param ([Parameter(Mandatory)] [string]$Path)

        [void][System.IO.Directory]::CreateDirectory((Split-Path -Path $Path -Parent))
        [System.IO.File]::Copy($env:ComSpec, $Path, $true)
        $process = Start-Process -FilePath $Path -ArgumentList '/d /k' -WindowStyle Hidden -PassThru
        Start-Sleep -Milliseconds 500
        return $process
    }

    function script:Stop-DLFakeProcess
    {
        param ([object[]]$Process)
        foreach ($item in @($Process))
        {
            if ($null -eq $item) { continue }
            Stop-Process -Id $item.Id -Force -ErrorAction SilentlyContinue
            [void]$item.WaitForExit(5000)
        }
    }

    function script:New-DLUserDataFiles
    {
        # What a user's %LOCALAPPDATA%\DeadLoad holds after the tray and their own runs used it.
        param ([Parameter(Mandatory)] [string]$Root)

        foreach ($relative in 'analysis.json', 'last-cleanup.json', 'configuration.json', 'last-user-action.json', 'tray-state.json', 'runs\20261217T120000Z-0a1b2c3d.json', 'logs\deadload-20261217.log')
        {
            New-DLTestFile -Path (Join-Path $Root $relative) -Bytes 64 | Out-Null
        }
    }
}

Describe 'Local policy templates on uninstall' {

    BeforeEach {
        $script:Sandbox = New-DLSandbox
        $script:Package = Join-Path $script:Sandbox.Root 'install\policy'
        $script:Store = Join-Path $script:Sandbox.Root 'PolicyDefinitions'
        [System.IO.File]::WriteAllText((New-DLTestFile -Path (Join-Path $script:Package 'DeadLoad.admx') -Bytes 0).FullName, 'admx v2')
        [System.IO.File]::WriteAllText((New-DLTestFile -Path (Join-Path $script:Package 'en-US\DeadLoad.adml') -Bytes 0).FullName, 'adml v2')
        # Windows' own templates and another vendor's, in the same folders.
        foreach ($relative in 'WindowsUpdate.admx', 'en-US\WindowsUpdate.adml', 'OtherVendor.admx', 'en-US\OtherVendor.adml', 'de-DE\WindowsUpdate.adml')
        {
            New-DLTestFile -Path (Join-Path $script:Store $relative) -Bytes 32 | Out-Null
        }
        $script:TestKey = 'HKCU:\Software\DeadLoadTest-{0}' -f [guid]::NewGuid().ToString('N')
    }
    AfterEach {
        if (Test-Path -LiteralPath $script:TestKey) { Remove-Item -LiteralPath $script:TestKey -Recurse -Force }
        Remove-DLSandbox -Sandbox $script:Sandbox
    }

    It 'removes the copies the package installed and nothing else' {
        $written = @(Install-DLAdmx -Source $script:Package -Destination $script:Store -Confirm:$false)
        $others = Get-DLTreeState -Path $script:Store
        $others = $others -split "`n" | Where-Object { $_ -notmatch 'DeadLoad\.adm' }

        $rows = @(Remove-DLAdmx -Source $script:Package -Destination $script:Store -Confirm:$false)
        ($rows | ForEach-Object { $_.Result }) -join ',' | Should -Be 'Removed,Removed'
        foreach ($path in $written) { [System.IO.File]::Exists($path) | Should -BeFalse }
        # Every other file and every language folder is exactly as it was.
        (Get-DLTreeState -Path $script:Store) -split "`n" | Should -Be $others
    }

    It 'keeps an ADMX an administrator replaced, and then the language files too' {
        [void](Install-DLAdmx -Source $script:Package -Destination $script:Store -Confirm:$false)
        [System.IO.File]::WriteAllText((Join-Path $script:Store 'DeadLoad.admx'), 'admx v9 from the administrator')

        $rows = @(Remove-DLAdmx -Source $script:Package -Destination $script:Store -Confirm:$false)
        ($rows | ForEach-Object { '{0}={1}' -f (Split-Path -Path $_.Path -Leaf), $_.Result }) -join ',' | Should -Be 'DeadLoad.admx=Kept,DeadLoad.adml=Kept'
        [System.IO.File]::ReadAllText((Join-Path $script:Store 'DeadLoad.admx')) | Should -Be 'admx v9 from the administrator'
        [System.IO.File]::ReadAllText((Join-Path $script:Store 'en-US\DeadLoad.adml')) | Should -Be 'adml v2'
    }

    It 'keeps a language file that is not DeadLoad''s copy while removing the ADMX' {
        [void](Install-DLAdmx -Source $script:Package -Destination $script:Store -Confirm:$false)
        New-DLTestFile -Path (Join-Path $script:Store 'fr-FR\DeadLoad.adml') -Bytes 40 | Out-Null

        $rows = @(Remove-DLAdmx -Source $script:Package -Destination $script:Store -Confirm:$false)
        @($rows | Where-Object { $_.Result -eq 'Removed' }).Count | Should -Be 2
        [System.IO.File]::Exists((Join-Path $script:Store 'fr-FR\DeadLoad.adml')) | Should -BeTrue
    }

    It 'removes an older copy an earlier install recorded, after an upgrade that did not copy them again' {
        $written = @(Install-DLAdmx -Source $script:Package -Destination $script:Store -Confirm:$false)
        Add-DLAdmxRecord -File $written -Destination $script:Store -Path $script:TestKey -Confirm:$false
        # The upgrade ships changed templates and was run without /InstallAdmxLocally.
        [System.IO.File]::WriteAllText((Join-Path $script:Package 'DeadLoad.admx'), 'admx v3')
        [System.IO.File]::WriteAllText((Join-Path $script:Package 'en-US\DeadLoad.adml'), 'adml v3')
        $record = @((Get-Item -LiteralPath $script:TestKey).GetValue('PolicyTemplates'))
        $record.Count | Should -Be 2

        $rows = @(Remove-DLAdmx -Source $script:Package -Destination $script:Store -Record $record -Confirm:$false)
        ($rows | ForEach-Object { $_.Result }) -join ',' | Should -Be 'Removed,Removed'
        $rows = @(Remove-DLAdmx -Source $script:Package -Destination $script:Store -Confirm:$false)
        $rows.Count | Should -Be 0
    }

    It 'adds to the record instead of replacing it' {
        $written = @(Install-DLAdmx -Source $script:Package -Destination $script:Store -Confirm:$false)
        Add-DLAdmxRecord -File $written -Destination $script:Store -Path $script:TestKey -Confirm:$false
        [System.IO.File]::WriteAllText((Join-Path $script:Package 'DeadLoad.admx'), 'admx v3')
        $written = @(Install-DLAdmx -Source $script:Package -Destination $script:Store -Confirm:$false)
        Add-DLAdmxRecord -File $written -Destination $script:Store -Path $script:TestKey -Confirm:$false
        Add-DLAdmxRecord -File $written -Destination $script:Store -Path $script:TestKey -Confirm:$false

        $record = @((Get-Item -LiteralPath $script:TestKey).GetValue('PolicyTemplates'))
        $record.Count | Should -Be 3
        @($record | Where-Object { $_ -match '^[0-9A-F]{64} DeadLoad\.admx$' }).Count | Should -Be 2
    }

    It 'uninstall drops the record with Version and InstallPath' {
        Set-DLLocalRegistry -Path $script:TestKey -Version '0.3.0' -InstallPath 'C:\X' -Confirm:$false
        $written = @(Install-DLAdmx -Source $script:Package -Destination $script:Store -Confirm:$false)
        Add-DLAdmxRecord -File $written -Destination $script:Store -Path $script:TestKey -Confirm:$false
        Remove-DLLocalRegistry -Path $script:TestKey -Confirm:$false | Should -Be 'Removed'
    }
}

Describe 'Install folder with a file in use' {

    BeforeEach {
        $script:Sandbox = New-DLSandbox
        $script:Install = Join-Path $script:Sandbox.Root 'Program Files\DeadLoad'
        $script:Aside = Join-Path $script:Sandbox.Root 'Temp'
        [void][System.IO.Directory]::CreateDirectory($script:Aside)
        foreach ($relative in 'engine\DeadLoad\DeadLoad.psd1', 'engine\DeadLoad\DeadLoad.psm1', 'engine\DeadLoad\Private\A.ps1', 'engine\Start-DeadLoad.ps1', 'engine\Invoke-DeadLoadUserAction.ps1', 'policy\DeadLoad.admx', 'tools\Measure-AutodeskFootprint.ps1')
        {
            New-DLTestFile -Path (Join-Path $script:Install $relative) -Bytes 16 | Out-Null
        }
        $script:Queued = New-Object 'System.Collections.Generic.List[string]'
        Mock -ModuleName DeadLoad.Install Register-DLDeleteAtRestart { $script:Queued.Add($Path) }
        $script:Running = $null
        $script:Held = $null
    }
    AfterEach {
        if ($script:Held) { $script:Held.Dispose() }
        Stop-DLFakeProcess -Process $script:Running
        Remove-DLSandbox -Sandbox $script:Sandbox
    }

    It 'removes the whole folder when nothing is in use' {
        $result = Remove-DLInstallTree -Path $script:Install -AsideFolder $script:Aside -Confirm:$false
        $result.Result | Should -Be 'Removed'
        [System.IO.Directory]::Exists($script:Install) | Should -BeFalse
        $script:Queued.Count | Should -Be 0
    }

    It 'moves a running image aside for the restart and removes the folder' {
        $script:Running = New-DLFakeProcess -Path (Join-Path $script:Install 'tray\DeadLoadTray.exe')

        $result = Remove-DLInstallTree -Path $script:Install -AsideFolder $script:Aside -Confirm:$false
        $result.Result | Should -Be 'MovedForRestart'
        [System.IO.Directory]::Exists($script:Install) | Should -BeFalse
        $aside = @([System.IO.Directory]::GetFiles($script:Aside))
        $aside.Count | Should -Be 1
        $aside[0] | Should -Match '\\DeadLoad-[0-9a-f]{32}\.dlold$'
        @($script:Queued) | Should -Be @($aside[0])
    }

    It 'leaves no startable engine when a file cannot even be moved: only it waits for the restart' {
        $locked = Join-Path $script:Install 'engine\DeadLoad\Private\A.ps1'
        $script:Held = [System.IO.File]::Open($locked, 'Open', 'Read', 'Read')

        $result = Remove-DLInstallTree -Path $script:Install -AsideFolder $script:Aside -Confirm:$false
        $result.Result | Should -Be 'PendingRestart'
        $left = @(Get-ChildItem -LiteralPath $script:Install -Recurse -Force -File | ForEach-Object { $_.FullName })
        $left | Should -Be @($locked)
        # The file first, then the folders it keeps, deepest first: the restart deletes them in order.
        $expected = @($locked, (Join-Path $script:Install 'engine\DeadLoad\Private'), (Join-Path $script:Install 'engine\DeadLoad'), (Join-Path $script:Install 'engine'), $script:Install)
        @($script:Queued) | Should -Be $expected
        @($result.Pending) | Should -Be $expected
        [System.IO.Directory]::GetFiles($script:Aside).Count | Should -Be 0
    }

    It 'deletes the engine''s entry points even when the file in use comes first' {
        # Held without delete sharing, the module itself cannot be removed; the scripts that
        # start the engine and its manifest are gone all the same.
        $locked = Join-Path $script:Install 'engine\DeadLoad\DeadLoad.psm1'
        $script:Held = [System.IO.File]::Open($locked, 'Open', 'Read', 'Read')

        [void](Remove-DLInstallTree -Path $script:Install -AsideFolder $script:Aside -Confirm:$false)
        foreach ($relative in 'engine\DeadLoad\DeadLoad.psd1', 'engine\Start-DeadLoad.ps1', 'engine\Invoke-DeadLoadUserAction.ps1')
        {
            [System.IO.File]::Exists((Join-Path $script:Install $relative)) | Should -BeFalse
        }
    }

    It 'refuses the whole folder when it holds a junction, deleting nothing' {
        New-DLTestFile -Path (Join-Path $script:Sandbox.Canary 'keep.txt') -Bytes 3 | Out-Null
        New-DLJunction -Link (Join-Path $script:Install 'tools\link') -Target $script:Sandbox.Canary
        $before = Get-DLTreeState -Path $script:Install
        $canary = Get-DLTreeState -Path $script:Sandbox.Canary

        { Remove-DLInstallTree -Path $script:Install -AsideFolder $script:Aside -Confirm:$false } | Should -Throw '*reparse point*'
        Get-DLTreeState -Path $script:Install | Should -Be $before
        Get-DLTreeState -Path $script:Sandbox.Canary | Should -Be $canary
    }
}

Describe 'Tray exit on uninstall' {

    BeforeEach {
        $script:Sandbox = New-DLSandbox
        $script:Install = Join-Path $script:Sandbox.Root 'Program Files\DeadLoad'
        $script:Manifest = [DeadLoad.Tray.InstallWatch]::EngineManifest($script:Install)
        New-DLTestFile -Path $script:Manifest -Bytes 4 | Out-Null
        $script:Watch = $null
        $script:Fakes = @()
    }
    AfterEach {
        if ($script:Watch) { $script:Watch.Dispose() }
        Stop-DLFakeProcess -Process $script:Fakes
        Remove-DLSandbox -Sandbox $script:Sandbox
    }

    It 'a tray in this session sees the request the uninstall sends' {
        $session = (Get-Process -Id $PID).SessionId
        $script:Watch = New-Object DeadLoad.Tray.InstallWatch ($script:Install, [DeadLoad.Tray.InstallWatch]::ExitEventName)
        $script:Watch.ExitRequested | Should -BeFalse

        $rows = @(Send-DLTrayExitRequest -SessionId $session, $session)
        $rows.Count | Should -Be 1
        $rows[0].Result | Should -Be 'Signaled'
        $script:Watch.ExitRequested | Should -BeTrue
    }

    It 'reports a session without a tray' {
        $rows = @(Send-DLTrayExitRequest -SessionId (Get-Process -Id $PID).SessionId -EventName ('DeadLoadTray.Exit.Test-{0}' -f [guid]::NewGuid().ToString('N')))
        $rows[0].Result | Should -Be 'NoEvent'
    }

    It 'leaves only once the engine stays missing, and an engine back in place cancels it' {
        $script:Watch = New-Object DeadLoad.Tray.InstallWatch ($script:Install, ('Local\DeadLoadTray.Exit.Test-{0}' -f [guid]::NewGuid().ToString('N')))
        $now = [DateTime]::UtcNow
        $later = $now + [DeadLoad.Tray.InstallWatch]::ConfirmAfter
        $script:Watch.Armed | Should -BeTrue
        $script:Watch.InstallGone($now) | Should -BeFalse

        # An upgrade swaps the engine folder: missing for a moment, then back.
        [System.IO.File]::Delete($script:Manifest)
        $script:Watch.InstallGone($now) | Should -BeFalse
        $script:Watch.Confirming | Should -BeTrue
        New-DLTestFile -Path $script:Manifest -Bytes 4 | Out-Null
        $script:Watch.InstallGone($later) | Should -BeFalse
        $script:Watch.Confirming | Should -BeFalse

        # An uninstall: still missing at the confirming check.
        [System.IO.File]::Delete($script:Manifest)
        $script:Watch.InstallGone($now) | Should -BeFalse
        $script:Watch.InstallGone($now.AddMilliseconds(500)) | Should -BeFalse
        $script:Watch.InstallGone($later) | Should -BeTrue
    }

    It 'never leaves for a missing engine when it started without one (a development build)' {
        [System.IO.File]::Delete($script:Manifest)
        $script:Watch = New-Object DeadLoad.Tray.InstallWatch ($script:Install, ('Local\DeadLoadTray.Exit.Test-{0}' -f [guid]::NewGuid().ToString('N')))
        $now = [DateTime]::UtcNow
        $script:Watch.Armed | Should -BeFalse
        $script:Watch.InstallGone($now) | Should -BeFalse
        $script:Watch.InstallGone($now.AddMinutes(5)) | Should -BeFalse
    }

    It 'stops a tray of this install that does not leave when asked, and never one from elsewhere' {
        $ours = New-DLFakeProcess -Path (Join-Path $script:Install 'tray\DeadLoadTray.exe')
        $other = New-DLFakeProcess -Path (Join-Path $script:Sandbox.Root 'build\tray\DeadLoadTray.exe')
        $script:Fakes = @($ours, $other)
        Mock -ModuleName DeadLoad.Install Get-DLTrayProcess { @(Get-Process -Id ($script:Fakes | ForEach-Object { $_.Id })) }

        $result = Stop-DLTray -InstallPath $script:Install -GraceSeconds 1 -Confirm:$false
        $result.Running | Should -Be 2
        $result.Exited | Should -Be 0
        $result.Stopped | Should -Be 1
        $result.Remaining | Should -Be 1
        $ours.WaitForExit(5000) | Should -BeTrue
        $other.HasExited | Should -BeFalse
    }

    It 'counts a tray that leaves when asked as exited, not stopped' {
        $ours = New-DLFakeProcess -Path (Join-Path $script:Install 'tray\DeadLoadTray.exe')
        $script:Fakes = @($ours)
        Mock -ModuleName DeadLoad.Install Get-DLTrayProcess { @(Get-Process -Id $script:Fakes[0].Id) }
        # The request reaches it; it ends by itself while the uninstall waits.
        Mock -ModuleName DeadLoad.Install Send-DLTrayExitRequest {
            Stop-Process -Id $script:Fakes[0].Id -Force
            [pscustomobject]@{ SessionId = $SessionId[0]; Result = 'Signaled' }
        }

        $result = Stop-DLTray -InstallPath $script:Install -GraceSeconds 5 -Confirm:$false
        $result.Exited | Should -Be 1
        $result.Stopped | Should -Be 0
        $result.Remaining | Should -Be 0
    }
}

Describe 'Per-user data with PurgeData' {

    BeforeEach {
        $script:Sandbox = New-DLSandbox
        $script:Profiles = @(
            [pscustomobject]@{ Sid = $script:Sandbox.AliceSid; Path = $script:Sandbox.Alice }
            [pscustomobject]@{ Sid = $script:Sandbox.BobSid; Path = $script:Sandbox.Bob }
        )
        foreach ($entry in $script:Profiles)
        {
            New-DLUserDataFiles -Root (Join-Path $entry.Path 'AppData\Local\DeadLoad')
            New-DLTestFile -Path (Join-Path $entry.Path 'Documents\drawing.dwg') -Bytes 32 | Out-Null
            New-DLTestFile -Path (Join-Path $entry.Path 'AppData\Local\Temp\keep.tmp') -Bytes 32 | Out-Null
        }
        New-DLTestFile -Path (Join-Path $script:Sandbox.Canary 'keep.txt') -Bytes 8 | Out-Null
        $script:Held = $null
    }
    AfterEach {
        if ($script:Held) { $script:Held.Dispose() }
        Remove-DLSandbox -Sandbox $script:Sandbox
    }

    It 'removes every profile''s DeadLoad folder and nothing else in the profile' {
        $rest = @{}
        foreach ($entry in $script:Profiles)
        {
            $rest[$entry.Sid] = (Get-DLTreeState -Path $entry.Path) -split "`n" | Where-Object { $_ -notmatch '\\AppData\\Local\\DeadLoad' }
        }

        $rows = @(Remove-DLUserData -UserProfile $script:Profiles -Confirm:$false)
        ($rows | ForEach-Object { '{0}={1}' -f $_.Sid, $_.Folder }) | Should -Be @(('{0}=Removed' -f $script:Sandbox.AliceSid), ('{0}=Removed' -f $script:Sandbox.BobSid))
        foreach ($entry in $script:Profiles)
        {
            [System.IO.Directory]::Exists((Join-Path $entry.Path 'AppData\Local\DeadLoad')) | Should -BeFalse
            (Get-DLTreeState -Path $entry.Path) -split "`n" | Should -Be $rest[$entry.Sid]
        }
    }

    It 'refuses a profile where <Name>, deleting nothing there or outside' -ForEach @(
        @{ Name = 'a folder inside DeadLoad is a junction'; Plant = {
                param ($Sandbox)
                New-DLJunction -Link (Join-Path $Sandbox.Bob 'AppData\Local\DeadLoad\logs\link') -Target $Sandbox.Canary
                return $Sandbox.Bob
            }
        }
        @{ Name = 'the DeadLoad folder is a junction'; Plant = {
                param ($Sandbox)
                $real = Join-Path $Sandbox.Bob 'AppData\Local\DeadLoad'
                $moved = Join-Path $Sandbox.Canary 'DeadLoad'
                [System.IO.Directory]::Move($real, $moved)
                New-DLJunction -Link $real -Target $moved
                return $Sandbox.Bob
            }
        }
        @{ Name = 'AppData\Local is a junction'; Plant = {
                param ($Sandbox)
                $real = Join-Path $Sandbox.Bob 'AppData\Local'
                $moved = Join-Path $Sandbox.Canary 'Local'
                [System.IO.Directory]::Move($real, $moved)
                New-DLJunction -Link $real -Target $moved
                return $Sandbox.Bob
            }
        }
        @{ Name = 'the profile folder is a junction'; Plant = {
                param ($Sandbox)
                $moved = Join-Path $Sandbox.Canary 'bob'
                [System.IO.Directory]::Move($Sandbox.Bob, $moved)
                New-DLJunction -Link $Sandbox.Bob -Target $moved
                return $Sandbox.Bob
            }
        }
    ) {
        $bobPath = & $Plant $script:Sandbox
        $canary = Get-DLTreeState -Path $script:Sandbox.Canary
        $bob = Get-DLTreeState -Path $bobPath

        $rows = @(Remove-DLUserData -UserProfile $script:Profiles -Confirm:$false)
        $rows[0].Folder | Should -Be 'Removed'
        $rows[1].Folder | Should -Be 'Refused'
        $rows[1].Reason | Should -Match 'reparse point'
        Get-DLTreeState -Path $script:Sandbox.Canary | Should -Be $canary
        Get-DLTreeState -Path $bobPath | Should -Be $bob
    }

    It 'skips a file the signed-in user has open, removes the rest and says so' {
        $root = Join-Path $script:Sandbox.Alice 'AppData\Local\DeadLoad'
        $open = Join-Path $root 'logs\deadload-20261217.log'
        $script:Held = [System.IO.File]::Open($open, 'Open', 'ReadWrite', 'ReadWrite')

        $result = Remove-DLUserDataFolder -ProfilePath $script:Sandbox.Alice -Confirm:$false
        $result.Result | Should -Be 'Partial'
        $result.Reason | Should -Match '1 file'
        @(Get-ChildItem -LiteralPath $root -Recurse -Force -File | ForEach-Object { $_.FullName }) | Should -Be @($open)
    }

    It 'changes nothing with -WhatIf' {
        $before = Get-DLTreeState -Path $script:Sandbox.Alice
        (Remove-DLUserDataFolder -ProfilePath $script:Sandbox.Alice -WhatIf).Result | Should -Be 'WhatIf'
        Get-DLTreeState -Path $script:Sandbox.Alice | Should -Be $before
    }

    It 'reports a profile without a DeadLoad folder as absent' {
        (Remove-DLUserDataFolder -ProfilePath (Join-Path $script:Sandbox.Root 'Users\carol') -Confirm:$false).Result | Should -Be 'Absent'
    }
}

Describe 'Per-user tray values with PurgeData' {

    BeforeAll {
        if (-not ('DLTestRegistryLink' -as [type]))
        {
            Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
public static class DLTestRegistryLink
{
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)] private static extern int RegCreateKeyExW(IntPtr key, string subKey, int reserved, string keyClass, int options, int access, IntPtr security, out IntPtr result, out int disposition);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)] private static extern int RegSetValueExW(IntPtr key, string name, int reserved, int type, byte[] data, int size);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)] private static extern int RegOpenKeyExW(IntPtr key, string subKey, int options, int access, out IntPtr result);
    [DllImport("advapi32.dll")] private static extern int RegCloseKey(IntPtr key);
    [DllImport("ntdll.dll")] private static extern int NtDeleteKey(IntPtr key);
    private static readonly IntPtr CurrentUser = new IntPtr(unchecked((int)0x80000001));

    // A volatile link key (REG_OPTION_CREATE_LINK | REG_OPTION_VOLATILE) pointing at an NT path.
    public static void Create(string subKey, string target)
    {
        IntPtr key;
        int disposition;
        int status = RegCreateKeyExW(CurrentUser, subKey, 0, null, 3, 0x22, IntPtr.Zero, out key, out disposition);
        if (status != 0) { throw new Win32Exception(status); }
        try
        {
            byte[] data = Encoding.Unicode.GetBytes(target);
            status = RegSetValueExW(key, "SymbolicLinkValue", 0, 6, data, data.Length);
            if (status != 0) { throw new Win32Exception(status); }
        }
        finally { RegCloseKey(key); }
    }

    // Deletes the link itself, never its target.
    public static void Delete(string subKey)
    {
        IntPtr key;
        int status = RegOpenKeyExW(CurrentUser, subKey, 0x8, 0x10000, out key);
        if (status != 0) { return; }
        try { NtDeleteKey(key); }
        finally { RegCloseKey(key); }
    }
}
'@
        }
    }

    BeforeEach {
        $script:Root = 'Software\DeadLoadTest-{0}' -f [guid]::NewGuid().ToString('N')
        $script:RootPath = 'HKCU:\{0}' -f $script:Root
        $script:Tray = '{0}\SOFTWARE\DeadLoad\Tray' -f $script:RootPath
        $script:Policy = '{0}\SOFTWARE\Policies\DeadLoad\Tray' -f $script:RootPath
        $null = New-Item -Path $script:Tray -Force
        $null = New-ItemProperty -LiteralPath $script:Tray -Name 'FirstRunDismissed' -Value 1 -PropertyType DWord
        $null = New-Item -Path $script:Policy -Force
        $null = New-ItemProperty -LiteralPath $script:Policy -Name 'AllowCleanTemp' -Value 0 -PropertyType DWord
    }
    AfterEach {
        if (Test-Path -LiteralPath $script:RootPath) { Remove-Item -LiteralPath $script:RootPath -Recurse -Force }
    }

    It 'removes the first-run value and the then empty keys, and leaves policy alone' {
        Remove-DLUserRegistry -Hive CurrentUser -Root $script:Root -Confirm:$false | Should -Be 'Removed'
        Test-Path -LiteralPath ('{0}\SOFTWARE\DeadLoad' -f $script:RootPath) | Should -BeFalse
        (Get-ItemProperty -LiteralPath $script:Policy).AllowCleanTemp | Should -Be 0
        Remove-DLUserRegistry -Hive CurrentUser -Root $script:Root -Confirm:$false | Should -Be 'Absent'
    }

    It 'keeps a key that holds values DeadLoad did not write' {
        $null = New-ItemProperty -LiteralPath $script:Tray -Name 'SomethingElse' -Value 'x' -PropertyType String
        Remove-DLUserRegistry -Hive CurrentUser -Root $script:Root -Confirm:$false | Should -Be 'Kept'
        @((Get-Item -LiteralPath $script:Tray).GetValueNames()) | Should -Be @('SomethingElse')
    }

    It 'refuses a DeadLoad key that is a registry link and changes nothing behind it' {
        Remove-Item -LiteralPath ('{0}\SOFTWARE\DeadLoad' -f $script:RootPath) -Recurse -Force
        $target = '{0}\Elsewhere\Tray' -f $script:RootPath
        $null = New-Item -Path $target -Force
        $null = New-ItemProperty -LiteralPath $target -Name 'FirstRunDismissed' -Value 1 -PropertyType DWord
        $sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $link = '{0}\SOFTWARE\DeadLoad' -f $script:Root
        [DLTestRegistryLink]::Create($link, ('\REGISTRY\USER\{0}\{1}\Elsewhere' -f $sid, $script:Root))
        try
        {
            # The link resolves: the value is visible through it.
            (Get-ItemProperty -LiteralPath $script:Tray).FirstRunDismissed | Should -Be 1

            Remove-DLUserRegistry -Hive CurrentUser -Root $script:Root -Confirm:$false | Should -Be 'Refused'
            (Get-ItemProperty -LiteralPath $target).FirstRunDismissed | Should -Be 1
        }
        finally { [DLTestRegistryLink]::Delete($link) }
    }
}
