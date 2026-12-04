$script:DLEventSource = 'DeadLoad'
$script:DLRunIdPattern = '^\d{8}T\d{6}Z-[0-9a-f]{8}$'
$script:DLMachineModes = @('Maintenance', 'PressureCheck', 'OnDemand')

function Write-DLEvent
{
    <#
        .SYNOPSIS
            Writes one Application log event (ARCHITECTURE section 10). Without a registered
            source (the installer registers it) the event goes to the run log only.
    #>
    param
    (
        [hashtable]$Run,
        [Parameter(Mandatory)] [int]$Id,
        [ValidateSet('Information', 'Warning', 'Error')] [string]$Level = 'Information',
        [Parameter(Mandatory)] [string]$Message
    )

    if ($Run)
    {
        $Run.Events.Add([pscustomobject]@{ Id = $Id; Level = $Level; Message = $Message })
        Write-DLLog -Run $Run -Message ('EVENT {0} {1} {2}' -f $Id, $Level, $Message)
        if ($Run.ContainsKey('NoEventLog') -and $Run.NoEventLog) { return }
    }

    if (-not (Test-DLEventSource)) { return }
    try
    {
        $type = [System.Diagnostics.EventLogEntryType]::$Level
        # The event log caps a message at about 31,000 characters.
        if ($Message.Length -gt 30000) { $Message = $Message.Substring(0, 30000) }
        [System.Diagnostics.EventLog]::WriteEntry($script:DLEventSource, $Message, $type, $Id)
    }
    catch
    {
        Write-Verbose ('Event {0} not written: {1}' -f $Id, $_.Exception.Message)
    }
}

function Test-DLEventSource
{
    [OutputType([bool])]
    param ()

    if ($null -ne $script:DLEventSourceExists) { return $script:DLEventSourceExists }
    $exists = $false
    try { $exists = [System.Diagnostics.EventLog]::SourceExists($script:DLEventSource) } catch { $exists = $false }
    $script:DLEventSourceExists = $exists
    return $exists
}

function New-DLCategoryStat
{
    param ([string]$Id, [bool]$Enabled)

    return [ordered]@{
        Id = $Id; Enabled = $Enabled; Groups = 0; ScannedCount = 0; ScannedBytes = [int64]0
        ProtectedCount = 0; CandidateCount = 0; CandidateBytes = [int64]0; ActedCount = 0
        FreedBytes = [int64]0; SkippedCount = 0; FailedCount = 0
    }
}

function New-DLRunSummary
{
    <#
        .SYNOPSIS
            The run summary (NFR-3: the only object on the output stream), shaped as
            last-run.json (ARCHITECTURE section 10).
    #>
    param
    (
        [Parameter(Mandatory)] [hashtable]$Run,
        [string]$Result,
        [string]$Reason,
        [pscustomobject]$Volume
    )

    $end = Get-DLUtcNow
    # Generic lists go through ToArray(): @() over an empty List[object] throws "Argument types
    # do not match" in some PowerShell builds.
    $trace = @()
    if ($Run.ContainsKey('Trace') -and $Run.Trace) { $trace = @($Run.Trace | ForEach-Object { $_ }) }
    $summary = [pscustomobject][ordered]@{
        PSTypeName      = 'DeadLoad.RunSummary'
        SchemaVersion   = 1
        Product         = 'DeadLoad'
        Version         = $script:DLVersion
        RunId           = $Run.RunId
        Computer        = $env:COMPUTERNAME
        Mode            = $Run.Mode
        StartTime       = $Run.StartTime.ToString('o')
        EndTime         = $end.ToString('o')
        DurationSeconds = [math]::Round(($end - $Run.StartTime).TotalSeconds, 1)
        ReportOnly      = [bool]$Run.ReportOnly
        WhatIf          = [bool]$Run.WhatIf
        Result          = $Result
        Reason          = $Reason
        Volume          = $Volume
        Budget          = [pscustomobject]$Run.Budget
        Totals          = [pscustomobject]$Run.Totals
        Categories      = @($Run.Categories.Values | ForEach-Object { [pscustomobject]$_ })
        Skips           = $Run.Skips.ToArray()
        Failures        = $Run.Failures.ToArray()
        Configuration   = $trace
        Profiles        = @($Run.Aliases | ForEach-Object { [pscustomobject]@{ Alias = $_.Alias; Sid = $_.Sid } })
        # A run that did not get the run lock logs nothing to the shared log file.
        LogPath         = $(if ($Run.LockHeld) { $Run.LogPath } else { $null })
    }
    return $summary
}

