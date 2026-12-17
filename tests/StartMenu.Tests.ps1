#Requires -Version 5.1
# The Start menu shortcuts "DeadLoad" and "DeadLoad diagnostic" (D41) both installers and the
# engine's Maintenance run keep in repair (D38), the installers' decisions about starting the
# tray for the signed-in user, and the mode the
# installers state on their last line. Shortcuts are written only under %TEMP% sandboxes; no
# task is registered and no tray is started.

BeforeAll {
    $script:RepoRoot = Split-Path -Path $PSScriptRoot -Parent
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    Import-Module (Join-Path $script:RepoRoot 'packaging\shared\DeadLoad.Install.psm1') -Force
    Import-Module (Join-Path $script:RepoRoot 'src\engine\DeadLoad\DeadLoad.psd1') -Force
    $script:Engine = Get-Module DeadLoad

    function script:Read-DLTestShortcut
    {
        param ([Parameter(Mandatory)] [string]$Path)
        $shell = New-Object -ComObject 'WScript.Shell'
        $link = $shell.CreateShortcut($Path)
        return [pscustomobject]@{ TargetPath = $link.TargetPath; Arguments = $link.Arguments; IconLocation = $link.IconLocation; WorkingDirectory = $link.WorkingDirectory; Description = $link.Description }
    }

    function script:Set-DLTestShortcut
    {
        # A shortcut someone changed: same target, other arguments and icon.
        param ([Parameter(Mandatory)] [string]$Path, [Parameter(Mandatory)] [string]$Target)
        $shell = New-Object -ComObject 'WScript.Shell'
        $link = $shell.CreateShortcut($Path)
        $link.TargetPath = $Target
        $link.Arguments = ''
        $link.IconLocation = (Join-Path $env:SystemRoot 'System32\shell32.dll') + ',3'
        $link.Save()
    }
}

AfterAll {
    Remove-Module -Name DeadLoad -Force -ErrorAction SilentlyContinue
}

