Add-Type -AssemblyName System.IO.Compression -ErrorAction SilentlyContinue
Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue

function Get-DLSha256
{
    param ([Parameter(Mandatory)] [System.IO.Stream]$Stream)

    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return ([System.BitConverter]::ToString($sha.ComputeHash($Stream)) -replace '-', '') }
    finally { $sha.Dispose() }
}

function Get-DLFileSha256
{
    param ([Parameter(Mandatory)] [string]$Path)

    # Read-share so a Copy/Move destination file another process holds open can still be hashed.
    $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try { return Get-DLSha256 -Stream $stream }
    finally { $stream.Dispose() }
}

function Expand-DLDestination
{
    <#
        .SYNOPSIS
            Expands a Copy/Move destination: {Computer}, {User} (profile folder name),
            {Category}, {Version}, {Root}; then appends the item's path relative to its group.
    #>
    param ([string]$Template, [pscustomobject]$Item, [string]$RelativePath)

    $user = ''
    if ($Item.Group.ProfilePath) { $user = Split-Path -Path $Item.Group.ProfilePath -Leaf }
    $version = ''
    if ($Item.Group.Version) { $version = [string]$Item.Group.Version }
    $base = $Template.Replace('{Computer}', $env:COMPUTERNAME).Replace('{User}', $user).Replace('{Category}', $Item.Category).Replace('{Version}', $version).Replace('{Root}', $Item.Group.Path)
    if ($base -match '(^|\\)\.\.(\\|$)') { return $null }
    return (Join-Path $base $RelativePath)
}

function Add-DLArchiveEntry
{
    <#
        .SYNOPSIS
            Writes one source stream into an open archive under a unique entry name and
            returns that name.
    #>
    param
    (
        [Parameter(Mandatory)] [System.IO.Compression.ZipArchive]$Archive,
        [Parameter(Mandatory)] [System.IO.Stream]$Source,
        [Parameter(Mandatory)] [string]$EntryName,
        [Parameter(Mandatory)] [datetime]$LastWriteTime
    )

    $name = $EntryName
    # A new archive is written in Create mode, which cannot be searched and has no entries yet.
    if ($Archive.Mode -ne [System.IO.Compression.ZipArchiveMode]::Create -and $Archive.GetEntry($name))
    {
        $stem = [System.IO.Path]::GetFileNameWithoutExtension($EntryName)
        $extension = [System.IO.Path]::GetExtension($EntryName)
        $name = '{0}.{1}{2}' -f $stem, (Get-DLUtcNow).ToString('yyyyMMddHHmmssfff'), $extension
    }
    $entry = $Archive.CreateEntry($name, [System.IO.Compression.CompressionLevel]::Optimal)
    $entry.LastWriteTime = $LastWriteTime
    $target = $entry.Open()
    try { $Source.CopyTo($target) } finally { $target.Dispose() }
    return $name
}

function Test-DLArchiveEntry
{
    # Rereads the written archive and compares the entry with the source by length and hash.
    [OutputType([bool])]
    param ([System.IO.Stream]$Stream, [string]$EntryName, [int64]$Length, [string]$Sha256)

    try
    {
        $Stream.Position = 0
        $zip = New-Object System.IO.Compression.ZipArchive -ArgumentList $Stream, ([System.IO.Compression.ZipArchiveMode]::Read), $true
        try
        {
            $entry = $zip.GetEntry($EntryName)
            if (-not $entry) { return $false }
            if ([int64]$entry.Length -ne $Length) { return $false }
            $content = $entry.Open()
            try { return ((Get-DLSha256 -Stream $content) -eq $Sha256) }
            finally { $content.Dispose() }
        }
        finally { $zip.Dispose() }
    }
    catch
    {
        return $false
    }
}

