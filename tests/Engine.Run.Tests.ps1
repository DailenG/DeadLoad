#Requires -Version 5.1
# Run lifecycle (ENG-03, ENG-04, ENG-05, ENG-09): one run at a time, a trace of a run that was
# killed, the time budget during the scan, and one report per mode. Every test builds its own
# sandbox under %TEMP%; a sandbox data root has its own run lock, so these tests never meet a
# real run's lock or each other's.

BeforeAll {
    $script:RepoRoot = Split-Path -Path $PSScriptRoot -Parent
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    Import-Module (Join-Path $script:RepoRoot 'src\engine\DeadLoad\DeadLoad.psd1') -Force
    $script:module = Get-Module DeadLoad

    function script:Set-DLRunTestEnvironment
    {
        param ([pscustomobject]$Sandbox)

        $script:sb = $Sandbox
        Mock -ModuleName DeadLoad Get-DLProfile {
            if ($Current) { return [pscustomobject]@{ Sid = $script:sb.AliceSid; Path = $script:sb.Alice; Loaded = $true } }
            [pscustomobject]@{ Sid = $script:sb.AliceSid; Path = $script:sb.Alice; Loaded = $true }
            [pscustomobject]@{ Sid = $script:sb.BobSid; Path = $script:sb.Bob; Loaded = $true }
        }
        Mock -ModuleName DeadLoad Get-DLMachinePath { @{ WindowsTemp = $script:sb.WindowsTemp; ProgramData = $script:sb.ProgramData; SystemDrive = $script:sb.SystemDrive } }
        Mock -ModuleName DeadLoad Get-DLProcessOwner { }
        Mock -ModuleName DeadLoad Test-DLLastAccessTracking { $true }
        Mock -ModuleName DeadLoad Get-DLDesktopConnectorWorkspace { }
        Mock -ModuleName DeadLoad Get-DLInstalledRevitYear { , [int[]]@(2026) }
        Mock -ModuleName DeadLoad Get-DLVolume { [pscustomobject]@{ Drive = [System.IO.Path]::GetPathRoot($script:sb.Root); SizeBytes = [int64]100MB; FreeBytes = [int64]90MB } }
    }

    # One user-action category on {LocalAppData}\T selecting files older than 7 days: fit for
    # every mode.
    function script:New-DLRunTestConfiguration
    {
        param ([hashtable]$General = @{})
        $definition = @{
            Id = 'test.files'; Risk = 'Routine'; Scope = 'User'; Unit = 'File'; Recurse = $true; Guarded = $false; UserAction = $true
            Roots = @('{LocalAppData}\T')
            Settings = @{ Enabled = 1; AgeDays = 7; AgeBasis = 'Modified'; RoutineAction = 'Delete'; MinAgeHours = 0; ProtectNewest = 0; PressureEnabled = 0 }
        }
        return (New-DLTestConfiguration -Definitions @($definition) -General $General)
    }

    function script:Invoke-DLRunTest
    {
        param ([string]$Mode = 'Maintenance', [hashtable]$Configuration = (New-DLRunTestConfiguration))
        return @(Invoke-DeadLoad -Mode $Mode -Configuration $Configuration -DataRoot $script:sb.Data -NoEventLog)
    }

    function script:Get-DLRunTestLockName
    {
        param ([string]$Mode = 'Maintenance', [string]$DataRoot = $script:sb.Data)
        return (& $script:module { param($m, $d) Get-DLRunLockName -Mode $m -DataRoot $d } $Mode $DataRoot)
    }

    # Readable while the run still writes it.
    function script:Read-DLRunTestText
    {
        param ([string]$Path)
        $stream = [System.IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
        try { return (New-Object System.IO.StreamReader($stream)).ReadToEnd() }
        finally { $stream.Dispose() }
    }

    function script:Get-DLRunTestLog
    {
        $log = @(Get-ChildItem -LiteralPath (Join-Path $script:sb.Data 'logs') -Filter 'deadload-*.log')
        $log.Count | Should -Be 1
        return (Read-DLRunTestText -Path $log[0].FullName)
    }

    function script:Read-DLRunTestReport
    {
        param ([string]$Name)
        return ([System.IO.File]::ReadAllText((Join-Path $script:sb.Data $Name)) | ConvertFrom-Json)
    }

    # Another run in progress: a second runspace (its own thread, as a mutex is owned per
    # thread) takes the lock and keeps it until released.
    function script:Start-DLLockHolder
    {
        param ([string]$Name)
        $ready = New-Object System.Threading.ManualResetEvent($false)
        $release = New-Object System.Threading.ManualResetEvent($false)
        $shell = [powershell]::Create()
        [void]$shell.AddScript({
                param ($name, $ready, $release)
                $mutex = New-Object System.Threading.Mutex($false, $name)
                [void]$mutex.WaitOne()
                [void]$ready.Set()
                [void]$release.WaitOne(120000)
                $mutex.ReleaseMutex()
                $mutex.Dispose()
            }).AddArgument($Name).AddArgument($ready).AddArgument($release)
        $handle = $shell.BeginInvoke()
        if (-not $ready.WaitOne(30000)) { throw 'The lock holder did not take the lock.' }
        return [pscustomobject]@{ Shell = $shell; Handle = $handle; Ready = $ready; Release = $release }
    }

    function script:Stop-DLLockHolder
    {
        param ([pscustomobject]$Holder)
        [void]$Holder.Release.Set()
        [void]$Holder.Shell.EndInvoke($Holder.Handle)
        $Holder.Shell.Dispose()
        $Holder.Ready.Dispose()
        $Holder.Release.Dispose()
    }
}

Describe 'Run lock (ENG-09)' {

    BeforeEach { Set-DLRunTestEnvironment -Sandbox (New-DLSandbox) }
    AfterEach { Remove-DLSandbox -Sandbox $script:sb }

    It 'names one lock for every machine mode and one per user' {
        $sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        foreach ($mode in 'Maintenance', 'PressureCheck', 'OnDemand')
        {
            Get-DLRunTestLockName -Mode $mode -DataRoot (Join-Path $env:ProgramData 'DeadLoad') | Should -Be 'Global\DeadLoad.Engine'
        }
        Get-DLRunTestLockName -Mode 'User' -DataRoot (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'DeadLoad') | Should -Be ('Global\DeadLoad.User.' + $sid)
        # Any other data root (the test seam) has a lock of its own, whatever its spelling.
        $sandbox = Get-DLRunTestLockName
        $sandbox | Should -Match '^Global\\DeadLoad\.Engine\.[0-9a-f]{16}$'
        Get-DLRunTestLockName -DataRoot ($script:sb.Data.ToUpperInvariant() + '\') | Should -Be $sandbox
    }

    It 'skips at once with its own small report while another run holds the lock, in every machine mode' {
        $old = New-DLTestFile -Path (Join-Path $script:sb.Alice 'AppData\Local\T\old.tmp') -ModifiedDaysAgo 30
        $holder = Start-DLLockHolder -Name (Get-DLRunTestLockName)
        $summaries = @()
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        try
        {
            foreach ($mode in 'Maintenance', 'PressureCheck', 'OnDemand') { $summaries += Invoke-DLRunTest -Mode $mode }
        }
        finally
        {
            $watch.Stop()
            Stop-DLLockHolder -Holder $holder
        }

        $summaries.Count | Should -Be 3
        foreach ($summary in $summaries)
        {
            $summary.Result | Should -Be 'Skipped'
            $summary.Reason | Should -Be 'Another run is in progress'
            $summary.LogPath | Should -BeNullOrEmpty
            Test-Path -LiteralPath (Join-Path $script:sb.Data ('runs\{0}.json' -f $summary.RunId)) | Should -BeTrue
        }
        # Never waits for the holder.
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 20
        Test-Path -LiteralPath $old.FullName | Should -BeTrue
        # The files beside the run reports belong to the run holding the lock.
        foreach ($name in 'last-run.json', 'last-maintenance.json', 'last-pressurecheck.json', 'last-ondemand.json', 'logs')
        {
            Test-Path -LiteralPath (Join-Path $script:sb.Data $name) | Should -BeFalse
        }
        @(Get-ChildItem -LiteralPath (Join-Path $script:sb.Data 'runs') -Filter '*.started').Count | Should -Be 0

        $next = Invoke-DLRunTest
        $next[0].Result | Should -Be 'Success'
        Test-Path -LiteralPath $old.FullName | Should -BeFalse
    }

    It 'keeps User runs apart from machine runs, and one user to one run at a time' {
        $first = New-DLTestFile -Path (Join-Path $script:sb.Alice 'AppData\Local\T\first.tmp') -ModifiedDaysAgo 30
        $holder = Start-DLLockHolder -Name (Get-DLRunTestLockName -Mode 'Maintenance')
        try { $user = Invoke-DLRunTest -Mode 'User' }
        finally { Stop-DLLockHolder -Holder $holder }
        $user[0].Result | Should -Be 'Success'
        Test-Path -LiteralPath $first.FullName | Should -BeFalse

        $second = New-DLTestFile -Path (Join-Path $script:sb.Alice 'AppData\Local\T\second.tmp') -ModifiedDaysAgo 30
        $holder = Start-DLLockHolder -Name (Get-DLRunTestLockName -Mode 'User')
        try
        {
            $blocked = Invoke-DLRunTest -Mode 'User'
            $machine = Invoke-DLRunTest -Mode 'Maintenance'
        }
        finally { Stop-DLLockHolder -Holder $holder }
        $blocked[0].Result | Should -Be 'Skipped'
        $blocked[0].Reason | Should -Be 'Another run is in progress'
        $machine[0].Result | Should -Be 'Success'
        Test-Path -LiteralPath $second.FullName | Should -BeFalse
    }

    It 'takes and logs a lock abandoned by a run that was killed' {
        $name = Get-DLRunTestLockName
        # Keeps the lock object alive after its holder dies, as a waiting run would.
        $keep = New-Object System.Threading.Mutex($false, $name)
        $ready = Join-Path $script:sb.Root 'holder.ready'
        $holderScript = Join-Path $script:sb.Root 'Hold-Lock.ps1'
        $text = "param ([string]`$Name, [string]`$Ready)`r`n`$mutex = New-Object System.Threading.Mutex(`$false, `$Name)`r`n[void]`$mutex.WaitOne()`r`n[System.IO.File]::WriteAllText(`$Ready, 'held')`r`nStart-Sleep -Seconds 120`r`n"
        [System.IO.File]::WriteAllText($holderScript, $text, (New-Object System.Text.UTF8Encoding($false)))
        $exe = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
        $arguments = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $holderScript), '-Name', $name, '-Ready', ('"{0}"' -f $ready))
        $process = Start-Process -FilePath $exe -ArgumentList $arguments -PassThru -WindowStyle Hidden
        try
        {
            $until = [datetime]::UtcNow.AddSeconds(60)
            while (-not [System.IO.File]::Exists($ready) -and -not $process.HasExited -and [datetime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 100 }
            [System.IO.File]::Exists($ready) | Should -BeTrue
            $process.Kill()
            $process.WaitForExit()

            $summary = Invoke-DLRunTest
        }
        finally
        {
            if (-not $process.HasExited) { $process.Kill() }
            $keep.Dispose()
        }

        $summary[0].Result | Should -Be 'Success'
        Get-DLRunTestLog | Should -Match 'was abandoned: the run holding it ended without releasing it'
    }

    It 'fails, not skips, when the lock belongs to another account' {
        Mock -ModuleName DeadLoad Get-DLRunLockOwner { 'S-1-5-21-1000-1000-1000-1999' }
        $holder = Start-DLLockHolder -Name (Get-DLRunTestLockName)
        try { $summary = Invoke-DLRunTest }
        finally { Stop-DLLockHolder -Holder $holder }

        $summary[0].Result | Should -Be 'Failed'
        $summary[0].Reason | Should -Match 'S-1-5-21-1000-1000-1000-1999, not by SYSTEM, Administrators or this account'
        Test-Path -LiteralPath (Join-Path $script:sb.Data ('runs\{0}.json' -f $summary[0].RunId)) | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:sb.Data 'last-run.json') | Should -BeFalse
    }
}

