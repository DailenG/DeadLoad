<#
    .SYNOPSIS
        Standard-user half of the sandbox acceptance run (docs/OPERATIONS.md section 9, step 5).
        Started by Invoke-DeadLoadSandboxAcceptance.ps1 as a non-admin local account; writes its
        checks as JSON to -OutFile. Never run it outside a disposable machine.

        With -DiagnosticFolder it runs only the diagnostic checks (D41), as a person without
        DeadLoad would: DeadLoad-Diagnostic.exe from that folder, copied to the user's Downloads
        with a Zone.Identifier stream ZoneId=3 (as a browser download), must write the zip
        without elevation and clean up after itself; DeadLoad-Diagnostic-strict.exe, when there
        (an unsigned build compiled without -AllowUnsignedDiagnostic), must refuse to run; and
        the installed "DeadLoad diagnostic" Start menu entry must work for this user too.
#>
[CmdletBinding()]
param
(
    [Parameter(Mandatory)] [string]$OutFile,
    [string]$InstallPath = (Join-Path $env:ProgramFiles 'DeadLoad'),
    [string]$DiagnosticFolder,

    # Main: every standard-user check (the caller has set the machine's local ReportOnly = 1).
    # CleanTempOff: only "Clean my temp files" while policy sets Tray AllowCleanTemp = 0.
    # Ignored with -DiagnosticFolder, which runs only the diagnostic checks.
    [ValidateSet('Main', 'CleanTempOff')] [string]$Phase = 'Main'
)

$ErrorActionPreference = 'Stop'
$checks = New-Object 'System.Collections.Generic.List[object]'
$step = 'StandardUser'
if ($DiagnosticFolder) { $step = 'StandardUserDiagnostic' }

function Add-Check
{
    param ([string]$Check, [bool]$Pass, [string]$Actual)
    $checks.Add([pscustomobject]@{ Step = $step; Check = $Check; Pass = $Pass; Actual = $Actual })
}

function Invoke-Safely
{
    param ([string]$Check, [scriptblock]$Body)
    try { & $Body }
    catch { Add-Check -Check $Check -Pass $false -Actual ('error: {0}' -f $_.Exception.Message) }
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
Add-Check -Check 'runs without admin rights' -Pass (-not $isAdmin) -Actual ('{0}, admin {1}' -f [Security.Principal.WindowsIdentity]::GetCurrent().Name, $isAdmin)

function Invoke-Diagnostic
{
    # Runs a diagnostic EXE as this user with output redirected (so it neither pauses nor opens
    # Explorer); returns its exit code, output, the zips it wrote (into -Destination, else
    # where a double-click puts them: the Desktop, or Downloads without one) and any extraction
    # folder it left in %TEMP%.
    param ([string]$Exe, [string]$Name, [string]$Destination)
    $folders = @($Destination)
    $arguments = @()
    if ($Destination)
    {
        if (-not [IO.Directory]::Exists($Destination)) { [void][IO.Directory]::CreateDirectory($Destination) }
        $arguments = @('-Destination', ('"{0}"' -f $Destination))
    }
    else { $folders = @(@([Environment]::GetFolderPath('Desktop'), (Join-Path $env:USERPROFILE 'Downloads'), $env:USERPROFILE) | Where-Object { $_ -and [IO.Directory]::Exists($_) }) }
    $before = @($folders | ForEach-Object { Get-ChildItem -LiteralPath $_ -Filter 'DeadLoad-diagnostic-*.zip' -ErrorAction SilentlyContinue } | ForEach-Object { $_.FullName })
    $log = Join-Path (Split-Path -Parent $OutFile) ('diagnostic-{0}.txt' -f $Name)
    $start = @{ FilePath = $Exe; RedirectStandardOutput = $log; Wait = $true; PassThru = $true; WindowStyle = 'Hidden' }
    if ($arguments.Count -gt 0) { $start.ArgumentList = $arguments }
    $process = Start-Process @start
    $text = ''
    if (Test-Path -LiteralPath $log) { $text = (Get-Content -LiteralPath $log -Raw) }
    $zips = @($folders | ForEach-Object { Get-ChildItem -LiteralPath $_ -Filter 'DeadLoad-diagnostic-*.zip' -ErrorAction SilentlyContinue } | Where-Object { $before -notcontains $_.FullName })
    $left = @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Directory -Filter 'DeadLoad-Diagnostic-*' -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })
    return [pscustomobject]@{ Exit = $process.ExitCode; Text = (($text -replace '\s+', ' ').Trim()); Zips = $zips; Left = $left }
}

