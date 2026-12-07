#Requires -Version 5.1
# The DeadLoad window's Save (ARCHITECTURE D28; docs/design/ENGINE-UI-CONTRACT.md section 11): the
# engine side of -Action ApplySettings, Invoke-DLWindowSettingChange, through the real catalog,
# config reader and Set-/Reset-DeadLoadSetting. The registry seams, elevation, the event log and
# Task Scheduler are mocked, so no test touches HKLM.

BeforeAll {
    $script:RepoRoot = Split-Path -Path $PSScriptRoot -Parent
    Import-Module (Join-Path $script:RepoRoot 'src\engine\DeadLoad\DeadLoad.psd1') -Force
    $script:module = Get-Module DeadLoad

    function script:Invoke-DLTestBatch
    {
        param ([object[]]$Change)
        return (& $script:module { param($List) Invoke-DLWindowSettingChange -Change $List } $Change)
    }

    function script:Get-DLTestRow
    {
        param ([object]$Outcome, [string]$Name)
        return @($Outcome.Changes | Where-Object { $_.name -eq $Name })[0]
    }

    function script:Get-TestValue
    {
        param ([string]$Root, [string]$SubKey, [string]$Name)
        $values = $global:DLTestRegistry[('{0}|{1}' -f $Root, $SubKey)]
        if (-not $values) { return $null }
        return $values[$Name]
    }
}

AfterAll {
    Remove-Variable -Name DLTestRegistry -Scope Global -ErrorAction SilentlyContinue
    Remove-Module DeadLoad -Force -ErrorAction SilentlyContinue
}

