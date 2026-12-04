function Get-DLGuardState
{
    <#
        .SYNOPSIS
            SR-2: owner SIDs of running guarded processes, plus the names of every running
            process (for machine categories guarded by any owner). Cached for 30 seconds;
            -Refresh forces a new read before a group is acted on.
    #>
    param
    (
        [Parameter(Mandatory)] [hashtable]$Run,
        [switch]$Refresh
    )

    $now = Get-DLUtcNow
    if (-not $Refresh -and $Run.ContainsKey('Guard') -and $Run.Guard -and ($now - $Run.Guard.ReadAt).TotalSeconds -lt 30) { return $Run.Guard }

    $guarded = ConvertTo-DLArray -Value $Run.Config.GuardedProcesses
    $sids = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $names = New-Object 'System.Collections.Generic.List[string]'
    foreach ($process in @(Get-DLProcessOwner -OwnerOf $guarded))
    {
        $names.Add([string]$process.Name)
        foreach ($pattern in $guarded)
        {
            if ([string]$process.Name -like $pattern)
            {
                if ($process.Sid) { [void]$sids.Add([string]$process.Sid) }
                break
            }
        }
    }
    $Run.Guard = [pscustomobject]@{ ReadAt = $now; Sids = (ConvertTo-DLArray -Value $sids); Names = $names.ToArray() }
    return $Run.Guard
}

function Test-DLAnyOwnerGuard
{
    # Machine categories (installer extracts) wait while any installer-type process runs.
    [OutputType([bool])]
    param ([pscustomobject]$Guard, [string[]]$Pattern)

    foreach ($name in $Guard.Names)
    {
        foreach ($p in $Pattern)
        {
            if ($name -like $p) { return $true }
        }
    }
    return $false
}

function ConvertFrom-DLTextByte
{
    # Text and its encoding, so a rewrite keeps Revit.ini in the encoding Revit wrote.
    param ([byte[]]$Bytes)

    $encoding = New-Object System.Text.UTF8Encoding($false)
    $offset = 0
    if ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0xFF -and $Bytes[1] -eq 0xFE) { $encoding = New-Object System.Text.UnicodeEncoding($false, $true); $offset = 2 }
    elseif ($Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF) { $encoding = New-Object System.Text.UTF8Encoding($true); $offset = 3 }
    return [pscustomobject]@{ Text = $encoding.GetString($Bytes, $offset, $Bytes.Length - $offset); Encoding = $encoding }
}

function Set-DLIniMinimum
{
    <#
        .SYNOPSIS
            Returns the ini text with each named key of a section raised to at least its
            minimum (added when missing; never lowered). Changed is false when nothing moved.
    #>
    param ([string]$Text, [string]$Section, [hashtable]$Minimum)

    $newline = "`r`n"
    $lines = New-Object 'System.Collections.Generic.List[string]'
    foreach ($line in ($Text -split "`r?`n")) { $lines.Add($line) }
    if ($lines.Count -gt 0 -and $lines[$lines.Count - 1] -eq '') { $lines.RemoveAt($lines.Count - 1) }

    $start = -1
    $end = $lines.Count
    for ($i = 0; $i -lt $lines.Count; $i++)
    {
        if ($lines[$i] -match '^\s*\[(.+)\]\s*$')
        {
            if ($start -ge 0) { $end = $i; break }
            if ($Matches[1] -eq $Section) { $start = $i }
        }
    }
    if ($start -lt 0)
    {
        $lines.Add(('[{0}]' -f $Section))
        $start = $lines.Count - 1
        $end = $lines.Count
    }

    $changed = $false
    foreach ($key in @($Minimum.Keys | Sort-Object))
    {
        $found = $false
        for ($i = $start + 1; $i -lt $end; $i++)
        {
            if ($lines[$i] -match ('^\s*{0}\s*=\s*(.*)$' -f [regex]::Escape($key)))
            {
                $found = $true
                $current = 0
                if (-not [int]::TryParse($Matches[1].Trim(), [ref]$current) -or $current -lt [int]$Minimum[$key])
                {
                    $lines[$i] = '{0}={1}' -f $key, $Minimum[$key]
                    $changed = $true
                }
                break
            }
        }
        if (-not $found)
        {
            $lines.Insert($end, ('{0}={1}' -f $key, $Minimum[$key]))
            $end++
            $changed = $true
        }
    }
    return [pscustomobject]@{ Text = (($lines -join $newline) + $newline); Changed = $changed }
}

