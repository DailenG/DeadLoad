# Local settings writer (ARCHITECTURE D28, D33): the shared core of Set-/Reset-DeadLoadSetting and
# Enable-/Disable-DeadLoadCategory. Writes go only to the local layer ($script:DLRegistryRoots.Local,
# HKLM\SOFTWARE\DeadLoad); the Policies keys belong to Group Policy and are never written.

# Settings whose change alters the scheduled tasks: the schedule itself and the time budget, which
# sets every task's time limit and is part of the schedule fingerprint (D35).
$script:DLScheduleSettingNames = @('General\TimeBudgetMinutes')

function Test-DLElevated
{
    # True for an elevated administrator or SYSTEM (whose token holds Administrators).
    [OutputType([bool])]
    param ()

    $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    try { return ([System.Security.Principal.WindowsPrincipal]$identity).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator) }
    finally { $identity.Dispose() }
}

function Get-DLCallerIdentity
{
    # The Windows account making a change, for event 1004.
    [OutputType([string])]
    param ()

    $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    try { return $identity.Name }
    finally { $identity.Dispose() }
}

function Set-DLLocalRegistryValue
{
    <#
        .SYNOPSIS
            Writes one value under the local DeadLoad key (64-bit view), creating the subkey.
            The only registry write the settings cmdlets make; tests mock it.
    #>
    param
    (
        [string]$SubKey = '',
        [Parameter(Mandatory)] [string]$Name,
        [Parameter(Mandatory)] [object]$Value,
        [Parameter(Mandatory)] [ValidateSet('DWord', 'String')] [string]$Kind
    )

    $hive, $path = $script:DLRegistryRoots['Local']
    if ($SubKey) { $path = '{0}\{1}' -f $path, $SubKey }
    $base = $null
    $key = $null
    try
    {
        $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::$hive, [Microsoft.Win32.RegistryView]::Registry64)
        $key = $base.CreateSubKey($path)
        $key.SetValue($Name, $Value, [Microsoft.Win32.RegistryValueKind]::$Kind)
    }
    finally
    {
        if ($key) { $key.Dispose() }
        if ($base) { $base.Dispose() }
    }
}

function Remove-DLLocalRegistryValue
{
    <#
        .SYNOPSIS
            Removes one value under the local DeadLoad key (64-bit view); an absent key or
            value is not an error. Tests mock it.
    #>
    param
    (
        [string]$SubKey = '',
        [Parameter(Mandatory)] [string]$Name
    )

    $hive, $path = $script:DLRegistryRoots['Local']
    if ($SubKey) { $path = '{0}\{1}' -f $path, $SubKey }
    $base = $null
    $key = $null
    try
    {
        $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::$hive, [Microsoft.Win32.RegistryView]::Registry64)
        $key = $base.OpenSubKey($path, $true)
        if ($key) { $key.DeleteValue($Name, $false) }
    }
    finally
    {
        if ($key) { $key.Dispose() }
        if ($base) { $base.Dispose() }
    }
}

function Test-DLScheduleInstalled
{
    # True when the DeadLoad task folder exists (an installed machine); a development box
    # without the tasks, or without a reachable Task Scheduler, has nothing to re-apply.
    [OutputType([bool])]
    param ()

    try { return ($null -ne (Get-DLTaskFolder -Service (Get-DLTaskService))) }
    catch
    {
        Write-Verbose ('Task Scheduler not reachable: {0}' -f $_.Exception.Message)
        return $false
    }
}