function ConvertTo-DLJson
{
    # Windows PowerShell 5.1 serializes dates as \/Date()\/; summaries hold ISO strings only.
    param ([Parameter(Mandatory)] [object]$InputObject)

    $copy = $InputObject | Select-Object -Property * -ExcludeProperty PSTypeName
    return ($copy | ConvertTo-Json -Depth 8)
}

function Get-DLReportName
{
    # ENG-05: last-run.json keeps the latest machine run (unchanged contract) and
    # last-<mode>.json the latest run of each mode, so the daily PressureCheck no longer hides
    # the weekly Maintenance result. A user's own run reports beside, never over, the
    # machine's files.
    [OutputType([string[]])]
    param ([Parameter(Mandatory)] [string]$Mode)

    if ($Mode -eq 'User') { return , @('last-user-action.json') }
    return , @('last-run.json', ('last-{0}.json' -f $Mode.ToLowerInvariant()))
}

function Write-DLReportText
{
    # Write-then-rename so a reader never sees half a file.
    param ([Parameter(Mandatory)] [string]$Path, [Parameter(Mandatory)] [string]$Text)

    $temporary = $Path + '.tmp'
    [System.IO.File]::WriteAllText($temporary, $Text, (New-Object System.Text.UTF8Encoding($false)))
    # [NullString]: PowerShell turns $null into '' for a string argument, which Replace rejects.
    if ([System.IO.File]::Exists($Path)) { [System.IO.File]::Replace($temporary, $Path, [NullString]::Value) }
    else { [System.IO.File]::Move($temporary, $Path) }
}

function Save-DLRunReport
{
    <#
        .SYNOPSIS
            Writes runs\<runId>.json, then last-run.json and last-<mode>.json (a User run:
            last-user-action.json) under the data root, appends log lines not streamed yet,
            and prunes this product's own logs and run files older than LogRetentionDays.
            A run that did not get the run lock writes runs\<runId>.json only: every other
            file belongs to the run that holds it.
    #>
    param ([hashtable]$Run, [pscustomobject]$Summary)

    try
    {
        $runs = Join-Path $Run.DataRoot 'runs'
        foreach ($directory in $Run.DataRoot, $runs)
        {
            if (-not [System.IO.Directory]::Exists($directory)) { [void][System.IO.Directory]::CreateDirectory($directory) }
        }
        $json = ConvertTo-DLJson -InputObject $Summary
        $encoding = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText((Join-Path $runs ('{0}.json' -f $Run.RunId)), $json, $encoding)
        if (-not $Run.LockHeld) { return }

        foreach ($name in (Get-DLReportName -Mode $Run.Mode)) { Write-DLReportText -Path (Join-Path $Run.DataRoot $name) -Text $json }
        $logs = Split-Path -Path $Run.LogPath -Parent
        if ($Run.LogLines.Count -gt 0)
        {
            if (-not [System.IO.Directory]::Exists($logs)) { [void][System.IO.Directory]::CreateDirectory($logs) }
            [System.IO.File]::AppendAllLines($Run.LogPath, [string[]]$Run.LogLines, $encoding)
            $Run.LogLines.Clear()
        }

        $days = [int]$Run.Config.General.LogRetentionDays
        if ($days -gt 0)
        {
            $cutoff = (Get-DLUtcNow).AddDays(-$days)
            foreach ($pair in @(@($runs, '*.json'), @($logs, 'deadload-*.log')))
            {
                if (-not [System.IO.Directory]::Exists($pair[0])) { continue }
                foreach ($old in @((New-Object System.IO.DirectoryInfo $pair[0]).GetFiles($pair[1])))
                {
                    if ($old.LastWriteTimeUtc -lt $cutoff -and -not (Test-DLReparsePoint -Item $old)) { $old.Delete() }
                }
            }
        }
    }
    catch
    {
        Write-Warning ('DeadLoad report not saved: {0}' -f $_.Exception.Message)
    }
}