function Update-DLRevitIni
{
    <#
        .SYNOPSIS
            Raises the shelf minimums in one Revit.ini through handles under the held chain
            (ENG-01): read by handle, the new text written to a new temp file beside it, then
            renamed over Revit.ini. The rename replaces the name only, so a link planted there
            is replaced, never written through.
    #>
    param
    (
        [hashtable]$Run,
        [pscustomobject]$Group,
        [string]$Path,
        [hashtable]$Minimum,
        [string]$Category,
        [object]$Stat
    )

    $detail = 'capacity>={0} life>={1}' -f $Minimum.JournalShelfCapacity, $Minimum.JournalShelfLife
    $planOnly = ($Run.ReportOnly -or $Run.WhatIf)
    # Acting needs the file to ourselves (Revit rewrites it on exit); planning only reads.
    $share = [DeadLoad.Native.SafeTree]::ShareNone
    if ($planOnly) { $share = [DeadLoad.Native.SafeTree]::ShareRead }
    $tree = $null
    $original = $null
    $work = $null
    $replaced = $false
    try
    {
        $tree = New-DLSafeTree -Root $Group.Path -Anchor $Group.Anchor
        $original = [DeadLoad.Native.SafeTree]::Stream($tree.OpenFile($Path, [DeadLoad.Native.SafeTree]::AccessRead, $share), $false)
        # SYSTEM writes this content back where the user reads it: one name only, so it cannot
        # be a hard link to a file the user may not read.
        if ([DeadLoad.Native.SafeTree]::Query($original.SafeFileHandle).Links -ne 1)
        {
            Add-DLSkip -Run $Run -Path $Path -Category $Category -Reason 'Changed' -Detail 'more than one name'
            return
        }
        $buffer = New-Object System.IO.MemoryStream
        $original.CopyTo($buffer)
        $content = ConvertFrom-DLTextByte -Bytes $buffer.ToArray()
        $updated = Set-DLIniMinimum -Text $content.Text -Section 'Backups' -Minimum $Minimum
        if (-not $updated.Changed) { return }
        $Stat.CandidateCount++
        if ($planOnly)
        {
            Write-DLDecision -Run $Run -Category $Category -Decision 'WouldAct' -Rule 'ShelfMinimum' -Path $Path -Detail $detail
            return
        }

        $temporary = $Path + '.deadload.tmp'
        Remove-DLStaleTemporary -Tree $tree -Path $temporary
        $work = [DeadLoad.Native.SafeTree]::Stream($tree.CreateFile($temporary), $true)
        [byte[]]$bytes = @($content.Encoding.GetPreamble()) + @($content.Encoding.GetBytes($updated.Text))
        $work.Write($bytes, 0, $bytes.Length)
        $work.Flush($true)
        [DeadLoad.Native.SafeTree]::CopyMetadata($original.SafeFileHandle, $work.SafeFileHandle)
        # A rename cannot replace a file that is open, our own handle included.
        $original.Dispose()
        $original = $null
        $tree.Rename($work.SafeFileHandle, $Path, $true)
        $replaced = $true
        $Stat.ActedCount++
        Write-DLDecision -Run $Run -Category $Category -Decision 'Acted' -Rule 'ShelfMinimum' -Path $Path -Detail $detail
    }
    catch
    {
        $reason = Get-DLSafeReason -ErrorRecord $_
        if ($reason) { Add-DLSkip -Run $Run -Path $Path -Category $Category -Reason $reason }
        else { Add-DLFailure -Run $Run -Path $Path -Category $Category -Message $_.Exception.Message }
    }
    finally
    {
        if ($work)
        {
            if (-not $replaced)
            {
                try { [DeadLoad.Native.SafeTree]::Delete($work.SafeFileHandle) }
                catch { Write-Verbose ('Temporary Revit.ini not removed: {0}' -f $_.Exception.Message) }
            }
            $work.Dispose()
        }
        if ($original) { $original.Dispose() }
        if ($tree) { $tree.Dispose() }
    }
}

function Invoke-DLRevitIniShelf
{
    <#
        .SYNOPSIS
            FR-10 (category revit.ini.journalshelf): raises [Backups] JournalShelfCapacity and
            JournalShelfLife in each profile's Revit.ini so Revit does not prune journals
            DeadLoad is told to keep. Skipped while the profile's owner runs a guarded
            process (Revit rewrites the file on exit).
    #>
    param
    (
        [hashtable]$Run,
        [hashtable]$Entry,
        [object[]]$Profiles
    )

    $definition = $Entry.Definition
    $settings = $Entry.Settings
    $id = $definition.Id
    $stat = $Run.Categories[$id]
    $minimum = @{ JournalShelfCapacity = [int]$settings.ShelfCapacity; JournalShelfLife = [int]$settings.ShelfLifeDays }

    foreach ($userProfile in $Profiles)
    {
        $tokens = Get-DLTokenMap -UserProfile $userProfile
        $guard = Get-DLGuardState -Run $Run -Refresh
        foreach ($template in $definition.Roots)
        {
            foreach ($group in @(Resolve-DLRoot -Template $template -Tokens $tokens -Run $Run -Category $id))
            {
                $stat.Groups++
                $ini = New-Object System.IO.FileInfo (Join-Path $group.Path 'Revit.ini')
                if (-not $ini.Exists) { continue }
                $stat.ScannedCount++
                if (Test-DLReparsePoint -Item $ini) { Add-DLSkip -Run $Run -Path $ini.FullName -Category $id -Reason 'Reparse'; continue }
                if ($guard.Sids -contains $userProfile.Sid) { Add-DLSkip -Run $Run -Path $ini.FullName -Category $id -Reason 'Process'; continue }
                # Path checks name the reason in the log; Update-DLRevitIni acts by handle.
                Invoke-DLActHook -Stage 'RevitIni' -Path $ini.FullName
                Update-DLRevitIni -Run $Run -Group $group -Path $ini.FullName -Minimum $minimum -Category $id -Stat $stat
            }
        }
    }
}