Describe 'Start menu shortcut' {

    BeforeEach {
        $script:Sandbox = New-DLSandbox
        $script:Install = Join-Path $script:Sandbox.Root 'Program Files\DeadLoad'
        $script:Exe = Join-Path $script:Install 'tray\DeadLoadTray.exe'
        New-DLTestFile -Path $script:Exe -Bytes 100 | Out-Null
        $script:Programs = Join-Path $script:Sandbox.Root 'Start Menu\Programs'
        [void][System.IO.Directory]::CreateDirectory($script:Programs)
        $script:Link = Join-Path $script:Programs 'DeadLoad.lnk'
        $script:Diagnostic = Join-Path $script:Install 'tools\DeadLoad-Diagnostic.exe'
        New-DLTestFile -Path $script:Diagnostic -Bytes 100 | Out-Null
        $script:DiagnosticLink = Join-Path $script:Programs 'DeadLoad diagnostic.lnk'
    }
    AfterEach { Remove-DLSandbox -Sandbox $script:Sandbox }

    It 'is created pointing at the tray with --open, its icon and the tray folder, with no temporary file left' {
        Set-DLStartMenuShortcut -InstallPath $script:Install -Path $script:Link -Confirm:$false | Should -Be 'Created'
        $link = Read-DLTestShortcut -Path $script:Link
        $link.TargetPath | Should -Be $script:Exe
        $link.Arguments | Should -BeExactly '--open'
        $link.IconLocation | Should -Be ('{0},0' -f $script:Exe)
        $link.WorkingDirectory | Should -Be (Join-Path $script:Install 'tray')
        $link.Description | Should -Not -BeNullOrEmpty
        @(Get-ChildItem -LiteralPath $script:Programs).Name | Should -Be @('DeadLoad.lnk')
    }

    It 'leaves a correct shortcut alone' {
        Set-DLStartMenuShortcut -InstallPath $script:Install -Path $script:Link -Confirm:$false | Out-Null
        $written = [System.IO.File]::GetLastWriteTimeUtc($script:Link)
        Set-DLStartMenuShortcut -InstallPath $script:Install -Path $script:Link -Confirm:$false | Should -Be 'Current'
        [System.IO.File]::GetLastWriteTimeUtc($script:Link) | Should -Be $written
    }

    It 'repairs a shortcut whose arguments and icon were changed' {
        Set-DLTestShortcut -Path $script:Link -Target $script:Exe
        Set-DLStartMenuShortcut -InstallPath $script:Install -Path $script:Link -Confirm:$false | Should -Be 'Repaired'
        $link = Read-DLTestShortcut -Path $script:Link
        $link.Arguments | Should -BeExactly '--open'
        $link.IconLocation | Should -Be ('{0},0' -f $script:Exe)
    }

    It 'changes nothing with -WhatIf' {
        Set-DLStartMenuShortcut -InstallPath $script:Install -Path $script:Link -WhatIf | Should -Be 'WhatIf'
        Test-Path -LiteralPath $script:Link | Should -BeFalse
    }

    It 'refuses a Start menu folder that is a junction and writes nothing through it' {
        $elsewhere = Join-Path $script:Sandbox.Canary 'Programs'
        [void][System.IO.Directory]::CreateDirectory($elsewhere)
        $junction = Join-Path $script:Sandbox.Root 'Linked\Programs'
        New-DLJunction -Link $junction -Target $elsewhere
        { Set-DLStartMenuShortcut -InstallPath $script:Install -Path (Join-Path $junction 'DeadLoad.lnk') -Confirm:$false } | Should -Throw '*reparse point*'
        @(Get-ChildItem -LiteralPath $elsewhere).Count | Should -Be 0
    }

    It 'is removed by an uninstall, and an absent one is fine' {
        Set-DLStartMenuShortcut -InstallPath $script:Install -Path $script:Link -Confirm:$false | Out-Null
        Remove-DLStartMenuShortcut -Path $script:Link -Confirm:$false | Should -Be 'Removed'
        Test-Path -LiteralPath $script:Link | Should -BeFalse
        Remove-DLStartMenuShortcut -Path $script:Link -Confirm:$false | Should -Be 'Absent'
    }

    It 'names the two entries DeadLoad and DeadLoad diagnostic in the all-users Start menu' {
        $programs = [Environment]::GetFolderPath([Environment+SpecialFolder]::CommonPrograms)
        Get-DLStartMenuShortcutPath | Should -Be (Join-Path $programs 'DeadLoad.lnk')
        Get-DLStartMenuShortcutPath -Entry Diagnostic | Should -Be (Join-Path $programs 'DeadLoad diagnostic.lnk')
    }

    It 'creates the diagnostic entry pointing at the diagnostic EXE with no arguments, its icon and the tools folder' {
        Set-DLStartMenuShortcut -InstallPath $script:Install -Entry Diagnostic -Path $script:DiagnosticLink -Confirm:$false | Should -Be 'Created'
        $link = Read-DLTestShortcut -Path $script:DiagnosticLink
        $link.TargetPath | Should -Be $script:Diagnostic
        $link.Arguments | Should -BeExactly ''
        $link.IconLocation | Should -Be ('{0},0' -f $script:Diagnostic)
        $link.WorkingDirectory | Should -Be (Join-Path $script:Install 'tools')
        $link.Description | Should -Match 'diagnostic'
        @(Get-ChildItem -LiteralPath $script:Programs).Name | Should -Be @('DeadLoad diagnostic.lnk')
    }

    It 'repairs a changed diagnostic entry, leaves a correct one alone and removes it on uninstall' {
        Set-DLTestShortcut -Path $script:DiagnosticLink -Target $script:Exe
        Set-DLStartMenuShortcut -InstallPath $script:Install -Entry Diagnostic -Path $script:DiagnosticLink -Confirm:$false | Should -Be 'Repaired'
        (Read-DLTestShortcut -Path $script:DiagnosticLink).TargetPath | Should -Be $script:Diagnostic
        Set-DLStartMenuShortcut -InstallPath $script:Install -Entry Diagnostic -Path $script:DiagnosticLink -Confirm:$false | Should -Be 'Current'
        Remove-DLStartMenuShortcut -Entry Diagnostic -Path $script:DiagnosticLink -Confirm:$false | Should -Be 'Removed'
        Test-Path -LiteralPath $script:DiagnosticLink | Should -BeFalse
    }

    Context 'Engine Maintenance repair (D38)' {

        It 'does nothing when DeadLoad is not installed (<Case>)' -ForEach @(
            @{ Case = 'no InstallPath'; Folder = '' }
            @{ Case = 'no tray exe'; Folder = 'Missing' }
        ) {
            $path = $Folder
            if ($path) { $path = Join-Path $script:Sandbox.Root $path }
            & $script:Engine { param($i, $f) Repair-DLStartMenuShortcut -InstallPath $i -Folder $f } $path $script:Programs | Should -BeExactly 'DeadLoad NotInstalled; DeadLoad diagnostic NotInstalled'
            @(Get-ChildItem -LiteralPath $script:Programs).Count | Should -Be 0
        }

        It 'recreates deleted shortcuts and repairs changed ones, exactly as the installers write them' {
            & $script:Engine { param($i, $f) Repair-DLStartMenuShortcut -InstallPath $i -Folder $f } $script:Install $script:Programs | Should -BeExactly 'DeadLoad Created; DeadLoad diagnostic Created'
            Set-DLStartMenuShortcut -InstallPath $script:Install -Path $script:Link -Confirm:$false | Should -Be 'Current'
            Set-DLStartMenuShortcut -InstallPath $script:Install -Entry Diagnostic -Path $script:DiagnosticLink -Confirm:$false | Should -Be 'Current'
            Set-DLTestShortcut -Path $script:Link -Target $script:Exe
            Remove-Item -LiteralPath $script:DiagnosticLink
            & $script:Engine { param($i, $f) Repair-DLStartMenuShortcut -InstallPath $i -Folder $f } $script:Install $script:Programs | Should -BeExactly 'DeadLoad Repaired; DeadLoad diagnostic Created'
            Set-DLStartMenuShortcut -InstallPath $script:Install -Path $script:Link -Confirm:$false | Should -Be 'Current'
            Set-DLTestShortcut -Path $script:DiagnosticLink -Target $script:Exe
            & $script:Engine { param($i, $f) Repair-DLStartMenuShortcut -InstallPath $i -Folder $f } $script:Install $script:Programs | Should -BeExactly 'DeadLoad Current; DeadLoad diagnostic Repaired'
            Set-DLStartMenuShortcut -InstallPath $script:Install -Entry Diagnostic -Path $script:DiagnosticLink -Confirm:$false | Should -Be 'Current'
            & $script:Engine { param($i, $f) Repair-DLStartMenuShortcut -InstallPath $i -Folder $f } $script:Install $script:Programs | Should -BeExactly 'DeadLoad Current; DeadLoad diagnostic Current'
            @(Get-ChildItem -LiteralPath $script:Programs | ForEach-Object { $_.Name } | Sort-Object) | Should -Be @('DeadLoad diagnostic.lnk', 'DeadLoad.lnk')
        }

        It 'keeps the DeadLoad entry when the diagnostic EXE is not installed' {
            Remove-Item -LiteralPath $script:Diagnostic
            & $script:Engine { param($i, $f) Repair-DLStartMenuShortcut -InstallPath $i -Folder $f } $script:Install $script:Programs | Should -BeExactly 'DeadLoad Created; DeadLoad diagnostic NotInstalled'
            @(Get-ChildItem -LiteralPath $script:Programs).Name | Should -Be @('DeadLoad.lnk')
        }

        It 'refuses a Start menu folder that is a junction and writes nothing through it' {
            $junction = Join-Path $script:Sandbox.Root 'Linked'
            New-DLJunction -Link $junction -Target $script:Sandbox.Canary
            { & $script:Engine { param($i, $p) Repair-DLStartMenuEntry -Entry DeadLoad -InstallPath $i -Path $p } $script:Install (Join-Path $junction 'DeadLoad.lnk') } | Should -Throw '*reparse point*'
            & $script:Engine { param($i, $f) Repair-DLStartMenuShortcut -InstallPath $i -Folder $f } $script:Install $junction | Should -Match '^DeadLoad failed \(Refused: .+reparse point\.\); DeadLoad diagnostic failed \(Refused: .+reparse point\.\)$'
            @(Get-ChildItem -LiteralPath $script:Sandbox.Canary).Count | Should -Be 0
        }
    }
}

