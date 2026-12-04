#Requires -Version 5.1
# Local settings writer (ARCHITECTURE D28, D33): Set-/Reset-DeadLoadSetting and
# Get-/Enable-/Disable-DeadLoadCategory through the engine's real catalog and config reader. The
# registry read and write seams, elevation, the event log and Task Scheduler are mocked, so no
# test touches HKLM; one test drives the real write seam against a throwaway HKCU key.

BeforeAll {
    $script:RepoRoot = Split-Path -Path $PSScriptRoot -Parent
    Import-Module (Join-Path $script:RepoRoot 'src\engine\DeadLoad\DeadLoad.psd1') -Force
    $script:module = Get-Module DeadLoad

    function Get-TestValue
    {
        param ([string]$Root, [string]$SubKey, [string]$Name)
        $values = $global:DLTestRegistry[('{0}|{1}' -f $Root, $SubKey)]
        if (-not $values) { return $null }
        return $values[$Name]
    }
}

AfterAll {
    Remove-Variable -Name DLTestRegistry, DLTestKinds -Scope Global -ErrorAction SilentlyContinue
    Remove-Module DeadLoad -Force -ErrorAction SilentlyContinue
}

Describe 'Local settings cmdlets' {

    BeforeEach {
        $global:DLTestRegistry = @{}
        $global:DLTestKinds = @{}
        Mock -ModuleName DeadLoad Get-DLRegistryKeyValues {
            $values = $global:DLTestRegistry[('{0}|{1}' -f $Root, $SubKey)]
            if ($values) { return $values.Clone() }
            return @{}
        }
        Mock -ModuleName DeadLoad Set-DLLocalRegistryValue {
            $table = 'Local|{0}' -f $SubKey
            if (-not $global:DLTestRegistry.ContainsKey($table)) { $global:DLTestRegistry[$table] = @{} }
            $global:DLTestRegistry[$table][$Name] = $Value
            $global:DLTestKinds[('{0}\{1}' -f $SubKey, $Name)] = $Kind
        }
        Mock -ModuleName DeadLoad Remove-DLLocalRegistryValue {
            $table = 'Local|{0}' -f $SubKey
            if ($global:DLTestRegistry.ContainsKey($table)) { $global:DLTestRegistry[$table].Remove($Name) }
        }
        Mock -ModuleName DeadLoad Test-DLElevated { $true }
        Mock -ModuleName DeadLoad Get-DLCallerIdentity { 'TESTHOST\admin' }
        Mock -ModuleName DeadLoad Write-DLEvent { }
        Mock -ModuleName DeadLoad Test-DLScheduleInstalled { $false }
        Mock -ModuleName DeadLoad Sync-DeadLoadSchedule {
            [pscustomobject]@{ Name = 'Maintenance'; Action = 'Updated' }
            [pscustomobject]@{ Name = 'PressureCheck'; Action = 'Unchanged' }
            [pscustomobject]@{ Name = 'OnDemand'; Action = 'Unchanged' }
        }
    }

    Context 'Set-DeadLoadSetting' {

        It 'writes a valid value and returns the change with its effective value' {
            $row = Set-DeadLoadSetting -Name 'General\ReportOnly' -Value 1 -InformationAction SilentlyContinue
            Get-TestValue -Root Local -SubKey '' -Name 'ReportOnly' | Should -Be 1
            $global:DLTestKinds['\ReportOnly'] | Should -Be 'DWord'
            $row.Name | Should -Be 'General\ReportOnly'
            $row.OldValue | Should -BeNullOrEmpty
            $row.NewValue | Should -Be 1
            $row.EffectiveValue | Should -Be 1
            $row.EffectiveSource | Should -Be 'Local'
            @($row.PSObject.Properties.Name) -join ',' | Should -Be 'Name,OldValue,NewValue,EffectiveValue,EffectiveSource'
        }

        It 'accepts <Name> = <Value> and stores <Stored> as <Kind>' -ForEach @(
            @{ Name = 'Schedule\MaintenanceTime'; Value = '04:00'; SubKey = 'Schedule'; ValueName = 'MaintenanceTime'; Stored = '04:00'; Kind = 'String' }
            @{ Name = 'schedule\maintenancedays'; Value = 'Monday, Thursday'; SubKey = 'Schedule'; ValueName = 'MaintenanceDays'; Stored = 'Monday,Thursday'; Kind = 'String' }
            @{ Name = 'TimeBudgetMinutes'; Value = '45'; SubKey = ''; ValueName = 'TimeBudgetMinutes'; Stored = 45; Kind = 'DWord' }
            @{ Name = 'Tray\NotifyOnCompletion'; Value = $true; SubKey = 'Tray'; ValueName = 'NotifyOnCompletion'; Stored = 1; Kind = 'DWord' }
            @{ Name = 'General\OnDemandMode'; Value = 'PressureCheck'; SubKey = ''; ValueName = 'OnDemandMode'; Stored = 'PressureCheck'; Kind = 'String' }
            @{ Name = 'Categories\autocad.movebak\Folders'; Value = '{UserProfile}\CAD Backups;D:\CAD\Backups'; SubKey = 'Categories\autocad.movebak'; ValueName = 'Folders'; Stored = '{UserProfile}\CAD Backups;D:\CAD\Backups'; Kind = 'String' }
        ) {
            $null = Set-DeadLoadSetting -Name $Name -Value $Value -InformationAction SilentlyContinue
            Get-TestValue -Root Local -SubKey $SubKey -Name $ValueName | Should -Be $Stored
            $global:DLTestKinds[('{0}\{1}' -f $SubKey, $ValueName)] | Should -Be $Kind
        }

        It 'rejects <Name> = <Value> and writes nothing' -ForEach @(
            @{ Name = 'General\TimeBudgetMinutes'; Value = 0; Reason = '*below minimum*' }
            @{ Name = 'General\ReportOnly'; Value = 2; Reason = '*expected 0 or 1*' }
            @{ Name = 'Schedule\MaintenanceTime'; Value = '25:00'; Reason = '*HH:mm*' }
            @{ Name = 'Schedule\MaintenanceDays'; Value = 'Someday'; Reason = '*not a day name*' }
            @{ Name = 'General\OnDemandMode'; Value = 'User'; Reason = '*expected one of*' }
            @{ Name = 'Categories\autocad.movebak\Folders'; Value = '\\server\share'; Reason = '*network paths*' }
        ) {
            { Set-DeadLoadSetting -Name $Name -Value $Value } | Should -Throw $Reason
            Should -Invoke -ModuleName DeadLoad Set-DLLocalRegistryValue -Times 0 -Exactly
            Should -Invoke -ModuleName DeadLoad Write-DLEvent -Times 0 -Exactly
        }

        It 'rejects the unknown name <Name>' -ForEach @(
            @{ Name = 'General\NoSuchSetting'; Reason = '*Unknown setting*' }
            @{ Name = 'Nowhere\ReportOnly'; Reason = '*Unknown setting*' }
            @{ Name = 'Categories\no.such.category\Enabled'; Reason = '*Unknown category id*' }
            @{ Name = 'Categories\revit.journals\NoSuchSetting'; Reason = '*Unknown category setting*' }
            @{ Name = 'Categories\revit.journals\Folders'; Reason = '*not a setting of revit.journals*' }
            @{ Name = 'CustomTargets\Mine'; Reason = '*Unknown setting*' }
        ) {
            { Set-DeadLoadSetting -Name $Name -Value 1 } | Should -Throw $Reason
            Should -Invoke -ModuleName DeadLoad Set-DLLocalRegistryValue -Times 0 -Exactly
        }

        It 'writes a value policy also sets, warns that policy wins, and shows the effective value' {
            $global:DLTestRegistry['MachinePolicy|'] = @{ ReportOnly = 1 }
            $row = Set-DeadLoadSetting -Name 'General\ReportOnly' -Value 0 -WarningVariable warnings -WarningAction SilentlyContinue -InformationAction SilentlyContinue
            Get-TestValue -Root Local -SubKey '' -Name 'ReportOnly' | Should -Be 0
            $global:DLTestRegistry['MachinePolicy|'].ReportOnly | Should -Be 1
            $row.EffectiveValue | Should -Be 1
            $row.EffectiveSource | Should -Be 'Policy'
            @($warnings).Count | Should -Be 1
            [string]$warnings[0] | Should -Match 'Group Policy'
            [string]$warnings[0] | Should -Match 'effective value stays "1" \(Policy\)'
        }

        It 'records each change in event 1004 with the old and new value and the account' {
            $global:DLTestRegistry['Local|Schedule'] = @{ MaintenanceTime = '03:00' }
            $null = Set-DeadLoadSetting -Name 'Schedule\MaintenanceTime' -Value '04:30' -InformationAction SilentlyContinue
            Should -Invoke -ModuleName DeadLoad Write-DLEvent -Times 1 -Exactly -ParameterFilter {
                $Id -eq 1004 -and $Level -eq 'Information' -and $Message -match 'Schedule\\MaintenanceTime from 03:00 to 04:30' -and $Message -match 'TESTHOST\\admin' -and $Message -match 'Set-DeadLoadSetting'
            }
        }

        It 'does not rewrite or log a value that is already set' {
            $global:DLTestRegistry['Local|'] = @{ ReportOnly = 1 }
            $row = Set-DeadLoadSetting -Name 'General\ReportOnly' -Value 1 -InformationAction SilentlyContinue
            $row.OldValue | Should -Be 1
            $row.NewValue | Should -Be 1
            Should -Invoke -ModuleName DeadLoad Set-DLLocalRegistryValue -Times 0 -Exactly
            Should -Invoke -ModuleName DeadLoad Write-DLEvent -Times 0 -Exactly
        }

        It 'refuses to write without administrator rights' {
            Mock -ModuleName DeadLoad Test-DLElevated { $false }
            { Set-DeadLoadSetting -Name 'General\ReportOnly' -Value 0 } | Should -Throw '*administrator*'
            Should -Invoke -ModuleName DeadLoad Set-DLLocalRegistryValue -Times 0 -Exactly
            Should -Invoke -ModuleName DeadLoad Write-DLEvent -Times 0 -Exactly
        }

        It 'writes nothing and logs nothing under -WhatIf' {
            Mock -ModuleName DeadLoad Test-DLScheduleInstalled { $true }
            $out = @(Set-DeadLoadSetting -Name 'Schedule\MaintenanceTime' -Value '05:00' -WhatIf)
            $out.Count | Should -Be 0
            Should -Invoke -ModuleName DeadLoad Set-DLLocalRegistryValue -Times 0 -Exactly
            Should -Invoke -ModuleName DeadLoad Write-DLEvent -Times 0 -Exactly
            Should -Invoke -ModuleName DeadLoad Sync-DeadLoadSchedule -Times 0 -Exactly
        }

        It 'still rejects an invalid value under -WhatIf' {
            { Set-DeadLoadSetting -Name 'Schedule\MaintenanceTime' -Value 'noon' -WhatIf } | Should -Throw '*HH:mm*'
        }
    }

    Context 'Schedule re-apply' {

        It 're-applies the tasks at once after <Name> when they exist, and says so' -ForEach @(
            @{ Name = 'Schedule\MaintenanceTime'; Value = '04:00' }
            @{ Name = 'General\TimeBudgetMinutes'; Value = 30 }
        ) {
            Mock -ModuleName DeadLoad Test-DLScheduleInstalled { $true }
            $null = Set-DeadLoadSetting -Name $Name -Value $Value -InformationAction SilentlyContinue -InformationVariable info
            Should -Invoke -ModuleName DeadLoad Sync-DeadLoadSchedule -Times 1 -Exactly
            ($info | ForEach-Object { [string]$_.MessageData }) -join ' ' | Should -Match 'Scheduled tasks re-applied: Maintenance Updated'
        }

        It 'only writes on a machine without the tasks' {
            $null = Set-DeadLoadSetting -Name 'Schedule\MaintenanceTime' -Value '04:00' -InformationAction SilentlyContinue -InformationVariable info
            Get-TestValue -Root Local -SubKey 'Schedule' -Name 'MaintenanceTime' | Should -Be '04:00'
            Should -Invoke -ModuleName DeadLoad Sync-DeadLoadSchedule -Times 0 -Exactly
            ($info | ForEach-Object { [string]$_.MessageData }) -join ' ' | Should -Match 'No DeadLoad scheduled tasks'
        }

        It 'does not touch the tasks for a setting outside the schedule' {
            Mock -ModuleName DeadLoad Test-DLScheduleInstalled { $true }
            $null = Set-DeadLoadSetting -Name 'General\ReportOnly' -Value 0 -InformationAction SilentlyContinue
            Should -Invoke -ModuleName DeadLoad Sync-DeadLoadSchedule -Times 0 -Exactly
        }

        It 'syncs once for several schedule resets' {
            Mock -ModuleName DeadLoad Test-DLScheduleInstalled { $true }
            $global:DLTestRegistry['Local|Schedule'] = @{ MaintenanceTime = '04:00'; MaintenanceDays = 'Monday' }
            $rows = @(Reset-DeadLoadSetting -Name 'Schedule\MaintenanceTime', 'Schedule\MaintenanceDays' -InformationAction SilentlyContinue)
            $rows.Count | Should -Be 2
            Should -Invoke -ModuleName DeadLoad Sync-DeadLoadSchedule -Times 1 -Exactly
        }
    }

    Context 'Reset-DeadLoadSetting' {

        It 'removes the local value so the default applies again' {
            $global:DLTestRegistry['Local|'] = @{ ReportOnly = 1; TimeBudgetMinutes = 45 }
            $row = Reset-DeadLoadSetting -Name 'General\ReportOnly' -InformationAction SilentlyContinue
            $global:DLTestRegistry['Local|'].ContainsKey('ReportOnly') | Should -BeFalse
            $global:DLTestRegistry['Local|'].TimeBudgetMinutes | Should -Be 45
            $row.OldValue | Should -Be 1
            $row.NewValue | Should -BeNullOrEmpty
            $row.EffectiveValue | Should -Be 0
            $row.EffectiveSource | Should -Be 'Default'
            Should -Invoke -ModuleName DeadLoad Write-DLEvent -Times 1 -Exactly -ParameterFilter { $Id -eq 1004 -and $Message -match 'General\\ReportOnly from 1 to \(not set\)' -and $Message -match 'Reset-DeadLoadSetting' }
        }

        It 'reports a setting with no local value unchanged and logs nothing' {
            $row = Reset-DeadLoadSetting -Name 'Tray\CollectDays' -InformationAction SilentlyContinue
            $row.OldValue | Should -BeNullOrEmpty
            Should -Invoke -ModuleName DeadLoad Remove-DLLocalRegistryValue -Times 0 -Exactly
            Should -Invoke -ModuleName DeadLoad Write-DLEvent -Times 0 -Exactly
        }

        It 'never removes a policy value' {
            $global:DLTestRegistry['MachinePolicy|'] = @{ ReportOnly = 1 }
            $global:DLTestRegistry['Local|'] = @{ ReportOnly = 0 }
            $row = Reset-DeadLoadSetting -Name 'ReportOnly' -InformationAction SilentlyContinue
            $global:DLTestRegistry['MachinePolicy|'].ReportOnly | Should -Be 1
            $row.EffectiveSource | Should -Be 'Policy'
        }

        It 'refuses without administrator rights and writes nothing under -WhatIf' {
            $global:DLTestRegistry['Local|'] = @{ ReportOnly = 1 }
            Mock -ModuleName DeadLoad Test-DLElevated { $false }
            { Reset-DeadLoadSetting -Name 'General\ReportOnly' } | Should -Throw '*administrator*'
            $null = Reset-DeadLoadSetting -Name 'General\ReportOnly' -WhatIf
            $global:DLTestRegistry['Local|'].ReportOnly | Should -Be 1
            Should -Invoke -ModuleName DeadLoad Remove-DLLocalRegistryValue -Times 0 -Exactly
        }
    }

    Context 'Categories' {

        It 'enables and disables a category in the local layer' {
            $row = Enable-DeadLoadCategory -Id 'autocad.movebak' -InformationAction SilentlyContinue
            Get-TestValue -Root Local -SubKey 'Categories\autocad.movebak' -Name 'Enabled' | Should -Be 1
            $global:DLTestKinds['Categories\autocad.movebak\Enabled'] | Should -Be 'DWord'
            $row.Name | Should -Be 'Categories\autocad.movebak\Enabled'
            $row.EffectiveValue | Should -Be 1
            $row.EffectiveSource | Should -Be 'Local'

            $row = Disable-DeadLoadCategory -Id 'autocad.movebak' -InformationAction SilentlyContinue
            Get-TestValue -Root Local -SubKey 'Categories\autocad.movebak' -Name 'Enabled' | Should -Be 0
            $row.OldValue | Should -Be 1
            $row.EffectiveValue | Should -Be 0
            Should -Invoke -ModuleName DeadLoad Write-DLEvent -Times 2 -Exactly -ParameterFilter { $Id -eq 1004 }
        }

        It 'lists each category with its risk, state and the source of Enabled' {
            $null = Enable-DeadLoadCategory -Id 'autocad.movebak' -InformationAction SilentlyContinue
            $global:DLTestRegistry['MachinePolicy|Categories\revit.webcache'] = @{ Enabled = 0 }
            $all = @(Get-DeadLoadCategory)
            $all.Count | Should -BeGreaterThan 10
            @($all[0].PSObject.Properties.Name) -join ',' | Should -Be 'Id,DisplayName,Risk,Enabled,EnabledSource'
            $movebak = $all | Where-Object Id -eq 'autocad.movebak'
            $movebak.DisplayName | Should -Not -BeNullOrEmpty
            $movebak.Risk | Should -Be 'Restricted'
            $movebak.Enabled | Should -BeTrue
            $movebak.EnabledSource | Should -Be 'Local'
            $webcache = $all | Where-Object Id -eq 'revit.webcache'
            $webcache.Enabled | Should -BeFalse
            $webcache.EnabledSource | Should -Be 'Policy'
            ($all | Where-Object Id -eq 'revit.journals').EnabledSource | Should -Be 'Default'
            @(Get-DeadLoadCategory -Id 'autocad.*' | ForEach-Object { $_.Id }) | Should -Contain 'autocad.movebak'
            @(Get-DeadLoadCategory -Id 'autocad.*' | Where-Object { $_.Id -notlike 'autocad.*' }).Count | Should -Be 0
        }

        It 'takes Get-DeadLoadCategory output from the pipeline' {
            $rows = @(Get-DeadLoadCategory -Id 'autodesk.cer', 'autodesk.installlogs' | Disable-DeadLoadCategory -InformationAction SilentlyContinue)
            $rows.Count | Should -Be 2
            Get-TestValue -Root Local -SubKey 'Categories\autodesk.cer' -Name 'Enabled' | Should -Be 0
            Get-TestValue -Root Local -SubKey 'Categories\autodesk.installlogs' -Name 'Enabled' | Should -Be 0
        }

        It 'rejects an unknown category id' {
            { Enable-DeadLoadCategory -Id 'no.such.category' } | Should -Throw '*Unknown category id*'
            Should -Invoke -ModuleName DeadLoad Set-DLLocalRegistryValue -Times 0 -Exactly
        }

        It 'accepts a custom target id, defined or not yet' {
            $global:DLTestRegistry['MachinePolicy|CustomTargets'] = @{ LogDump = 'Path={LocalAppData}\Vendor\Logs;Include=*.log;AgeDays=30' }
            $row = Disable-DeadLoadCategory -Id 'custom.LogDump' -InformationAction SilentlyContinue
            $row.EffectiveSource | Should -Be 'Local'
            $row.EffectiveValue | Should -Be 0
            $row = Enable-DeadLoadCategory -Id 'custom.Later' -InformationAction SilentlyContinue -InformationVariable info
            Get-TestValue -Root Local -SubKey 'Categories\custom.Later' -Name 'Enabled' | Should -Be 1
            $row.EffectiveSource | Should -BeNullOrEmpty
            ($info | ForEach-Object { [string]$_.MessageData }) -join ' ' | Should -Match 'custom.Later'
        }

        It 'refuses without administrator rights' {
            Mock -ModuleName DeadLoad Test-DLElevated { $false }
            { Enable-DeadLoadCategory -Id 'autocad.movebak' } | Should -Throw '*administrator*'
            { Disable-DeadLoadCategory -Id 'autocad.movebak' } | Should -Throw '*administrator*'
            Should -Invoke -ModuleName DeadLoad Set-DLLocalRegistryValue -Times 0 -Exactly
        }

        It 'writes nothing under -WhatIf' {
            $out = @(Enable-DeadLoadCategory -Id 'autocad.movebak' -WhatIf)
            $out.Count | Should -Be 0
            Should -Invoke -ModuleName DeadLoad Set-DLLocalRegistryValue -Times 0 -Exactly
            Should -Invoke -ModuleName DeadLoad Write-DLEvent -Times 0 -Exactly
        }
    }
}

