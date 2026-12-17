#Requires -Version 5.1
# The managed deployment contract (ARCHITECTURE D45 and D46, docs/admin/DEPLOYMENT.md): install
# options remembered and reused, their precedence against a later local change, the rollback of
# a failed install or upgrade, restart exit codes, the detection script, and one list of exit
# codes across the setup, the toolkit, the winget manifest and the guide. Install-DLProduct runs
# for real against a %TEMP% sandbox and an HKCU test key: the module's machine locations are
# pointed there, the machine-wide steps (legacy retirement, data folder ACL, event log) are
# replaced, and the payload's engine is a stand-in that logs the task registrations it is asked
# for. Nothing here touches HKLM, Program Files, the event log or Task Scheduler.

BeforeAll {
    $script:RepoRoot = Split-Path -Path $PSScriptRoot -Parent
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    $script:ModulePath = Join-Path $script:RepoRoot 'packaging\shared\DeadLoad.Install.psm1'
    Import-Module $script:ModulePath -Force
    $script:InstallModule = Get-Module DeadLoad.Install
    $script:Detection = Join-Path $script:RepoRoot 'packaging\detection\Test-DeadLoadInstalled.ps1'
    $script:HostExe = (Get-Process -Id $PID).Path

    function script:New-DLFakePayload
    {
        # A payload shaped like the real one whose engine only logs Sync-DeadLoadSchedule calls
        # (version and action) to the file DEADLOAD_TEST_TASKLOG names.
        param ([Parameter(Mandatory)] [string]$Root, [Parameter(Mandatory)] [string]$Version)

        $engine = Join-Path $Root 'engine\DeadLoad'
        [void][System.IO.Directory]::CreateDirectory($engine)
        $manifest = "@{{`r`n    ModuleVersion = '{0}'`r`n    RootModule = 'DeadLoad.psm1'`r`n    FunctionsToExport = @('Sync-DeadLoadSchedule', 'Get-DeadLoadConfiguration')`r`n}}`r`n" -f $Version
        [System.IO.File]::WriteAllText((Join-Path $engine 'DeadLoad.psd1'), $manifest)
        $module = @'
function Sync-DeadLoadSchedule
{
    [CmdletBinding(SupportsShouldProcess)]
    param ([switch]$Register, [switch]$Remove, [string]$InstallPath)
    $action = 'Register'
    if ($Remove) { $action = 'Remove' }
    [System.IO.File]::AppendAllText($env:DEADLOAD_TEST_TASKLOG, ('{0} {1}' -f '__VERSION__', $action) + [Environment]::NewLine)
    [pscustomobject]@{ Name = 'Maintenance'; Action = $action }
}
function Get-DeadLoadConfiguration { param ([switch]$Trace) }
'@
        [System.IO.File]::WriteAllText((Join-Path $engine 'DeadLoad.psm1'), $module.Replace('__VERSION__', $Version))
        foreach ($relative in 'engine\Start-DeadLoad.ps1', 'tray\DeadLoadTray.exe', 'policy\DeadLoad.admx', 'policy\en-US\DeadLoad.adml', 'tools\DeadLoad-Diagnostic.exe')
        {
            $path = Join-Path $Root $relative
            [void][System.IO.Directory]::CreateDirectory((Split-Path -Path $path -Parent))
            [System.IO.File]::WriteAllText($path, ('{0} {1}' -f $relative, $Version))
        }
    }

    function script:Get-DLValue
    {
        # One registry value, or $null when the key or value is missing.
        param ([Parameter(Mandatory)] [string]$Path, [Parameter(Mandatory)] [string]$Name)
        if (-not (Test-Path -LiteralPath $Path)) { return $null }
        return (Get-Item -LiteralPath $Path).GetValue($Name)
    }

    function script:Get-DLKeyState
    {
        # Every value of a key as text, for before and after comparisons; '' when it is absent.
        param ([Parameter(Mandatory)] [string]$Path)
        if (-not (Test-Path -LiteralPath $Path)) { return '' }
        $key = Get-Item -LiteralPath $Path
        return ((@($key.GetValueNames()) | Sort-Object | ForEach-Object { '{0}={1}' -f $_, $key.GetValue($_) }) -join ';')
    }
}

AfterAll {
    # A fresh import puts the module's machine locations back.
    Import-Module $script:ModulePath -Force
}

