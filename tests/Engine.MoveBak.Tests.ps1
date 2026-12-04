#Requires -Version 5.1
# autocad.movebak (ARCHITECTURE D27): AutoCAD MOVEBAK backup folders. Every test builds its own
# sandbox under %TEMP%; profiles, registry values and drive types come through the module's
# private seams.

BeforeAll {
    $script:RepoRoot = Split-Path -Path $PSScriptRoot -Parent
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    Import-Module (Join-Path $script:RepoRoot 'src\engine\DeadLoad\DeadLoad.psd1') -Force

    $defaults = Import-PowerShellDataFile -LiteralPath (Join-Path $script:RepoRoot 'src\engine\DeadLoad\Data\Defaults.psd1')
    $script:MoveBakDefinition = @($defaults.Categories | Where-Object { $_.Id -eq 'autocad.movebak' })[0]

    function script:Set-DLMoveBakEnvironment
    {
        param ([pscustomobject]$Sandbox)

        $script:sb = $Sandbox
        # SID -> @( @{ Key; Value } ); a SID missing from $script:loaded is a signed-out user.
        $script:moveBak = @{}
        $script:loaded = @{ $Sandbox.AliceSid = $true; $Sandbox.BobSid = $true }
        $script:fixed = $true
        $script:tracking = $true

        Mock -ModuleName DeadLoad Get-DLProfile {
            [pscustomobject]@{ Sid = $script:sb.AliceSid; Path = $script:sb.Alice; Loaded = [bool]$script:loaded[$script:sb.AliceSid] }
            [pscustomobject]@{ Sid = $script:sb.BobSid; Path = $script:sb.Bob; Loaded = [bool]$script:loaded[$script:sb.BobSid] }
        }
        Mock -ModuleName DeadLoad Get-DLAutoCadMoveBak { foreach ($setting in @($script:moveBak[$Sid])) { if ($setting) { [pscustomobject]$setting } } }
        Mock -ModuleName DeadLoad Test-DLFixedDrive { $script:fixed }
        Mock -ModuleName DeadLoad Get-DLMachinePath { @{ WindowsTemp = $script:sb.WindowsTemp; ProgramData = $script:sb.ProgramData; SystemDrive = $script:sb.SystemDrive } }
        Mock -ModuleName DeadLoad Get-DLProcessOwner { }
        Mock -ModuleName DeadLoad Test-DLLastAccessTracking { $script:tracking }
        Mock -ModuleName DeadLoad Get-DLDesktopConnectorWorkspace { }
        Mock -ModuleName DeadLoad Get-DLVolume { [pscustomobject]@{ Drive = [System.IO.Path]::GetPathRoot($script:sb.Root); SizeBytes = [int64]100GB; FreeBytes = [int64]90GB } }
    }

    function script:Invoke-DLMoveBakRun
    {
        param ([hashtable]$Settings = @{}, [switch]$ReportOnly, [switch]$WhatIf)
        $categorySettings = @{ Enabled = 1 }
        foreach ($key in $Settings.Keys) { $categorySettings[$key] = $Settings[$key] }
        $config = New-DLTestConfiguration -Definitions @($script:MoveBakDefinition) -Categories @{ 'autocad.movebak' = $categorySettings }
        return @(Invoke-DeadLoad -Mode Maintenance -Configuration $config -DataRoot $script:sb.Data -NoEventLog -ReportOnly:$ReportOnly -WhatIf:$WhatIf)
    }

    function script:Get-DLMoveBakStateFile
    {
        $path = Join-Path $script:sb.Data 'state\movebak.json'
        if (-not (Test-Path -LiteralPath $path)) { return $null }
        return (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json)
    }

    # A MOVEBAK folder with an old and a new backup, an old drawing and an old backup one level down.
    function script:New-DLMoveBakFolder
    {
        param ([string]$Path)
        [pscustomobject]@{
            OldBak     = New-DLTestFile -Path (Join-Path $Path 'plan.bak') -ModifiedDaysAgo 45
            NewBak     = New-DLTestFile -Path (Join-Path $Path 'section.bak') -ModifiedDaysAgo 5
            OldDwg     = New-DLTestFile -Path (Join-Path $Path 'plan.dwg') -ModifiedDaysAgo 45
            NestedBak  = New-DLTestFile -Path (Join-Path $Path 'sub\detail.bak') -ModifiedDaysAgo 45
        }
    }
}

