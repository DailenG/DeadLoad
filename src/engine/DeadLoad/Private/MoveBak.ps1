# autocad.movebak (ARCHITECTURE D27): the folders AutoCAD's MOVEBAK command sends drawing
# backups to. Folders come from the category's Folders setting (policy, trusted) and from each
# user's own AcetMoveBak registry value (user-writable, so only folders inside that user's own
# profile are used), remembered per profile for runs when the user is signed out.

function ConvertFrom-DLFolderList
{
    <#
        .SYNOPSIS
            Parses a Folders setting: entries separated by semicolons, each a {Token}\... template
            (a token of the engine's token map) or a local drive path such as D:\CAD\Backups.
            Returns Folders (string[]) and Error ($null, or why the whole value is rejected).
    #>
    param ([string]$Text)

    $folders = New-Object 'System.Collections.Generic.List[string]'
    $known = @($script:DLUserTokens) + @($script:DLMachineTokens)
    foreach ($raw in ([string]$Text -split ';'))
    {
        $entry = $raw.Trim()
        if (-not $entry) { continue }
        $fail = { param($why) return [pscustomobject]@{ Folders = @(); Error = ('{0}: {1}' -f $entry, $why) } }
        if ($entry.StartsWith('\\')) { return (& $fail 'network paths are not allowed') }
        if ($entry.IndexOfAny([char[]]'*?/"<>|') -ge 0) { return (& $fail 'wildcards, forward slashes and quotes are not allowed') }
        if ($entry -match '(^|\\)\.\.(\\|$)') { return (& $fail '.. is not allowed') }
        if ($entry -match '^\{(\w+)\}(\\.*)?$')
        {
            if ($known -notcontains $Matches[1]) { return (& $fail ('unknown token {' + $Matches[1] + '}')) }
            if ($entry.IndexOf(':') -ge 0) { return (& $fail 'a colon is allowed only after a drive letter') }
        }
        elseif ($entry -match '^[A-Za-z]:\\')
        {
            if ($entry.IndexOf(':', 2) -ge 0) { return (& $fail 'a colon is allowed only after a drive letter') }
        }
        else
        {
            return (& $fail 'expected {UserProfile}\... (or another token) or a drive path such as D:\CAD\Backups')
        }
        if ($entry.Length -gt 3) { $entry = $entry.TrimEnd('\') }
        if (-not $folders.Contains($entry)) { $folders.Add($entry) }
    }
    return [pscustomobject]@{ Folders = $folders.ToArray(); Error = $null }
}

function ConvertTo-DLMoveBakTemplate
{
    <#
        .SYNOPSIS
            One raw AcetMoveBak value as a {UserProfile}\... template, or $null (with a skip)
            when it is unusable. Environment variables expand against the owning profile.
            The value is user-writable, so a folder outside that user's own profile is never
            used from here (a SYSTEM run must not delete *.bak wherever a user points it);
            an administrator lists such a folder in the Folders setting instead.
    #>
    param
    (
        [hashtable]$Run,
        [string]$Category,
        [string]$Value,
        [hashtable]$Tokens,
        [string]$Source
    )

    $text = ([string]$Value).Trim().Trim('"').Trim()
    if (-not $text -or $text -eq '.') { return $null }

    $variables = [ordered]@{ USERPROFILE = 'UserProfile'; LOCALAPPDATA = 'LocalAppData'; APPDATA = 'AppData'; TEMP = 'Temp'; TMP = 'Temp'; SYSTEMDRIVE = 'SystemDrive'; PROGRAMDATA = 'ProgramData' }
    foreach ($name in $variables.Keys)
    {
        $replacement = [string]$Tokens[$variables[$name]]
        if (-not $replacement) { continue }
        $text = [regex]::Replace($text, ('%' + $name + '%'), $replacement.TrimEnd('\').Replace('$', '$$'), [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    }

    if ($text -match '%\w+%')
    {
        Add-DLSkip -Run $Run -Path '' -Category $Category -Reason 'Unresolved' -Detail ('{0}: MOVEBAK folder uses an environment variable DeadLoad does not expand' -f $Source)
        return $null
    }
    if ($text -notmatch '^[A-Za-z]:\\' -or $text.IndexOfAny([char[]]'*?"<>|') -ge 0 -or $text.IndexOf(':', 2) -ge 0)
    {
        Add-DLSkip -Run $Run -Path '' -Category $Category -Reason 'NotLocal' -Detail ('{0}: MOVEBAK folder is not a local drive path' -f $Source)
        return $null
    }

    $full = ConvertTo-DLFullPath -Path $text
    $profilePath = ConvertTo-DLFullPath -Path ([string]$Tokens['UserProfile'])
    if (-not (Test-DLPathUnder -Path $full -Parent $profilePath))
    {
        Add-DLSkip -Run $Run -Path '' -Category $Category -Reason 'OutsideProfile' -Detail ('{0}: MOVEBAK folder is outside the user profile; list it in the Folders setting to include it' -f $Source)
        return $null
    }
    return ('{UserProfile}' + $full.Substring($profilePath.Length))
}

function Get-DLMoveBakState
{
    # Remembered MOVEBAK folders per profile SID ({UserProfile}\... templates), from the data
    # root, which standard users cannot write (SR-8). Read once per run.
    param ([hashtable]$Run)

    if ($Run.ContainsKey('MoveBakState')) { return $Run.MoveBakState }
    $path = Join-Path (Join-Path $Run.DataRoot 'state') 'movebak.json'
    $profiles = @{}
    if ([System.IO.File]::Exists($path))
    {
        try
        {
            $json = [System.IO.File]::ReadAllText($path) | ConvertFrom-Json
            foreach ($property in @($json.profiles.PSObject.Properties))
            {
                $profiles[$property.Name] = @(@($property.Value) | ForEach-Object { [string]$_ } | Where-Object { $_ })
            }
        }
        catch
        {
            Write-DLLog -Run $Run -Message ('Remembered MOVEBAK folders not readable, starting empty: {0}' -f $_.Exception.Message)
            $profiles = @{}
        }
    }
    $Run.MoveBakState = @{ Path = $path; Profiles = $profiles; Dirty = $false }
    return $Run.MoveBakState
}

function Save-DLMoveBakState
{
    <#
        .SYNOPSIS
            Drops profiles that no longer exist and writes the remembered folders when they
            changed. Machine runs only; a what-if run changes nothing on disk.
    #>
    param ([hashtable]$Run, [object[]]$Profiles)

    if (-not $Run.ContainsKey('MoveBakState') -or $Run.Mode -eq 'User') { return }
    $state = $Run.MoveBakState
    $present = @($Profiles | ForEach-Object { $_.Sid })
    foreach ($sid in @($state.Profiles.Keys))
    {
        if ($present -notcontains $sid)
        {
            $state.Profiles.Remove($sid)
            $state.Dirty = $true
        }
    }
    if (-not $state.Dirty -or $Run.WhatIf) { return }

    $ordered = [ordered]@{}
    foreach ($sid in @($state.Profiles.Keys | Sort-Object)) { $ordered[$sid] = [string[]]@($state.Profiles[$sid]) }
    try
    {
        Write-DLJsonFile -Path $state.Path -InputObject ([ordered]@{ schemaVersion = 1; profiles = $ordered })
        $state.Dirty = $false
    }
    catch
    {
        Write-DLLog -Run $Run -Message ('Remembered MOVEBAK folders not saved: {0}' -f $_.Exception.Message)
    }
}

function Test-DLRememberedMoveBak
{
    # A remembered entry is used only in the form this engine writes: inside the profile.
    [OutputType([bool])]
    param ([string]$Template)

    return ($Template -match '^\{UserProfile\}(\\[^*?"<>|:]*)?$' -and $Template -notmatch '(^|\\)\.\.(\\|$)')
}

function Get-DLMoveBakTemplate
{
    <#
        .SYNOPSIS
            Root templates of autocad.movebak for one profile: the Folders setting, then the
            user's own MOVEBAK folders (read from a loaded hive and remembered; remembered ones
            when the hive is not loaded).
    #>
    param
    (
        [hashtable]$Run,
        [string]$Category,
        [hashtable]$Settings,
        [pscustomobject]$UserProfile,
        [hashtable]$Tokens
    )

    $templates = New-Object 'System.Collections.Generic.List[string]'
    $parsed = ConvertFrom-DLFolderList -Text ([string]$Settings.Folders)
    if ($parsed.Error) { Write-DLLog -Run $Run -Message ('Category {0}: Folders not used: {1}' -f $Category, $parsed.Error) }
    foreach ($folder in $parsed.Folders) { $templates.Add($folder) }

    if ([int]$Settings.ReadUserSetting -ne 1 -or -not $UserProfile) { return $templates.ToArray() }

    $state = Get-DLMoveBakState -Run $Run
    $sid = $UserProfile.Sid
    $alias = Register-DLProfileAlias -Run $Run -UserProfile $UserProfile
    $userFolders = New-Object 'System.Collections.Generic.List[string]'
    if ($UserProfile.Loaded)
    {
        foreach ($setting in @(Get-DLAutoCadMoveBak -Sid $sid))
        {
            $source = '{0} AcetMoveBak {1}' -f ('{' + $alias + '}'), $setting.Key
            $template = ConvertTo-DLMoveBakTemplate -Run $Run -Category $Category -Value $setting.Value -Tokens $Tokens -Source $source
            if ($template -and -not $userFolders.Contains($template)) { $userFolders.Add($template) }
        }
        $before = @($state.Profiles[$sid]) -join ';'
        $after = @($userFolders) -join ';'
        if ($userFolders.Count -gt 0) { $state.Profiles[$sid] = $userFolders.ToArray() }
        elseif ($state.Profiles.ContainsKey($sid)) { $state.Profiles.Remove($sid) }
        if ($before -ne $after) { $state.Dirty = $true }
    }
    elseif ($state.Profiles.ContainsKey($sid))
    {
        foreach ($template in @($state.Profiles[$sid]))
        {
            if (Test-DLRememberedMoveBak -Template $template) { $userFolders.Add($template) }
        }
        if ($userFolders.Count -gt 0) { Write-DLLog -Run $Run -Message ('Category {0}: profile {1} is not loaded; using its remembered MOVEBAK folder(s).' -f $Category, $alias) }
    }
    foreach ($template in $userFolders) { if (-not $templates.Contains($template)) { $templates.Add($template) } }
    return $templates.ToArray()
}