function Resolve-DLSettingName
{
    <#
        .SYNOPSIS
            Maps a setting name to its catalog entry and local registry location, or throws.

        .DESCRIPTION
            Accepted forms (case-insensitive): <General setting> or General\<setting>,
            Pressure|Schedule|Tray\<setting>, Categories\<id>\<setting>. A category id must be
            a known category or a custom target id (custom.<name>). Returns Name (canonical,
            e.g. General\ReportOnly), TraceName (as Get-DeadLoadConfiguration -Trace shows it),
            SubKey, ValueName and Entry.
    #>
    param
    (
        [Parameter(Mandatory)] [string]$Name,
        [Parameter(Mandatory)] [hashtable]$Catalog,
        [Parameter(Mandatory)] [string[]]$CategoryId
    )

    $parts = @($Name.Trim().Trim('\') -split '\\')
    if ($parts.Count -eq 1) { $parts = @('General') + $parts }

    if ($parts.Count -eq 3 -and $parts[0] -eq 'Categories')
    {
        $id = Resolve-DLCategoryId -Id $parts[1] -CategoryId $CategoryId
        $entry = $Catalog.Settings | Where-Object { $_.Section -eq 'Category' -and $_.Name -eq $parts[2] } | Select-Object -First 1
        if (-not $entry)
        {
            $known = @($Catalog.Settings | Where-Object { $_.Section -eq 'Category' -and (-not $_.ContainsKey('Categories') -or $_.Categories -contains $id) } | ForEach-Object { $_.Name })
            throw ('Unknown category setting "{0}". Settings of {1}: {2}' -f $parts[2], $id, ($known -join ', '))
        }
        if ($entry.ContainsKey('Categories') -and $entry.Categories -notcontains $id)
        {
            throw ('{0} is not a setting of {1}; it applies to {2} only.' -f $entry.Name, $id, ($entry.Categories -join ', '))
        }
        $subKey = 'Categories\{0}' -f $id
        return [pscustomobject]@{ Name = ('{0}\{1}' -f $subKey, $entry.Name); TraceName = ('{0}\{1}' -f $subKey, $entry.Name); SubKey = $subKey; ValueName = $entry.Name; Entry = $entry }
    }

    $sections = @($Catalog.Sections | Where-Object { $_.Name -ne 'Category' })
    $section = $sections | Where-Object { $_.Name -eq $parts[0] } | Select-Object -First 1
    if ($parts.Count -ne 2 -or -not $section)
    {
        throw ('Unknown setting "{0}". Use General\<name>, Pressure\<name>, Schedule\<name>, Tray\<name> or Categories\<id>\<name>; Get-DeadLoadConfiguration -Trace lists every setting.' -f $Name)
    }
    $entry = $Catalog.Settings | Where-Object { $_.Section -eq $section.Name -and $_.Name -eq $parts[1] } | Select-Object -First 1
    if (-not $entry)
    {
        $known = @($Catalog.Settings | Where-Object { $_.Section -eq $section.Name } | ForEach-Object { $_.Name })
        throw ('Unknown setting "{0}". {1} settings: {2}' -f $Name, $section.Name, ($known -join ', '))
    }
    $traceName = $entry.Name
    if ($section.SubKey) { $traceName = '{0}\{1}' -f $section.SubKey, $entry.Name }
    return [pscustomobject]@{ Name = ('{0}\{1}' -f $section.Name, $entry.Name); TraceName = $traceName; SubKey = $section.SubKey; ValueName = $entry.Name; Entry = $entry }
}

function Resolve-DLCategoryId
{
    # The canonical id of a known category, or a custom target id (custom.<name>, the form
    # ConvertFrom-DLCustomTarget gives); anything else throws.
    [OutputType([string])]
    param
    (
        [Parameter(Mandatory)] [string]$Id,
        [Parameter(Mandatory)] [string[]]$CategoryId
    )

    $match = $CategoryId | Where-Object { $_ -eq $Id } | Select-Object -First 1
    if ($match) { return $match }
    if ($Id -match '^custom\.[A-Za-z0-9][A-Za-z0-9._-]{0,63}$') { return $Id }
    throw ('Unknown category id "{0}". Known: {1}; a custom target is custom.<name>.' -f $Id, ($CategoryId -join ', '))
}

function Get-DLEffectiveSetting
{
    # The effective value and its source for one trace name; both empty for a custom target
    # that is not defined (yet).
    param ([Parameter(Mandatory)] [hashtable]$Config, [Parameter(Mandatory)] [string]$TraceName)

    $row = $Config.Trace | Where-Object { $_.Name -eq $TraceName } | Select-Object -First 1
    if (-not $row) { return [pscustomobject]@{ Value = $null; Source = $null } }
    return [pscustomobject]@{ Value = $row.Value; Source = $row.Source }
}

function Invoke-DLLocalSettingChange
{
    <#
        .SYNOPSIS
            Sets (-Value) or removes (-Remove) one local value: ShouldProcess, write, event
            1004, policy warning. Returns the change row (Name, OldValue, NewValue,
            EffectiveValue, EffectiveSource), or nothing under -WhatIf. An unchanged value is
            not rewritten and logs no event.
    #>
    param
    (
        [Parameter(Mandatory)] [System.Management.Automation.PSCmdlet]$Caller,
        [Parameter(Mandatory)] [pscustomobject]$Setting,
        [object]$Value,
        [switch]$Remove
    )

    $old = (Get-DLRegistryKeyValues -Root Local -SubKey $Setting.SubKey)[$Setting.ValueName]
    $new = $null
    $kind = 'String'
    if (-not $Remove)
    {
        $raw = $Value
        if ($raw -is [bool]) { $raw = [int]$raw }
        $converted = ConvertTo-DLSettingValue -Entry $Setting.Entry -Raw $raw
        if (-not $converted.Ok) { throw ('Invalid value "{0}" for {1}: {2}.' -f $Value, $Setting.Name, $converted.Error) }
        $new = $converted.Value
        if (@('Bool', 'Int') -contains $Setting.Entry.Type) { $new = [int]$new; $kind = 'DWord' }
        else { $new = [string]$new }
    }

    $unchanged = ($null -eq $old -and $null -eq $new) -or ($null -ne $old -and $null -ne $new -and ([string]$old -ceq [string]$new) -and (($old -is [string]) -eq ($new -is [string])))
    $location = 'HKLM\SOFTWARE\DeadLoad'
    if ($Setting.SubKey) { $location = '{0}\{1}' -f $location, $Setting.SubKey }
    $action = 'Remove local value {0}' -f $Setting.ValueName
    if (-not $Remove) { $action = 'Set local value {0} to "{1}"' -f $Setting.ValueName, $new }
    if (-not $Caller.ShouldProcess($location, $action)) { return }

    if ($unchanged)
    {
        Write-Verbose ('{0} is already {1}; nothing written.' -f $Setting.Name, $(if ($null -eq $new) { 'not set locally' } else { '"{0}"' -f $new }))
    }
    else
    {
        if ($Remove) { Remove-DLLocalRegistryValue -SubKey $Setting.SubKey -Name $Setting.ValueName }
        else { Set-DLLocalRegistryValue -SubKey $Setting.SubKey -Name $Setting.ValueName -Value $new -Kind $kind }
    }

    $effective = Get-DLEffectiveSetting -Config (Get-DLConfiguration) -TraceName $Setting.TraceName
    $describe = { param($v) if ($null -eq $v) { '(not set)' } else { [string]$v } }
    if (-not $unchanged)
    {
        $message = 'Local setting changed: {0} from {1} to {2} by {3} ({4}). Effective value: {5} ({6}).' -f $Setting.Name, (& $describe $old), (& $describe $new), (Get-DLCallerIdentity), $Caller.MyInvocation.MyCommand.Name, (& $describe $effective.Value), $effective.Source
        Write-DLEvent -Id 1004 -Level Information -Message $message
        Write-Verbose $message
    }
    if (-not $Remove -and @('Policy', 'UserPolicy') -contains $effective.Source)
    {
        Write-Warning ('{0}: Group Policy sets this setting and wins over the local value. The local value "{1}" is saved; the effective value stays "{2}" ({3}).' -f $Setting.Name, $new, $effective.Value, $effective.Source)
    }
    if ($null -eq $effective.Source)
    {
        Write-Information ('{0}: no category {1} is defined on this machine; the value applies once its custom target is.' -f $Setting.Name, ($Setting.SubKey -replace '^Categories\\', ''))
    }

    return [pscustomobject][ordered]@{
        Name            = $Setting.Name
        OldValue        = $old
        NewValue        = $new
        EffectiveValue  = $effective.Value
        EffectiveSource = $effective.Source
    }
}

function Test-DLScheduleSetting
{
    [OutputType([bool])]
    param ([Parameter(Mandatory)] [string]$Name)
    return ($Name -like 'Schedule\*' -or $script:DLScheduleSettingNames -contains $Name)
}

function Sync-DLScheduleAfterChange
{
    # D28: a schedule change reaches the tasks at once on an installed machine, not at the end
    # of the next run (D15's re-apply stays as drift repair).
    param ()

    # A DeadLoad window batch (Invoke-DLWindowSettingChange) re-applies once, after its last change.
    if ($script:DLDeferScheduleSync)
    {
        $script:DLScheduleSyncPending = $true
        return
    }

    if (-not (Test-DLScheduleInstalled))
    {
        Write-Information 'No DeadLoad scheduled tasks on this machine; the setting is saved and the tasks pick it up when DeadLoad is installed.'
        return
    }
    try
    {
        $rows = @(Sync-DeadLoadSchedule -Confirm:$false -WhatIf:$false)
        Write-Information ('Scheduled tasks re-applied: {0}.' -f (($rows | ForEach-Object { '{0} {1}' -f $_.Name, $_.Action }) -join ', '))
    }
    catch
    {
        Write-Warning ('The setting is saved, but the scheduled tasks were not updated: {0} The next Maintenance or PressureCheck run re-applies them, or run Sync-DeadLoadSchedule.' -f $_.Exception.Message)
    }
}

function Assert-DLCanWriteSettings
{
    # Writes need an elevated administrator; -WhatIf previews without one.
    param ()

    if ($WhatIfPreference) { return }
    if (-not (Test-DLElevated))
    {
        throw 'Changing DeadLoad settings needs administrator rights: run PowerShell as administrator (elevated) and try again.'
    }
}
