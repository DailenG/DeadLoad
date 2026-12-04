#Requires -Version 5.1
# Phase 3 (scheduler): task XML from policy, validated by Task Scheduler itself without
# registering anything (TASK_VALIDATE_ONLY), and -WhatIf changing nothing. ENG-04: every
# task's time limit follows the time budget, and Sync re-applies a changed budget.

BeforeAll {
    $script:RepoRoot = Split-Path -Path $PSScriptRoot -Parent
    Import-Module (Join-Path $script:RepoRoot 'src\engine\DeadLoad\DeadLoad.psd1') -Force
    $script:schedule = @{ MaintenanceDays = 'Sunday,Wednesday'; MaintenanceTime = '03:00'; PressureCheckTime = '12:30'; RunOnlyIfIdle = 1; AllowOnBattery = 0 }
    $script:module = Get-Module DeadLoad

    function script:New-DLTestTaskXml
    {
        param ([string]$Name, [hashtable]$Schedule = $script:schedule, [int]$Budget = 20, [string]$InstallPath = 'C:\X', [string]$Fingerprint = '')
        return (& $script:module { param($n, $s, $b, $p, $f) New-DLTaskXml -Name $n -Schedule $s -TimeBudgetMinutes $b -InstallPath $p -Fingerprint $f } $Name $Schedule $Budget $InstallPath $Fingerprint)
    }

    function script:Get-DLTestTaskLimit
    {
        param ([string]$XmlText)
        [xml]$xml = $XmlText
        $ns = New-Object System.Xml.XmlNamespaceManager $xml.NameTable
        $ns.AddNamespace('t', 'http://schemas.microsoft.com/windows/2004/02/mit/task')
        return $xml.SelectSingleNode('//t:ExecutionTimeLimit', $ns).InnerText
    }
}