Describe 'Remembered install options: record and resolution' {

    BeforeEach { $script:Key = 'HKCU:\Software\DeadLoadTest-{0}\Setup' -f [guid]::NewGuid().ToString('N') }
    AfterEach { Remove-Item -LiteralPath (Split-Path -Path $script:Key -Parent) -Recurse -Force -ErrorAction SilentlyContinue }

    It 'names the options the administrator gave, a given false included' {
        $options = Get-DLPackageOptions -Parameters @{ NoTray = 'false'; ResetOptions = 'true' }
        @($options.Explicit | Sort-Object) -join ',' | Should -Be 'NoTray,ResetOptions'
        $options.NoTray | Should -BeFalse
        $options.ResetOptions | Should -BeTrue
        @((Get-DLPackageOptions -Parameters @{}).Explicit).Count | Should -Be 0
    }

    It 'writes NoTray and InstallAdmxLocally always and ReportOnly only when it was chosen' {
        Write-DLSetupOptions -Path $script:Key -Record ([pscustomobject]@{ NoTray = $true; InstallAdmxLocally = $false; ReportOnly = $null }) -Confirm:$false
        $key = Get-Item -LiteralPath $script:Key
        $key.GetValue('NoTray') | Should -Be 1
        $key.GetValueKind('NoTray') | Should -Be 'DWord'
        $key.GetValue('InstallAdmxLocally') | Should -Be 0
        @($key.GetValueNames()) | Should -Not -Contain 'ReportOnly'
        $read = Read-DLSetupOptions -Path $script:Key
        $read.NoTray | Should -BeTrue
        $read.InstallAdmxLocally | Should -BeFalse
        $read.ReportOnly | Should -BeNullOrEmpty

        Write-DLSetupOptions -Path $script:Key -Record ([pscustomobject]@{ NoTray = $false; InstallAdmxLocally = $true; ReportOnly = $false }) -Confirm:$false
        (Read-DLSetupOptions -Path $script:Key).ReportOnly | Should -BeFalse
        (Get-Item -LiteralPath $script:Key).GetValue('ReportOnly') | Should -Be 0
    }

    It 'is removed by an uninstall, and nothing is remembered then' {
        Write-DLSetupOptions -Path $script:Key -Record ([pscustomobject]@{ NoTray = $true; InstallAdmxLocally = $true; ReportOnly = $true }) -Confirm:$false
        Remove-DLSetupOptions -Path $script:Key -Confirm:$false | Should -Be 'Removed'
        Test-Path -LiteralPath $script:Key | Should -BeFalse
        Read-DLSetupOptions -Path $script:Key | Should -BeNullOrEmpty
        Remove-DLSetupOptions -Path $script:Key -Confirm:$false | Should -Be 'Absent'
        { Remove-DLSetupOptions -Path 'HKCU:\Software\Policies\DeadLoad\Setup' -Confirm:$false } | Should -Throw '*policy key*'
    }

    It 'resolves <Case>' -ForEach @(
        @{ Case = 'nothing given, nothing remembered: off'; Given = @{}; Recorded = $null; NoTray = $false; Admx = $false; Source = 'Default'; ReportOnly = $null; RecordReportOnly = $null }
        @{ Case = 'nothing given: the remembered options'; Given = @{}; Recorded = @{ NoTray = $true; InstallAdmxLocally = $true; ReportOnly = $true }; NoTray = $true; Admx = $true; Source = 'Remembered'; ReportOnly = $null; RecordReportOnly = $true }
        @{ Case = 'a given false over a remembered true'; Given = @{ NoTray = 'false'; InstallAdmxLocally = 'false' }; Recorded = @{ NoTray = $true; InstallAdmxLocally = $true; ReportOnly = $null }; NoTray = $false; Admx = $false; Source = 'Argument'; ReportOnly = $null; RecordReportOnly = $null }
        @{ Case = 'a given ReportOnly applied and remembered'; Given = @{ ReportOnly = '0' }; Recorded = @{ NoTray = $false; InstallAdmxLocally = $false; ReportOnly = $true }; NoTray = $false; Admx = $false; Source = 'Remembered'; ReportOnly = $false; RecordReportOnly = $false }
        @{ Case = 'ResetOptions: only this run'; Given = @{ ResetOptions = 'true' }; Recorded = @{ NoTray = $true; InstallAdmxLocally = $true; ReportOnly = $true }; NoTray = $false; Admx = $false; Source = 'Default'; ReportOnly = $null; RecordReportOnly = $null }
    ) {
        $recordedObject = $null
        if ($Recorded) { $recordedObject = [pscustomobject]$Recorded }
        $resolved = Resolve-DLInstallOptions -Options (Get-DLPackageOptions -Parameters $Given) -Recorded $recordedObject
        $resolved.NoTray | Should -Be $NoTray
        $resolved.InstallAdmxLocally | Should -Be $Admx
        $resolved.Source['InstallAdmxLocally'] | Should -Be $Source
        # A remembered ReportOnly is never applied again: the local value is the live setting.
        if ($null -eq $ReportOnly) { $resolved.ReportOnly | Should -BeNullOrEmpty } else { $resolved.ReportOnly | Should -Be $ReportOnly }
        if ($null -eq $RecordReportOnly) { $resolved.Record.ReportOnly | Should -BeNullOrEmpty } else { $resolved.Record.ReportOnly | Should -Be $RecordReportOnly }
        $resolved.Record.NoTray | Should -Be $NoTray
    }

    It 'treats an options object without Explicit as given in full (callers that build it by hand)' {
        $resolved = Resolve-DLInstallOptions -Options ([pscustomobject]@{ NoTray = $false; ReportOnly = $null; InstallAdmxLocally = $true; PurgeData = $false }) -Recorded ([pscustomobject]@{ NoTray = $true; InstallAdmxLocally = $false; ReportOnly = $null })
        $resolved.NoTray | Should -BeFalse
        $resolved.InstallAdmxLocally | Should -BeTrue
    }
}

