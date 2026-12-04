#Requires -Version 5.1
# The share-safe diagnostic (tools/Measure-AutodeskFootprint.ps1 -Diagnostic) and the
# diagnostic.json the support bundle adds. The probe runs for real in a child process of the
# same host against a sandbox profile and an HKCU test key (DEADLOAD_TEST_PROBEPROFILE and
# DEADLOAD_TEST_PROBEHIVE); machine-wide locations are the real ones, read-only.

BeforeAll {
    $script:RepoRoot = Split-Path -Path $PSScriptRoot -Parent
    $script:ProbePath = Join-Path $script:RepoRoot 'tools\Measure-AutodeskFootprint.ps1'
    $script:HostPath = (Get-Process -Id $PID).Path
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem

    $script:Sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    # Names that must never leave the machine. Each one is planted where the probe looks.
    $script:Sentinels = [ordered]@{
        Model     = 'SentinelModelQx7Tower'
        Hub       = 'SentinelHubKp3'
        Project   = 'SentinelProjectZr9'
        Vendor    = 'SentinelVendorWm2'
        TempDir   = 'SentinelTempDirLp6'
        BakStore  = 'SentinelBakStoreVn4'
        BakAbs    = 'SentinelBakAbsJ5'
        Drawing   = 'SentinelDrawingHx8'
        Server    = 'SentinelServerTq2'
        UserFiles = 'SentinelUserFilesRc8'
        Job       = 'SentinelJobBb1'
    }

    function script:New-DLProbeSandbox
    {
        $sandbox = New-DLSandbox
        $s = $script:Sentinels
        $user = $sandbox.Alice
        $local = Join-Path $user 'AppData\Local'
        $roaming = Join-Path $user 'AppData\Roaming'
        $revit = Join-Path $local 'Autodesk\Revit\Autodesk Revit 2024'

        # Revit journals, a model backup copy in Journals and a model-named subfolder.
        New-DLTestFile -Path (Join-Path $revit 'Journals\journal.0001.txt') -Bytes 4096 -ModifiedDaysAgo 2 | Out-Null
        New-DLTestFile -Path (Join-Path $revit 'Journals\journal.0002.txt') -Bytes 2048 -ModifiedDaysAgo 40 | Out-Null
        New-DLTestFile -Path (Join-Path $revit ('Journals\{0}_1-2-3.rvt' -f $s.Model)) -Bytes 8192 | Out-Null
        New-DLTestFile -Path (Join-Path $revit ('Journals\{0}\note.txt' -f $s.Model)) -Bytes 10 | Out-Null
        # A CollaborationCache hub and project, deep enough to need sanitizing at any row depth.
        New-DLTestFile -Path (Join-Path $revit ('CollaborationCache\{0}\{1}\{2}.rvt' -f $s.Hub, $s.Project, $s.Model)) -Bytes 65536 | Out-Null
        # A non-Autodesk name right below the Autodesk root, and the real user name as a folder.
        New-DLTestFile -Path (Join-Path $local ('Autodesk\{0}\cache.bin' -f $s.Vendor)) -Bytes 1024 | Out-Null
        New-DLTestFile -Path (Join-Path $local ('Autodesk\Identity Services\{0}\token.dat' -f $env:USERNAME)) -Bytes 512 | Out-Null
        # Civil 3D, local and roaming.
        New-DLTestFile -Path (Join-Path $local 'Autodesk\C3D 2025\enu\cache.dat') -Bytes 30000 | Out-Null
        New-DLTestFile -Path (Join-Path $roaming 'Autodesk\C3D 2025\enu\Support\acad.cuix') -Bytes 20000 | Out-Null
        # Temp.
        New-DLTestFile -Path (Join-Path $local ('Temp\{0}\x.tmp' -f $s.TempDir)) -Bytes 100 | Out-Null

        # MOVEBAK folders: one under the profile, one outside it (its path holds the real user
        # name, since the sandbox lives in %TEMP%).
        $bakStore = Join-Path $local $s.BakStore
        foreach ($index in 1..3) { New-DLTestFile -Path (Join-Path $bakStore ('{0}-{1}.bak' -f $s.Drawing, $index)) -Bytes (1000 * $index) -ModifiedDaysAgo (10 * $index) | Out-Null }
        New-DLTestFile -Path (Join-Path $bakStore ('{0}.dwg' -f $s.Drawing)) -Bytes 5000 | Out-Null
        $bakAbs = Join-Path $sandbox.Canary $s.BakAbs
        New-DLTestFile -Path (Join-Path $bakAbs ('{0}.bak' -f $s.Drawing)) -Bytes 700 | Out-Null

        # Revit.ini (UTF-16, as Revit writes it): 2024 points at a user files folder, 2025 at Documents.
        $userFiles = Join-Path $user $s.UserFiles
        New-DLTestFile -Path (Join-Path $userFiles 'A.rvt') -Bytes 3000 -ModifiedDaysAgo 100 | Out-Null
        New-DLTestFile -Path (Join-Path $userFiles ('{0}_2023-05-01.rvt' -f $s.Model)) -Bytes 2000 | Out-Null
        New-DLTestFile -Path (Join-Path $userFiles ('{0}\B.rvt' -f $s.Job)) -Bytes 1000 | Out-Null
        New-DLTestFile -Path (Join-Path $userFiles ('{0}\deep\C.rvt' -f $s.Job)) -Bytes 999 | Out-Null
        New-DLTestFile -Path (Join-Path $userFiles ('{0}_backup\incremental_1_1.dat' -f $s.Model)) -Bytes 4000 | Out-Null
        New-DLTestFile -Path (Join-Path $userFiles 'readme.txt') -Bytes 10 | Out-Null
        New-DLTestFile -Path (Join-Path $user 'Documents\Mine.rvt') -Bytes 10 | Out-Null
        $ini2024 = Join-Path $roaming 'Autodesk\Revit\Autodesk Revit 2024\Revit.ini'
        $ini2025 = Join-Path $roaming 'Autodesk\Revit\Autodesk Revit 2025\Revit.ini'
        foreach ($ini in $ini2024, $ini2025) { [void][System.IO.Directory]::CreateDirectory((Split-Path -Path $ini -Parent)) }
        [System.IO.File]::WriteAllText($ini2024, ("[Directories]`r`nProjectPath=%USERPROFILE%\{0}`r`nFamilyTemplatePath=C:\ProgramData\Autodesk\RVT 2024\Family Templates\English`r`n[Journal]`r`nJournalShelfCapacity=10`r`n" -f $s.UserFiles), [System.Text.Encoding]::Unicode)
        [System.IO.File]::WriteAllText($ini2025, "[Directories]`r`nProjectPath=%USERPROFILE%\Documents`r`n", [System.Text.Encoding]::Unicode)

        # The user hive stand-in, with AutoCAD MOVEBAK values.
        $hiveKey = 'Software\DeadLoadTest-{0}' -f [guid]::NewGuid().ToString('N').Substring(0, 12)
        $values = @(
            , @('R25.0\ACAD-8101:409', ('%LOCALAPPDATA%\{0}' -f $s.BakStore))
            , @('R25.0\ACAD-8100:409', ('%LOCALAPPDATA%\{0}' -f $s.BakStore))
            , @('R24.3\ACAD-7101:409', $bakAbs)
            , @('R24.1\ACAD-5101:409', ('\\{0}\cad\bak' -f $s.Server))
            , @('R24.0\ACAD-4101:409', $null)
        )
        foreach ($entry in $values)
        {
            $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey(('{0}\Software\Autodesk\AutoCAD\{1}\FixedProfile\General' -f $hiveKey, $entry[0]))
            try { if ($entry[1]) { $key.SetValue('AcetMoveBak', $entry[1], [Microsoft.Win32.RegistryValueKind]::ExpandString) } else { $key.SetValue('MaxHatch', 100000, [Microsoft.Win32.RegistryValueKind]::DWord) } }
            finally { $key.Close() }
        }

        $sandbox | Add-Member -NotePropertyName HiveKey -NotePropertyValue $hiveKey
        $sandbox | Add-Member -NotePropertyName Out -NotePropertyValue (Join-Path $sandbox.Root 'Out')
        [void][System.IO.Directory]::CreateDirectory($sandbox.Out)
        return $sandbox
    }

    function script:Remove-DLProbeSandbox
    {
        param ([pscustomobject]$Sandbox)
        if (-not $Sandbox) { return }
        [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($Sandbox.HiveKey, $false)
        Remove-DLSandbox -Sandbox $Sandbox
    }

    function script:Invoke-DLProbe
    {
        # The probe in a child process with the test seam set; returns exit code and stdout lines.
        param ([Parameter(Mandatory)] [pscustomobject]$Sandbox, [Parameter(Mandatory)] [string]$Arguments)

        $info = New-Object System.Diagnostics.ProcessStartInfo
        $info.FileName = $script:HostPath
        $info.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" {1}' -f $script:ProbePath, $Arguments
        $info.UseShellExecute = $false
        $info.CreateNoWindow = $true
        $info.RedirectStandardOutput = $true
        $info.RedirectStandardError = $true
        $info.EnvironmentVariables['DEADLOAD_TEST_PROBEPROFILE'] = $Sandbox.Alice
        $info.EnvironmentVariables['DEADLOAD_TEST_PROBEHIVE'] = 'Registry::HKEY_CURRENT_USER\' + $Sandbox.HiveKey

        $process = [System.Diagnostics.Process]::Start($info)
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(180000)) { $process.Kill(); throw 'The probe did not finish within 180 seconds.' }
        $process.WaitForExit()
        return [pscustomobject]@{
            ExitCode = $process.ExitCode
            Lines    = @($stdoutTask.Result -split "`r?`n" | Where-Object { $_ -ne '' })
            Stderr   = $stderrTask.Result
        }
    }

    function script:Read-DLZipEntry
    {
        param ([string]$ZipPath)
        $entries = [ordered]@{}
        $zip = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
        try
        {
            foreach ($entry in $zip.Entries)
            {
                $reader = New-Object System.IO.StreamReader ($entry.Open())
                try { $entries[$entry.FullName] = $reader.ReadToEnd() } finally { $reader.Dispose() }
            }
        }
        finally { $zip.Dispose() }
        return $entries
    }

    function script:Get-DLIdentityLeaks
    {
        # Every sentinel, the computer name, the user name and the SID found in the text.
        param ([string]$Text)
        $needles = @($script:Sentinels.Values) + @($env:COMPUTERNAME, $env:USERNAME, $script:Sid)
        return @(foreach ($needle in $needles) { if ($Text -match ('(?i)(?<![A-Za-z0-9])' + [regex]::Escape($needle) + '(?![A-Za-z0-9])')) { $needle } })
    }
}

