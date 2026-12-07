# The settings the DeadLoad window may change (ARCHITECTURE D28; docs/design/ENGINE-UI-CONTRACT.md
# section 11). The window offers exactly these, and the elevated ApplySettings action enforces the
# same list itself: the window runs as the signed-in user and is not trusted with anything else.

$script:DLWindowSettingNames = @(
    'General\Enabled', 'General\ReportOnly', 'General\TimeBudgetMinutes'
    'Schedule\MaintenanceDays', 'Schedule\MaintenanceTime', 'Schedule\PressureCheckTime', 'Schedule\RunOnlyIfIdle', 'Schedule\AllowOnBattery'
    'Pressure\FloorGB', 'Pressure\FloorPercent', 'Pressure\TargetGB', 'Pressure\TargetPercent'
    'Tray\LowDiskNotifications', 'Tray\NotifyBelowGB', 'Tray\NotifyBelowPercent', 'Tray\NotifyOnCompletion'
    'Categories\autocad.movebak\Folders', 'Categories\autocad.movebak\ReadUserSetting'
)

# Categories the window shows read-only (D28): turning them on can lose cloud work that was saved
# but not synchronized (collabcache) or the model backups of removed Revit versions (oldversions),
# so they stay a deliberate Group Policy or Set-DeadLoadSetting change.
$script:DLWindowLockedCategoryIds = @('revit.collabcache', 'revit.oldversions')

# A request larger than every field of every card is not one the window sends.
$script:DLWindowMaxChanges = 100

# Set while a batch runs: Sync-DLScheduleAfterChange then only records that the tasks need a
# re-apply, so a batch of schedule changes re-registers them once (D28).
$script:DLDeferScheduleSync = $false
$script:DLScheduleSyncPending = $false

function Test-DLWindowSetting
{
    <#
        .SYNOPSIS
            Whether the DeadLoad window may change a setting (canonical name, as
            Resolve-DLSettingName returns it). Returns @{ Allowed; Reason }.
    #>
    param
    (
        [Parameter(Mandatory)] [string]$Name,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$CategoryId
    )

    if ($script:DLWindowSettingNames -contains $Name) { return @{ Allowed = $true; Reason = $null } }
    if ($Name -match '^Categories\\(?<id>[^\\]+)\\Enabled$')
    {
        $id = $Matches['id']
        if ($script:DLWindowLockedCategoryIds -contains $id)
        {
            return @{ Allowed = $false; Reason = ('{0} is changed only with Group Policy or Set-DeadLoadSetting, not from the DeadLoad window.' -f $Name) }
        }
        if ($CategoryId -contains $id) { return @{ Allowed = $true; Reason = $null } }
    }
    return @{ Allowed = $false; Reason = ('{0} cannot be changed from the DeadLoad window; use Group Policy or Set-DeadLoadSetting.' -f $Name) }
}

function ConvertTo-DLWindowText
{
    # One display string per value, as configuration.json carries it: switches as 1 or 0, lists
    # joined with "; ".
    param ([AllowNull()] [object]$Value)

    if ($null -eq $Value) { return $null }
    if ($Value -is [string]) { return $Value }
    if ($Value -is [bool]) { if ($Value) { return '1' } return '0' }
    if ($Value -is [System.Collections.IEnumerable]) { return (@($Value | ForEach-Object { [string]$_ }) -join '; ') }
    return [string]$Value
}

