#Requires -Version 5.1
# ENG-01: SYSTEM acts inside user-writable folders, so a user can try to swap a folder for a
# junction between the last check and the act. These tests swap at exactly that moment
# (through the Invoke-DLActHook seam) and prove the canary outside every target survives:
# the act must either find the junction by handle and skip, or hold the chain so the swap
# itself fails.

BeforeAll {
    $script:RepoRoot = Split-Path -Path $PSScriptRoot -Parent
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    Import-Module (Join-Path $script:RepoRoot 'src\engine\DeadLoad\DeadLoad.psd1') -Force

    function script:Set-DLTestEnvironment
    {
        param ([pscustomobject]$Sandbox)

        $script:sb = $Sandbox
        $script:swap = $null
        $script:swapped = $false
        $script:swapBlocked = $false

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
        # The swap: the first time the given stage is reached, the folder is renamed away and a
        # junction to the canary takes its name.
        Mock -ModuleName DeadLoad Invoke-DLActHook {
            if (-not $script:swap -or $script:swapped -or $script:swapBlocked -or $Stage -ne $script:swap.Stage) { return }
            try
            {
                [System.IO.Directory]::Move($script:swap.Folder, $script:swap.Folder + '.moved')
            }
            catch
            {
                $script:swapBlocked = $true
                return
            }
            New-DLJunction -Link $script:swap.Folder -Target $script:swap.Target
            $script:swapped = $true
        }
    }

    function script:Invoke-DLTestRun
    {
        param ([hashtable]$Configuration)
        return @(Invoke-DeadLoad -Mode Maintenance -Configuration $Configuration -DataRoot $script:sb.Data -NoEventLog)
    }

    function script:New-DLTestDefinition
    {
        param ([string]$Root = '{LocalAppData}\T\*', [string]$Unit = 'File')
        $settings = @{ Enabled = 1; AgeDays = 7; AgeBasis = 'Modified'; RoutineAction = 'Delete'; MinAgeHours = 0; ProtectNewest = 0; PressureEnabled = 0 }
        return @{ Id = 'test.files'; Scope = 'User'; Unit = $Unit; Recurse = $true; Guarded = $true; Roots = @($Root); Settings = $settings }
    }

    function script:Get-DLReparseSkip
    {
        param ([object]$Summary)
        return @($Summary.Skips | Where-Object { $_.Reason -eq 'Reparse' })
    }
}