Describe 'Scheduled task definitions' {

    It 'builds <Name> as SYSTEM with the right triggers and limits' -ForEach @(
        @{ Name = 'Maintenance'; Calendar = 1; Event = 0 }
        @{ Name = 'PressureCheck'; Calendar = 1; Event = 1 }
        @{ Name = 'OnDemand'; Calendar = 0; Event = 0 }
    ) {
        $xmlText = New-DLTestTaskXml -Name $Name -InstallPath 'C:\Program Files\DeadLoad' -Fingerprint 'schedule abc'
        [xml]$xml = $xmlText
        $ns = New-Object System.Xml.XmlNamespaceManager $xml.NameTable
        $ns.AddNamespace('t', 'http://schemas.microsoft.com/windows/2004/02/mit/task')
        $xml.SelectSingleNode('//t:Principal/t:UserId', $ns).InnerText | Should -Be 'S-1-5-18'
        # The shipped 20-minute budget plus the 15-minute margin.
        $xml.SelectSingleNode('//t:ExecutionTimeLimit', $ns).InnerText | Should -Be 'PT35M'
        @($xml.SelectNodes('//t:CalendarTrigger', $ns)).Count | Should -Be $Calendar
        @($xml.SelectNodes('//t:EventTrigger', $ns)).Count | Should -Be $Event
        $xml.SelectSingleNode('//t:Exec/t:Arguments', $ns).InnerText | Should -Be ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\DeadLoad\engine\Start-DeadLoad.ps1" -Mode {0}' -f $Name)
        $xml.SelectSingleNode('//t:DisallowStartIfOnBatteries', $ns).InnerText | Should -Be 'true'
        $xml.SelectSingleNode('//t:Description', $ns).InnerText | Should -Match 'schedule abc'
    }

    It 'puts the policy days and idle condition on Maintenance only' {
        [xml]$maintenance = New-DLTestTaskXml -Name 'Maintenance'
        [xml]$pressure = New-DLTestTaskXml -Name 'PressureCheck'
        $maintenance.Task.Triggers.CalendarTrigger.ScheduleByWeek.DaysOfWeek.ChildNodes.Name -join ',' | Should -Be 'Sunday,Wednesday'
        $maintenance.Task.Settings.RunOnlyIfIdle | Should -Be 'true'
        $pressure.Task.Settings.RunOnlyIfIdle | Should -Be 'false'
        $pressure.Task.Triggers.EventTrigger.Subscription | Should -Match 'EventID=2013'
    }

    It 'lets tasks start on battery when the policy allows it' {
        $schedule = $script:schedule.Clone()
        $schedule.AllowOnBattery = 1
        [xml]$xml = New-DLTestTaskXml -Name 'Maintenance' -Schedule $schedule
        $xml.Task.Settings.DisallowStartIfOnBatteries | Should -Be 'false'
    }

    It 'derives every time limit from a <Budget>-minute budget: <Limit>' -ForEach @(
        @{ Budget = 1; Limit = 'PT16M' }
        @{ Budget = 45; Limit = 'PT1H' }
        @{ Budget = 60; Limit = 'PT1H15M' }
        @{ Budget = 600; Limit = 'PT10H15M' }
    ) {
        foreach ($name in 'Maintenance', 'PressureCheck', 'OnDemand')
        {
            Get-DLTestTaskLimit -XmlText (New-DLTestTaskXml -Name $name -Budget $Budget) | Should -Be $Limit
        }
    }

    It 'changes the fingerprint when any schedule input or the time budget changes' {
        $a = & $script:module { param($s) Get-DLScheduleFingerprint -Schedule $s -InstallPath 'C:\X' -TimeBudgetMinutes 20 } $script:schedule
        $changed = $script:schedule.Clone()
        $changed.MaintenanceTime = '04:00'
        $b = & $script:module { param($s) Get-DLScheduleFingerprint -Schedule $s -InstallPath 'C:\X' -TimeBudgetMinutes 20 } $changed
        $c = & $script:module { param($s) Get-DLScheduleFingerprint -Schedule $s -InstallPath 'C:\X' -TimeBudgetMinutes 90 } $script:schedule
        $a | Should -Not -Be $b
        $a | Should -Not -Be $c
    }

    It 'is accepted by Task Scheduler (<Name>, validate only, nothing registered)' -ForEach @(
        @{ Name = 'Maintenance' }
        @{ Name = 'PressureCheck' }
        @{ Name = 'OnDemand' }
    ) {
        $xmlText = New-DLTestTaskXml -Name $Name -InstallPath 'C:\Program Files\DeadLoad'
        $service = New-Object -ComObject 'Schedule.Service'
        $service.Connect()
        $definition = $service.NewTask(0)
        # Parsing into a definition object catches schema errors; TASK_VALIDATE_ONLY (1) asks
        # the service to check the whole registration without storing it.
        { $definition.XmlText = $xmlText } | Should -Not -Throw
        $root = $service.GetFolder('\')
        $validated = $true
        try { [void]$root.RegisterTask(('DeadLoadValidate-{0}' -f $Name), $xmlText, 1, $null, $null, 3, $null) }
        catch
        {
            # Validation of a SYSTEM principal needs elevation; an access error is not a schema error.
            if ($_.Exception.HResult -ne -2147024891) { throw }
            $validated = $false
        }
        if (-not $validated) { Set-ItResult -Inconclusive -Because 'Task Scheduler validation needs elevation; the definition parsed' }
        $task = $null
        try { $task = $root.GetTask(('DeadLoadValidate-{0}' -f $Name)) } catch { $task = $null }
        $task | Should -BeNullOrEmpty
    }

    It 'registers nothing with -WhatIf' {
        Mock -ModuleName DeadLoad Get-DLTaskService { throw 'Task Scheduler must not be contacted under -WhatIf' }
        $rows = @(Sync-DeadLoadSchedule -Register -InstallPath 'C:\Program Files\DeadLoad' -WhatIf)
        $rows.Count | Should -Be 3
        @($rows | Where-Object { $_.Action -ne 'WhatIf' }).Count | Should -Be 0
    }
}

Describe 'Schedule sync and the time budget' {

    BeforeEach {
        # A Task Scheduler folder stand-in: GetTask answers with the stored description,
        # RegisterTask records the XML.
        $state = @{ Description = ''; Registered = @{} }
        $script:taskState = $state
        $folder = [pscustomobject]@{}
        $folder | Add-Member -MemberType ScriptMethod -Name GetTask -Value ({
                param ($name)
                [pscustomobject]@{ Definition = [pscustomobject]@{ RegistrationInfo = [pscustomobject]@{ Description = $state.Description } } }
            }.GetNewClosure())
        $folder | Add-Member -MemberType ScriptMethod -Name RegisterTask -Value ({
                param ($name, $xml, $flags, $user, $password, $logonType, $sddl)
                $state.Registered[$name] = $xml
            }.GetNewClosure())
        $script:taskFolder = $folder
        $script:budget = 100
        Mock -ModuleName DeadLoad Get-DLTaskService { [pscustomobject]@{} }
        Mock -ModuleName DeadLoad Get-DLTaskFolder { $script:taskFolder }
        Mock -ModuleName DeadLoad Get-DLConfiguration { @{ Schedule = $script:schedule; General = @{ TimeBudgetMinutes = $script:budget } } }
    }

    It 'updates all three tasks, OnDemand included, when only the time budget changed' {
        $script:taskState.Description = 'DeadLoad run. ' + (& $script:module { param($s) Get-DLScheduleFingerprint -Schedule $s -InstallPath 'C:\X' -TimeBudgetMinutes 20 } $script:schedule)

        $rows = @(Sync-DeadLoadSchedule -InstallPath 'C:\X' -Confirm:$false)

        ($rows | ForEach-Object { '{0}={1}' -f $_.Name, $_.Action }) -join ',' | Should -Be 'Maintenance=Updated,PressureCheck=Updated,OnDemand=Updated'
        foreach ($name in 'Maintenance', 'PressureCheck', 'OnDemand')
        {
            Get-DLTestTaskLimit -XmlText $script:taskState.Registered[$name] | Should -Be 'PT1H55M'
        }
    }

    It 'leaves the tasks alone when the budget and schedule are unchanged' {
        $script:taskState.Description = 'DeadLoad run. ' + (& $script:module { param($s) Get-DLScheduleFingerprint -Schedule $s -InstallPath 'C:\X' -TimeBudgetMinutes 100 } $script:schedule)

        $rows = @(Sync-DeadLoadSchedule -InstallPath 'C:\X' -Confirm:$false)

        @($rows | Where-Object { $_.Action -ne 'Unchanged' }).Count | Should -Be 0
        $script:taskState.Registered.Count | Should -Be 0
    }
}