function Get-DLWindowSettingInfo
{
    <#
        .SYNOPSIS
            What the window's Settings editor needs beside the effective values: the settings it
            may change with their catalog type and range (so the window validates with the
            engine's own rules), and every category with its text and risk tier.
    #>
    param ([hashtable]$Config = (Get-DLConfiguration))

    $catalog = Import-DLDataFile -Name 'Settings.psd1'
    $categoryIds = @($Config.Categories.Keys)
    $names = New-Object 'System.Collections.Generic.List[string]'
    foreach ($name in $script:DLWindowSettingNames) { $names.Add($name) }
    foreach ($id in $categoryIds)
    {
        if ($script:DLWindowLockedCategoryIds -notcontains $id) { $names.Add(('Categories\{0}\Enabled' -f $id)) }
    }

    $settings = New-Object 'System.Collections.Generic.List[object]'
    foreach ($name in $names)
    {
        $setting = Resolve-DLSettingName -Name $name -Catalog $catalog -CategoryId $categoryIds
        $entry = $setting.Entry
        $values = $null
        if ($entry.ContainsKey('Values')) { $values = @($entry.Values) }
        $settings.Add([pscustomobject][ordered]@{
                name      = $setting.Name
                traceName = $setting.TraceName
                type      = [string]$entry.Type
                min       = $(if ($entry.ContainsKey('Min')) { [int64]$entry.Min } else { $null })
                max       = $(if ($entry.ContainsKey('Max')) { [int64]$entry.Max } else { $null })
                values    = $values
            })
    }

    $categories = New-Object 'System.Collections.Generic.List[object]'
    foreach ($id in $categoryIds)
    {
        $definition = $Config.Categories[$id].Definition
        $categories.Add([pscustomobject][ordered]@{
                id          = $id
                displayName = [string]$definition.DisplayName
                description = [string]$definition.Description
                risk        = [string]$definition.Risk
                editable    = ($script:DLWindowLockedCategoryIds -notcontains $id)
            })
    }

    return [pscustomobject][ordered]@{ Settings = $settings.ToArray(); Categories = $categories.ToArray() }
}

function Get-DLWindowChangeField
{
    # One field of a change object from ConvertFrom-Json (PSCustomObject) or a hashtable (tests).
    param ([AllowNull()] [object]$Item, [Parameter(Mandatory)] [string]$Name)

    if ($null -eq $Item) { return $null }
    if ($Item -is [System.Collections.IDictionary])
    {
        if ($Item.Contains($Name)) { return $Item[$Name] }
        return $null
    }
    $property = $Item.PSObject.Properties[$Name]
    if ($property) { return $property.Value }
    return $null
}

function Invoke-DLWindowSettingOne
{
    # Checks and applies one change of a window batch; returns its result row.
    param
    (
        [AllowNull()] [object]$Item,
        [Parameter(Mandatory)] [hashtable]$Catalog,
        [Parameter(Mandatory)] [hashtable]$Config,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$CategoryId,
        [Parameter(Mandatory)] [hashtable]$Seen
    )

    $name = Get-DLWindowChangeField -Item $Item -Name 'name'
    $reset = [bool](Get-DLWindowChangeField -Item $Item -Name 'reset')
    $value = Get-DLWindowChangeField -Item $Item -Name 'value'
    if ($value -is [bool]) { $value = [int]$value }
    $row = [ordered]@{
        name            = [string]$name
        action          = $(if ($reset) { 'Reset' } else { 'Set' })
        requested       = $(if ($reset) { $null } else { ConvertTo-DLWindowText -Value $value })
        oldValue        = $null
        newValue        = $null
        effectiveValue  = $null
        effectiveSource = $null
        status          = 'Rejected'
        error           = $null
    }

    if (-not ($name -is [string]) -or -not $name.Trim())
    {
        $row.error = 'The change names no setting.'
        return [pscustomobject]$row
    }
    if (-not $reset -and $null -eq $value)
    {
        $row.error = 'The change carries no value.'
        return [pscustomobject]$row
    }
    try { $setting = Resolve-DLSettingName -Name $name -Catalog $Catalog -CategoryId $CategoryId }
    catch
    {
        $row.error = $_.Exception.Message
        return [pscustomobject]$row
    }
    $row.name = $setting.Name
    if ($Seen.ContainsKey($setting.Name))
    {
        $row.error = ('{0} is named more than once in this request.' -f $setting.Name)
        return [pscustomobject]$row
    }
    $Seen[$setting.Name] = $true

    $allowed = Test-DLWindowSetting -Name $setting.Name -CategoryId $CategoryId
    if (-not $allowed.Allowed)
    {
        $row.error = $allowed.Reason
        return [pscustomobject]$row
    }
    $effective = Get-DLEffectiveSetting -Config $Config -TraceName $setting.TraceName
    $row.effectiveValue = ConvertTo-DLWindowText -Value $effective.Value
    $row.effectiveSource = $effective.Source
    # The window shows such a field locked; a request for it anyway is refused, not written
    # beneath the policy where it would wait unseen until the policy is removed.
    if (@('Policy', 'UserPolicy') -contains $effective.Source)
    {
        $row.error = ('Set by Group Policy: {0} stays "{1}". Change it in the policy.' -f $setting.Name, $row.effectiveValue)
        return [pscustomobject]$row
    }
    if (-not $reset)
    {
        $converted = ConvertTo-DLSettingValue -Entry $setting.Entry -Raw $value
        if (-not $converted.Ok)
        {
            $row.error = ('Invalid value "{0}" for {1}: {2}.' -f $row.requested, $setting.Name, $converted.Error)
            return [pscustomobject]$row
        }
    }

    try
    {
        $common = @{ Confirm = $false; InformationAction = 'SilentlyContinue'; WarningAction = 'SilentlyContinue' }
        if ($reset) { $result = @(Reset-DeadLoadSetting -Name $setting.Name @common) | Select-Object -Last 1 }
        else { $result = @(Set-DeadLoadSetting -Name $setting.Name -Value $value @common) | Select-Object -Last 1 }
        if ($null -eq $result) { throw 'The setting was not written.' }
        $row.oldValue = ConvertTo-DLWindowText -Value $result.OldValue
        $row.newValue = ConvertTo-DLWindowText -Value $result.NewValue
        $row.effectiveValue = ConvertTo-DLWindowText -Value $result.EffectiveValue
        $row.effectiveSource = $result.EffectiveSource
        $row.status = 'Applied'
        if ([string]$row.oldValue -ceq [string]$row.newValue -and ($null -eq $row.oldValue) -eq ($null -eq $row.newValue)) { $row.status = 'Unchanged' }
    }
    catch
    {
        $row.status = 'Failed'
        $row.error = $_.Exception.Message
    }
    return [pscustomobject]$row
}

function Invoke-DLScheduleSyncCaptured
{
    # One re-apply of the tasks for a whole batch; its messages become the result, not prose on
    # the host (stdout of the action carries only the JSON line).
    param ()

    $InformationPreference = 'Continue'
    $WarningPreference = 'Continue'
    $records = @(Sync-DLScheduleAfterChange 3>&1 6>&1)
    $warned = $false
    $lines = New-Object 'System.Collections.Generic.List[string]'
    foreach ($record in $records)
    {
        if ($record -is [System.Management.Automation.WarningRecord]) { $warned = $true; $lines.Add($record.Message) }
        elseif ($record -is [System.Management.Automation.InformationRecord]) { $lines.Add([string]$record.MessageData) }
        elseif ($null -ne $record) { $lines.Add([string]$record) }
    }
    return [pscustomobject][ordered]@{ ok = (-not $warned); message = ($lines -join ' ') }
}

function Invoke-DLWindowSettingChange
{
    <#
        .SYNOPSIS
            Applies the changes the DeadLoad window sent (the ApplySettings user action), each
            through Set-DeadLoadSetting or Reset-DeadLoadSetting, so validation, event 1004 and
            the policy rules are the cmdlets' own.

        .DESCRIPTION
            Needs an elevated administrator. Each change is an object with name and value, or
            name and reset = true. A change is rejected, and nothing is written for it, when its
            name is unknown, outside the window's list (Test-DLWindowSetting), named twice, set
            by Group Policy, or its value fails the catalog. The others are applied. Schedule
            changes re-apply the scheduled tasks once, after the last change.

        .OUTPUTS
            Changes (one row per change: name, action, requested, oldValue, newValue,
            effectiveValue, effectiveSource, status Applied, Unchanged, Rejected or Failed,
            error) and Schedule (null, or ok and message of the one re-apply).
    #>
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Change
    )

    Assert-DLCanWriteSettings
    if ($Change.Count -gt $script:DLWindowMaxChanges) { throw ('Too many changes in one request ({0}; at most {1}).' -f $Change.Count, $script:DLWindowMaxChanges) }
    $catalog = Import-DLDataFile -Name 'Settings.psd1'
    $config = Get-DLConfiguration
    $categoryIds = @($config.Categories.Keys)
    $seen = @{}
    $rows = New-Object 'System.Collections.Generic.List[object]'
    $script:DLScheduleSyncPending = $false
    $script:DLDeferScheduleSync = $true
    try
    {
        foreach ($item in $Change)
        {
            $rows.Add((Invoke-DLWindowSettingOne -Item $item -Catalog $catalog -Config $config -CategoryId $categoryIds -Seen $seen))
        }
    }
    finally
    {
        $script:DLDeferScheduleSync = $false
    }

    $schedule = $null
    if ($script:DLScheduleSyncPending)
    {
        $script:DLScheduleSyncPending = $false
        $schedule = Invoke-DLScheduleSyncCaptured
    }
    return [pscustomobject][ordered]@{ Changes = $rows.ToArray(); Schedule = $schedule }
}