Describe 'Trace of an unfinished run (ENG-03)' {

    BeforeEach { Set-DLRunTestEnvironment -Sandbox (New-DLSandbox) }
    AfterEach { Remove-DLSandbox -Sandbox $script:sb }

    It 'marks the run in progress and writes its log as it goes' {
        New-DLTestFile -Path (Join-Path $script:sb.Alice 'AppData\Local\T\old.tmp') -ModifiedDaysAgo 30 | Out-Null
        $script:midRun = $null
        # Looks at the data root halfway through the run, as a kill at that point would leave it.
        Mock -ModuleName DeadLoad Get-DLProfile {
            $log = @(Get-ChildItem -LiteralPath (Join-Path $script:sb.Data 'logs') -Filter 'deadload-*.log')[0]
            $script:midRun = @{
                Markers = @(Get-ChildItem -LiteralPath (Join-Path $script:sb.Data 'runs') -Filter '*.started' | ForEach-Object { $_.Name })
                Log     = (Read-DLRunTestText -Path $log.FullName)
            }
            [pscustomobject]@{ Sid = $script:sb.AliceSid; Path = $script:sb.Alice; Loaded = $true }
        }

        $summary = Invoke-DLRunTest

        $summary[0].Result | Should -Be 'Success'
        $script:midRun.Markers | Should -Be @(('{0}.started' -f $summary[0].RunId))
        $script:midRun.Log | Should -Match 'EVENT 1000 Information DeadLoad .* run started'
        $script:midRun.Log | Should -Match 'Effective configuration'
        @(Get-ChildItem -LiteralPath (Join-Path $script:sb.Data 'runs') -Filter '*.started').Count | Should -Be 0
        Get-DLRunTestLog | Should -Match 'EVENT 1001 Information Run Success'
    }

    It 'reports a run that was killed once (3004) and records it as Failed for its mode' {
        $runs = Join-Path $script:sb.Data 'runs'
        [void][System.IO.Directory]::CreateDirectory($runs)
        $killedId = '20261101T120000Z-0badf00d'
        $marker = [pscustomobject][ordered]@{
            SchemaVersion = 1; Product = 'DeadLoad'; Version = '0.0.0'; RunId = $killedId; Mode = 'PressureCheck'
            StartTime = '2026-11-01T12:00:00.0000000Z'; ProcessId = 4242; ReportOnly = $false; WhatIf = $false
            LogPath = (Join-Path $script:sb.Data 'logs\deadload-20261101.log')
        }
        $markerPath = Join-Path $runs ('{0}.started' -f $killedId)
        [System.IO.File]::WriteAllText($markerPath, ($marker | ConvertTo-Json))
        # The older success the killed run would otherwise leave standing.
        [System.IO.File]::WriteAllText((Join-Path $script:sb.Data 'last-pressurecheck.json'), '{ "RunId": "20261031T120000Z-00000000", "Mode": "PressureCheck", "Result": "Success" }')

        $summary = Invoke-DLRunTest -Mode 'Maintenance'

        $summary[0].Result | Should -Be 'Success'
        Get-DLRunTestLog | Should -Match ('EVENT 3004 Error Previous run did not finish: run {0}, mode PressureCheck, started 2026-11-01T12:00:00' -f $killedId)
        Test-Path -LiteralPath $markerPath | Should -BeFalse
        $record = Read-DLRunTestReport -Name ('runs\{0}.json' -f $killedId)
        $record.Result | Should -Be 'Failed'
        $record.Reason | Should -Match '^Run did not finish; reported by run '
        $record.Mode | Should -Be 'PressureCheck'
        $record.EndTime | Should -BeNullOrEmpty
        $pressure = Read-DLRunTestReport -Name 'last-pressurecheck.json'
        $pressure.RunId | Should -Be $killedId
        $pressure.Result | Should -Be 'Failed'
        # One format for readers: the record has the properties of a full run report.
        $full = Read-DLRunTestReport -Name 'last-run.json'
        ($record.PSObject.Properties.Name -join ',') | Should -Be ($full.PSObject.Properties.Name -join ',')

        Invoke-DLRunTest -Mode 'Maintenance' | Out-Null
        ([regex]::Matches((Get-DLRunTestLog), 'EVENT 3004 ')).Count | Should -Be 1
    }
}