Describe 'ENG-01 a folder swapped for a junction between check and act' {

    BeforeEach {
        Set-DLTestEnvironment -Sandbox (New-DLSandbox)
    }

    AfterEach {
        Remove-DLSandbox -Sandbox $script:sb
    }

    It 'does not delete through a swapped <Where>' -ForEach @(
        @{ Where = 'folder inside the group'; Swap = 'T\g\sub'; Mirror = 'sub' }
        @{ Where = 'folder above the group root'; Swap = 'T'; Mirror = 'T' }
    ) {
        $local = Join-Path $script:sb.Alice 'AppData\Local'
        $victim = New-DLTestFile -Path (Join-Path $local 'T\g\sub\victim.tmp') -ModifiedDaysAgo 30
        $relative = $victim.FullName.Substring((Join-Path $local $Swap).Length)
        New-DLTestFile -Path (Join-Path $script:sb.Canary ($Mirror + $relative)) -ModifiedDaysAgo 30 | Out-Null
        $before = Get-DLTreeState -Path $script:sb.Canary
        $script:swap = @{ Stage = 'DeleteFile'; Folder = (Join-Path $local $Swap); Target = (Join-Path $script:sb.Canary $Mirror) }

        $summary = Invoke-DLTestRun -Configuration (New-DLTestConfiguration -Definitions @((New-DLTestDefinition)))

        Get-DLTreeState -Path $script:sb.Canary | Should -Be $before
        $script:swapped | Should -BeTrue
        @(Get-DLReparseSkip -Summary $summary[0]).Count | Should -BeGreaterThan 0
        $summary[0].Totals.DeletedCount | Should -Be 0
    }

    It 'does not remove an empty directory through a swapped parent' {
        $root = Join-Path $script:sb.Alice 'AppData\Local\T\g'
        $empty = Join-Path $root 'sub\empty'
        [void][System.IO.Directory]::CreateDirectory($empty)
        [void][System.IO.Directory]::CreateDirectory((Join-Path $script:sb.Canary 'sub\empty'))
        $before = Get-DLTreeState -Path $script:sb.Canary
        $script:swap = @{ Stage = 'DeleteDirectory'; Folder = (Join-Path $root 'sub'); Target = (Join-Path $script:sb.Canary 'sub') }

        InModuleScope DeadLoad -Parameters @{ Empty = $empty; Root = $root; Anchor = $script:sb.Alice } {
            param ($Empty, $Root, $Anchor)
            [void](Remove-DLEmptyDirectory -Path @($Empty) -StopRoot $Root -Anchor $Anchor -Confirm:$false)
        }

        Get-DLTreeState -Path $script:sb.Canary | Should -Be $before
        $script:swapped | Should -BeTrue
        [System.IO.Directory]::Exists((Join-Path $script:sb.Canary 'sub\empty')) | Should -BeTrue
    }

    It 'does not delete a folder item through a parent swapped while it is emptied' {
        $local = Join-Path $script:sb.Alice 'AppData\Local'
        New-DLTestFile -Path (Join-Path $local 'F\g\old\a\f1.tmp') -ModifiedDaysAgo 30 | Out-Null
        New-DLTestFile -Path (Join-Path $local 'F\g\old\f2.tmp') -ModifiedDaysAgo 30 | Out-Null
        [void][System.IO.Directory]::CreateDirectory((Join-Path $script:sb.Canary 'g\old\a'))
        # A folder item is as new as its newest file or folder; age the folders too.
        foreach ($folder in 'F\g\old\a', 'F\g\old')
        {
            [System.IO.Directory]::SetCreationTimeUtc((Join-Path $local $folder), [datetime]::UtcNow.AddDays(-30))
            [System.IO.Directory]::SetLastWriteTimeUtc((Join-Path $local $folder), [datetime]::UtcNow.AddDays(-30))
        }
        New-DLTestFile -Path (Join-Path $script:sb.Canary 'g\keep.txt') -ModifiedDaysAgo 30 | Out-Null
        $before = Get-DLTreeState -Path $script:sb.Canary
        $script:swap = @{ Stage = 'DeleteDirectory'; Folder = (Join-Path $local 'F\g'); Target = (Join-Path $script:sb.Canary 'g') }

        Invoke-DLTestRun -Configuration (New-DLTestConfiguration -Definitions @((New-DLTestDefinition -Root '{LocalAppData}\F\*' -Unit 'Folder'))) | Out-Null

        Get-DLTreeState -Path $script:sb.Canary | Should -Be $before
        # Either the held chain refused the swap, or the swap happened and nothing went through it.
        ($script:swapBlocked -or $script:swapped) | Should -BeTrue
    }

    It 'does not write a journal archive through a swapped <Where>' -ForEach @(
        @{ Where = 'archive folder'; Swap = 'Archive'; Existing = $true }
        @{ Where = 'group root, archive folder not yet created'; Swap = ''; Existing = $false }
    ) {
        $journals = Join-Path $script:sb.Alice 'AppData\Local\Autodesk\Revit\Autodesk Revit 2026\Journals'
        $journal = New-DLTestFile -Path (Join-Path $journals 'journal.0001.txt') -Bytes 4096 -ModifiedDaysAgo 10
        $archiveName = 'journals-{0}.zip' -f $journal.LastWriteTimeUtc.ToLocalTime().ToString('yyyy-MM')
        $mirror = Join-Path $script:sb.Canary 'Journals'
        foreach ($folder in @((Join-Path $journals 'Archive'), (Join-Path $mirror 'Archive')))
        {
            if (-not $Existing -and $folder.StartsWith($journals)) { continue }
            [void][System.IO.Directory]::CreateDirectory($folder)
            $zip = [System.IO.Compression.ZipFile]::Open((Join-Path $folder $archiveName), 'Create')
            try
            {
                $writer = New-Object System.IO.StreamWriter ($zip.CreateEntry('journal.0000.txt').Open())
                $writer.Write('earlier journal'); $writer.Dispose()
            }
            finally { $zip.Dispose() }
        }
        New-DLTestFile -Path (Join-Path $mirror 'journal.0001.txt') -Bytes 4096 -ModifiedDaysAgo 10 | Out-Null
        $before = Get-DLTreeState -Path $script:sb.Canary
        $swapFolder = $journals
        $swapTarget = $mirror
        if ($Swap) { $swapFolder = Join-Path $journals $Swap; $swapTarget = Join-Path $mirror $Swap }
        $script:swap = @{ Stage = 'Archive'; Folder = $swapFolder; Target = $swapTarget }

        $summary = Invoke-DLTestRun -Configuration (New-DLTestConfiguration -Categories @{ 'revit.journals' = @{ ProtectNewest = 0; MinAgeHours = 0 }; 'revit.journals.archive' = @{ Enabled = 0 } })

        Get-DLTreeState -Path $script:sb.Canary | Should -Be $before
        $script:swapped | Should -BeTrue
        @(Get-DLReparseSkip -Summary $summary[0]).Count | Should -BeGreaterThan 0
        $summary[0].Totals.CompressedCount | Should -Be 0
    }

    It 'does not rewrite Revit.ini through a swapped folder' {
        $folder = Join-Path $script:sb.Bob 'AppData\Roaming\Autodesk\Revit\Autodesk Revit 2026'
        $text = "[Backups]`r`nJournalShelfCapacity=50`r`n"
        [void][System.IO.Directory]::CreateDirectory($folder)
        [System.IO.File]::WriteAllText((Join-Path $folder 'Revit.ini'), $text)
        [void][System.IO.Directory]::CreateDirectory((Join-Path $script:sb.Canary 'R'))
        [System.IO.File]::WriteAllText((Join-Path $script:sb.Canary 'R\Revit.ini'), $text)
        $before = Get-DLTreeState -Path $script:sb.Canary
        $script:swap = @{ Stage = 'RevitIni'; Folder = $folder; Target = (Join-Path $script:sb.Canary 'R') }

        $summary = Invoke-DLTestRun -Configuration (New-DLTestConfiguration)

        Get-DLTreeState -Path $script:sb.Canary | Should -Be $before
        $script:swapped | Should -BeTrue
        @(Get-DLReparseSkip -Summary $summary[0]).Count | Should -BeGreaterThan 0
        [System.IO.File]::ReadAllText((Join-Path ($folder + '.moved') 'Revit.ini')) | Should -Be $text
    }
}

