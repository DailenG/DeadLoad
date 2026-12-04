function New-DLRunContext
{
    <#
        .SYNOPSIS
            The state of one run: configuration, clock, budgets, counters, skips, failures,
            decision log, and the profile alias map used to keep user names out of reports.
            LogLines holds log lines only until Open-DLRunLog streams them to the log file.
    #>
    param
    (
        [Parameter(Mandatory)] [hashtable]$Configuration,
        [Parameter(Mandatory)] [string]$Mode,
        [Parameter(Mandatory)] [string]$DataRoot,
        [bool]$ReportOnly,
        [bool]$WhatIf
    )

    $now = Get-DLUtcNow
    $runId = '{0}-{1}' -f $now.ToString('yyyyMMddTHHmmssZ'), ([guid]::NewGuid().ToString('N').Substring(0, 8))
    $logDirectory = Join-Path $DataRoot 'logs'

    return @{
        RunId          = $runId
        Mode           = $Mode
        Config         = $Configuration
        DataRoot       = $DataRoot
        LogPath        = (Join-Path $logDirectory ('deadload-{0}.log' -f $now.ToString('yyyyMMdd')))
        LogLines       = (New-Object 'System.Collections.Generic.List[string]')
        StartTime      = $now
        Deadline       = $now.AddMinutes([double]$Configuration.General.TimeBudgetMinutes)
        ReportOnly     = $ReportOnly
        WhatIf         = $WhatIf
        Skips          = (New-Object 'System.Collections.Generic.List[object]')
        SkipCounts     = @{}
        Failures       = (New-Object 'System.Collections.Generic.List[object]')
        Events         = (New-Object 'System.Collections.Generic.List[object]')
        Aliases        = (New-Object 'System.Collections.Generic.List[object]')
        Categories     = [ordered]@{}
        Budget         = @{ TimeExhausted = $false; BytesExhausted = $false; ItemsExhausted = $false }
        ActedCount     = 0
        ActedBytes     = [int64]0
        Totals         = [ordered]@{
            ScannedCount = 0; ScannedBytes = [int64]0; ProtectedCount = 0; CandidateCount = 0
            CandidateBytes = [int64]0; DeletedCount = 0; CompressedCount = 0; CopiedCount = 0
            MovedCount = 0; FreedBytes = [int64]0; SkippedCount = 0; FailedCount = 0
        }
        AccessFallbackLogged = $false
    }
}

function Register-DLProfileAlias
{
    # P1, P2, ... in ProfileList order; reports and logs show the alias, never the folder.
    param ([hashtable]$Run, [pscustomobject]$UserProfile)

    foreach ($entry in $Run.Aliases)
    {
        if ($entry.Sid -eq $UserProfile.Sid) { return $entry.Alias }
    }
    $alias = 'P{0}' -f ($Run.Aliases.Count + 1)
    $Run.Aliases.Add([pscustomobject]@{ Alias = $alias; Sid = $UserProfile.Sid; Path = (ConvertTo-DLFullPath -Path $UserProfile.Path) })
    return $alias
}

function ConvertTo-DLReportPath
{
    # Replaces a profile folder prefix with {P<n>} so a report path carries no user name.
    param ([hashtable]$Run, [string]$Path)

    if (-not $Path) { return $Path }
    foreach ($entry in $Run.Aliases)
    {
        if (Test-DLPathUnder -Path $Path -Parent $entry.Path)
        {
            return ('{' + $entry.Alias + '}') + (ConvertTo-DLFullPath -Path $Path).Substring($entry.Path.Length)
        }
    }
    return $Path
}

function Write-DLLog
{
    param ([hashtable]$Run, [string]$Message)

    $line = '{0} {1}' -f (Get-DLUtcNow).ToString('yyyy-MM-ddTHH:mm:ss.fffZ'), $Message
    if ($Run.LogWriter)
    {
        try { $Run.LogWriter.WriteLine($line) }
        catch
        {
            # A full or failing disk must not end the run: keep the lines for Save-DLRunReport.
            Close-DLRunLog -Run $Run
            $Run.LogLines.Add($line)
        }
    }
    else { $Run.LogLines.Add($line) }
    Write-Verbose $Message
}