Describe 'autocad.movebak' {

    BeforeEach {
        Set-DLMoveBakEnvironment -Sandbox (New-DLSandbox)
    }

    AfterEach {
        Remove-DLSandbox -Sandbox $script:sb
    }

    It 'ships disabled, Restricted, deleting *.bak not changed for 30 days' {
        $script:MoveBakDefinition.Risk | Should -Be 'Restricted'
        $script:MoveBakDefinition.Settings.Enabled | Should -Be 0
        $script:MoveBakDefinition.Settings.AgeDays | Should -Be 30
        $script:MoveBakDefinition.Settings.AgeBasis | Should -Be 'Modified'
        $script:MoveBakDefinition.Settings.PressureEnabled | Should -Be 0

        $folder = New-DLMoveBakFolder -Path (Join-Path $script:sb.Alice 'AutoCAD Backups')
        $script:moveBak[$script:sb.AliceSid] = @(@{ Key = 'R25.0\ACAD-8101:409'; Value = (Join-Path $script:sb.Alice 'AutoCAD Backups') })
        $config = New-DLTestConfiguration -Definitions @($script:MoveBakDefinition)
        $summary = Invoke-DeadLoad -Mode Maintenance -Configuration $config -DataRoot $script:sb.Data -NoEventLog
        $summary.Result | Should -Be 'Success'
        $folder.OldBak.FullName | Should -Exist
    }

    It 'deletes old backups in a user''s own MOVEBAK folder and nothing else' {
        $folder = New-DLMoveBakFolder -Path (Join-Path $script:sb.Alice 'AutoCAD Backups')
        $script:moveBak[$script:sb.AliceSid] = @(@{ Key = 'R25.0\ACAD-8101:409'; Value = (Join-Path $script:sb.Alice 'AutoCAD Backups\') })

        $summary = Invoke-DLMoveBakRun
        $summary.Result | Should -Be 'Success'
        $folder.OldBak.FullName | Should -Not -Exist
        $folder.NewBak.FullName | Should -Exist
        $folder.OldDwg.FullName | Should -Exist
        $folder.NestedBak.FullName | Should -Exist
        $summary.Totals.DeletedCount | Should -Be 1

        $state = Get-DLMoveBakStateFile
        @($state.profiles.($script:sb.AliceSid)) | Should -Be @('{UserProfile}\AutoCAD Backups')
    }

    It 'expands %USERPROFILE% against the owning profile, not the account running the engine' {
        $folder = New-DLMoveBakFolder -Path (Join-Path $script:sb.Bob 'BAK')
        $script:moveBak[$script:sb.BobSid] = @(@{ Key = 'R24.3\ACAD-7101:409'; Value = '%UserProfile%\BAK' })

        $null = Invoke-DLMoveBakRun
        $folder.OldBak.FullName | Should -Not -Exist
        $folder.NewBak.FullName | Should -Exist
    }

    It 'never uses a user''s MOVEBAK folder outside their profile' {
        $canary = New-DLTestFile -Path (Join-Path $script:sb.Canary 'shared.bak') -ModifiedDaysAgo 90
        $script:moveBak[$script:sb.AliceSid] = @(@{ Key = 'R25.0\ACAD-8101:409'; Value = $script:sb.Canary })
        $script:moveBak[$script:sb.BobSid] = @(@{ Key = 'R25.0\ACAD-8101:409'; Value = (Join-Path $script:sb.Bob '..\alice') })

        $summary = Invoke-DLMoveBakRun
        $canary.FullName | Should -Exist
        @($summary.Skips | Where-Object { $_.Reason -eq 'OutsideProfile' }).Count | Should -Be 2
        Get-DLMoveBakStateFile | Should -BeNullOrEmpty
    }

    It 'rejects a MOVEBAK value on a network path or with an unknown variable' {
        $script:moveBak[$script:sb.AliceSid] = @(
            @{ Key = 'R25.0\ACAD-8101:409'; Value = '\\server\share\bak' }
            @{ Key = 'R24.3\ACAD-7101:409'; Value = '%HOMESHARE%\bak' }
        )
        $summary = Invoke-DLMoveBakRun
        @($summary.Skips | ForEach-Object { $_.Reason } | Sort-Object) | Should -Be @('NotLocal', 'Unresolved')
    }

    It 'uses the remembered folder while the user is signed out, and forgets it once MOVEBAK is cleared' {
        $folder = New-DLMoveBakFolder -Path (Join-Path $script:sb.Alice 'AutoCAD Backups')
        $script:moveBak[$script:sb.AliceSid] = @(@{ Key = 'R25.0\ACAD-8101:409'; Value = (Join-Path $script:sb.Alice 'AutoCAD Backups') })
        $null = Invoke-DLMoveBakRun -ReportOnly
        $folder.OldBak.FullName | Should -Exist
        @((Get-DLMoveBakStateFile).profiles.($script:sb.AliceSid)) | Should -Be @('{UserProfile}\AutoCAD Backups')

        # Signed out: the hive is not read, the remembered folder is cleaned.
        $script:loaded[$script:sb.AliceSid] = $false
        $script:moveBak.Remove($script:sb.AliceSid)
        $null = Invoke-DLMoveBakRun
        $folder.OldBak.FullName | Should -Not -Exist
        Should -Invoke -ModuleName DeadLoad Get-DLAutoCadMoveBak -ParameterFilter { $Sid -eq $script:sb.AliceSid } -Times 1 -Exactly

        # Signed in again without a MOVEBAK value: forgotten, nothing more is cleaned there.
        $script:loaded[$script:sb.AliceSid] = $true
        $again = New-DLTestFile -Path (Join-Path $script:sb.Alice 'AutoCAD Backups\again.bak') -ModifiedDaysAgo 60
        $null = Invoke-DLMoveBakRun
        $again.FullName | Should -Exist
        (Get-DLMoveBakStateFile).profiles.($script:sb.AliceSid) | Should -BeNullOrEmpty
    }

    It 'ignores a remembered entry that does not point inside the profile' {
        $canary = New-DLTestFile -Path (Join-Path $script:sb.Canary 'old.bak') -ModifiedDaysAgo 90
        $statePath = Join-Path $script:sb.Data 'state\movebak.json'
        [void][System.IO.Directory]::CreateDirectory((Split-Path -Path $statePath -Parent))
        $planted = @{ schemaVersion = 1; profiles = @{ $script:sb.AliceSid = @($script:sb.Canary, '{UserProfile}\..\..\Canary') } } | ConvertTo-Json -Depth 5
        [System.IO.File]::WriteAllText($statePath, $planted)
        $script:loaded[$script:sb.AliceSid] = $false

        $null = Invoke-DLMoveBakRun
        $canary.FullName | Should -Exist
    }

    It 'cleans a policy folder shared by every profile once, and per-user folders for each profile' {
        $shared = Join-Path $script:sb.Root 'CAD\Backups'
        $sharedFolder = New-DLMoveBakFolder -Path $shared
        $aliceFolder = New-DLMoveBakFolder -Path (Join-Path $script:sb.Alice 'Bak')
        $bobFolder = New-DLMoveBakFolder -Path (Join-Path $script:sb.Bob 'Bak')

        $summary = Invoke-DLMoveBakRun -Settings @{ Folders = ('{0};{{UserProfile}}\Bak' -f $shared); ReadUserSetting = 0 }
        $sharedFolder.OldBak.FullName | Should -Not -Exist
        $aliceFolder.OldBak.FullName | Should -Not -Exist
        $bobFolder.OldBak.FullName | Should -Not -Exist
        foreach ($folder in $sharedFolder, $aliceFolder, $bobFolder) { $folder.NewBak.FullName | Should -Exist; $folder.OldDwg.FullName | Should -Exist }
        @($summary.Categories | Where-Object { $_.Id -eq 'autocad.movebak' })[0].Groups | Should -Be 3
        $summary.Totals.DeletedCount | Should -Be 3
        Should -Invoke -ModuleName DeadLoad Get-DLAutoCadMoveBak -Times 0 -Exactly
    }

    It 'never enters a protected folder or follows a junction to a MOVEBAK folder' {
        $documents = New-DLMoveBakFolder -Path (Join-Path $script:sb.Alice 'Documents\Bak')
        $canary = New-DLTestFile -Path (Join-Path $script:sb.Canary 'Bak\old.bak') -ModifiedDaysAgo 90
        New-DLJunction -Link (Join-Path $script:sb.Bob 'Linked') -Target $script:sb.Canary
        $script:moveBak[$script:sb.AliceSid] = @(@{ Key = 'R25.0\ACAD-8101:409'; Value = (Join-Path $script:sb.Alice 'Documents\Bak') })
        $script:moveBak[$script:sb.BobSid] = @(@{ Key = 'R25.0\ACAD-8101:409'; Value = (Join-Path $script:sb.Bob 'Linked\Bak') })

        $summary = Invoke-DLMoveBakRun
        $documents.OldBak.FullName | Should -Exist
        $canary.FullName | Should -Exist
        @($summary.Skips | ForEach-Object { $_.Reason } | Sort-Object) | Should -Be @('ProtectedPath', 'Reparse')
    }

    It 'skips a policy folder that is not on a fixed local drive' {
        $folder = New-DLMoveBakFolder -Path (Join-Path $script:sb.Root 'CAD\Backups')
        $script:fixed = $false
        $summary = Invoke-DLMoveBakRun -Settings @{ Folders = (Join-Path $script:sb.Root 'CAD\Backups'); ReadUserSetting = 0 }
        $folder.OldBak.FullName | Should -Exist
        # The folder is named for every profile, so each profile's pass reports it.
        @($summary.Skips | Where-Object { $_.Reason -eq 'NotLocal' }).Count | Should -BeGreaterThan 0
        @($summary.Skips | Where-Object { $_.Reason -ne 'NotLocal' }).Count | Should -Be 0
    }

    It 'plans without deleting or remembering under -WhatIf' {
        $folder = New-DLMoveBakFolder -Path (Join-Path $script:sb.Alice 'AutoCAD Backups')
        $script:moveBak[$script:sb.AliceSid] = @(@{ Key = 'R25.0\ACAD-8101:409'; Value = (Join-Path $script:sb.Alice 'AutoCAD Backups') })
        # Hashing the tree reads every file, which refreshes last access; judge by write time.
        $script:tracking = $false
        $before = Get-DLTreeState -Path $script:sb.Alice

        $summary = Invoke-DLMoveBakRun -WhatIf
        @($summary.Categories | Where-Object { $_.Id -eq 'autocad.movebak' })[0].CandidateCount | Should -Be 1
        Get-DLTreeState -Path $script:sb.Alice | Should -Be $before
        Get-DLMoveBakStateFile | Should -BeNullOrEmpty
    }

    It 'rejects a Folders value it cannot use (<Value>)' -ForEach @(
        @{ Value = '\\server\share\Backups' }
        @{ Value = '{UserProfile}\..\Backups' }
        @{ Value = '{Nope}\Backups' }
        @{ Value = 'Backups' }
        @{ Value = 'D:\CAD\*.bak' }
    ) {
        $override = @{ Categories = @{ 'autocad.movebak' = @{ Folders = $Value } } }
        $config = InModuleScope DeadLoad -Parameters @{ Override = $override } { param($Override) Get-DLConfiguration -Override $Override -NoRegistry }
        @($config.Rejected | Where-Object { $_.Name -eq 'Categories\autocad.movebak\Folders' }).Count | Should -Be 1
        $config.Categories['autocad.movebak'].Settings.Folders | Should -Be ''
    }
}