Describe 'Install-DLProduct: remembered options, rollback and restart codes' {

    BeforeEach {
        $script:Sandbox = New-DLSandbox
        $script:TestKey = 'HKCU:\Software\DeadLoadTest-{0}' -f [guid]::NewGuid().ToString('N')
        $script:Local = Join-Path $script:TestKey 'DeadLoad'
        $script:Record = Join-Path $script:TestKey 'DeadLoad\Setup'
        $script:Entry = Join-Path $script:TestKey 'Uninstall\DeadLoad'
        $script:Run = Join-Path $script:TestKey 'Run'
        $script:Definitions = Join-Path $script:Sandbox.Root 'PolicyDefinitions'
        & $script:InstallModule {
            param ($TestKey, $Definitions)
            $script:DLLocalKey = Join-Path $TestKey 'DeadLoad'
            $script:DLSetupOptionsKey = Join-Path $TestKey 'DeadLoad\Setup'
            $script:DLUninstallKey = Join-Path $TestKey 'Uninstall\DeadLoad'
            $script:DLRunKey = Join-Path $TestKey 'Run'
            $script:DLPolicyDefinitions = $Definitions
            $script:DLSessionManagerKey = Join-Path $TestKey 'Session Manager'
        } $script:TestKey $script:Definitions

        $script:Install = Join-Path $script:Sandbox.Root 'Program Files\DeadLoad'
        $script:DataPath = Join-Path $script:Sandbox.ProgramData 'DeadLoad'
        $global:DLTestStartMenu = Join-Path $script:Sandbox.Root 'Start Menu'
        [void][System.IO.Directory]::CreateDirectory($global:DLTestStartMenu)
        $global:DLTestEventSource = $false
        $script:V1 = Join-Path $script:Sandbox.Root 'payload1'
        $script:V2 = Join-Path $script:Sandbox.Root 'payload2'
        New-DLFakePayload -Root $script:V1 -Version '0.9.1'
        New-DLFakePayload -Root $script:V2 -Version '0.9.2'
        $script:Setup1 = Join-Path $script:Sandbox.Root 'DeadLoad-0.9.1-Setup.exe'
        $script:Setup2 = Join-Path $script:Sandbox.Root 'DeadLoad-0.9.2-Setup.exe'
        [System.IO.File]::WriteAllText($script:Setup1, 'setup 0.9.1')
        [System.IO.File]::WriteAllText($script:Setup2, 'setup 0.9.2')
        $script:TaskLog = Join-Path $script:Sandbox.Root 'tasks.log'
        $env:DEADLOAD_TEST_TASKLOG = $script:TaskLog
        $env:DEADLOAD_TEST_INSTALL_HOOK = $null

        Mock -ModuleName DeadLoad.Install Find-DLLegacyInstall { }
        Mock -ModuleName DeadLoad.Install Remove-DLLegacyFolder { 'Absent' }
        Mock -ModuleName DeadLoad.Install Get-DLLegacyTask { }
        Mock -ModuleName DeadLoad.Install Find-DLLegacyChocolateyPackage { }
        Mock -ModuleName DeadLoad.Install Set-DLDataAcl { [void][System.IO.Directory]::CreateDirectory($Path) }
        Mock -ModuleName DeadLoad.Install Test-DLEventSource { [bool]$global:DLTestEventSource }
        Mock -ModuleName DeadLoad.Install Register-DLEventSource {
            if ($global:DLTestEventSource) { return 'Present' }
            $global:DLTestEventSource = $true
            'Registered'
        }
        Mock -ModuleName DeadLoad.Install Unregister-DLEventSource { $global:DLTestEventSource = $false; 'Removed' }
        Mock -ModuleName DeadLoad.Install Get-DLStartMenuShortcutPath {
            $name = 'DeadLoad.lnk'
            if ($Entry -eq 'Diagnostic') { $name = 'DeadLoad diagnostic.lnk' }
            Join-Path $global:DLTestStartMenu $name
        }

        function script:Invoke-DLTestInstall
        {
            param ([Parameter(Mandatory)] [string]$Payload, [hashtable]$Parameters = @{}, [string]$Setup)
            $splat = @{ Payload = $Payload; Options = (Get-DLPackageOptions -Parameters $Parameters); InstallPath = $script:Install; DataPath = $script:DataPath; Confirm = $false }
            if ($Setup) { $splat.SetupExe = $Setup }
            return (Install-DLProduct @splat -WarningAction SilentlyContinue 6>$null)
        }

        function script:Get-DLInstallSnapshot
        {
            # Everything a rollback must put back, as comparable text.
            $state = [ordered]@{}
            foreach ($name in 'engine', 'tray', 'policy', 'tools', 'setup') { $state[$name] = Get-DLTreeState -Path (Join-Path $script:Install $name) }
            $state.Siblings = @((New-Object System.IO.DirectoryInfo $script:Install).GetDirectories() | ForEach-Object { $_.Name } | Sort-Object) -join ','
            $keys = @{ Local = $script:Local; Record = $script:Record; Entry = $script:Entry; Run = $script:Run }
            foreach ($key in $keys.Keys) { $state[$key] = Get-DLKeyState -Path $keys[$key] }
            $state.StartMenu = Get-DLTreeState -Path $global:DLTestStartMenu
            $state.Definitions = ''
            if ([System.IO.Directory]::Exists($script:Definitions)) { $state.Definitions = Get-DLTreeState -Path $script:Definitions }
            $state.EventSource = [bool]$global:DLTestEventSource
            return [pscustomobject]$state
        }
    }
    AfterEach {
        $env:DEADLOAD_TEST_INSTALL_HOOK = $null
        $env:DEADLOAD_TEST_TASKLOG = $null
        & $script:InstallModule { Remove-Module -Name DeadLoad -Force -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $script:TestKey) { Remove-Item -LiteralPath $script:TestKey -Recurse -Force }
        Remove-DLSandbox -Sandbox $script:Sandbox
        Remove-Variable -Name DLTestStartMenu, DLTestEventSource -Scope Global -ErrorAction SilentlyContinue
    }

    It 'remembers NoTray and InstallAdmxLocally and applies them to an upgrade and a repair without arguments' {
        Invoke-DLTestInstall -Payload $script:V1 -Parameters @{ NoTray = 'true'; InstallAdmxLocally = 'true' } -Setup $script:Setup1 | Out-Null
        Get-DLValue -Path $script:Record -Name 'NoTray' | Should -Be 1
        Get-DLValue -Path $script:Record -Name 'InstallAdmxLocally' | Should -Be 1
        @((Get-Item -LiteralPath $script:Record).GetValueNames()) | Should -Not -Contain 'ReportOnly'
        Get-DLValue -Path $script:Run -Name 'DeadLoadTray' | Should -BeNullOrEmpty
        $admx = Join-Path $script:Definitions 'DeadLoad.admx'
        [System.IO.File]::ReadAllText($admx) | Should -Be 'policy\DeadLoad.admx 0.9.1'

        [System.IO.File]::Delete($admx)
        $upgrade = Invoke-DLTestInstall -Payload $script:V2 -Setup $script:Setup2
        $upgrade.PreviousVersion | Should -Be '0.9.1'
        $upgrade.Options.Source['NoTray'] | Should -Be 'Remembered'
        $upgrade.Options.Source['InstallAdmxLocally'] | Should -Be 'Remembered'
        Get-DLValue -Path $script:Run -Name 'DeadLoadTray' | Should -BeNullOrEmpty
        [System.IO.File]::ReadAllText($admx) | Should -Be 'policy\DeadLoad.admx 0.9.2'

        $repair = Invoke-DLTestInstall -Payload $script:V2 -Setup $script:Setup2
        $repair.Options.NoTray | Should -BeTrue
        Get-DLValue -Path $script:Run -Name 'DeadLoadTray' | Should -BeNullOrEmpty
        Get-DLValue -Path $script:Record -Name 'NoTray' | Should -Be 1
    }

    It 'lets an explicit argument override a remembered option and remembers the new value' {
        Invoke-DLTestInstall -Payload $script:V1 -Parameters @{ NoTray = 'true' } | Out-Null
        Invoke-DLTestInstall -Payload $script:V2 -Parameters @{ NoTray = 'false' } | Out-Null
        Get-DLValue -Path $script:Run -Name 'DeadLoadTray' | Should -Be ('"{0}"' -f (Join-Path $script:Install 'tray\DeadLoadTray.exe'))
        Get-DLValue -Path $script:Record -Name 'NoTray' | Should -Be 0
        Invoke-DLTestInstall -Payload $script:V2 | Out-Null
        Get-DLValue -Path $script:Run -Name 'DeadLoadTray' | Should -Not -BeNullOrEmpty
    }

    It 'forgets every remembered option with ResetOptions and leaves the local ReportOnly value alone' {
        Invoke-DLTestInstall -Payload $script:V1 -Parameters @{ NoTray = 'true'; InstallAdmxLocally = 'true'; ReportOnly = 'true' } | Out-Null
        Get-DLValue -Path $script:Record -Name 'ReportOnly' | Should -Be 1
        Invoke-DLTestInstall -Payload $script:V1 -Parameters @{ ResetOptions = 'true' } | Out-Null
        Get-DLValue -Path $script:Record -Name 'NoTray' | Should -Be 0
        Get-DLValue -Path $script:Record -Name 'InstallAdmxLocally' | Should -Be 0
        @((Get-Item -LiteralPath $script:Record).GetValueNames()) | Should -Not -Contain 'ReportOnly'
        Get-DLValue -Path $script:Run -Name 'DeadLoadTray' | Should -Not -BeNullOrEmpty
        Get-DLValue -Path $script:Local -Name 'ReportOnly' | Should -Be 1
    }

    It 'keeps a ReportOnly value changed after the install (DeadLoad window, Set- or Reset-DeadLoadSetting) across upgrades and repairs' {
        Invoke-DLTestInstall -Payload $script:V1 -Parameters @{ ReportOnly = 'true' } | Out-Null
        Get-DLValue -Path $script:Local -Name 'ReportOnly' | Should -Be 1
        # "Clean up on schedule" saved in the DeadLoad window writes ReportOnly = 0.
        $null = New-ItemProperty -LiteralPath $script:Local -Name 'ReportOnly' -Value 0 -PropertyType DWord -Force
        Invoke-DLTestInstall -Payload $script:V2 | Out-Null
        Get-DLValue -Path $script:Local -Name 'ReportOnly' | Should -Be 0
        Get-DLValue -Path $script:Record -Name 'ReportOnly' | Should -Be 1
        # Reset-DeadLoadSetting removes the local value: the shipped default applies, and stays.
        Remove-ItemProperty -LiteralPath $script:Local -Name 'ReportOnly'
        Invoke-DLTestInstall -Payload $script:V2 | Out-Null
        @((Get-Item -LiteralPath $script:Local).GetValueNames()) | Should -Not -Contain 'ReportOnly'
        # Only the administrator's explicit argument changes it again.
        Invoke-DLTestInstall -Payload $script:V2 -Parameters @{ ReportOnly = 'true' } | Out-Null
        Get-DLValue -Path $script:Local -Name 'ReportOnly' | Should -Be 1
    }

    It 'keeps the options of an install that remembered nothing (an upgrade from 0.2.0)' {
        Invoke-DLTestInstall -Payload $script:V1 -Parameters @{ NoTray = 'true'; InstallAdmxLocally = 'true' } | Out-Null
        Remove-Item -LiteralPath $script:Record -Force
        $upgrade = Invoke-DLTestInstall -Payload $script:V2
        $upgrade.Options.Source['NoTray'] | Should -Be 'Inferred'
        $upgrade.Options.NoTray | Should -BeTrue
        $upgrade.Options.InstallAdmxLocally | Should -BeTrue
        Get-DLValue -Path $script:Run -Name 'DeadLoadTray' | Should -BeNullOrEmpty
        Get-DLValue -Path $script:Record -Name 'NoTray' | Should -Be 1
    }

    It 'rolls a failed upgrade back to the previous version: files, tasks, registry, entry, setup copy, shortcuts, record' {
        Invoke-DLTestInstall -Payload $script:V1 -Parameters @{ InstallAdmxLocally = 'true' } -Setup $script:Setup1 | Out-Null
        $before = Get-DLInstallSnapshot
        $before.Entry | Should -Match 'DisplayVersion=0\.9\.1'
        $before.StartMenu | Should -Match 'DeadLoad\.lnk'
        [System.IO.File]::WriteAllText($script:TaskLog, '')

        $env:DEADLOAD_TEST_INSTALL_HOOK = '0.9.2:Fail'
        { Invoke-DLTestInstall -Payload $script:V2 -Setup $script:Setup2 } | Should -Throw '*forced failure*'

        $after = Get-DLInstallSnapshot
        foreach ($property in $before.PSObject.Properties) { $after.($property.Name) | Should -Be $property.Value -Because $property.Name }
        Get-DLTreeState -Path (Join-Path $script:Install 'engine') | Should -Be (Get-DLTreeState -Path (Join-Path $script:V1 'engine'))
        # The new engine registered its tasks; the restored engine registered its own again.
        @([System.IO.File]::ReadAllLines($script:TaskLog) | Where-Object { $_ }) -join ',' | Should -Be '0.9.2 Register,0.9.1 Register'
    }

    It 'removes everything a failed first install added' {
        $env:DEADLOAD_TEST_INSTALL_HOOK = '0.9.1:Fail'
        { Invoke-DLTestInstall -Payload $script:V1 -Parameters @{ InstallAdmxLocally = 'true' } -Setup $script:Setup1 } | Should -Throw '*forced failure*'

        [System.IO.Directory]::Exists($script:Install) | Should -BeFalse
        [System.IO.Directory]::Exists($script:DataPath) | Should -BeFalse
        foreach ($key in $script:Local, $script:Record, $script:Entry, $script:Run) { Test-Path -LiteralPath $key | Should -BeFalse -Because $key }
        @([System.IO.Directory]::GetFiles($global:DLTestStartMenu)).Count | Should -Be 0
        [System.IO.File]::Exists((Join-Path $script:Definitions 'DeadLoad.admx')) | Should -BeFalse
        $global:DLTestEventSource | Should -BeFalse
        @([System.IO.File]::ReadAllLines($script:TaskLog) | Where-Object { $_ }) -join ',' | Should -Be '0.9.1 Register,0.9.1 Remove'
    }

    It 'ignores the test hook for any other version' {
        $env:DEADLOAD_TEST_INSTALL_HOOK = '0.9.9:Fail'
        (Invoke-DLTestInstall -Payload $script:V1).Version | Should -Be '0.9.1'
        $env:DEADLOAD_TEST_INSTALL_HOOK = 'not-a-hook'
        (Invoke-DLTestInstall -Payload $script:V1).Version | Should -Be '0.9.1'
    }

    It 'passes restart code <Code> from the legacy MSI removal on, without restarting' -ForEach @(
        @{ Code = 3010 }
        @{ Code = 1641 }
    ) {
        Mock -ModuleName DeadLoad.Install Find-DLLegacyInstall { [pscustomobject]@{ ProductCode = '{DCD33BCE-C996-4E9B-9044-B77CCCB33EAD}'; DisplayName = 'Get-FreeSpace'; DisplayVersion = '1.3.5.0' } }
        Mock -ModuleName DeadLoad.Install Invoke-DLMsiExec ([scriptblock]::Create('return {0}' -f $Code))
        (Invoke-DLTestInstall -Payload $script:V1).RestartExitCode | Should -Be $Code
    }

    It 'cancels the deletes an uninstall queued for the next restart in the install folder before it copies files' {
        $manager = Join-Path $script:TestKey 'Session Manager'
        $null = New-Item -Path $manager -Force
        $queued = @(('\??\{0}\tray\DeadLoadTray.exe' -f $script:Install), '', 'C:\Other\keep.dll', '')
        $null = New-ItemProperty -LiteralPath $manager -Name 'PendingFileRenameOperations' -Value $queued -PropertyType MultiString
        Invoke-DLTestInstall -Payload $script:V1 | Out-Null
        Test-Path -LiteralPath $manager | Should -BeTrue
        @((Get-Item -LiteralPath $manager).GetValue('PendingFileRenameOperations')) | Should -Be @('C:\Other\keep.dll', '')
    }

    It 'reports no restart code for a plain install, and the code the test hook names' {
        (Invoke-DLTestInstall -Payload $script:V1).RestartExitCode | Should -Be 0
        $env:DEADLOAD_TEST_INSTALL_HOOK = '0.9.1:3010'
        (Invoke-DLTestInstall -Payload $script:V1).RestartExitCode | Should -Be 3010
    }

    Context 'Detection script' {

        BeforeEach {
            $script:RelativeKey = $script:TestKey.Substring('HKCU:\'.Length)
            function script:Invoke-DLDetection
            {
                param ([string]$MinimumVersion = '', [string]$Bitness = 'Native')
                $exe = $script:HostExe
                # Intune runs detection scripts as 32-bit processes by default.
                if ($Bitness -eq '32') { $exe = Join-Path $env:SystemRoot 'SysWOW64\WindowsPowerShell\v1.0\powershell.exe' }
                $arguments = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $script:Detection,
                    '-InstallPath', $script:Install, '-UninstallKey', ('{0}\Uninstall\DeadLoad' -f $script:RelativeKey), '-LocalKey', ('{0}\DeadLoad' -f $script:RelativeKey), '-Hive', 'CurrentUser')
                # Windows PowerShell drops an empty argument to a native command: name it only with a value.
                if ($MinimumVersion) { $arguments += @('-MinimumVersion', $MinimumVersion) }
                # Windows PowerShell turns redirected native stderr into an error under Stop.
                $ErrorActionPreference = 'Continue'
                $output = @(& $exe @arguments 2>$null)
                return [pscustomobject]@{ Exit = $LASTEXITCODE; Output = ($output -join "`n") }
            }
        }

        It 'is false before any install, with nothing on STDOUT' {
            $result = Invoke-DLDetection -MinimumVersion '0.9.1'
            $result.Exit | Should -Be 1
            $result.Output | Should -BeNullOrEmpty
        }

        It 'is true after an install, an upgrade and a repair, for that version or earlier only' {
            Invoke-DLTestInstall -Payload $script:V1 -Setup $script:Setup1 | Out-Null
            (Invoke-DLDetection -MinimumVersion '0.9.1').Exit | Should -Be 0
            (Invoke-DLDetection -MinimumVersion '0.9.2').Exit | Should -Be 1
            Invoke-DLTestInstall -Payload $script:V2 -Setup $script:Setup2 | Out-Null
            $result = Invoke-DLDetection -MinimumVersion '0.9.2'
            $result.Exit | Should -Be 0
            $result.Output | Should -Be 'DeadLoad 0.9.2 is installed (Apps and features entry 0.9.2).'
            Invoke-DLTestInstall -Payload $script:V2 -Setup $script:Setup2 | Out-Null
            (Invoke-DLDetection).Exit | Should -Be 0
        }

        It 'is true for a Chocolatey install, which has no Apps and features entry' {
            Invoke-DLTestInstall -Payload $script:V1 | Out-Null
            Test-Path -LiteralPath $script:Entry | Should -BeFalse
            (Invoke-DLDetection -MinimumVersion '0.9.1').Output | Should -Be 'DeadLoad 0.9.1 is installed (HKLM\SOFTWARE\DeadLoad Version 0.9.1).'
        }

        It 'is false after an uninstall, though local settings stay' {
            Invoke-DLTestInstall -Payload $script:V1 -Parameters @{ ReportOnly = 'true' } -Setup $script:Setup1 | Out-Null
            # The uninstall steps that remove the rule's evidence, at the test locations.
            Remove-DLUninstallEntry -Path $script:Entry -Confirm:$false | Should -Be 'Removed'
            Remove-DLSetupOptions -Path $script:Record -Confirm:$false | Should -Be 'Removed'
            Remove-DLLocalRegistry -Path $script:Local -Confirm:$false | Should -Be 'Kept'
            [void](Remove-DLProductTree -Path $script:Install -Confirm:$false)
            Test-Path -LiteralPath $script:Local | Should -BeTrue
            (Invoke-DLDetection -MinimumVersion '0.9.1').Exit | Should -Be 1
        }

        It 'is false when the engine is gone even though the entry stayed' {
            Invoke-DLTestInstall -Payload $script:V1 -Setup $script:Setup1 | Out-Null
            [void](Remove-DLProductTree -Path (Join-Path $script:Install 'engine') -Confirm:$false)
            (Invoke-DLDetection -MinimumVersion '0.9.1').Exit | Should -Be 1
        }

        It 'reads the 64-bit locations from a 32-bit PowerShell' -Skip:(-not (Test-Path -LiteralPath (Join-Path $env:SystemRoot 'SysWOW64\WindowsPowerShell\v1.0\powershell.exe'))) {
            Invoke-DLTestInstall -Payload $script:V1 -Setup $script:Setup1 | Out-Null
            (Invoke-DLDetection -MinimumVersion '0.9.1' -Bitness '32').Exit | Should -Be 0
        }

        It 'refuses a MinimumVersion that is not a version' {
            (Invoke-DLDetection -MinimumVersion 'latest').Exit | Should -Be 2
        }
    }
}