Describe 'Measure-AutodeskFootprint.ps1 -Diagnostic' {

    BeforeAll {
        $script:Box = New-DLProbeSandbox
        # MaxDepth 6 and no folding: every folder the probe walks gets a row, so names at
        # any depth reach the output and must be sanitized there.
        $script:Run = Invoke-DLProbe -Sandbox $script:Box -Arguments ('-Diagnostic -Destination "{0}" -TotalTimeBudgetSeconds 30 -MaxDepth 6 -MinRowBytes 0' -f $script:Box.Out)
        $script:ZipPath = @($script:Run.Lines | Where-Object { $_ -match '\.zip$' } | Select-Object -Last 1)[0]
        $script:Entries = $null
        $script:Json = $null
        if ($script:ZipPath -and [System.IO.File]::Exists($script:ZipPath))
        {
            $script:Entries = Read-DLZipEntry -ZipPath $script:ZipPath
            $script:Json = $script:Entries['footprint.json'] | ConvertFrom-Json
            $script:Footprint = $script:Json.ProfileFootprints[0]
        }
    }
    AfterAll { Remove-DLProbeSandbox -Sandbox $script:Box }

    It 'exits 0 and prints the zip path last' {
        $script:Run.ExitCode | Should -Be 0 -Because $script:Run.Stderr
        $script:Run.Lines[-1] | Should -Be $script:ZipPath
        Split-Path -Path $script:ZipPath -Parent | Should -Be $script:Box.Out
        Split-Path -Path $script:ZipPath -Leaf | Should -Match '^DeadLoad-diagnostic-\d{8}-\d{6}\.zip$'
    }

    It 'holds exactly footprint.json and README.txt' {
        @($script:Entries.Keys | Sort-Object) -join ',' | Should -Be 'footprint.json,README.txt'
    }

    It 'carries no sentinel name, computer name, user name or SID in <Entry>' -ForEach @(
        @{ Entry = 'footprint.json' }
        @{ Entry = 'README.txt' }
    ) {
        Get-DLIdentityLeaks -Text $script:Entries[$Entry] | Should -BeNullOrEmpty
    }

    It 'is 7-bit ASCII' {
        @([System.Text.Encoding]::UTF8.GetBytes($script:Entries['footprint.json'] + $script:Entries['README.txt']) | Where-Object { $_ -gt 127 }).Count | Should -Be 0
    }

    It 'leaves the computer name and SID fields empty and says it is share-safe' {
        $script:Json.ProbeVersion | Should -Be '1.2.0'
        $script:Json.Machine.Computer | Should -BeNullOrEmpty
        $script:Json.Profiles[0].Sid | Should -BeNullOrEmpty
        $script:Json.Privacy.ShareSafe | Should -BeTrue
        $script:Json.Privacy.CurrentUserOnly | Should -BeTrue
        $script:Json.Privacy.HiddenNames | Should -BeGreaterThan 0
        @($script:Json.ProfileFootprints).Count | Should -Be 1
    }

    It 'keeps sizes and counts, with hidden names in place of folder names' {
        $script:Footprint.LocalAutodesk.Rows[0].Path | Should -Be '{LocalAppData}\Autodesk'
        $script:Footprint.LocalAutodesk.Rows[0].Bytes | Should -BeGreaterThan 100000
        $cache = @($script:Footprint.LocalAutodesk.Rows | Where-Object { $_.Path -like '*\CollaborationCache\*\*' -and $_.Depth -eq 5 })
        $cache.Count | Should -Be 1
        $cache[0].Path | Should -Match '^\{LocalAppData\}\\Autodesk\\Revit\\Autodesk Revit 2024\\CollaborationCache\\\{h:[0-9a-f]{8}\}\\\{h:[0-9a-f]{8}\}$'
        $cache[0].Bytes | Should -Be 65536
        $temp = @($script:Footprint.Temp.Rows | Where-Object { $_.Depth -eq 1 })
        $temp.Count | Should -Be 1
        $temp[0].Path | Should -Match '^\{Temp\}\\\{h:[0-9a-f]{8}\}$'
    }

    It 'reports journals by class and name shape, model names hidden' {
        $journals = @($script:Footprint.RevitJournals)[0]
        $journals.Classes.Journal.Files | Should -Be 2
        $shapes = @($journals.NameShapes.PSObject.Properties | ForEach-Object { $_.Name })
        $shapes | Should -Contain 'journal.N.txt'
        @($shapes | Where-Object { $_ -match '^\{h:[0-9a-f]{8}\}_N-N-N\.rvt$' }).Count | Should -Be 1
        @($journals.Subdirectories) | Should -Match '^\{h:[0-9a-f]{8}\}$'
    }

    It 'pulls out the Civil 3D folders, local and roaming' {
        $civil = @($script:Footprint.Civil3D)
        ($civil | ForEach-Object { $_.Path } | Sort-Object) -join ',' | Should -Be '{AppData}\Autodesk\C3D 2025,{LocalAppData}\Autodesk\C3D 2025'
        ($civil | Where-Object { $_.Path -like '{LocalAppData}*' }).Bytes | Should -Be 30000
    }

    It 'reads MOVEBAK for every release and product, expanded against the profile' {
        $movebak = @($script:Footprint.AutoCadMoveBak)
        $movebak.Count | Should -Be 5
        $local = @($movebak | Where-Object { $_.ProductKey -eq 'ACAD-8101:409' })[0]
        $local.Configured | Should -BeTrue
        $local.ValueKind | Should -Be 'ExpandString'
        $local.Key | Should -Be 'HKCU\Software\Autodesk\AutoCAD\R25.0\ACAD-8101:409\FixedProfile\General'
        $local.Value | Should -Match '^%LOCALAPPDATA%\\\{h:[0-9a-f]{8}\}$'
        $local.Folder.Path | Should -Match '^\{LocalAppData\}\\\{h:[0-9a-f]{8}\}$'
        $local.Folder.Exists | Should -BeTrue
        $local.Folder.Bak.Files | Should -Be 3
        $local.Folder.Bak.Bytes | Should -Be 6000
        $local.Folder.Bak.AgeCounts.From7to30d | Should -Be 2
        $local.Folder.Bak.AgeCounts.From30to90d | Should -Be 1
    }

    It 'summarizes a MOVEBAK folder outside the profile without leaking its path' {
        $outside = @($script:Footprint.AutoCadMoveBak | Where-Object { $_.Release -eq 'R24.3' })[0]
        $outside.Folder.Bak.Files | Should -Be 1
        $outside.Folder.Path | Should -Match '^\{SystemDrive\}\\'
    }

    It 'reports a UNC MOVEBAK folder as remote without reading it, and an unset one as not configured' {
        $remote = @($script:Footprint.AutoCadMoveBak | Where-Object { $_.Release -eq 'R24.1' })[0]
        $remote.Folder.Remote | Should -BeTrue
        $remote.Folder.Bak | Should -BeNullOrEmpty
        $remote.Folder.Path | Should -Match '^\{UNC\}\\\{h:[0-9a-f]{8}\}\\'
        $unset = @($script:Footprint.AutoCadMoveBak | Where-Object { $_.Release -eq 'R24.0' })[0]
        $unset.Configured | Should -BeFalse
        $unset.Folder | Should -BeNullOrEmpty
    }

    It 'summarizes the Revit user files folder one level deep, by count only' {
        $files = @($script:Footprint.RevitUserFiles | Where-Object { $_.Path -like '*Autodesk Revit 2024*' })[0]
        $files.Directories | Should -Contain ('ProjectPath=' + $files.ProjectPath.Path)
        $files.ProjectPath.Path | Should -Match '^\{UserProfile\}\\\{h:[0-9a-f]{8}\}$'
        $files.ProjectPath.Entered | Should -BeTrue
        $files.ProjectPath.Rvt.Files | Should -Be 3
        $files.ProjectPath.Rvt.Bytes | Should -Be 6000
        $files.ProjectPath.TimestampedRvt | Should -Be 1
        $files.ProjectPath.BackupFolders | Should -Be 1
        $files.ProjectPath.BackupContents.Bytes | Should -Be 4000
    }

    It 'does not enter a Revit user files folder in Documents' {
        $documents = @($script:Footprint.RevitUserFiles | Where-Object { $_.Path -like '*Autodesk Revit 2025*' })[0]
        $documents.ProjectPath.Path | Should -Be '{UserProfile}\Documents'
        $documents.ProjectPath.Protected | Should -BeTrue
        $documents.ProjectPath.Entered | Should -BeFalse
        $documents.ProjectPath.Rvt | Should -BeNullOrEmpty
    }
}