function Get-ZipEntries
{
    param ([string]$Path)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [IO.Compression.ZipFile]::OpenRead($Path)
    try { return @($zip.Entries | ForEach-Object { $_.FullName } | Sort-Object) }
    finally { $zip.Dispose() }
}

if ($DiagnosticFolder)
{
    Invoke-Safely -Check 'downloaded diagnostic EXE' -Body {
        $downloads = Join-Path $env:USERPROFILE 'Downloads'
        if (-not [IO.Directory]::Exists($downloads)) { [void][IO.Directory]::CreateDirectory($downloads) }
        $exe = Join-Path $downloads 'DeadLoad-Diagnostic.exe'
        Copy-Item -LiteralPath (Join-Path $DiagnosticFolder 'DeadLoad-Diagnostic.exe') -Destination $exe -Force
        # What a browser writes for a file from the internet (Mark of the Web).
        Set-Content -LiteralPath $exe -Stream 'Zone.Identifier' -Value @('[ZoneTransfer]', 'ZoneId=3', 'HostUrl=https://github.com/') -Encoding ASCII
        $zone = (Get-Content -LiteralPath $exe -Stream 'Zone.Identifier') -join ' '
        Add-Check -Check 'the downloaded copy carries Mark of the Web (Zone.Identifier ZoneId=3)' -Pass ($zone -match 'ZoneId=3') -Actual $zone
        $manifest = [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($exe))
        Add-Check -Check 'diagnostic EXE manifest requests asInvoker (no elevation prompt)' -Pass ($manifest -match 'level=.asInvoker.' -and $manifest -notmatch 'level=.requireAdministrator.') -Actual ('asInvoker {0}' -f ($manifest -match 'level=.asInvoker.'))
        # No -Destination: as a double-click runs it.
        $run = Invoke-Diagnostic -Exe $exe -Name 'downloaded'
        $entries = @()
        if ($run.Zips.Count -eq 1) { $entries = Get-ZipEntries -Path $run.Zips[0].FullName }
        Add-Check -Check 'downloaded diagnostic EXE run as a standard user exits 0 and writes the zip (footprint.json, README.txt)' -Pass ($run.Exit -eq 0 -and $run.Zips.Count -eq 1 -and ($entries -join ',') -eq 'footprint.json,README.txt') -Actual ('exit {0}; zips {1}; entries {2}; {3}' -f $run.Exit, $run.Zips.Count, ($entries -join ','), $run.Text)
        Add-Check -Check 'it says where the zip is and how to send it' -Pass ($run.Zips.Count -eq 1 -and $run.Text.Contains($run.Zips[0].FullName) -and $run.Text -match 'feedback') -Actual $run.Text
        Add-Check -Check 'its extraction folder in %TEMP% is removed' -Pass ($run.Left.Count -eq 0) -Actual ($run.Left -join ', ')
    }

    $strict = Join-Path $DiagnosticFolder 'DeadLoad-Diagnostic-strict.exe'
    if (Test-Path -LiteralPath $strict)
    {
        Invoke-Safely -Check 'unsigned diagnostic EXE' -Body {
            $exe = Join-Path $env:TEMP 'DeadLoad-Diagnostic-strict.exe'
            Copy-Item -LiteralPath $strict -Destination $exe -Force
            $run = Invoke-Diagnostic -Exe $exe -Name 'strict' -Destination (Join-Path $env:USERPROFILE 'dl-strict')
            Add-Check -Check 'an unsigned diagnostic built without -AllowUnsignedDiagnostic refuses: exit 2, no zip, nothing left in %TEMP%' -Pass ($run.Exit -eq 2 -and $run.Zips.Count -eq 0 -and $run.Text -match 'Refused' -and $run.Left.Count -eq 0) -Actual ('exit {0}; zips {1}; {2}' -f $run.Exit, $run.Zips.Count, $run.Text)
        }
    }

    Invoke-Safely -Check 'Start menu diagnostic' -Body {
        $link = Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::CommonPrograms)) 'DeadLoad diagnostic.lnk'
        $shell = New-Object -ComObject 'WScript.Shell'
        $target = $shell.CreateShortcut($link).TargetPath
        $run = Invoke-Diagnostic -Exe $target -Name 'startmenu' -Destination (Join-Path $env:USERPROFILE 'dl-startmenu')
        Add-Check -Check 'the "DeadLoad diagnostic" Start menu entry runs for a standard user and writes the zip' -Pass ($run.Exit -eq 0 -and $run.Zips.Count -eq 1 -and $run.Left.Count -eq 0) -Actual ('target {0}; exit {1}; zips {2}; {3}' -f $target, $run.Exit, $run.Zips.Count, $run.Text)
    }

    $checks | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $OutFile -Encoding UTF8
    return
}

$powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$userAction = Join-Path $InstallPath 'engine\Invoke-DeadLoadUserAction.ps1'

if ($Phase -eq 'CleanTempOff')
{
    Invoke-Safely -Check 'tray CleanTemp turned off by policy' -Body {
        $path = Join-Path $env:TEMP 'dlseed-user-policy-old.tmp'
        [IO.File]::WriteAllBytes($path, (New-Object byte[] 4096))
        $stamp = (Get-Date).AddDays(-30)
        [IO.File]::SetCreationTime($path, $stamp); [IO.File]::SetLastWriteTime($path, $stamp); [IO.File]::SetLastAccessTime($path, $stamp)
        $stdout = & $powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $userAction -Action CleanTemp
        $exit = $LASTEXITCODE
        $result = ($stdout | Select-Object -Last 1) | ConvertFrom-Json
        $kept = Test-Path -LiteralPath $path
        Add-Check -Check 'AllowCleanTemp = 0 by policy still turns off the user''s own temp cleanup under machine report-only (Disabled, file kept, source named)' -Pass ($exit -eq 0 -and $result.Result -eq 'Disabled' -and $kept -and $result.Message -match 'Group Policy' -and $result.Message -notmatch 'your administrator') -Actual ('exit {0}; {1}; file kept {2}' -f $exit, ($stdout -join ' '), $kept)
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    }
    $checks | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $OutFile -Encoding UTF8
    return
}

Invoke-Safely -Check 'tray CleanTemp' -Body {
    $old = @()
    for ($i = 1; $i -le 3; $i++)
    {
        $path = Join-Path $env:TEMP ('dlseed-user-old-{0}.tmp' -f $i)
        [IO.File]::WriteAllBytes($path, (New-Object byte[] 4096))
        $stamp = (Get-Date).AddDays(-30)
        [IO.File]::SetCreationTime($path, $stamp); [IO.File]::SetLastWriteTime($path, $stamp); [IO.File]::SetLastAccessTime($path, $stamp)
        $old += $path
    }
    $young = Join-Path $env:TEMP 'dlseed-user-young.tmp'
    [IO.File]::WriteAllBytes($young, (New-Object byte[] 4096))
    $stamp = (Get-Date).AddHours(-2)
    [IO.File]::SetCreationTime($young, $stamp); [IO.File]::SetLastWriteTime($young, $stamp); [IO.File]::SetLastAccessTime($young, $stamp)

    $stdout = & $powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $userAction -Action CleanTemp
    $exit = $LASTEXITCODE
    $result = ($stdout | Select-Object -Last 1) | ConvertFrom-Json
    $remaining = @($old | Where-Object { Test-Path -LiteralPath $_ }).Count
    $machineReportOnly = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\DeadLoad' -ErrorAction SilentlyContinue).ReportOnly
    Add-Check -Check 'CleanTemp result Success' -Pass ($exit -eq 0 -and $result.Result -eq 'Success') -Actual ('exit {0}; {1}' -f $exit, ($stdout -join ' '))
    Add-Check -Check 'CleanTemp removed the 30-day files, kept the 2-hour file' -Pass ($remaining -eq 0 -and (Test-Path -LiteralPath $young)) -Actual ('old left {0}, young kept {1}' -f $remaining, (Test-Path -LiteralPath $young))
    Add-Check -Check 'the user''s own temp cleanup works while the machine is in report-only mode (local ReportOnly = 1, D39)' -Pass ($machineReportOnly -eq 1 -and $remaining -eq 0 -and $result.Result -eq 'Success') -Actual ('machine ReportOnly {0}; old left {1}; {2}' -f $machineReportOnly, $remaining, $result.Message)
    $userReport = @(Get-ChildItem -LiteralPath $env:LOCALAPPDATA -Filter 'last-user-action.json' -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1)
    $where = 'none found under LocalAppData'
    if ($userReport.Count -gt 0) { $where = $userReport[0].FullName }
    Add-Check -Check 'user run reported to its own file' -Pass ($userReport.Count -gt 0) -Actual $where
    if ($userReport.Count -gt 0)
    {
        $summary = Get-Content -LiteralPath $userReport[0].FullName -Raw | ConvertFrom-Json
        Add-Check -Check 'the user''s own run is not report-only and deleted the seeded files' -Pass ($summary.ReportOnly -eq $false -and [int64]$summary.Totals.FreedBytes -ge 12288) -Actual ('ReportOnly {0}; FreedBytes {1}' -f $summary.ReportOnly, $summary.Totals.FreedBytes)
    }
}