Describe 'Clear-DLPendingDelete' {

    BeforeEach {
        $script:Key = 'HKCU:\Software\DeadLoadTest-{0}' -f [guid]::NewGuid().ToString('N')
        $null = New-Item -Path $script:Key -Force
        $script:Root = 'C:\Program Files\DeadLoad'
        function script:Set-DLPending { param ([string[]]$Entries) $null = New-ItemProperty -LiteralPath $script:Key -Name 'PendingFileRenameOperations' -Value $Entries -PropertyType MultiString -Force }
        function script:Get-DLPending { return @((Get-Item -LiteralPath $script:Key).GetValue('PendingFileRenameOperations')) }
    }
    AfterEach { Remove-Item -LiteralPath $script:Key -Recurse -Force }

    It 'removes only delete pairs under the install folder, prefixed or plain, any case, and keeps every other pair in order' {
        Set-DLPending -Entries @(
            '\??\C:\Users\x\AppData\Local\Temp\DeadLoad-Setup-0123.dlold', ''
            '\??\C:\Program Files\DeadLoad\setup\DeadLoad-Setup.exe', ''
            '\??\C:\Program Files\Vendor\a.dll', '!\??\C:\Program Files\Vendor\b.dll'
            'c:\program files\deadload\tray\DeadLoadTray.exe', ''
            '\??\C:\Program Files\DeadLoad\tray\x.dll', '!\??\C:\Program Files\DeadLoad\tray\y.dll'
            '\??\C:\Program Files\DeadLoadOther\z.dll', ''
            '\??\C:\Program Files\DeadLoad', ''
        )
        Clear-DLPendingDelete -InstallPath $script:Root -Path $script:Key -Confirm:$false 6>$null | Should -Be 3
        Get-DLPending | Should -Be @(
            '\??\C:\Users\x\AppData\Local\Temp\DeadLoad-Setup-0123.dlold', ''
            '\??\C:\Program Files\Vendor\a.dll', '!\??\C:\Program Files\Vendor\b.dll'
            '\??\C:\Program Files\DeadLoad\tray\x.dll', '!\??\C:\Program Files\DeadLoad\tray\y.dll'
            '\??\C:\Program Files\DeadLoadOther\z.dll', ''
        )
        (Get-Item -LiteralPath $script:Key).GetValueKind('PendingFileRenameOperations') | Should -Be 'MultiString'
    }

    It 'leaves the value untouched when nothing is under the install folder' {
        Set-DLPending -Entries @('\??\C:\Temp\a.tmp', '')
        $before = (Get-Item -LiteralPath $script:Key).GetValue('PendingFileRenameOperations')
        Clear-DLPendingDelete -InstallPath $script:Root -Path $script:Key -Confirm:$false | Should -Be 0
        Get-DLPending | Should -Be @($before)
    }

    It 'removes the value when every pair was a delete under the install folder, and tolerates its absence' {
        Set-DLPending -Entries @('\??\C:\Program Files\DeadLoad\tools\DeadLoad-Diagnostic.exe', '')
        Clear-DLPendingDelete -InstallPath $script:Root -Path $script:Key -Confirm:$false 6>$null | Should -Be 1
        @((Get-Item -LiteralPath $script:Key).GetValueNames()) | Should -Not -Contain 'PendingFileRenameOperations'
        Clear-DLPendingDelete -InstallPath $script:Root -Path $script:Key -Confirm:$false | Should -Be 0
    }

    It 'leaves a list with an odd number of entries alone' {
        Set-DLPending -Entries @('\??\C:\Program Files\DeadLoad\a.dll', '', 'C:\b')
        Clear-DLPendingDelete -InstallPath $script:Root -Path $script:Key -Confirm:$false -WarningAction SilentlyContinue | Should -Be 0
        @(Get-DLPending).Count | Should -Be 3
    }
}