Describe 'Measure-AutodeskFootprint.ps1 without -ShareSafe' {

    BeforeAll {
        $script:Box = New-DLProbeSandbox
        $script:Run = Invoke-DLProbe -Sandbox $script:Box -Arguments '-CurrentUserOnly -TotalTimeBudgetSeconds 30 -MaxDepth 6 -MinRowBytes 0'
        $script:Text = $script:Run.Lines -join "`n"
    }
    AfterAll { Remove-DLProbeSandbox -Sandbox $script:Box }

    It 'emits JSON on stdout with the raw names (the sandbox does reach the output)' {
        $script:Run.ExitCode | Should -Be 0 -Because $script:Run.Stderr
        $json = $script:Text | ConvertFrom-Json
        $json.Machine.Computer | Should -Be $env:COMPUTERNAME
        $json.Profiles[0].Sid | Should -Be $script:Sid
        $script:Text | Should -Match $script:Sentinels.Project
        $script:Text | Should -Match $script:Sentinels.BakStore
        $json.Privacy.ShareSafe | Should -BeFalse
    }
}

Describe 'Export-DeadLoadSupportBundle diagnostic.json' {

    BeforeAll {
        $script:Box = New-DLProbeSandbox
        $env:DEADLOAD_TEST_PROBEPROFILE = $script:Box.Alice
        $env:DEADLOAD_TEST_PROBEHIVE = 'Registry::HKEY_CURRENT_USER\' + $script:Box.HiveKey

        function script:Invoke-DLBundle
        {
            # The engine module copied into an install-shaped layout, with or without tools\.
            param ([string]$Layout, [switch]$WithProbe)

            $root = Join-Path $script:Box.Root $Layout
            [void][System.IO.Directory]::CreateDirectory((Join-Path $root 'engine'))
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'src\engine\DeadLoad') -Destination (Join-Path $root 'engine') -Recurse
            if ($WithProbe)
            {
                [void][System.IO.Directory]::CreateDirectory((Join-Path $root 'tools'))
                [System.IO.File]::Copy($script:ProbePath, (Join-Path $root 'tools\Measure-AutodeskFootprint.ps1'))
            }
            $destination = Join-Path $root 'out'
            [void][System.IO.Directory]::CreateDirectory($destination)
            Import-Module (Join-Path $root 'engine\DeadLoad\DeadLoad.psd1') -Force
            try
            {
                Mock -ModuleName DeadLoad Write-DLEvent { }
                $warnings = $null
                $zip = Export-DeadLoadSupportBundle -Days 1 -Destination $destination -WarningVariable warnings -WarningAction SilentlyContinue
                return [pscustomobject]@{ Zip = $zip; Warnings = @($warnings | ForEach-Object { [string]$_ }); Entries = (Read-DLZipEntry -ZipPath $zip.FullName) }
            }
            finally { Remove-Module -Name DeadLoad -Force -ErrorAction SilentlyContinue }
        }
    }
    AfterAll {
        Remove-Item -Path Env:\DEADLOAD_TEST_PROBEPROFILE, Env:\DEADLOAD_TEST_PROBEHIVE -ErrorAction SilentlyContinue
        Remove-DLProbeSandbox -Sandbox $script:Box
    }

    It 'adds a share-safe diagnostic.json from the installed tools folder' {
        $bundle = Invoke-DLBundle -Layout 'installed' -WithProbe
        @($bundle.Warnings | Where-Object { $_ -like 'Diagnostic*' }) | Should -BeNullOrEmpty
        $bundle.Entries.Contains('diagnostic.json') | Should -BeTrue
        $json = $bundle.Entries['diagnostic.json'] | ConvertFrom-Json
        $json.Privacy.ShareSafe | Should -BeTrue
        $json.Privacy.CurrentUserOnly | Should -BeTrue
        Get-DLIdentityLeaks -Text $bundle.Entries['diagnostic.json'] | Should -BeNullOrEmpty
    }

    It 'still creates the bundle, with a warning, when the probe is missing' {
        $bundle = Invoke-DLBundle -Layout 'a\b\noprobe'
        [System.IO.File]::Exists($bundle.Zip.FullName) | Should -BeTrue
        $bundle.Entries.Contains('diagnostic.json') | Should -BeFalse
        @($bundle.Warnings | Where-Object { $_ -like 'Diagnostic not included:*' }).Count | Should -Be 1
    }
}