Describe 'Local registry write seam' {

    BeforeEach {
        $script:TestPath = 'Software\DeadLoadTest-{0}' -f [guid]::NewGuid().ToString('N')
        & $script:module { param($path) $script:DLSavedLocalRoot = $script:DLRegistryRoots['Local']; $script:DLRegistryRoots['Local'] = @('CurrentUser', $path) } $script:TestPath
    }
    AfterEach {
        & $script:module { $script:DLRegistryRoots['Local'] = $script:DLSavedLocalRoot }
        if (Test-Path -LiteralPath ('HKCU:\{0}' -f $script:TestPath)) { Remove-Item -LiteralPath ('HKCU:\{0}' -f $script:TestPath) -Recurse -Force }
    }

    It 'writes typed values into the local key and subkeys and removes them' {
        & $script:module {
            Set-DLLocalRegistryValue -SubKey '' -Name 'ReportOnly' -Value 0 -Kind DWord
            Set-DLLocalRegistryValue -SubKey 'Schedule' -Name 'MaintenanceTime' -Value '04:00' -Kind String
        }
        $root = Get-Item -LiteralPath ('HKCU:\{0}' -f $script:TestPath)
        $root.GetValue('ReportOnly') | Should -Be 0
        $root.GetValueKind('ReportOnly') | Should -Be 'DWord'
        $schedule = Get-Item -LiteralPath ('HKCU:\{0}\Schedule' -f $script:TestPath)
        $schedule.GetValue('MaintenanceTime') | Should -Be '04:00'
        $schedule.GetValueKind('MaintenanceTime') | Should -Be 'String'
        (& $script:module { Get-DLRegistryKeyValues -Root Local -SubKey 'Schedule' }).MaintenanceTime | Should -Be '04:00'

        & $script:module {
            Remove-DLLocalRegistryValue -SubKey 'Schedule' -Name 'MaintenanceTime'
            Remove-DLLocalRegistryValue -SubKey 'Schedule' -Name 'MaintenanceTime'
            Remove-DLLocalRegistryValue -SubKey 'NoSuchKey' -Name 'Anything'
        }
        @((Get-Item -LiteralPath ('HKCU:\{0}\Schedule' -f $script:TestPath)).GetValueNames()) | Should -Not -Contain 'MaintenanceTime'
    }

    It 'targets HKLM\SOFTWARE\DeadLoad, never the Policies key, outside tests' {
        & $script:module { $script:DLSavedLocalRoot } | Should -Be @('LocalMachine', 'SOFTWARE\DeadLoad')
    }
}
