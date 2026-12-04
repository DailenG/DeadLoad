function Get-DeadLoadCategory
{
    <#
        .SYNOPSIS
            Lists the DeadLoad categories with their risk tier, whether each is enabled and
            where that comes from.

        .DESCRIPTION
            Built-in categories and the custom targets Group Policy or the local key define.
            EnabledSource is Policy, Local or Default. Reads only; no elevation needed.

        .PARAMETER Id
            Category ids to show; wildcards allowed. Default: all.

        .OUTPUTS
            One object per category: Id, DisplayName, Risk (Routine, Review, Restricted),
            Enabled (bool) and EnabledSource.

        .EXAMPLE
            Get-DeadLoadCategory

        .EXAMPLE
            Get-DeadLoadCategory -Id autocad.*
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param
    (
        [Parameter(Position = 0)]
        [string[]]$Id = @('*')
    )

    $config = Get-DLConfiguration
    foreach ($categoryId in $config.Categories.Keys)
    {
        if (-not ($Id | Where-Object { $categoryId -like $_ })) { continue }
        $category = $config.Categories[$categoryId]
        $enabled = Get-DLEffectiveSetting -Config $config -TraceName ('Categories\{0}\Enabled' -f $categoryId)
        [pscustomobject][ordered]@{
            Id            = $categoryId
            DisplayName   = $category.Definition.DisplayName
            Risk          = $category.Definition.Risk
            Enabled       = ([int]$category.Settings.Enabled -eq 1)
            EnabledSource = $enabled.Source
        }
    }
}

function Enable-DeadLoadCategory
{
    <#
        .SYNOPSIS
            Turns one or more DeadLoad categories on for this machine (local layer).

        .DESCRIPTION
            Sets Categories\<id>\Enabled = 1 in HKLM\SOFTWARE\DeadLoad, exactly like
            Set-DeadLoadSetting: policy still wins (with a warning), event 1004 records the
            change, and an elevated administrator is needed. An unknown id is an error; a
            custom target id (custom.<name>) is accepted. Read a category's description in the
            Group Policy template or docs before turning on a Restricted one.

        .PARAMETER Id
            Category ids, for example autocad.movebak. Accepts Get-DeadLoadCategory output.

        .OUTPUTS
            One object per category: Name, OldValue, NewValue, EffectiveValue, EffectiveSource.

        .EXAMPLE
            Set-DeadLoadSetting -Name Categories\autocad.movebak\Folders -Value 'D:\CAD\Backups'
            Enable-DeadLoadCategory -Id autocad.movebak

        .EXAMPLE
            Get-DeadLoadCategory | Where-Object Risk -eq 'Routine' | Enable-DeadLoadCategory -WhatIf
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    [OutputType([pscustomobject])]
    param
    (
        [Parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [string[]]$Id
    )

    begin
    {
        if (-not $PSBoundParameters.ContainsKey('InformationAction')) { $InformationPreference = 'Continue' }
        Assert-DLCanWriteSettings
        $catalog = Import-DLDataFile -Name 'Settings.psd1'
        $categoryIds = @((Get-DLConfiguration).Categories.Keys)
    }

    process
    {
        foreach ($item in $Id)
        {
            $setting = Resolve-DLSettingName -Name ('Categories\{0}\Enabled' -f $item) -Catalog $catalog -CategoryId $categoryIds
            Invoke-DLLocalSettingChange -Caller $PSCmdlet -Setting $setting -Value 1
        }
    }
}

function Disable-DeadLoadCategory
{
    <#
        .SYNOPSIS
            Turns one or more DeadLoad categories off for this machine (local layer).

        .DESCRIPTION
            Sets Categories\<id>\Enabled = 0 in HKLM\SOFTWARE\DeadLoad, exactly like
            Set-DeadLoadSetting: policy still wins (with a warning), event 1004 records the
            change, and an elevated administrator is needed. An unknown id is an error; a
            custom target id (custom.<name>) is accepted. Reset-DeadLoadSetting
            -Name Categories\<id>\Enabled returns a category to its shipped default.

        .PARAMETER Id
            Category ids, for example revit.webcache. Accepts Get-DeadLoadCategory output.

        .OUTPUTS
            One object per category: Name, OldValue, NewValue, EffectiveValue, EffectiveSource.

        .EXAMPLE
            Disable-DeadLoadCategory -Id revit.webcache
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    [OutputType([pscustomobject])]
    param
    (
        [Parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [string[]]$Id
    )

    begin
    {
        if (-not $PSBoundParameters.ContainsKey('InformationAction')) { $InformationPreference = 'Continue' }
        Assert-DLCanWriteSettings
        $catalog = Import-DLDataFile -Name 'Settings.psd1'
        $categoryIds = @((Get-DLConfiguration).Categories.Keys)
    }

    process
    {
        foreach ($item in $Id)
        {
            $setting = Resolve-DLSettingName -Name ('Categories\{0}\Enabled' -f $item) -Catalog $catalog -CategoryId $categoryIds
            Invoke-DLLocalSettingChange -Caller $PSCmdlet -Setting $setting -Value 0
        }
    }
}
