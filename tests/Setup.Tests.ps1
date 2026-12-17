#Requires -Version 5.1
# Setup EXE (D29): the wrapper's decisions and its extraction folder, the setup's install-module
# steps (Apps and features entry, setup copy) against %TEMP% sandboxes and an HKCU test key, and
# the build's package assembly with a stand-in toolkit zip. Nothing here elevates, installs or
# downloads; the full EXE is proven by tests\Sandbox.

BeforeAll {
    $script:RepoRoot = Split-Path -Path $PSScriptRoot -Parent
    $script:SetupSource = Join-Path $script:RepoRoot 'packaging\setup'
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    Import-Module (Join-Path $script:RepoRoot 'packaging\shared\DeadLoad.Install.psm1') -Force
    Import-Module (Join-Path $script:RepoRoot 'build\DeadLoadSetup.psm1') -Force

    # The wrapper is compiled into the EXE, not imported: its functions are defined here from
    # its syntax tree, without running its main body.
    $tokens = $null
    $errors = $null
    $wrapper = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:SetupSource 'DeadLoad-Setup.ps1'), [ref]$tokens, [ref]$errors)
    foreach ($function in $wrapper.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] })
    {
        . ([scriptblock]::Create(($function.Extent.Text -replace '^function\s+', 'function script:')))
    }
    $script:WrapperAst = $wrapper

    function script:Grant-DLTestAccess
    {
        # The protected ACL leaves a non-elevated test account only the owner's rights, which
        # still allow rewriting the DACL; cleanup grants itself full control first.
        param ([Parameter(Mandatory)] [string]$Path)
        $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
        $security = New-Object System.Security.AccessControl.DirectorySecurity
        $security.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule ($me, 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow')))
        $extensions = 'System.IO.FileSystemAclExtensions' -as [type]
        if ($extensions -and $extensions.GetMethod('SetAccessControl', [type[]]@([System.IO.DirectoryInfo], [System.Security.AccessControl.DirectorySecurity])))
        {
            $extensions::SetAccessControl((New-Object System.IO.DirectoryInfo $Path), $security)
        }
        else { (New-Object System.IO.DirectoryInfo $Path).SetAccessControl($security) }
    }
}

Describe 'Setup wrapper: deploy mode' {

    It 'chooses <Expected> (hide console <Hide>) for -DeployMode "<Given>", SYSTEM <System>, redirected <Redirected>, <Count> console process(es)' -ForEach @(
        @{ Given = ''; System = $true; Redirected = $false; Count = 1; Expected = 'Silent'; Hide = $false }
        @{ Given = ''; System = $false; Redirected = $true; Count = 1; Expected = 'Silent'; Hide = $false }
        @{ Given = ''; System = $false; Redirected = $false; Count = 2; Expected = 'Silent'; Hide = $false }
        @{ Given = ''; System = $false; Redirected = $false; Count = 1; Expected = 'Interactive'; Hide = $true }
        @{ Given = 'Interactive'; System = $false; Redirected = $false; Count = 1; Expected = 'Interactive'; Hide = $true }
        @{ Given = 'Interactive'; System = $false; Redirected = $false; Count = 3; Expected = 'Interactive'; Hide = $false }
        @{ Given = 'Silent'; System = $false; Redirected = $false; Count = 1; Expected = 'Silent'; Hide = $false }
        @{ Given = 'NonInteractive'; System = $true; Redirected = $false; Count = 1; Expected = 'NonInteractive'; Hide = $false }
    ) {
        $mode = Resolve-DLSetupDeployMode -DeployMode $Given -IsSystem $System -IsRedirected $Redirected -ConsoleProcessCount $Count
        $mode.DeployMode | Should -Be $Expected
        $mode.HideConsole | Should -Be $Hide
    }
}

