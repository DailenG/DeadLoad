function Set-DeadLoadSetting
{
    <#
        .SYNOPSIS
            Changes one DeadLoad setting on this machine, in the local layer
            (HKLM\SOFTWARE\DeadLoad), without Group Policy or regedit (D28).

        .DESCRIPTION
            The name is a catalog setting: General\<name> (or just <name>), Pressure\<name>,
            Schedule\<name>, Tray\<name> or Categories\<id>\<name>; Get-DeadLoadConfiguration
            -Trace lists them all with their effective values. The value is checked by the
            same catalog the engine reads with (type, range, allowed values); an unknown name
            or an invalid value is an error and nothing is written.

            Group Policy (HKLM\SOFTWARE\Policies\DeadLoad) is never written and still wins: when
            policy sets the same setting, the local value is saved anyway and a warning shows
            the effective value. A Schedule setting or General\TimeBudgetMinutes re-applies
            the scheduled tasks at once when they exist on this machine. Every change logs
            event 1004 (Application log, source DeadLoad) with the old and new value and the
            Windows account. A value that is already set is not rewritten and logs no event.

            Needs an elevated administrator; -WhatIf previews without one.

        .PARAMETER Name
            Setting name, for example General\ReportOnly, Schedule\MaintenanceTime,
            Categories\autocad.movebak\Enabled or Tray\NotifyOnCompletion.

        .PARAMETER Value
            New value: 0 or 1 (or $true / $false) for on/off settings, a whole number, one of
            the allowed words, HH:mm for a time, comma-separated day names for days.

        .OUTPUTS
            One object per setting: Name, OldValue (local value before, empty when not set),
            NewValue, EffectiveValue and EffectiveSource (Policy, UserPolicy, Local, Default).

        .EXAMPLE
            Set-DeadLoadSetting -Name General\ReportOnly -Value 0

            Leaves report-only mode: runs act on what they plan.

        .EXAMPLE
            Set-DeadLoadSetting -Name Schedule\MaintenanceDays -Value 'Monday,Thursday'
            Set-DeadLoadSetting -Name Schedule\MaintenanceTime -Value '04:00'

            Moves the weekly maintenance run; the scheduled task changes at once.

        .EXAMPLE
            Set-DeadLoadSetting -Name Categories\autocad.movebak\Folders -Value '{UserProfile}\CAD Backups;D:\CAD\Backups'
            Enable-DeadLoadCategory -Id autocad.movebak

            Tells DeadLoad where AutoCAD drawing backups are kept, then turns that category on.

        .EXAMPLE
            Set-DeadLoadSetting -Name Tray\NotifyOnCompletion -Value 1 -WhatIf

            Shows what would be written without writing it.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    [OutputType([pscustomobject])]
    param
    (
        [Parameter(Mandatory, Position = 0, ValueFromPipelineByPropertyName)]
        [string]$Name,

        [Parameter(Mandatory, Position = 1, ValueFromPipelineByPropertyName)]
        [AllowEmptyString()]
        [object]$Value
    )

    begin
    {
        if (-not $PSBoundParameters.ContainsKey('InformationAction')) { $InformationPreference = 'Continue' }
        Assert-DLCanWriteSettings
        $catalog = Import-DLDataFile -Name 'Settings.psd1'
        $categoryIds = @((Get-DLConfiguration).Categories.Keys)
        $sync = $false
    }

    process
    {
        $setting = Resolve-DLSettingName -Name $Name -Catalog $catalog -CategoryId $categoryIds
        $row = Invoke-DLLocalSettingChange -Caller $PSCmdlet -Setting $setting -Value $Value
        if (-not $row) { return }
        if (Test-DLScheduleSetting -Name $setting.Name) { $sync = $true }
        $row
    }

    end
    {
        if ($sync) { Sync-DLScheduleAfterChange }
    }
}

function Reset-DeadLoadSetting
{
    <#
        .SYNOPSIS
            Removes the local value of one or more DeadLoad settings, so Group Policy or the
            shipped default applies again (D28).

        .DESCRIPTION
            Removes the value from HKLM\SOFTWARE\DeadLoad only; the Policies key is never
            touched. Names are checked like Set-DeadLoadSetting. A Schedule setting or
            General\TimeBudgetMinutes re-applies the scheduled tasks at once when they exist on
            this machine. Each removed value logs event 1004; a setting with no local value is
            reported unchanged and logs nothing. Needs an elevated administrator; -WhatIf
            previews without one.

        .PARAMETER Name
            One or more setting names, for example General\ReportOnly or
            Categories\revit.journals\AgeDays.

        .OUTPUTS
            One object per setting: Name, OldValue, NewValue (empty), EffectiveValue and
            EffectiveSource.

        .EXAMPLE
            Reset-DeadLoadSetting -Name General\ReportOnly

            Removes a report-only value written by the package's /ReportOnly parameter.

        .EXAMPLE
            Reset-DeadLoadSetting -Name Schedule\MaintenanceDays, Schedule\MaintenanceTime

            Returns the weekly run to the shipped schedule (or the policy's) and updates the task.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    [OutputType([pscustomobject])]
    param
    (
        [Parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [string[]]$Name
    )

    begin
    {
        if (-not $PSBoundParameters.ContainsKey('InformationAction')) { $InformationPreference = 'Continue' }
        Assert-DLCanWriteSettings
        $catalog = Import-DLDataFile -Name 'Settings.psd1'
        $categoryIds = @((Get-DLConfiguration).Categories.Keys)
        $sync = $false
    }

    process
    {
        foreach ($item in $Name)
        {
            $setting = Resolve-DLSettingName -Name $item -Catalog $catalog -CategoryId $categoryIds
            $row = Invoke-DLLocalSettingChange -Caller $PSCmdlet -Setting $setting -Remove
            if (-not $row) { continue }
            if (Test-DLScheduleSetting -Name $setting.Name) { $sync = $true }
            $row
        }
    }

    end
    {
        if ($sync) { Sync-DLScheduleAfterChange }
    }
}