Describe 'Time budget during the scan (ENG-04)' {

    BeforeEach { Set-DLRunTestEnvironment -Sandbox (New-DLSandbox) }
    AfterEach { Remove-DLSandbox -Sandbox $script:sb }

    It 'stops scanning at the deadline, acts on nothing and ends Partial' {
        $files = foreach ($user in $script:sb.Alice, $script:sb.Bob)
        {
            foreach ($sub in 'a', 'b', 'c') { New-DLTestFile -Path (Join-Path $user ('AppData\Local\T\{0}\old.tmp' -f $sub)) -ModifiedDaysAgo 30 }
        }
        # A mocked clock: each profile's scan costs 20 minutes of a 30-minute budget, so the
        # deadline passes before the second profile is scanned.
        $script:clock = [datetime]::UtcNow
        Mock -ModuleName DeadLoad Get-DLUtcNow { $script:clock }
        Mock -ModuleName DeadLoad Get-DLDesktopConnectorWorkspace { $script:clock = $script:clock.AddMinutes(20) }

        $summary = Invoke-DLRunTest -Configuration (New-DLRunTestConfiguration -General @{ TimeBudgetMinutes = 30 })

        $summary[0].Result | Should -Be 'Partial'
        $summary[0].Reason | Should -Be 'Budget exhausted'
        $summary[0].Budget.TimeExhausted | Should -BeTrue
        $summary[0].Totals.ScannedCount | Should -Be 3
        $summary[0].Totals.DeletedCount | Should -Be 0
        foreach ($file in $files) { Test-Path -LiteralPath $file.FullName | Should -BeTrue }
        Get-DLRunTestLog | Should -Match 'Time budget reached while scanning test\.files at \{P2\}'
    }
}