Describe 'ApplySettings in the engine' {

    BeforeEach {
        $global:DLTestRegistry = @{}
        Mock -ModuleName DeadLoad Get-DLRegistryKeyValues {
            $values = $global:DLTestRegistry[('{0}|{1}' -f $Root, $SubKey)]
            if ($values) { return $values.Clone() }
            return @{}
        }
        Mock -ModuleName DeadLoad Set-DLLocalRegistryValue {
            $table = 'Local|{0}' -f $SubKey
            if (-not $global:DLTestRegistry.ContainsKey($table)) { $global:DLTestRegistry[$table] = @{} }
            $global:DLTestRegistry[$table][$Name] = $Value
        }
        Mock -ModuleName DeadLoad Remove-DLLocalRegistryValue {
            $table = 'Local|{0}' -f $SubKey
            if ($global:DLTestRegistry.ContainsKey($table)) { $global:DLTestRegistry[$table].Remove($Name) }
        }
        Mock -ModuleName DeadLoad Test-DLElevated { $true }
        Mock -ModuleName DeadLoad Get-DLCallerIdentity { 'TESTHOST\admin' }
        Mock -ModuleName DeadLoad Write-DLEvent { }
        Mock -ModuleName DeadLoad Test-DLScheduleInstalled { $true }
        Mock -ModuleName DeadLoad Sync-DeadLoadSchedule {
            [pscustomobject]@{ Name = 'Maintenance'; Action = 'Updated' }
            [pscustomobject]@{ Name = 'PressureCheck'; Action = 'Unchanged' }
            [pscustomobject]@{ Name = 'OnDemand'; Action = 'Unchanged' }
        }
    }

    It 'applies every valid change through the cmdlets, logs 1004 for each and re-applies the tasks once' {
        $global:DLTestRegistry['Local|'] = @{ ReportOnly = 1 }
        $outcome = Invoke-DLTestBatch -Change @(
            [pscustomobject]@{ name = 'General\ReportOnly'; value = '0' }
            [pscustomobject]@{ name = 'Schedule\MaintenanceTime'; value = '04:30' }
            [pscustomobject]@{ name = 'Schedule\MaintenanceDays'; value = 'Monday,Thursday' }
            [pscustomobject]@{ name = 'TimeBudgetMinutes'; value = 45 }
            [pscustomobject]@{ name = 'Categories\autocad.movebak\Enabled'; value = $true }
            [pscustomobject]@{ name = 'Categories\autocad.movebak\Folders'; value = '{UserProfile}\CAD Backups;D:\CAD\Backups' }
            [pscustomobject]@{ name = 'Tray\NotifyOnCompletion'; value = '1' }
        )

        @($outcome.Changes).Count | Should -Be 7
        @($outcome.Changes | Where-Object { $_.status -ne 'Applied' }).Count | Should -Be 0
        Get-TestValue -Root Local -SubKey '' -Name 'ReportOnly' | Should -Be 0
        Get-TestValue -Root Local -SubKey 'Schedule' -Name 'MaintenanceTime' | Should -Be '04:30'
        Get-TestValue -Root Local -SubKey 'Schedule' -Name 'MaintenanceDays' | Should -Be 'Monday,Thursday'
        Get-TestValue -Root Local -SubKey '' -Name 'TimeBudgetMinutes' | Should -Be 45
        Get-TestValue -Root Local -SubKey 'Categories\autocad.movebak' -Name 'Enabled' | Should -Be 1
        Get-TestValue -Root Local -SubKey 'Tray' -Name 'NotifyOnCompletion' | Should -Be 1

        $row = Get-DLTestRow -Outcome $outcome -Name 'General\ReportOnly'
        @($row.PSObject.Properties.Name) -join ',' | Should -Be 'name,action,requested,oldValue,newValue,effectiveValue,effectiveSource,status,error'
        $row.action | Should -Be 'Set'
        $row.requested | Should -Be '0'
        $row.oldValue | Should -Be '1'
        $row.newValue | Should -Be '0'
        $row.effectiveValue | Should -Be '0'
        $row.effectiveSource | Should -Be 'Local'
        $row.error | Should -BeNullOrEmpty
        (Get-DLTestRow -Outcome $outcome -Name 'General\TimeBudgetMinutes').newValue | Should -Be '45'
        (Get-DLTestRow -Outcome $outcome -Name 'Categories\autocad.movebak\Enabled').requested | Should -Be '1'

        Should -Invoke -ModuleName DeadLoad Write-DLEvent -Times 7 -Exactly -ParameterFilter { $Id -eq 1004 }
        Should -Invoke -ModuleName DeadLoad Sync-DeadLoadSchedule -Times 1 -Exactly
        $outcome.Schedule.ok | Should -BeTrue
        $outcome.Schedule.message | Should -Match 'Scheduled tasks re-applied: Maintenance Updated'
    }

    It 'does not touch the tasks when no schedule setting changed' {
        $outcome = Invoke-DLTestBatch -Change @([pscustomobject]@{ name = 'Pressure\FloorGB'; value = '40' })
        (Get-DLTestRow -Outcome $outcome -Name 'Pressure\FloorGB').status | Should -Be 'Applied'
        $outcome.Schedule | Should -BeNullOrEmpty
        Should -Invoke -ModuleName DeadLoad Sync-DeadLoadSchedule -Times 0 -Exactly
    }

    It 'reports the schedule re-apply failing without failing the saved settings' {
        Mock -ModuleName DeadLoad Sync-DeadLoadSchedule { throw 'Task Scheduler unavailable.' }
        $outcome = Invoke-DLTestBatch -Change @([pscustomobject]@{ name = 'Schedule\PressureCheckTime'; value = '13:15' })
        (Get-DLTestRow -Outcome $outcome -Name 'Schedule\PressureCheckTime').status | Should -Be 'Applied'
        $outcome.Schedule.ok | Should -BeFalse
        $outcome.Schedule.message | Should -Match 'Task Scheduler unavailable'
    }

    It 'rejects <Name>, which the window does not offer, and writes nothing' -ForEach @(
        @{ Name = 'Categories\revit.collabcache\Enabled'; Reason = '*only with Group Policy or Set-DeadLoadSetting*' }
        @{ Name = 'Categories\revit.oldversions\Enabled'; Reason = '*only with Group Policy or Set-DeadLoadSetting*' }
        @{ Name = 'General\MaxItemsPerRun'; Reason = '*cannot be changed from the DeadLoad window*' }
        @{ Name = 'Tray\AllowCleanTemp'; Reason = '*cannot be changed from the DeadLoad window*' }
        @{ Name = 'Categories\revit.journals\AgeDays'; Reason = '*cannot be changed from the DeadLoad window*' }
    ) {
        $outcome = Invoke-DLTestBatch -Change @([pscustomobject]@{ name = $Name; value = '1' })
        $row = @($outcome.Changes)[0]
        $row.status | Should -Be 'Rejected'
        $row.error | Should -BeLike $Reason
        Should -Invoke -ModuleName DeadLoad Set-DLLocalRegistryValue -Times 0 -Exactly
        Should -Invoke -ModuleName DeadLoad Write-DLEvent -Times 0 -Exactly
    }

    It 'rejects a setting Group Policy sets, applies the rest, and never writes beneath the policy' {
        $global:DLTestRegistry['MachinePolicy|Pressure'] = @{ FloorGB = 50 }
        $outcome = Invoke-DLTestBatch -Change @(
            [pscustomobject]@{ name = 'Pressure\FloorGB'; value = '40' }
            [pscustomobject]@{ name = 'Pressure\TargetGB'; value = '60' }
        )
        $locked = Get-DLTestRow -Outcome $outcome -Name 'Pressure\FloorGB'
        $locked.status | Should -Be 'Rejected'
        $locked.error | Should -Match 'Set by Group Policy'
        $locked.effectiveValue | Should -Be '50'
        $locked.effectiveSource | Should -Be 'Policy'
        Get-TestValue -Root Local -SubKey 'Pressure' -Name 'FloorGB' | Should -BeNullOrEmpty
        (Get-DLTestRow -Outcome $outcome -Name 'Pressure\TargetGB').status | Should -Be 'Applied'
        Get-TestValue -Root Local -SubKey 'Pressure' -Name 'TargetGB' | Should -Be 60
    }

    It 'rejects the invalid request <Label> and writes nothing' -ForEach @(
        @{ Label = 'time out of range'; Change = @{ name = 'Schedule\MaintenanceTime'; value = '25:00' }; Reason = '*HH:mm*' }
        @{ Label = 'percent above the catalog maximum'; Change = @{ name = 'Pressure\FloorPercent'; value = '95' }; Reason = '*above maximum 90*' }
        @{ Label = 'no day'; Change = @{ name = 'Schedule\MaintenanceDays'; value = '' }; Reason = '*at least one day*' }
        @{ Label = 'network folder'; Change = @{ name = 'Categories\autocad.movebak\Folders'; value = '\\server\share' }; Reason = '*network paths*' }
        @{ Label = 'unknown setting'; Change = @{ name = 'General\NoSuchSetting'; value = '1' }; Reason = '*Unknown setting*' }
        @{ Label = 'unknown category'; Change = @{ name = 'Categories\no.such\Enabled'; value = '1' }; Reason = '*Unknown category id*' }
        @{ Label = 'no name'; Change = @{ value = '1' }; Reason = '*names no setting*' }
        @{ Label = 'no value'; Change = @{ name = 'General\ReportOnly' }; Reason = '*no value*' }
    ) {
        $outcome = Invoke-DLTestBatch -Change @([pscustomobject]$Change)
        $row = @($outcome.Changes)[0]
        $row.status | Should -Be 'Rejected'
        $row.error | Should -BeLike $Reason
        Should -Invoke -ModuleName DeadLoad Set-DLLocalRegistryValue -Times 0 -Exactly
        Should -Invoke -ModuleName DeadLoad Write-DLEvent -Times 0 -Exactly
    }

    It 'rejects a setting named twice in one request' {
        $outcome = Invoke-DLTestBatch -Change @(
            [pscustomobject]@{ name = 'General\ReportOnly'; value = '0' }
            [pscustomobject]@{ name = 'reportonly'; value = '1' }
        )
        @($outcome.Changes)[0].status | Should -Be 'Applied'
        @($outcome.Changes)[1].status | Should -Be 'Rejected'
        @($outcome.Changes)[1].error | Should -Match 'more than once'
        Get-TestValue -Root Local -SubKey '' -Name 'ReportOnly' | Should -Be 0
    }

    It 'removes a local value for a reset and reports a value already set as unchanged' {
        $global:DLTestRegistry['Local|Schedule'] = @{ MaintenanceTime = '05:00'; AllowOnBattery = 1 }
        $outcome = Invoke-DLTestBatch -Change @(
            [pscustomobject]@{ name = 'Schedule\MaintenanceTime'; reset = $true }
            [pscustomobject]@{ name = 'Schedule\AllowOnBattery'; value = '1' }
        )
        $reset = Get-DLTestRow -Outcome $outcome -Name 'Schedule\MaintenanceTime'
        $reset.action | Should -Be 'Reset'
        $reset.status | Should -Be 'Applied'
        $reset.oldValue | Should -Be '05:00'
        $reset.newValue | Should -BeNullOrEmpty
        $reset.effectiveSource | Should -Be 'Default'
        $global:DLTestRegistry['Local|Schedule'].ContainsKey('MaintenanceTime') | Should -BeFalse
        (Get-DLTestRow -Outcome $outcome -Name 'Schedule\AllowOnBattery').status | Should -Be 'Unchanged'
        Should -Invoke -ModuleName DeadLoad Write-DLEvent -Times 1 -Exactly -ParameterFilter { $Id -eq 1004 }
        Should -Invoke -ModuleName DeadLoad Sync-DeadLoadSchedule -Times 1 -Exactly
    }

    It 'reports a write that fails as Failed and still applies the others' {
        Mock -ModuleName DeadLoad Set-DLLocalRegistryValue { throw 'Access is denied.' } -ParameterFilter { $Name -eq 'NotifyBelowGB' }
        $outcome = Invoke-DLTestBatch -Change @(
            [pscustomobject]@{ name = 'Tray\NotifyBelowGB'; value = '15' }
            [pscustomobject]@{ name = 'Tray\NotifyBelowPercent'; value = '12' }
        )
        $failed = Get-DLTestRow -Outcome $outcome -Name 'Tray\NotifyBelowGB'
        $failed.status | Should -Be 'Failed'
        $failed.error | Should -Match 'Access is denied'
        (Get-DLTestRow -Outcome $outcome -Name 'Tray\NotifyBelowPercent').status | Should -Be 'Applied'
    }

    It 'refuses the whole request without administrator rights' {
        Mock -ModuleName DeadLoad Test-DLElevated { $false }
        { Invoke-DLTestBatch -Change @([pscustomobject]@{ name = 'General\ReportOnly'; value = '0' }) } | Should -Throw '*administrator*'
        Should -Invoke -ModuleName DeadLoad Set-DLLocalRegistryValue -Times 0 -Exactly
        Should -Invoke -ModuleName DeadLoad Write-DLEvent -Times 0 -Exactly
    }

    It 'refuses a request larger than the window can send' {
        $many = @(1..101 | ForEach-Object { [pscustomobject]@{ name = 'General\ReportOnly'; value = '0' } })
        { Invoke-DLTestBatch -Change $many } | Should -Throw '*Too many changes*'
        Should -Invoke -ModuleName DeadLoad Set-DLLocalRegistryValue -Times 0 -Exactly
    }

    It 'leaves Set-DeadLoadSetting re-applying the tasks itself after a batch' {
        $null = Invoke-DLTestBatch -Change @([pscustomobject]@{ name = 'General\ReportOnly'; value = '0' })
        $null = Set-DeadLoadSetting -Name 'Schedule\MaintenanceTime' -Value '06:00' -InformationAction SilentlyContinue
        Should -Invoke -ModuleName DeadLoad Sync-DeadLoadSchedule -Times 1 -Exactly
    }
}