Invoke-Safely -Check 'tray CollectLogs' -Body {
    $stdout = & $powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $userAction -Action CollectLogs
    $result = ($stdout | Select-Object -Last 1) | ConvertFrom-Json
    $exists = $false
    if ($result.Path) { $exists = Test-Path -LiteralPath $result.Path }
    Add-Check -Check 'CollectLogs wrote a bundle' -Pass ($result.Result -eq 'Success' -and $exists) -Actual ($stdout -join ' ')
}

Invoke-Safely -Check 'start OnDemand' -Body {
    $service = New-Object -ComObject 'Schedule.Service'
    $service.Connect()
    $task = $service.GetFolder('\DeadLoad').GetTask('OnDemand')
    [void]$task.Run($null)
    Add-Check -Check 'standard user can start \DeadLoad\OnDemand' -Pass $true -Actual 'Run accepted'
}

Invoke-Safely -Check 'disable OnDemand' -Body {
    # Merged inside cmd: with ErrorActionPreference Stop, Windows PowerShell 5.1 turns a native
    # command's stderr line into a terminating error, and access denied is the expected answer.
    $output = & cmd.exe /d /c 'schtasks.exe /Change /TN \DeadLoad\OnDemand /DISABLE 2>&1'
    $exit = $LASTEXITCODE
    Add-Check -Check 'standard user cannot disable OnDemand' -Pass ($exit -ne 0) -Actual ('exit {0}: {1}' -f $exit, (($output | Out-String).Trim()))
}

Invoke-Safely -Check 'read last-run.json' -Body {
    $path = Join-Path $env:ProgramData 'DeadLoad\last-run.json'
    $last = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    Add-Check -Check 'standard user can read last-run.json' -Pass ($null -ne $last.Result) -Actual ('Result {0}, RunId {1}' -f $last.Result, $last.RunId)
}

$probe = Join-Path $env:ProgramData 'DeadLoad\standard-user-write-probe.txt'
try
{
    [IO.File]::WriteAllText($probe, 'x')
    Add-Check -Check 'standard user cannot write to ProgramData\DeadLoad' -Pass $false -Actual 'write succeeded'
}
catch [System.UnauthorizedAccessException]
{
    Add-Check -Check 'standard user cannot write to ProgramData\DeadLoad' -Pass $true -Actual 'access denied'
}
catch
{
    Add-Check -Check 'standard user cannot write to ProgramData\DeadLoad' -Pass $false -Actual ('unexpected: {0}' -f $_.Exception.Message)
}

Invoke-Safely -Check 'ApplySettings without elevation' -Body {
    # The window's Save elevates; started without elevation the action must change nothing.
    $before = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\DeadLoad\Tray' -ErrorAction SilentlyContinue).NotifyOnCompletion
    $json = '[{"name":"Tray\\NotifyOnCompletion","value":"1"},{"name":"General\\ReportOnly","value":"0"}]'
    $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
    $file = Join-Path $env:TEMP 'deadload-apply-standard-user.json'
    $stdout = & $powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $userAction -Action ApplySettings -Changes $encoded -OutputPath $file
    $exit = $LASTEXITCODE
    $result = ($stdout | Where-Object { $_ -like '{*' } | Select-Object -Last 1) | ConvertFrom-Json
    $after = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\DeadLoad\Tray' -ErrorAction SilentlyContinue).NotifyOnCompletion
    Add-Check -Check 'standard user cannot change settings with ApplySettings (exit 1, nothing written)' -Pass ($exit -eq 1 -and $result.Result -eq 'Failed' -and $result.Message -match 'administrator' -and $before -eq $after) -Actual ('exit {0}; {1}; NotifyOnCompletion before {2}, after {3}' -f $exit, $result.Message, $before, $after)
}

Invoke-Safely -Check 'tray self-test' -Body {
    $exe = Join-Path $InstallPath 'tray\DeadLoadTray.exe'
    $log = Join-Path (Split-Path -Parent $OutFile) 'tray-self-test.txt'
    $process = Start-Process -FilePath $exe -ArgumentList '--self-test' -Wait -PassThru -RedirectStandardOutput $log -WindowStyle Hidden
    $text = ''
    if (Test-Path -LiteralPath $log) { $text = (Get-Content -LiteralPath $log -Raw) }
    Add-Check -Check 'tray --self-test exits 0 as a standard user' -Pass ($process.ExitCode -eq 0) -Actual ('exit {0}; {1}' -f $process.ExitCode, ($text -replace '\s+', ' ').Trim())
}

$checks | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $OutFile -Encoding UTF8