Describe 'Starting the tray for the signed-in user' {

    It 'starts nothing when nobody is signed in' {
        Start-DLTrayForUser -TrayExe 'C:\Program Files\DeadLoad\tray\DeadLoadTray.exe' -User $null -Confirm:$false | Should -Be 'NoUser'
    }

    It 'does nothing more when the tray already runs in the user''s session' {
        # This test host stands in for a running tray: same name, same session.
        $self = Get-Process -Id $PID
        $user = [pscustomobject]@{ Name = 'TEST\user'; Sid = $null; SessionId = $self.SessionId }
        Start-DLTrayForUser -TrayExe ('C:\Test\{0}.exe' -f $self.ProcessName) -User $user -Confirm:$false | Should -Be 'AlreadyRunning'
    }

    It 'asks a running tray to open its window rather than ignoring the request (-WhatIf: no task)' {
        $self = Get-Process -Id $PID
        $user = [pscustomobject]@{ Name = 'TEST\user'; Sid = $null; SessionId = $self.SessionId }
        Start-DLTrayForUser -TrayExe ('C:\Test\{0}.exe' -f $self.ProcessName) -User $user -OpenWindow -WhatIf | Should -Be 'WhatIf'
    }
}

Describe 'Mode stated on the last install line' {

    BeforeAll {
        $script:FakeInstall = Join-Path $script:RepoRoot 'src'
    }

    It 'says <Expected> for Enabled <Enabled> (<EnabledSource>), ReportOnly <ReportOnly> (<Source>)' -ForEach @(
        @{ Enabled = 1; EnabledSource = 'Default'; ReportOnly = 1; Source = 'Local'; Expected = 'runs in report-only mode: it measures and reports, and deletes nothing (set on this computer; Group Policy does not set it)' }
        @{ Enabled = 1; EnabledSource = 'Default'; ReportOnly = 1; Source = 'Policy'; Expected = 'runs in report-only mode: it measures and reports, and deletes nothing (set by Group Policy)' }
        @{ Enabled = 1; EnabledSource = 'Default'; ReportOnly = 0; Source = 'Default'; Expected = 'cleans up on its schedule (the default; Group Policy does not set it)' }
        @{ Enabled = 1; EnabledSource = 'Default'; ReportOnly = 0; Source = 'Policy'; Expected = 'cleans up on its schedule (set by Group Policy)' }
        @{ Enabled = 0; EnabledSource = 'Policy'; ReportOnly = 1; Source = 'Local'; Expected = 'is turned off: scheduled runs change nothing (set by Group Policy)' }
    ) {
        $script:Trace = @(
            [pscustomobject]@{ Name = 'Enabled'; Value = $Enabled; Source = $EnabledSource }
            [pscustomobject]@{ Name = 'ReportOnly'; Value = $ReportOnly; Source = $Source }
            [pscustomobject]@{ Name = 'Categories\user.temp\Enabled'; Value = 0; Source = 'Local' }
        )
        Mock -ModuleName DeadLoad.Install -CommandName Get-DeadLoadConfiguration -MockWith { $script:Trace }
        Get-DLEffectiveModeText -InstallPath $script:FakeInstall | Should -BeExactly $Expected
    }
}