function Open-DLRunLog
{
    <#
        .SYNOPSIS
            ENG-03: streams the run log to its file from here on, so a run killed by the task
            time limit, a restart or a crash leaves every line it wrote. Lines logged before
            this call are written first. Without a writable log folder the lines stay in
            memory and Save-DLRunReport appends them at the end, as before.
    #>
    param ([hashtable]$Run)

    try
    {
        $directory = Split-Path -Path $Run.LogPath -Parent
        if (-not [System.IO.Directory]::Exists($directory)) { [void][System.IO.Directory]::CreateDirectory($directory) }
        # The run lock makes this run the only writer of its data root's log; readers may
        # open the file while the run is in progress.
        $stream = New-Object System.IO.FileStream($Run.LogPath, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
        $writer = New-Object System.IO.StreamWriter($stream, (New-Object System.Text.UTF8Encoding($false)))
        # Flushed per line: the cost is one write call per line, small next to the PowerShell
        # work behind each line, and a killed run loses nothing it logged.
        $writer.AutoFlush = $true
        foreach ($line in $Run.LogLines) { $writer.WriteLine($line) }
        $Run.LogLines.Clear()
        $Run.LogWriter = $writer
    }
    catch
    {
        Write-Verbose ('Run log not streamed; written at the end instead: {0}' -f $_.Exception.Message)
    }
}

function Close-DLRunLog
{
    param ([hashtable]$Run)

    if (-not $Run.LogWriter) { return }
    $writer = $Run.LogWriter
    $Run.LogWriter = $null
    try { $writer.Dispose() } catch { Write-Verbose ('Run log not closed cleanly: {0}' -f $_.Exception.Message) }
}

function Write-DLDecision
{
    <#
        .SYNOPSIS
            FR-7: one line per item decision, naming the rule that caused it.
    #>
    param
    (
        [hashtable]$Run,
        [string]$Category,
        [string]$Decision,
        [string]$Rule,
        [string]$Path,
        [string]$Detail
    )

    $message = 'DECISION {0} {1} rule={2} path={3}' -f $Category, $Decision, $Rule, (ConvertTo-DLReportPath -Run $Run -Path $Path)
    if ($Detail) { $message += ' ' + $Detail }
    Write-DLLog -Run $Run -Message $message
}

function Add-DLSkip
{
    param ([hashtable]$Run, [string]$Path, [string]$Category, [string]$Reason, [string]$Detail)

    $Run.Totals.SkippedCount++
    if (-not $Run.SkipCounts.ContainsKey($Reason)) { $Run.SkipCounts[$Reason] = 0 }
    $Run.SkipCounts[$Reason]++
    if ($Run.Categories.Contains($Category)) { $Run.Categories[$Category].SkippedCount++ }
    $reportPath = ConvertTo-DLReportPath -Run $Run -Path $Path
    if ($Run.Skips.Count -lt 200)
    {
        $Run.Skips.Add([pscustomobject][ordered]@{ Path = $reportPath; Category = $Category; Reason = $Reason; Detail = $Detail })
    }
    Write-DLLog -Run $Run -Message ('SKIP {0} reason={1} path={2} {3}' -f $Category, $Reason, $reportPath, $Detail)
}

function Add-DLFailure
{
    param ([hashtable]$Run, [string]$Path, [string]$Category, [string]$Message)

    $Run.Totals.FailedCount++
    if ($Run.Categories.Contains($Category)) { $Run.Categories[$Category].FailedCount++ }
    $reportPath = ConvertTo-DLReportPath -Run $Run -Path $Path
    if ($Run.Failures.Count -lt 200)
    {
        $Run.Failures.Add([pscustomobject][ordered]@{ Path = $reportPath; Category = $Category; Message = $Message })
    }
    Write-DLLog -Run $Run -Message ('FAIL {0} path={1} {2}' -f $Category, $reportPath, $Message)
}

function Test-DLBudget
{
    <#
        .SYNOPSIS
            SR-4: true while the run may act on another item of NextBytes; sets the flag of
            the budget that stops it. Checked between items, never mid-item.
    #>
    [OutputType([bool])]
    param ([hashtable]$Run, [int64]$NextBytes = 0)

    $general = $Run.Config.General
    if ((Get-DLUtcNow) -ge $Run.Deadline)
    {
        $Run.Budget.TimeExhausted = $true
        return $false
    }
    if ([int]$general.MaxItemsPerRun -gt 0 -and $Run.ActedCount -ge [int]$general.MaxItemsPerRun)
    {
        $Run.Budget.ItemsExhausted = $true
        return $false
    }
    if ([int64]$general.MaxDeleteMBPerRun -gt 0 -and ($Run.ActedBytes + $NextBytes) -gt ([int64]$general.MaxDeleteMBPerRun * 1MB))
    {
        $Run.Budget.BytesExhausted = $true
        return $false
    }
    return $true
}

function Test-DLBudgetExhausted
{
    [OutputType([bool])]
    param ([hashtable]$Run)
    return ($Run.Budget.TimeExhausted -or $Run.Budget.BytesExhausted -or $Run.Budget.ItemsExhausted)
}

function Test-DLTimeLeft
{
    <#
        .SYNOPSIS
            SR-4 while scanning: true while the time budget lasts. The first call after the
            deadline sets the time flag and logs one line, so a long scan stops cleanly and
            the run ends Partial. From then on Test-DLBudget refuses every action, so a scan
            cut short is never acted on.
    #>
    [OutputType([bool])]
    param ([hashtable]$Run, [string]$Category, [string]$Path)

    if ($Run.Budget.TimeExhausted) { return $false }
    if ((Get-DLUtcNow) -lt $Run.Deadline) { return $true }
    $Run.Budget.TimeExhausted = $true
    $where = $Category
    if ($Path) { $where = '{0} at {1}' -f $Category, (ConvertTo-DLReportPath -Run $Run -Path $Path) }
    Write-DLLog -Run $Run -Message ('Time budget reached while scanning {0}; the scan stops, nothing more is acted on, and the run ends Partial.' -f $where)
    return $false
}

function Get-DLRunLockName
{
    <#
        .SYNOPSIS
            ENG-09: the run lock of a mode and data root. Machine modes share
            Global\DeadLoad.Engine; a User run takes Global\DeadLoad.User.<SID>, so users never
            block each other or the machine runs (ARCHITECTURE section 10). Global, so a
            user's second session shares the user's lock. A run on any other data root (the
            test seam) gets a suffix from that path: a test never meets a real run's lock.
    #>
    [OutputType([string])]
    param ([Parameter(Mandatory)] [string]$Mode, [Parameter(Mandatory)] [string]$DataRoot)

    if ($Mode -eq 'User')
    {
        $name = 'Global\DeadLoad.User.' + [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $default = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'DeadLoad'
    }
    else
    {
        $name = 'Global\DeadLoad.Engine'
        $default = Join-Path $env:ProgramData 'DeadLoad'
    }
    $root = [System.IO.Path]::GetFullPath($DataRoot).TrimEnd('\')
    if ([string]::Equals($root, [System.IO.Path]::GetFullPath($default).TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase)) { return $name }

    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $hash = [System.BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($root.ToUpperInvariant()))) -replace '-', '' }
    finally { $sha.Dispose() }
    return ('{0}.{1}' -f $name, $hash.Substring(0, 16).ToLowerInvariant())
}

function Get-DLRunLockOwner
{
    # The owner SID of the lock object: only SYSTEM, Administrators or the caller can be the
    # owner of a lock a DeadLoad run created.
    [OutputType([string])]
    param ([Parameter(Mandatory)] [System.Threading.Mutex]$Mutex)

    if ($PSVersionTable.PSEdition -eq 'Core') { $security = [System.Threading.ThreadingAclExtensions]::GetAccessControl($Mutex) }
    else { $security = $Mutex.GetAccessControl() }
    return $security.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
}

function Enter-DLRunLock
{
    <#
        .SYNOPSIS
            ENG-09: takes the run lock without waiting.

        .DESCRIPTION
            Acquired: the caller holds the lock until Exit-DLRunLock (same thread). Not
            acquired: another run holds it. Abandoned: the previous holder was killed while
            another process had the lock open; the lock is taken all the same.

            Created with access for SYSTEM, Administrators and the caller only. Throws when
            the lock is held or cannot be opened and its owner is none of those: a standard
            user created the name first to stop every run, and a Skipped result would hide
            that, so the run fails instead.

        .OUTPUTS
            Acquired, Abandoned, Mutex (held), Name.
    #>
    param ([Parameter(Mandatory)] [string]$Name)

    $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $trusted = @('S-1-5-18', 'S-1-5-32-544', $me)
    $security = New-Object System.Security.AccessControl.MutexSecurity
    foreach ($sid in $trusted)
    {
        $identity = New-Object System.Security.Principal.SecurityIdentifier $sid
        $security.AddAccessRule((New-Object System.Security.AccessControl.MutexAccessRule($identity, [System.Security.AccessControl.MutexRights]::FullControl, [System.Security.AccessControl.AccessControlType]::Allow)))
    }

    $created = $false
    try
    {
        if ($PSVersionTable.PSEdition -eq 'Core') { $mutex = [System.Threading.MutexAcl]::Create($false, $Name, [ref]$created, $security) }
        else { $mutex = [System.Threading.Mutex]::new($false, $Name, [ref]$created, $security) }
    }
    catch
    {
        throw ('Run lock {0} exists but cannot be opened: another account created it, or this session lacks the rights for this run. {1}' -f $Name, $_.Exception.Message)
    }

    $acquired = $false
    $abandoned = $false
    try { $acquired = $mutex.WaitOne(0) }
    catch
    {
        # PowerShell wraps the exception of a method call; the abandoned case is inside.
        $inner = $_.Exception
        while ($inner -and $inner -isnot [System.Threading.AbandonedMutexException]) { $inner = $inner.InnerException }
        if (-not $inner)
        {
            $mutex.Dispose()
            throw
        }
        # The wait owns the lock even though it reports the abandonment.
        $acquired = $true
        $abandoned = $true
    }

    if (-not $acquired)
    {
        $owner = $null
        try { $owner = Get-DLRunLockOwner -Mutex $mutex } catch { $owner = $null }
        $mutex.Dispose()
        if ($trusted -notcontains $owner)
        {
            throw ('Run lock {0} is held by {1}, not by SYSTEM, Administrators or this account; DeadLoad does not run while another account blocks it.' -f $Name, $(if ($owner) { $owner } else { 'an unreadable owner' }))
        }
        $mutex = $null
    }

    return [pscustomobject]@{ Acquired = $acquired; Abandoned = $abandoned; Mutex = $mutex; Name = $Name }
}

function Exit-DLRunLock
{
    param ([System.Threading.Mutex]$Mutex)

    if (-not $Mutex) { return }
    try { $Mutex.ReleaseMutex() }
    catch { Write-Verbose ('Run lock not released: {0}' -f $_.Exception.Message) }
    finally { $Mutex.Dispose() }
}