Describe 'ENG-01 the held chain' {

    BeforeEach {
        Set-DLTestEnvironment -Sandbox (New-DLSandbox)
    }

    AfterEach {
        Remove-DLSandbox -Sandbox $script:sb
    }

    It 'blocks renaming any folder from the profile down to the target while it is held' {
        $local = Join-Path $script:sb.Alice 'AppData\Local'
        $target = Join-Path $local 'T\g\sub'
        [void][System.IO.Directory]::CreateDirectory($target)

        $results = InModuleScope DeadLoad -Parameters @{ Anchor = $script:sb.Alice; Root = (Join-Path $local 'T\g'); Target = $target; Local = $local } {
            param ($Anchor, $Root, $Target, $Local)
            $tree = New-DLSafeTree -Anchor $Anchor -Root $Root
            $held = @{}
            try
            {
                $tree.HoldDirectory($Target, $false)
                foreach ($folder in @($Local, (Join-Path $Local 'T'), $Root, $Target))
                {
                    try { [System.IO.Directory]::Move($folder, $folder + '.x'); $held[$folder] = $false; [System.IO.Directory]::Move($folder + '.x', $folder) }
                    catch { $held[$folder] = $true }
                }
            }
            finally { $tree.Dispose() }
            $released = $true
            try { [System.IO.Directory]::Move($Target, $Target + '.x'); [System.IO.Directory]::Move($Target + '.x', $Target) } catch { $released = $false }
            [pscustomobject]@{ Held = $held; Released = $released }
        }

        foreach ($key in $results.Held.Keys) { $results.Held[$key] | Should -BeTrue -Because $key }
        $results.Released | Should -BeTrue
    }

    It 'refuses a target outside the group root and a reparse component, and deletes by handle' {
        $local = Join-Path $script:sb.Alice 'AppData\Local'
        $root = Join-Path $local 'T\g'
        $file = New-DLTestFile -Path (Join-Path $root 'f.tmp') -ModifiedDaysAgo 30
        New-DLTestFile -Path (Join-Path $script:sb.Canary 'c.tmp') -ModifiedDaysAgo 30 | Out-Null
        New-DLJunction -Link (Join-Path $root 'link') -Target $script:sb.Canary

        $reasons = InModuleScope DeadLoad -Parameters @{ Anchor = $script:sb.Alice; Root = $root; File = $file.FullName; Outside = (Join-Path $local 'T\other.tmp'); Through = (Join-Path $root 'link\c.tmp') } {
            param ($Anchor, $Root, $File, $Outside, $Through)
            $tree = New-DLSafeTree -Anchor $Anchor -Root $Root
            try
            {
                $outcome = @{}
                foreach ($case in @{ Name = 'Outside'; Path = $Outside }, @{ Name = 'Through'; Path = $Through })
                {
                    try { $tree.OpenFile($case.Path, [DeadLoad.Native.SafeTree]::AccessDelete, 0).Dispose(); $outcome[$case.Name] = 'opened' }
                    catch { $outcome[$case.Name] = Get-DLSafeReason -ErrorRecord $_ }
                }
                $handle = $tree.OpenFile($File, [DeadLoad.Native.SafeTree]::AccessDelete, 0)
                try { [DeadLoad.Native.SafeTree]::Delete($handle) } finally { $handle.Dispose() }
                $outcome
            }
            finally { $tree.Dispose() }
        }

        $reasons.Outside | Should -Be 'OutsideAnchor'
        $reasons.Through | Should -Be 'Reparse'
        Test-Path -LiteralPath $file.FullName | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:sb.Canary 'c.tmp') | Should -BeTrue
    }
}