Describe 'Setup wrapper: arguments' {

    It 'passes every argument on in the deployment script''s spelling' {
        $list = ConvertTo-DLSetupArgumentList -DeploymentType 'uninstall' -DeployMode 'silent' -ReportOnly '0' -NoTray $true -InstallAdmxLocally $true -PurgeData $true -ResetOptions $true -SuppressRebootPassThru $false -TerminalServerMode $false -DisableLogging $false
        $list -join ' ' | Should -BeExactly '-DeploymentType Uninstall -DeployMode Silent -ReportOnly 0 -NoTray -InstallAdmxLocally -PurgeData -ResetOptions'
    }

    It 'passes nothing for nothing given' {
        @(ConvertTo-DLSetupArgumentList).Count | Should -Be 0
    }

    It 'refuses -<Name> <Value> before anything is extracted' -ForEach @(
        @{ Name = 'ReportOnly'; Value = '2' }
        @{ Name = 'ReportOnly'; Value = 'true' }
        @{ Name = 'DeploymentType'; Value = 'Remove' }
        @{ Name = 'DeployMode'; Value = 'Quiet' }
    ) {
        $splat = @{ $Name = $Value }
        { ConvertTo-DLSetupArgumentList @splat } | Should -Throw -ExceptionType ([System.ArgumentException])
    }

    It 'accepts nothing the deployment script would reject' {
        $tokens = $null
        $errors = $null
        $deploy = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:SetupSource 'Invoke-AppDeployToolkit.ps1'), [ref]$tokens, [ref]$errors)
        $accepted = @($deploy.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        foreach ($parameter in $script:WrapperAst.ParamBlock.Parameters)
        {
            $accepted | Should -Contain $parameter.Name.VariablePath.UserPath
        }
        $reportOnly = $deploy.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'ReportOnly' }
        $set = $reportOnly.Attributes | Where-Object { $_.TypeName.Name -eq 'ValidateSet' }
        @($set.PositionalArguments | ForEach-Object { $_.Value }) -join ',' | Should -Be '1,0'
    }
}

Describe 'Setup wrapper: relaunch from the installed copy' {

    It 'recognizes <Path> as the installed copy: <Expected>' -ForEach @(
        @{ Path = 'C:\Program Files\DeadLoad\setup\DeadLoad-Setup.exe'; Expected = $true }
        @{ Path = 'c:\program files\deadload\SETUP\DeadLoad-Setup.exe'; Expected = $true }
        @{ Path = 'C:\Users\x\Downloads\DeadLoad-0.2.0-Setup.exe'; Expected = $false }
        @{ Path = 'C:\Program Files\DeadLoad\setup\old\DeadLoad-Setup.exe'; Expected = $false }
        @{ Path = 'C:\Program Files\DeadLoad\DeadLoad-Setup.exe'; Expected = $false }
    ) {
        Test-DLSetupRunsFromInstall -ExePath $Path -ProgramFiles 'C:\Program Files' | Should -Be $Expected
    }
}

Describe 'Setup wrapper: module path of the deployment process' {

    It 'falls back to the Windows PowerShell folders when the machine value is empty' {
        $path = Get-DLWindowsPowerShellModulePath -MachineValue ''
        $path | Should -Be ((Join-Path $env:ProgramFiles 'WindowsPowerShell\Modules') + ';' + (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\Modules'))
    }

    # The setup started from a PowerShell 7 shell inherits PowerShell 7's module folders; a 5.1
    # child that keeps them loads PowerShell 7's Microsoft.PowerShell.Security and fails.
    It 'lets a Windows PowerShell child use the security cmdlets when started from a PowerShell 7 environment' -Skip:(-not (Test-Path -LiteralPath (Join-Path $env:ProgramFiles 'PowerShell\7\Modules\Microsoft.PowerShell.Security'))) {
        $sandbox = New-DLSandbox
        $saved = $env:PSModulePath
        try
        {
            $probe = Join-Path $sandbox.Root 'probe.ps1'
            $outFile = Join-Path $sandbox.Root 'probe.txt'
            [System.IO.File]::WriteAllText($probe, ('$null = Get-Acl -LiteralPath $env:SystemRoot; [System.IO.File]::WriteAllText(''{0}'', $env:PSModulePath)' -f $outFile))
            $env:PSModulePath = (Join-Path $env:ProgramFiles 'PowerShell\7\Modules') + ';' + $saved
            $env:PSModulePath = Get-DLWindowsPowerShellModulePath
            $ps51 = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
            $code = Invoke-DLSetupProcess -FilePath $ps51 -ArgumentList @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $probe)) -WorkingDirectory $sandbox.Root
            $code | Should -Be 0
            [System.IO.File]::ReadAllText($outFile) | Should -Not -Match 'PowerShell\\7'
        }
        finally
        {
            $env:PSModulePath = $saved
            Remove-DLSandbox -Sandbox $sandbox
        }
    }
}