Describe 'What the window may change' {

    BeforeAll {
        Mock -ModuleName DeadLoad Get-DLRegistryKeyValues { @{} }
        $script:info = & $script:module { Get-DLWindowSettingInfo }
        $script:catalog = Import-PowerShellDataFile -LiteralPath (Join-Path $script:RepoRoot 'src\engine\DeadLoad\Data\Settings.psd1')
    }

    It 'lists the cards'' settings with the catalog''s type and range' {
        $names = @($script:info.Settings | ForEach-Object { $_.name })
        foreach ($name in 'General\Enabled', 'General\ReportOnly', 'General\TimeBudgetMinutes', 'Schedule\MaintenanceDays', 'Schedule\MaintenanceTime',
            'Schedule\PressureCheckTime', 'Schedule\RunOnlyIfIdle', 'Schedule\AllowOnBattery', 'Pressure\FloorGB', 'Pressure\FloorPercent',
            'Pressure\TargetGB', 'Pressure\TargetPercent', 'Tray\LowDiskNotifications', 'Tray\NotifyBelowGB', 'Tray\NotifyBelowPercent',
            'Tray\NotifyOnCompletion', 'Categories\autocad.movebak\Enabled', 'Categories\autocad.movebak\Folders', 'Categories\autocad.movebak\ReadUserSetting')
        {
            $names | Should -Contain $name
        }
        foreach ($row in $script:info.Settings)
        {
            $section, $setting = $row.name -split '\\', 2
            if ($section -eq 'Categories') { $entry = $script:catalog.Settings | Where-Object { $_.Section -eq 'Category' -and $_.Name -eq ($setting -split '\\')[1] } }
            else { $entry = $script:catalog.Settings | Where-Object { $_.Section -eq $section -and $_.Name -eq $setting } }
            $row.type | Should -Be $entry.Type
            if ($entry.ContainsKey('Min')) { $row.min | Should -Be $entry.Min; $row.max | Should -Be $entry.Max }
        }
        ($script:info.Settings | Where-Object { $_.name -eq 'General\ReportOnly' }).traceName | Should -Be 'ReportOnly'
        ($script:info.Settings | Where-Object { $_.name -eq 'Pressure\FloorPercent' }).max | Should -Be 90
    }

    It 'keeps revit.collabcache and revit.oldversions read-only and lists every category with its text' {
        $names = @($script:info.Settings | ForEach-Object { $_.name })
        $names | Should -Not -Contain 'Categories\revit.collabcache\Enabled'
        $names | Should -Not -Contain 'Categories\revit.oldversions\Enabled'
        $names | Should -Contain 'Categories\revit.journals\Enabled'
        $collab = $script:info.Categories | Where-Object { $_.id -eq 'revit.collabcache' }
        $collab.editable | Should -BeFalse
        $movebak = $script:info.Categories | Where-Object { $_.id -eq 'autocad.movebak' }
        $movebak.editable | Should -BeTrue
        $movebak.risk | Should -Be 'Restricted'
        $movebak.description | Should -Match 'MOVEBAK'
        @($movebak.PSObject.Properties.Name) -join ',' | Should -Be 'id,displayName,description,risk,editable'
    }
}