function Start-DLRunMarker
{
    <#
        .SYNOPSIS
            ENG-03: runs\<runId>.started exists only while a run is in progress. One left
            behind means the run never reached its report (task time limit, restart, crash);
            the next run reports it (Register-DLInterruptedRun).
    #>
    param ([Parameter(Mandatory)] [hashtable]$Run)

    try
    {
        $runs = Join-Path $Run.DataRoot 'runs'
        if (-not [System.IO.Directory]::Exists($runs)) { [void][System.IO.Directory]::CreateDirectory($runs) }
        $marker = [pscustomobject][ordered]@{
            SchemaVersion = 1
            Product       = 'DeadLoad'
            Version       = $script:DLVersion
            RunId         = $Run.RunId
            Mode          = $Run.Mode
            StartTime     = $Run.StartTime.ToString('o')
            ProcessId     = $PID
            ReportOnly    = [bool]$Run.ReportOnly
            WhatIf        = [bool]$Run.WhatIf
            LogPath       = $Run.LogPath
        }
        $path = Join-Path $runs ('{0}.started' -f $Run.RunId)
        [System.IO.File]::WriteAllText($path, ($marker | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
        $Run.MarkerPath = $path
    }
    catch
    {
        Write-DLLog -Run $Run -Message ('Run marker not written; if this run is stopped, the next run cannot report it: {0}' -f $_.Exception.Message)
    }
}

function Complete-DLRunMarker
{
    # Called after the report is saved, so a run killed while saving is still reported.
    param ([Parameter(Mandatory)] [hashtable]$Run)

    if (-not $Run.MarkerPath) { return }
    try { [System.IO.File]::Delete($Run.MarkerPath) }
    catch { Write-Warning ('DeadLoad run marker not removed: {0}' -f $_.Exception.Message) }
    $Run.MarkerPath = $null
}

function New-DLInterruptedSummary
{
    # The shape of New-DLRunSummary (ARCHITECTURE section 10), so readers parse one format.
    # EndTime, the duration and the counters are empty: the run never reached its end.
    param ([hashtable]$Run, [string]$RunId, [object]$Marker, [string]$StartTime)

    return [pscustomobject][ordered]@{
        SchemaVersion   = 1
        Product         = 'DeadLoad'
        Version         = [string]$Marker.Version
        RunId           = $RunId
        Computer        = $env:COMPUTERNAME
        Mode            = [string]$Marker.Mode
        StartTime       = $StartTime
        EndTime         = $null
        DurationSeconds = $null
        ReportOnly      = [bool]$Marker.ReportOnly
        WhatIf          = [bool]$Marker.WhatIf
        Result          = 'Failed'
        Reason          = ('Run did not finish; reported by run {0}' -f $Run.RunId)
        Volume          = $null
        Budget          = $null
        Totals          = $null
        Categories      = @()
        Skips           = @()
        Failures        = @()
        Configuration   = @()
        Profiles        = @()
        LogPath         = [string]$Marker.LogPath
    }
}

function Register-DLInterruptedRun
{
    <#
        .SYNOPSIS
            ENG-03: every runs\*.started marker but this run's belongs to a run that never
            finished; the run lock rules out one still in progress. Each raises Error event
            3004 and gets a Failed record ("Run did not finish") in runs\<runId>.json and, for
            a machine mode, in last-<mode>.json, so that mode stops showing an older result.
            The marker is then removed: each interruption is reported once.
    #>
    param ([Parameter(Mandatory)] [hashtable]$Run)

    $runs = Join-Path $Run.DataRoot 'runs'
    if (-not [System.IO.Directory]::Exists($runs)) { return }
    $own = '{0}.started' -f $Run.RunId
    foreach ($file in @((New-Object System.IO.DirectoryInfo $runs).GetFiles('*.started')))
    {
        if ($file.Name -eq $own -or (Test-DLReparsePoint -Item $file)) { continue }
        $marker = $null
        try { $marker = [System.IO.File]::ReadAllText($file.FullName) | ConvertFrom-Json } catch { $marker = $null }
        $runId = [System.IO.Path]::GetFileNameWithoutExtension($file.Name)
        $mode = [string]$marker.Mode
        # PowerShell 7's ConvertFrom-Json turns ISO 8601 text into a DateTime; 5.1 keeps text.
        $started = $marker.StartTime
        if ($started -is [datetime]) { $started = $started.ToUniversalTime().ToString('o') }
        $started = [string]$started
        if (-not $started) { $started = $file.CreationTimeUtc.ToString('o') }
        Write-DLEvent -Run $Run -Id 3004 -Level Error -Message ('Previous run did not finish: run {0}, mode {1}, started {2}, process {3}. It stopped before writing its report (task time limit, restart or crash); its log up to that point: {4}' -f $runId, $mode, $started, $marker.ProcessId, $marker.LogPath)
        try
        {
            # Names come from files in the protected data root, but only the engine's own
            # forms become file names.
            if ($runId -match $script:DLRunIdPattern)
            {
                $json = ConvertTo-DLJson -InputObject (New-DLInterruptedSummary -Run $Run -RunId $runId -Marker $marker -StartTime $started)
                $record = Join-Path $runs ('{0}.json' -f $runId)
                if (-not [System.IO.File]::Exists($record)) { [System.IO.File]::WriteAllText($record, $json, (New-Object System.Text.UTF8Encoding($false))) }
                if ($script:DLMachineModes -contains $mode) { Write-DLReportText -Path (Join-Path $Run.DataRoot ('last-{0}.json' -f $mode.ToLowerInvariant())) -Text $json }
            }
            $file.Delete()
        }
        catch
        {
            Write-DLLog -Run $Run -Message ('Record of the unfinished run {0} not written; it is reported again next run: {1}' -f $runId, $_.Exception.Message)
        }
    }
}

function Test-DLIntegrity
{
    <#
        .SYNOPSIS
            SR-7 / D14: when the module manifest is signed, every data file must carry a
            signature from the same certificate and an intact hash. Returns $null when the
            check passes (or the build is unsigned), else the reason.
    #>
    param
    (
        [Parameter(Mandatory)] [string]$ModuleRoot
    )

    $manifest = Get-AuthenticodeSignature -FilePath (Join-Path $ModuleRoot 'DeadLoad.psd1')
    if ($manifest.Status -eq 'NotSigned' -or -not $manifest.SignerCertificate) { return $null }
    if ($manifest.Status -eq 'HashMismatch') { return 'module manifest hash mismatch' }

    foreach ($file in @(Get-ChildItem -LiteralPath (Join-Path $ModuleRoot 'Data') -Filter '*.psd1'))
    {
        $signature = Get-AuthenticodeSignature -FilePath $file.FullName
        if (-not $signature.SignerCertificate) { return ('{0} is not signed' -f $file.Name) }
        if ($signature.Status -eq 'HashMismatch') { return ('{0} was modified after signing' -f $file.Name) }
        if ($signature.SignerCertificate.Thumbprint -ne $manifest.SignerCertificate.Thumbprint) { return ('{0} has a different signer' -f $file.Name) }
        # Same signer, intact hash: accept the same trust status as the manifest itself.
        if ($signature.Status -ne 'Valid' -and $signature.Status -ne $manifest.Status) { return ('{0} signature status {1}' -f $file.Name, $signature.Status) }
    }
    return $null
}