function Copy-DLVerifiedFile
{
    <#
        .SYNOPSIS
            Copies a file read through a handle under the held chain (ENG-01) and verifies
            length and SHA-256; an identical destination is a no-op. Returns Status (Copied,
            Identical, Skipped, Failed), Reason and a message.
    #>
    param ([object]$Tree, [pscustomobject]$Snapshot, [string]$DestinationPath)

    $source = $null
    try
    {
        $source = [DeadLoad.Native.SafeTree]::Stream($Tree.OpenFile($Snapshot.Path, [DeadLoad.Native.SafeTree]::AccessRead, [DeadLoad.Native.SafeTree]::ShareRead), $false)
        $reason = Test-DLHandleSnapshot -Handle $source.SafeFileHandle -Snapshot $Snapshot -SingleLink
        if ($reason) { return [pscustomobject]@{ Status = 'Skipped'; Reason = $reason; Message = $null } }
        $sourceHash = Get-DLSha256 -Stream $source
        if ([System.IO.File]::Exists($DestinationPath))
        {
            $existing = New-Object System.IO.FileInfo $DestinationPath
            if ($existing.Length -eq $Snapshot.Length -and (Get-DLFileSha256 -Path $DestinationPath) -eq $sourceHash)
            {
                return [pscustomobject]@{ Status = 'Identical'; Reason = $null; Message = $null }
            }
            return [pscustomobject]@{ Status = 'Failed'; Reason = $null; Message = 'a different file exists at the destination' }
        }
        $directory = Split-Path -Path $DestinationPath -Parent
        if (-not [System.IO.Directory]::Exists($directory)) { [void][System.IO.Directory]::CreateDirectory($directory) }
        $source.Position = 0
        $target = [System.IO.File]::Open($DestinationPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        try { $source.CopyTo($target) } finally { $target.Dispose() }
        [System.IO.File]::SetLastWriteTimeUtc($DestinationPath, $Snapshot.LastWriteTimeUtc)
        $copied = New-Object System.IO.FileInfo $DestinationPath
        if ($copied.Length -ne $Snapshot.Length -or (Get-DLFileSha256 -Path $DestinationPath) -ne $sourceHash)
        {
            return [pscustomobject]@{ Status = 'Failed'; Reason = $null; Message = 'verification failed after copy' }
        }
        return [pscustomobject]@{ Status = 'Copied'; Reason = $null; Message = $null }
    }
    catch
    {
        $reason = Get-DLSafeReason -ErrorRecord $_
        if ($reason) { return [pscustomobject]@{ Status = 'Skipped'; Reason = $reason; Message = $null } }
        return [pscustomobject]@{ Status = 'Failed'; Reason = $null; Message = $_.Exception.Message }
    }
    finally
    {
        if ($source) { $source.Dispose() }
    }
}

function Invoke-DLItemAction
{
    <#
        .SYNOPSIS
            Applies one action to one planned item and records the outcome. Report-only and
            -WhatIf log what would happen and change nothing.

        .OUTPUTS
            Status (Acted, Partial, Skipped, Failed, WhatIf, Budget) and FreedBytes.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Low')]
    param
    (
        [Parameter(Mandatory)] [hashtable]$Run,
        [Parameter(Mandatory)] [pscustomobject]$Item,
        [Parameter(Mandatory)] [string]$Action,
        [Parameter(Mandatory)] [hashtable]$Settings,
        [Parameter(Mandatory)] [hashtable]$Definition,
        [string]$Rule
    )

    $category = $Run.Categories[$Item.Category]
    if (-not (Test-DLBudget -Run $Run -NextBytes $Item.Length))
    {
        $Item.Outcome = 'Budget'
        return [pscustomobject]@{ Status = 'Budget'; FreedBytes = [int64]0 }
    }

    if ($Run.ReportOnly -or $Run.WhatIf)
    {
        Write-DLDecision -Run $Run -Category $Item.Category -Decision 'WouldAct' -Rule $Rule -Path $Item.Path -Detail ('action={0} bytes={1}' -f $Action, $Item.Length)
        $Item.Done = $true
        $Item.Outcome = 'WhatIf'
        return [pscustomobject]@{ Status = 'WhatIf'; FreedBytes = [int64]0 }
    }

    $result = $null
    switch ($Action)
    {
        'Delete' { $result = Invoke-DLDeleteItem -Run $Run -Item $Item }
        'Compress' { $result = Invoke-DLCompressItem -Run $Run -Item $Item -Definition $Definition }
        'Copy' { $result = Invoke-DLCopyItem -Run $Run -Item $Item -Settings $Settings -Move $false }
        'Move' { $result = Invoke-DLCopyItem -Run $Run -Item $Item -Settings $Settings -Move $true }
        default { $result = [pscustomobject]@{ Status = 'Skipped'; FreedBytes = [int64]0; Reason = 'NoAction' } }
    }

    $Item.Done = $true
    $Item.Outcome = $result.Status
    $Item.FreedBytes = [int64]$result.FreedBytes
    if ($result.PSObject.Properties['Reason']) { $Item.OutcomeReason = $result.Reason }
    if ($result.Status -in 'Acted', 'Partial')
    {
        $Run.ActedCount++
        $Run.ActedBytes += $result.FreedBytes
        $Run.Totals.FreedBytes += $result.FreedBytes
        $category.ActedCount++
        $category.FreedBytes += $result.FreedBytes
        switch ($Action)
        {
            'Delete' { $Run.Totals.DeletedCount++ }
            'Compress' { $Run.Totals.CompressedCount++ }
            'Copy' { $Run.Totals.CopiedCount++ }
            'Move' { $Run.Totals.MovedCount++ }
        }
        Write-DLDecision -Run $Run -Category $Item.Category -Decision 'Acted' -Rule $Rule -Path $Item.Path -Detail ('action={0} freed={1} status={2}' -f $Action, $result.FreedBytes, $result.Status)
    }
    return $result
}

function Invoke-DLDeleteItem
{
    param ([hashtable]$Run, [pscustomobject]$Item)

    if ($Item.Kind -eq 'File')
    {
        $outcome = Remove-DLFile -Snapshot $Item.Snapshot -GroupRoot $Item.Group.Path -Anchor $Item.Group.Anchor -Confirm:$false
        switch ($outcome.Status)
        {
            'Deleted'
            {
                $parent = Split-Path -Path $Item.Path -Parent
                [void]$Item.Group.Touched.Add($parent)
                return [pscustomobject]@{ Status = 'Acted'; FreedBytes = $outcome.Bytes }
            }
            'Skipped'
            {
                Add-DLSkip -Run $Run -Path $Item.Path -Category $Item.Category -Reason $outcome.Reason -Detail 're-check at action time'
                return [pscustomobject]@{ Status = 'Skipped'; FreedBytes = [int64]0; Reason = $outcome.Reason }
            }
            default
            {
                Add-DLFailure -Run $Run -Path $Item.Path -Category $Item.Category -Message $outcome.Reason
                return [pscustomobject]@{ Status = 'Failed'; FreedBytes = [int64]0; Reason = 'Failed' }
            }
        }
    }

    # Folder or root: every measured file, then the directories left empty, all under one
    # held chain so its folders are opened once.
    $freed = [int64]0
    $kept = 0
    $firstReason = $null
    $tree = New-DLSafeTree -Root $Item.Group.Path -Anchor $Item.Group.Anchor
    try
    {
        foreach ($snapshot in $Item.Files)
        {
            $outcome = Remove-DLFile -Snapshot $snapshot -GroupRoot $Item.Group.Path -Tree $tree -Confirm:$false
            if ($outcome.Status -eq 'Deleted') { $freed += $outcome.Bytes; continue }
            $kept++
            if ($outcome.Status -eq 'Skipped')
            {
                if (-not $firstReason) { $firstReason = $outcome.Reason }
                Add-DLSkip -Run $Run -Path $snapshot.Path -Category $Item.Category -Reason $outcome.Reason -Detail 're-check at action time'
            }
            else
            {
                if (-not $firstReason) { $firstReason = 'Failed' }
                Add-DLFailure -Run $Run -Path $snapshot.Path -Category $Item.Category -Message $outcome.Reason
            }
        }
        $directories = @($Item.Directories) + @($Item.Path)
        $isRoot = ($Item.Path -eq $Item.Group.Path)
        [void](Remove-DLEmptyDirectory -Path $directories -StopRoot $Item.Group.Path -IncludeStopRoot:$isRoot -Tree $tree -Confirm:$false)
    }
    finally
    {
        $tree.Dispose()
    }

    if ($kept -eq 0) { return [pscustomobject]@{ Status = 'Acted'; FreedBytes = $freed } }
    if ($freed -gt 0) { return [pscustomobject]@{ Status = 'Partial'; FreedBytes = $freed; Reason = $firstReason } }
    return [pscustomobject]@{ Status = 'Skipped'; FreedBytes = [int64]0; Reason = $firstReason }
}

function Invoke-DLCompressItem
{
    <#
        .SYNOPSIS
            FR-9: adds the file to the group's monthly archive and only then deletes the
            original. Freed bytes are the source size minus the archive's growth.

        .DESCRIPTION
            ENG-02: the archive is never rewritten in place. The current archive is copied to
            a temp file beside it, the entry is added there and verified (length and SHA-256)
            by rereading the temp file, the temp file atomically replaces the archive, and
            only then is the original deleted. An interrupted run leaves the old archive or the
            new one, never a truncated one, and the original is gone only once the new archive
            holds it. ENG-01: the source, the archive folder, the old archive and the temp file
            are all opened by handle under the held chain; nothing is reopened by path.
    #>
    param ([hashtable]$Run, [pscustomobject]$Item, [hashtable]$Definition)

    if ($Item.Kind -ne 'File')
    {
        Add-DLFailure -Run $Run -Path $Item.Path -Category $Item.Category -Message 'Compress applies to files only'
        return [pscustomobject]@{ Status = 'Failed'; FreedBytes = [int64]0 }
    }

    $reason = Test-DLFileUnchanged -Snapshot $Item.Snapshot -GroupRoot $Item.Group.Path
    if ($reason)
    {
        Add-DLSkip -Run $Run -Path $Item.Path -Category $Item.Category -Reason $reason -Detail 're-check before compress'
        return [pscustomobject]@{ Status = 'Skipped'; FreedBytes = [int64]0 }
    }

    $template = [string]$Definition.ArchivePath
    if (-not $template) { $template = '{Root}\Archive\{Category}-{yyyy}-{MM}.zip' }
    $month = $Item.Snapshot.LastWriteTimeUtc.ToLocalTime()
    $archivePath = ConvertTo-DLFullPath -Path ($template.Replace('{Root}', $Item.Group.Path).Replace('{Category}', $Item.Category).Replace('{yyyy}', $month.ToString('yyyy')).Replace('{MM}', $month.ToString('MM')))
    $archiveDirectory = Split-Path -Path $archivePath -Parent
    if (-not (Test-DLPathUnder -Path $archiveDirectory -Parent $Item.Group.Path))
    {
        Add-DLSkip -Run $Run -Path $archivePath -Category $Item.Category -Reason 'OutsideAnchor' -Detail 'archive outside the group root'
        return [pscustomobject]@{ Status = 'Skipped'; FreedBytes = [int64]0 }
    }

    # Path checks first: they name the offending folder in the log. The handles below are
    # what the act relies on.
    if ([System.IO.Directory]::Exists($archiveDirectory))
    {
        $chain = Test-DLPathChain -Anchor $Item.Group.Path -Path $archiveDirectory
        if ($chain)
        {
            Add-DLSkip -Run $Run -Path $archiveDirectory -Category $Item.Category -Reason $chain.Reason -Detail 'archive folder unsafe'
            return [pscustomobject]@{ Status = 'Skipped'; FreedBytes = [int64]0 }
        }
    }
    if ([System.IO.File]::Exists($archivePath) -and (Test-DLReparsePoint -Item (New-Object System.IO.FileInfo $archivePath)))
    {
        Add-DLSkip -Run $Run -Path $archivePath -Category $Item.Category -Reason 'Reparse' -Detail 'archive is a link'
        return [pscustomobject]@{ Status = 'Skipped'; FreedBytes = [int64]0 }
    }

    Invoke-DLActHook -Stage 'Archive' -Path $archivePath
    $tree = $null
    $source = $null
    $work = $null
    $replaced = $false
    $growth = [int64]0
    try
    {
        $tree = New-DLSafeTree -Root $Item.Group.Path -Anchor $Item.Group.Anchor
        # Held exclusively from here to its deletion: nobody can change or replace it meanwhile.
        $source = [DeadLoad.Native.SafeTree]::Stream($tree.OpenFile($Item.Path, [DeadLoad.Native.SafeTree]::AccessReadDelete, [DeadLoad.Native.SafeTree]::ShareNone), $false)
        $reason = Test-DLHandleSnapshot -Handle $source.SafeFileHandle -Snapshot $Item.Snapshot -SingleLink
        if ($reason)
        {
            Add-DLSkip -Run $Run -Path $Item.Path -Category $Item.Category -Reason $reason -Detail 're-check before compress'
            return [pscustomobject]@{ Status = 'Skipped'; FreedBytes = [int64]0 }
        }

        $tree.HoldDirectory($archiveDirectory, $true)
        $temporary = $archivePath + '.deadload.tmp'
        Remove-DLStaleTemporary -Tree $tree -Path $temporary
        $work = [DeadLoad.Native.SafeTree]::Stream($tree.CreateFile($temporary), $true)

        $before = [int64]0
        $mode = [System.IO.Compression.ZipArchiveMode]::Create
        $previous = $null
        try { $previous = [DeadLoad.Native.SafeTree]::Stream($tree.OpenFile($archivePath, [DeadLoad.Native.SafeTree]::AccessRead, [DeadLoad.Native.SafeTree]::ShareRead), $false) }
        catch { if ((Get-DLSafeReason -ErrorRecord $_) -ne 'Missing') { throw } }
        if ($previous)
        {
            try
            {
                # Its bytes go into a file the user can read: one name only, so it cannot be a
                # hard link to a file the user may not read.
                if ([DeadLoad.Native.SafeTree]::Query($previous.SafeFileHandle).Links -ne 1)
                {
                    throw (New-Object DeadLoad.Native.SafeTreeException -ArgumentList 'Changed', $archivePath, 'The archive has more than one name.')
                }
                $previous.CopyTo($work)
                $before = $previous.Length
            }
            finally { $previous.Dispose() }
            $mode = [System.IO.Compression.ZipArchiveMode]::Update
        }

        $sourceHash = Get-DLSha256 -Stream $source
        $source.Position = 0
        $zip = New-Object System.IO.Compression.ZipArchive -ArgumentList $work, $mode, $true
        try { $entryName = Add-DLArchiveEntry -Archive $zip -Source $source -EntryName $Item.Name -LastWriteTime $month }
        finally { $zip.Dispose() }
        $work.Flush($true)

        if (-not (Test-DLArchiveEntry -Stream $work -EntryName $entryName -Length $Item.Snapshot.Length -Sha256 $sourceHash))
        {
            Add-DLFailure -Run $Run -Path $Item.Path -Category $Item.Category -Message 'archive entry failed verification; original kept'
            return [pscustomobject]@{ Status = 'Failed'; FreedBytes = [int64]0 }
        }
        $growth = $work.Length - $before
        $tree.Rename($work.SafeFileHandle, $archivePath, $true)
        $replaced = $true
        [DeadLoad.Native.SafeTree]::Delete($source.SafeFileHandle)
    }
    catch
    {
        $reason = Get-DLSafeReason -ErrorRecord $_
        $detail = 'compress refused'
        # Verified copy in the archive, original still present: report, never retry blindly.
        if ($replaced) { $detail = 'archived, original kept' }
        if ($reason)
        {
            Add-DLSkip -Run $Run -Path $Item.Path -Category $Item.Category -Reason $reason -Detail $detail
            return [pscustomobject]@{ Status = 'Skipped'; FreedBytes = [int64]0 }
        }
        if ($replaced) { Add-DLFailure -Run $Run -Path $Item.Path -Category $Item.Category -Message ('{0}: {1}' -f $detail, $_.Exception.Message) }
        else { Add-DLFailure -Run $Run -Path $Item.Path -Category $Item.Category -Message ('compress failed: {0}' -f $_.Exception.Message) }
        return [pscustomobject]@{ Status = 'Failed'; FreedBytes = [int64]0 }
    }
    finally
    {
        if ($work)
        {
            # Never renamed: the temp file goes and the archive was not touched.
            if (-not $replaced)
            {
                try { [DeadLoad.Native.SafeTree]::Delete($work.SafeFileHandle) }
                catch { Write-Verbose ('Temporary archive not removed: {0}' -f $_.Exception.Message) }
            }
            $work.Dispose()
        }
        if ($source) { $source.Dispose() }
        if ($tree) { $tree.Dispose() }
    }
    $freed = [math]::Max([int64]0, $Item.Snapshot.Length - $growth)
    return [pscustomobject]@{ Status = 'Acted'; FreedBytes = [int64]$freed }
}

function Invoke-DLCopyItem
{
    param ([hashtable]$Run, [pscustomobject]$Item, [hashtable]$Settings, [bool]$Move)

    $template = [string]$Settings.Destination
    if (-not $template)
    {
        Add-DLFailure -Run $Run -Path $Item.Path -Category $Item.Category -Message 'no Destination configured'
        return [pscustomobject]@{ Status = 'Failed'; FreedBytes = [int64]0 }
    }

    $snapshots = @($Item.Snapshot)
    if ($Item.Kind -ne 'File') { $snapshots = @($Item.Files) }
    $freed = [int64]0
    $problems = 0
    # Sources are read as SYSTEM: through handles under the held chain, like every act.
    $tree = New-DLSafeTree -Root $Item.Group.Path -Anchor $Item.Group.Anchor
    try
    {
        foreach ($snapshot in $snapshots)
        {
            $reason = Test-DLFileUnchanged -Snapshot $snapshot -GroupRoot $Item.Group.Path
            if ($reason)
            {
                Add-DLSkip -Run $Run -Path $snapshot.Path -Category $Item.Category -Reason $reason -Detail 're-check before copy'
                $problems++
                continue
            }
            $relative = $snapshot.Path.Substring((ConvertTo-DLFullPath -Path $Item.Group.Path).Length).TrimStart('\')
            $destination = Expand-DLDestination -Template $template -Item $Item -RelativePath $relative
            if (-not $destination)
            {
                Add-DLFailure -Run $Run -Path $snapshot.Path -Category $Item.Category -Message 'destination rejected'
                $problems++
                continue
            }
            $copy = Copy-DLVerifiedFile -Tree $tree -Snapshot $snapshot -DestinationPath $destination
            if ($copy.Status -eq 'Skipped')
            {
                Add-DLSkip -Run $Run -Path $snapshot.Path -Category $Item.Category -Reason $copy.Reason -Detail 're-check before copy'
                $problems++
                continue
            }
            if ($copy.Status -eq 'Failed')
            {
                Add-DLFailure -Run $Run -Path $snapshot.Path -Category $Item.Category -Message $copy.Message
                $problems++
                continue
            }
            if ($Move)
            {
                $outcome = Remove-DLFile -Snapshot $snapshot -GroupRoot $Item.Group.Path -Tree $tree -Confirm:$false
                if ($outcome.Status -eq 'Deleted')
                {
                    $freed += $outcome.Bytes
                    [void]$Item.Group.Touched.Add((Split-Path -Path $snapshot.Path -Parent))
                }
                else
                {
                    Add-DLSkip -Run $Run -Path $snapshot.Path -Category $Item.Category -Reason $outcome.Reason -Detail 'copied, original kept'
                    $problems++
                }
            }
        }

        if ($Move -and $Item.Kind -ne 'File')
        {
            $isRoot = ($Item.Path -eq $Item.Group.Path)
            [void](Remove-DLEmptyDirectory -Path (@($Item.Directories) + @($Item.Path)) -StopRoot $Item.Group.Path -IncludeStopRoot:$isRoot -Tree $tree -Confirm:$false)
        }
    }
    finally
    {
        $tree.Dispose()
    }

    if ($problems -eq 0) { return [pscustomobject]@{ Status = 'Acted'; FreedBytes = $freed } }
    if ($problems -lt $snapshots.Count) { return [pscustomobject]@{ Status = 'Partial'; FreedBytes = $freed } }
    return [pscustomobject]@{ Status = 'Failed'; FreedBytes = [int64]0 }
}