Describe 'Exit codes: one list in the setup, the toolkit, the winget manifest and the guide' {

    BeforeAll {
        function script:Get-DLDocumentedCodes
        {
            # The codes of a script's .NOTES "Exit codes:" sentence.
            param ([Parameter(Mandatory)] [string]$Path)
            $tokens = $null
            $errors = $null
            $notes = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors).GetHelpContent().Notes
            return @([regex]::Matches(($notes -replace '\s+', ' '), '(?:Exit codes: |; )(\d+) ') | ForEach-Object { [int]$_.Groups[1].Value } | Sort-Object)
        }
        $script:Wrapper = Get-DLDocumentedCodes -Path (Join-Path $script:RepoRoot 'packaging\setup\DeadLoad-Setup.ps1')
        $script:Toolkit = Get-DLDocumentedCodes -Path (Join-Path $script:RepoRoot 'packaging\setup\Invoke-AppDeployToolkit.ps1')
    }

    It 'the setup documents the toolkit''s codes plus its own two (87, 69001), 3010 and 1641 among them' {
        @(@($script:Toolkit) + 87 + 69001 | Sort-Object) | Should -Be $script:Wrapper
        $script:Wrapper | Should -Contain 3010
        $script:Wrapper | Should -Contain 1641
    }

    It 'the toolkit treats 3010 and 1641 as restart codes and 0 alone as success' {
        $text = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'packaging\setup\Invoke-AppDeployToolkit.ps1'))
        $text | Should -Match 'AppRebootExitCodes = @\(1641, 3010\)'
        $text | Should -Match 'AppSuccessExitCodes = @\(0\)'
    }

    It 'docs/admin/DEPLOYMENT.md has one row for every code, and no other' {
        $guide = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'docs\admin\DEPLOYMENT.md'))
        $section = [regex]::Match($guide, '(?s)## Exit codes\n(.*?)\n## ').Groups[1].Value
        $rows = @([regex]::Matches($section, '(?m)^\| (\d+) \|') | ForEach-Object { [int]$_.Groups[1].Value } | Sort-Object)
        $rows | Should -Be $script:Wrapper
    }

    It 'the winget manifest maps every non-zero code the setup documents' {
        $sandbox = New-DLSandbox
        try
        {
            $setup = Join-Path $sandbox.Root 'DeadLoad-0.0.1-Setup.exe'
            New-DLTestFile -Path $setup -Bytes 16 | Out-Null
            $out = Join-Path $sandbox.Root 'manifest'
            [void](& (Join-Path $script:RepoRoot 'build\New-DeadLoadWingetManifest.ps1') -Version '0.0.1' -InstallerPath $setup -OutputPath $out)
            $text = [System.IO.File]::ReadAllText((Join-Path $out 'DeadLoad.DeadLoad.installer.yaml'))
            @([regex]::Matches($text, '(?m)^- InstallerReturnCode: (\d+)$') | ForEach-Object { [int]$_.Groups[1].Value } | Sort-Object) | Should -Be @($script:Wrapper | Where-Object { $_ -ne 0 })
            $text | Should -Match '(?m)^- InstallerReturnCode: 1641\r?\n  ReturnResponse: rebootInitiated$'
        }
        finally { Remove-DLSandbox -Sandbox $sandbox }
    }
}