Describe 'Reports per mode (ENG-05)' {

    BeforeEach { Set-DLRunTestEnvironment -Sandbox (New-DLSandbox) }
    AfterEach { Remove-DLSandbox -Sandbox $script:sb }

    It 'keeps the weekly result when the daily pressure check runs; last-run.json still shows the latest run' {
        $maintenance = Invoke-DLRunTest -Mode 'Maintenance'
        # Free space is above the floor, so the pressure check ends Skipped.
        $pressure = Invoke-DLRunTest -Mode 'PressureCheck'
        $onDemand = Invoke-DLRunTest -Mode 'OnDemand'
        $user = Invoke-DLRunTest -Mode 'User'

        $pressure[0].Result | Should -Be 'Skipped'
        (Read-DLRunTestReport -Name 'last-maintenance.json').RunId | Should -Be $maintenance[0].RunId
        (Read-DLRunTestReport -Name 'last-maintenance.json').Result | Should -Be 'Success'
        (Read-DLRunTestReport -Name 'last-pressurecheck.json').RunId | Should -Be $pressure[0].RunId
        (Read-DLRunTestReport -Name 'last-pressurecheck.json').Result | Should -Be 'Skipped'
        (Read-DLRunTestReport -Name 'last-ondemand.json').RunId | Should -Be $onDemand[0].RunId
        (Read-DLRunTestReport -Name 'last-run.json').RunId | Should -Be $onDemand[0].RunId
        [System.IO.File]::ReadAllText((Join-Path $script:sb.Data 'last-run.json')) | Should -Be ([System.IO.File]::ReadAllText((Join-Path $script:sb.Data 'last-ondemand.json')))
        # A user's own run keeps to its own file.
        (Read-DLRunTestReport -Name 'last-user-action.json').RunId | Should -Be $user[0].RunId
        Test-Path -LiteralPath (Join-Path $script:sb.Data 'last-user.json') | Should -BeFalse
        @(Get-ChildItem -LiteralPath $script:sb.Data -Filter '*.tmp').Count | Should -Be 0
    }
}