Describe 'Setup wrapper: extraction folder' {

    BeforeEach { $script:Sandbox = New-DLSandbox }
    AfterEach {
        foreach ($folder in @((New-Object System.IO.DirectoryInfo $script:Sandbox.Root).GetDirectories('DeadLoad-Setup-*'))) { Grant-DLTestAccess -Path $folder.FullName }
        Remove-DLSandbox -Sandbox $script:Sandbox
    }

    It 'is created with inheritance off and full control for SYSTEM and Administrators only' {
        $path = New-DLSetupFolder -Root $script:Sandbox.Root
        Split-Path -Path $path -Leaf | Should -Match '^DeadLoad-Setup-[0-9a-f]{32}$'
        $acl = Get-Acl -LiteralPath $path
        $acl.AreAccessRulesProtected | Should -BeTrue
        $rules = @($acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))
        @($rules | ForEach-Object { $_.IdentityReference.Value } | Sort-Object) -join ',' | Should -Be 'S-1-5-18,S-1-5-32-544'
        foreach ($rule in $rules)
        {
            $rule.IsInherited | Should -BeFalse
            $rule.AccessControlType | Should -Be 'Allow'
            ($rule.FileSystemRights -band [System.Security.AccessControl.FileSystemRights]::FullControl) | Should -Be ([System.Security.AccessControl.FileSystemRights]::FullControl)
            $rule.InheritanceFlags | Should -Be ([System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit')
        }
    }

    It 'is a new folder each time' {
        (New-DLSetupFolder -Root $script:Sandbox.Root) | Should -Not -Be (New-DLSetupFolder -Root $script:Sandbox.Root)
    }

    It 'is removed with its content, and a link in it is never entered' {
        $folder = Join-Path $script:Sandbox.Root 'extract'
        New-DLTestFile -Path (Join-Path $folder 'PSAppDeployToolkit\lib\a.dll') -Bytes 10 | Out-Null
        New-DLTestFile -Path (Join-Path $folder 'Files\engine\b.ps1') -Bytes 10 | Out-Null
        [System.IO.File]::SetAttributes((Join-Path $folder 'Files\engine\b.ps1'), [System.IO.FileAttributes]::ReadOnly)
        Remove-DLSetupFolder -Path $folder
        [System.IO.Directory]::Exists($folder) | Should -BeFalse

        New-DLTestFile -Path (Join-Path $folder 'own.txt') -Bytes 3 | Out-Null
        New-DLTestFile -Path (Join-Path $script:Sandbox.Canary 'keep.txt') -Bytes 3 | Out-Null
        New-DLJunction -Link (Join-Path $folder 'link') -Target $script:Sandbox.Canary
        $canary = Get-DLTreeState -Path $script:Sandbox.Canary
        Remove-DLSetupFolder -Path $folder 6>$null
        Get-DLTreeState -Path $script:Sandbox.Canary | Should -Be $canary
        Test-Path -LiteralPath (Join-Path $folder 'own.txt') | Should -BeFalse
    }
}

Describe 'Apps and features entry' {

    BeforeEach {
        $script:Sandbox = New-DLSandbox
        $script:Install = Join-Path $script:Sandbox.Root 'Program Files\DeadLoad'
        New-DLTestFile -Path (Join-Path $script:Install 'tray\DeadLoadTray.exe') -Bytes 3000 | Out-Null
        New-DLTestFile -Path (Join-Path $script:Install 'engine\DeadLoad\DeadLoad.psd1') -Bytes 2000 | Out-Null
        $script:SetupExe = Join-Path $script:Install 'setup\DeadLoad-Setup.exe'
        New-DLTestFile -Path $script:SetupExe -Bytes 100 | Out-Null
        $script:TestKey = 'HKCU:\Software\DeadLoadTest-{0}' -f [guid]::NewGuid().ToString('N')
        $script:Entry = Join-Path $script:TestKey 'Uninstall\DeadLoad'
    }
    AfterEach {
        if (Test-Path -LiteralPath $script:TestKey) { Remove-Item -LiteralPath $script:TestKey -Recurse -Force }
        Remove-DLSandbox -Sandbox $script:Sandbox
    }

    It 'writes the entry with quoted interactive and silent uninstall commands' {
        Set-DLUninstallEntry -Path $script:Entry -Version '0.2.0' -InstallPath $script:Install -SetupExe $script:SetupExe -Confirm:$false | Should -Be 'Written'
        $key = Get-Item -LiteralPath $script:Entry
        $key.GetValue('DisplayName') | Should -Be 'DeadLoad'
        $key.GetValue('DisplayVersion') | Should -Be '0.2.0'
        $key.GetValue('Publisher') | Should -Be 'DeadLoad'
        $key.GetValue('InstallLocation') | Should -Be $script:Install
        $key.GetValue('DisplayIcon') | Should -Be (Join-Path $script:Install 'tray\DeadLoadTray.exe')
        $key.GetValue('URLInfoAbout') | Should -Be 'https://github.com/DailenG/DeadLoad'
        $key.GetValue('UninstallString') | Should -BeExactly ('"{0}" -DeploymentType Uninstall -DeployMode Interactive' -f $script:SetupExe)
        $key.GetValue('QuietUninstallString') | Should -BeExactly ('"{0}" -DeploymentType Uninstall -DeployMode Silent' -f $script:SetupExe)
        foreach ($name in 'NoModify', 'NoRepair')
        {
            $key.GetValue($name) | Should -Be 1
            $key.GetValueKind($name) | Should -Be 'DWord'
        }
        # 3000 + 2000 + 100 bytes.
        $key.GetValue('EstimatedSize') | Should -Be 5
        $key.GetValueKind('EstimatedSize') | Should -Be 'DWord'
    }

    It 'a Chocolatey install creates no entry' {
        Set-DLUninstallEntry -Path $script:Entry -Version '0.2.0' -InstallPath $script:Install -Confirm:$false | Should -Be 'Absent'
        Test-Path -LiteralPath $script:Entry | Should -BeFalse
    }

    It 'a Chocolatey upgrade over a setup install updates only the version and size' {
        Set-DLUninstallEntry -Path $script:Entry -Version '0.2.0' -InstallPath $script:Install -SetupExe $script:SetupExe -Confirm:$false | Out-Null
        New-DLTestFile -Path (Join-Path $script:Install 'engine\more.ps1') -Bytes 4096 | Out-Null
        Set-DLUninstallEntry -Path $script:Entry -Version '0.2.1' -InstallPath $script:Install -Confirm:$false | Should -Be 'Updated'
        $key = Get-Item -LiteralPath $script:Entry
        $key.GetValue('DisplayVersion') | Should -Be '0.2.1'
        $key.GetValue('EstimatedSize') | Should -Be 9
        $key.GetValue('QuietUninstallString') | Should -BeExactly ('"{0}" -DeploymentType Uninstall -DeployMode Silent' -f $script:SetupExe)
    }

    It 'is removed by any uninstall' {
        Set-DLUninstallEntry -Path $script:Entry -Version '0.2.0' -InstallPath $script:Install -SetupExe $script:SetupExe -Confirm:$false | Out-Null
        Remove-DLUninstallEntry -Path $script:Entry -Confirm:$false | Should -Be 'Removed'
        Test-Path -LiteralPath $script:Entry | Should -BeFalse
        Remove-DLUninstallEntry -Path $script:Entry -Confirm:$false | Should -Be 'Absent'
    }

    It 'changes nothing with -WhatIf' {
        Set-DLUninstallEntry -Path $script:Entry -Version '0.2.0' -InstallPath $script:Install -SetupExe $script:SetupExe -WhatIf | Should -Be 'WhatIf'
        Test-Path -LiteralPath $script:Entry | Should -BeFalse
    }
}

Describe 'Setup copy in the install folder' {

    BeforeEach {
        $script:Sandbox = New-DLSandbox
        $script:Folder = Join-Path $script:Sandbox.Root 'Program Files\DeadLoad\setup'
        $script:Target = Join-Path $script:Folder 'DeadLoad-Setup.exe'
        $script:V1 = Join-Path $script:Sandbox.Root 'DeadLoad-0.2.0-Setup.exe'
        $script:V2 = Join-Path $script:Sandbox.Root 'DeadLoad-0.2.1-Setup.exe'
        # A real executable, so a copy of it can run: a running image cannot be overwritten or
        # deleted, only renamed, which no file handle reproduces faithfully.
        [System.IO.File]::Copy((Join-Path $env:SystemRoot 'System32\PING.EXE'), $script:V1)
        [System.IO.File]::WriteAllText($script:V2, 'setup v2')
        $script:Aside = Join-Path $script:Sandbox.Root 'Temp'
        [void][System.IO.Directory]::CreateDirectory($script:Aside)
        $script:Running = New-Object 'System.Collections.Generic.List[System.Diagnostics.Process]'
        $script:Locks = New-Object 'System.Collections.Generic.List[System.IDisposable]'

        function script:Start-DLRunningCopy
        {
            param ([string]$Path)
            $process = Start-Process -FilePath $Path -ArgumentList '-n', '60', '127.0.0.1' -WindowStyle Hidden -PassThru
            $script:Running.Add($process)
            Start-Sleep -Milliseconds 300
        }

        function script:Stop-DLRunningCopy
        {
            foreach ($process in $script:Running) { if (-not $process.HasExited) { $process.Kill(); $process.WaitForExit() } }
            $script:Running.Clear()
        }
    }
    AfterEach {
        Stop-DLRunningCopy
        foreach ($lock in $script:Locks) { $lock.Dispose() }
        Remove-DLSandbox -Sandbox $script:Sandbox
    }

    It 'copies the setup on a first install' {
        $result = Install-DLSetupCopy -Source $script:V1 -Destination $script:Folder -Confirm:$false
        $result.Mode | Should -Be 'Created'
        $result.Path | Should -Be $script:Target
        (Get-FileHash -LiteralPath $script:Target).Hash | Should -Be (Get-FileHash -LiteralPath $script:V1).Hash
    }

    It 'leaves an identical copy alone even while it runs (the relaunched setup)' {
        Install-DLSetupCopy -Source $script:V1 -Destination $script:Folder -Confirm:$false | Out-Null
        Start-DLRunningCopy -Path $script:Target
        (Install-DLSetupCopy -Source $script:V1 -Destination $script:Folder -Confirm:$false).Mode | Should -Be 'Current'
    }

    It 'replaces a running older copy by renaming it aside, and clears that at the next install' {
        Install-DLSetupCopy -Source $script:V1 -Destination $script:Folder -Confirm:$false | Out-Null
        Start-DLRunningCopy -Path $script:Target
        (Install-DLSetupCopy -Source $script:V2 -Destination $script:Folder -Confirm:$false).Mode | Should -Be 'Replaced'
        [System.IO.File]::ReadAllText($script:Target) | Should -Be 'setup v2'
        @((New-Object System.IO.DirectoryInfo $script:Folder).GetFiles('*.dlold-*')).Count | Should -Be 1
        Stop-DLRunningCopy
        Install-DLSetupCopy -Source $script:V2 -Destination $script:Folder -Confirm:$false | Out-Null
        @((New-Object System.IO.DirectoryInfo $script:Folder).GetFiles('*.dlold-*')).Count | Should -Be 0
    }

    It 'uninstall removes the folder' {
        Install-DLSetupCopy -Source $script:V1 -Destination $script:Folder -Confirm:$false | Out-Null
        Remove-DLSetupCopy -Path $script:Folder -AsideFolder $script:Aside -Confirm:$false | Should -Be 'Removed'
        [System.IO.Directory]::Exists($script:Folder) | Should -BeFalse
        Remove-DLSetupCopy -Path $script:Folder -AsideFolder $script:Aside -Confirm:$false | Should -Be 'Absent'
    }

    It 'uninstall through the running copy moves it out and deletes it at restart' {
        Mock -ModuleName DeadLoad.Install Register-DLDeleteAtRestart { }
        Install-DLSetupCopy -Source $script:V1 -Destination $script:Folder -Confirm:$false | Out-Null
        Start-DLRunningCopy -Path $script:Target
        Remove-DLSetupCopy -Path $script:Folder -AsideFolder $script:Aside -Confirm:$false 6>$null | Should -Be 'MovedForRestart'
        [System.IO.Directory]::Exists($script:Folder) | Should -BeFalse
        $moved = @((New-Object System.IO.DirectoryInfo $script:Aside).GetFiles('DeadLoad-Setup-*.dlold'))
        $moved.Count | Should -Be 1
        Should -Invoke -ModuleName DeadLoad.Install Register-DLDeleteAtRestart -Times 1 -Exactly -ParameterFilter { $Path -eq $moved[0].FullName }
    }

    It 'queues the copy where it is when it cannot even be moved, keeping the folder' {
        Mock -ModuleName DeadLoad.Install Register-DLDeleteAtRestart { }
        Install-DLSetupCopy -Source $script:V1 -Destination $script:Folder -Confirm:$false | Out-Null
        # Read sharing only: neither a delete nor a rename is possible.
        $script:Locks.Add((New-Object System.IO.FileStream ($script:Target, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)))
        Remove-DLSetupCopy -Path $script:Folder -AsideFolder $script:Aside -Confirm:$false -WarningAction SilentlyContinue | Should -Be 'DeleteAtRestart'
        [System.IO.File]::Exists($script:Target) | Should -BeTrue
        Should -Invoke -ModuleName DeadLoad.Install Register-DLDeleteAtRestart -Times 1 -Exactly -ParameterFilter { $Path -eq $script:Target }
    }

    It 'refuses a setup folder that is a junction' {
        New-DLTestFile -Path (Join-Path $script:Sandbox.Canary 'keep.txt') -Bytes 3 | Out-Null
        New-DLJunction -Link $script:Folder -Target $script:Sandbox.Canary
        try
        {
            { Remove-DLSetupCopy -Path $script:Folder -AsideFolder $script:Aside -Confirm:$false } | Should -Throw '*reparse point*'
            { Install-DLSetupCopy -Source $script:V1 -Destination $script:Folder -Confirm:$false } | Should -Throw '*reparse point*'
            Test-Path -LiteralPath (Join-Path $script:Sandbox.Canary 'keep.txt') | Should -BeTrue
            Test-Path -LiteralPath (Join-Path $script:Sandbox.Canary 'DeadLoad-Setup.exe') | Should -BeFalse
        }
        finally { [System.IO.Directory]::Delete($script:Folder, $false) }
    }
}

Describe 'Setup package assembly' {

    BeforeAll {
        function script:New-DLFakeToolkitZip
        {
            # A stand-in for the pinned toolkit zip: the module manifest and its LGPL notice.
            param ([string]$Root, [string]$Version, [switch]$NoLicense)
            $content = Join-Path $Root ('toolkit-' + $Version)
            $module = Join-Path $content 'PSAppDeployToolkit'
            [void][System.IO.Directory]::CreateDirectory($module)
            [System.IO.File]::WriteAllText((Join-Path $module 'PSAppDeployToolkit.psd1'), ("@{{ ModuleVersion = '{0}' }}" -f $Version))
            if (-not $NoLicense) { [System.IO.File]::WriteAllText((Join-Path $module 'COPYING.Lesser'), 'LGPL') }
            $zip = $content + '.zip'
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            [System.IO.Compression.ZipFile]::CreateFromDirectory($content, $zip)
            return $zip
        }
    }
    BeforeEach {
        $script:Sandbox = New-DLSandbox
        $script:Lock = Get-DLSetupLock
    }
    AfterEach { Remove-DLSandbox -Sandbox $script:Sandbox }

    It 'lays out the PSADT package: script, config, app icon, toolkit, Files and SupportFiles' {
        $zip = New-DLFakeToolkitZip -Root $script:Sandbox.Root -Version $script:Lock.PSAppDeployToolkit.Version
        $package = Join-Path $script:Sandbox.Root 'package'
        New-DLSetupPackage -Path $package -Lock $script:Lock -ToolkitArchive $zip
        foreach ($relative in 'Invoke-AppDeployToolkit.ps1', 'Config\config.psd1', 'Assets\AppIcon.png', 'PSAppDeployToolkit\PSAppDeployToolkit.psd1', 'PSAppDeployToolkit\COPYING.Lesser')
        {
            Test-Path -LiteralPath (Join-Path $package $relative) -PathType Leaf | Should -BeTrue -Because $relative
        }
        foreach ($relative in 'Files', 'SupportFiles') { Test-Path -LiteralPath (Join-Path $package $relative) -PathType Container | Should -BeTrue }
        (Get-FileHash -LiteralPath (Join-Path $package 'Invoke-AppDeployToolkit.ps1')).Hash | Should -Be (Get-FileHash -LiteralPath (Join-Path $script:SetupSource 'Invoke-AppDeployToolkit.ps1')).Hash
    }

    It 'refuses a toolkit of another version than the pin' {
        $zip = New-DLFakeToolkitZip -Root $script:Sandbox.Root -Version '4.0.0'
        { New-DLSetupPackage -Path (Join-Path $script:Sandbox.Root 'package') -Lock $script:Lock -ToolkitArchive $zip } | Should -Throw '*4.0.0*'
    }

    It 'refuses a toolkit without its LGPL notice' {
        $zip = New-DLFakeToolkitZip -Root $script:Sandbox.Root -Version $script:Lock.PSAppDeployToolkit.Version -NoLicense
        { New-DLSetupPackage -Path (Join-Path $script:Sandbox.Root 'package') -Lock $script:Lock -ToolkitArchive $zip } | Should -Throw '*COPYING.Lesser*'
    }

    It 'uses a cached toolkit zip only when its sha256 is the pinned one' {
        $zip = New-DLFakeToolkitZip -Root $script:Sandbox.Root -Version '4.1.8'
        $sha = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
        $cache = Join-Path $script:Sandbox.Root 'cache'
        [void][System.IO.Directory]::CreateDirectory((Join-Path $cache 'PSAppDeployToolkit'))
        $cached = Join-Path $cache ('PSAppDeployToolkit\{0}.zip' -f $sha)
        [System.IO.File]::Copy($zip, $cached)
        # An unreachable URL proves the cache hit does not download.
        $lock = @{ PSAppDeployToolkit = @{ Version = '4.1.8'; Url = 'https://invalid.invalid/toolkit.zip'; Sha256 = $sha } }
        Get-DLToolkitArchive -Lock $lock -CachePath $cache | Should -Be $cached
    }

    It 'the deployment script loads exactly the pinned toolkit version' {
        $text = [System.IO.File]::ReadAllText((Join-Path $script:SetupSource 'Invoke-AppDeployToolkit.ps1'))
        $versions = @([regex]::Matches($text, "ModuleVersion = '([^']+)'") | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
        $versions -join ',' | Should -Be $script:Lock.PSAppDeployToolkit.Version
    }
}
