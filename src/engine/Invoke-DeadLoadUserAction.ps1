<#
    .SYNOPSIS
        Tray entry point: runs one user action in the signed-in user's own context and writes
        exactly one compact JSON result object to stdout.

    .DESCRIPTION
        Started by DeadLoadTray.exe. Every action but ApplySettings runs without elevation, in the
        signed-in user's own context. The tray decides what to show, but this script re-reads the
        tray policy itself (machine policy > user policy > local > defaults) so a stale menu, or a
        user starting the script by hand, cannot run an action that policy has turned off.

        Actions:
          CleanTemp    Invoke-DeadLoad -Mode User (current profile, user-action categories, the
                       Tray.CleanTempMinAgeDays age floor). Writes Application event 4001.
          CollectLogs  Export-DeadLoadSupportBundle to SupportShare when it is set and reachable,
                       else to the user's Desktop. The cmdlet writes event 4002.
          Analyze      Invoke-DeadLoadAnalysis: the cleanup review's report-only scan of the
                       current profile; writes analysis.json (D22).
          Clean        Invoke-DeadLoadCleanup -Category: deletes the reviewed items of those
                       categories that a fresh plan still selects (D23). Writes event 4003.
          Configuration
                       Get-DeadLoadConfiguration -Trace: the effective configuration with the
                       source of every value, written to a JSON file (too large for one stdout
                       line) for the window's Settings page, with the settings the window may
                       change (catalog type and range) and the categories. Not gated by policy:
                       it only reads what policy says.
          ApplySettings
                       The Settings page's Save, started elevated (one UAC prompt): applies the
                       changes in -Changes through Set-DeadLoadSetting / Reset-DeadLoadSetting
                       (event 1004 each; one re-apply of the scheduled tasks) and writes the
                       outcome of every change to -OutputPath. Needs an elevated administrator.
                       Only the settings the window offers are accepted; a setting Group Policy
                       sets, or an invalid value, is rejected. Tray.AllowChangeSettings 0 refuses
                       the whole request (D40); the cmdlets stay available to administrators.
        Tray.AllowCleanTemp gates CleanTemp, Analyze and Clean: every way a user cleans their
        own files.

        stdout carries only the result (docs/design/ENGINE-UI-CONTRACT.md): { Action, Result,
        Message } and per action Path (CollectLogs, Analyze, Clean, Configuration,
        ApplySettings), FreedBytes (CleanTemp, Clean), AnalysisId, EstimatedBytes, ItemCount
        (Analyze), DeletedCount, SkippedCount (Clean), EngineVersion, SettingCount,
        RejectedCount (Configuration), AppliedCount, RejectedCount, FailedCount (ApplySettings).
        Prose goes to the verbose stream. Exit code 0 when the action was handled (whatever its
        Result), 2 when Clean was refused (Result Refused) or ApplySettings rejected a change or
        the whole request (Result Partial or Refused), 1 when the script itself failed or
        ApplySettings could not write a change (Result Failed).

    .PARAMETER Action
        CleanTemp, CollectLogs, Analyze, Clean, Configuration or ApplySettings.

    .PARAMETER Categories
        Clean: the category ids the user selected, comma-separated (one argument under -File).

    .PARAMETER AnalysisPath
        Analyze: where to write the analysis; Clean: the analysis to clean from. Default
        %LOCALAPPDATA%\DeadLoad\analysis.json.

    .PARAMETER AnalysisId
        Clean: the id of the analysis the user reviewed; a different file is refused.

    .PARAMETER Changes
        ApplySettings: base64 of a UTF-8 JSON array of changes, each {"name":"<setting>",
        "value":"<value>"} or {"name":"<setting>","reset":true}. On the command line, never in
        a file: a standard user can change a file the elevated process reads after the
        administrator approved, but not the command line the administrator approved.

    .PARAMETER OutputPath
        Configuration: the file to write. Default %LOCALAPPDATA%\DeadLoad\configuration.json.
        ApplySettings: where to write the outcome of every change (no file when omitted). The
        tray passes %ProgramData%\DeadLoad\settings\apply-<guid>.json: a folder the elevated
        account (whoever approved) can write and the signed-in user can read but not change.

    .PARAMETER ModulePath
        The DeadLoad module manifest. Default: DeadLoad\DeadLoad.psd1 beside this script.

    .PARAMETER NoEventLog
        Do not write events 4001 or 4003 and ask the engine not to write events (tests).

    .EXAMPLE
        powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File Invoke-DeadLoadUserAction.ps1 -Action CleanTemp

    .EXAMPLE
        powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File Invoke-DeadLoadUserAction.ps1 -Action Clean -Categories user.temp,autodesk.cer -AnalysisId 20261104T150000Z-1a2b3c4d

    .EXAMPLE
        powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File Invoke-DeadLoadUserAction.ps1 -Action ApplySettings -Changes W3sibmFtZSI6IkdlbmVyYWxcXFJlcG9ydE9ubHkiLCJ2YWx1ZSI6IjAifV0= -OutputPath C:\ProgramData\DeadLoad\settings\apply-test.json

        From an elevated prompt: leaves report-only mode ([{"name":"General\\ReportOnly","value":"0"}]).
#>
[CmdletBinding()]
param
(
    [Parameter(Mandatory)]
    [ValidateSet('CleanTemp', 'CollectLogs', 'Analyze', 'Clean', 'Configuration', 'ApplySettings')]
    [string]$Action,

    [string[]]$Categories,

    [string]$AnalysisPath,

    [string]$AnalysisId,

    [string]$OutputPath,

    [string]$Changes,

    # Resolved in the body: Windows PowerShell 5.1 leaves $PSScriptRoot empty in param()
    # defaults of a script started with -File, so a default here fails to bind before any
    # code runs and the tray gets exit 1 with no result.
    [string]$ModulePath,

    [switch]$NoEventLog
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

# Mirrors the Tray section of Data\Defaults.psd1 and the ranges of Data\Settings.psd1 for the
# values this script needs. Kept here because the script must answer even when the module
# cannot be loaded (a Disabled action never imports it).
$script:TrayDefaults = [ordered]@{
    AllowCleanTemp      = 1
    AllowCollectLogs    = 1
    AllowChangeSettings = 1
    CollectDays         = 7
    SupportShare        = ''
}
$script:TraySchema = @{
    AllowCleanTemp      = @{ Type = 'Bool' }
    AllowCollectLogs    = @{ Type = 'Bool' }
    AllowChangeSettings = @{ Type = 'Bool' }
    CollectDays         = @{ Type = 'Int'; Min = 1; Max = 365 }
    SupportShare        = @{ Type = 'String' }
}

function ConvertTo-DLUASetting
{
    <#
        .SYNOPSIS
            Validates one raw value against the tray schema. Returns @{ Valid; Value } so an
            invalid value lets the next source win, as the engine's reader does.
    #>
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory)] [string]$Name,
        [AllowNull()] [object]$Value
    )

    $invalid = @{ Valid = $false; Value = $null }
    if ($null -eq $Value) { return $invalid }
    $schema = $script:TraySchema[$Name]
    switch ($schema.Type)
    {
        'String'
        {
            return @{ Valid = $true; Value = ([string]$Value).Trim() }
        }
        default
        {
            $number = 0
            if (-not [int]::TryParse([string]$Value, [ref]$number)) { return $invalid }
            if ($schema.Type -eq 'Bool')
            {
                if ($number -ne 0 -and $number -ne 1) { return $invalid }
            }
            elseif ($number -lt $schema.Min -or $number -gt $schema.Max) { return $invalid }
            return @{ Valid = $true; Value = $number }
        }
    }
}

function Read-DLUARegistryLayer
{
    <#
        .SYNOPSIS
            Raw values of one registry key as a hashtable (empty when the key is absent). The
            64-bit view is used so HKLM\SOFTWARE\DeadLoad is the key the installer wrote even if
            a 32-bit host runs this script.
    #>
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory)] [Microsoft.Win32.RegistryHive]$Hive,
        [Parameter(Mandatory)] [string]$SubKey
    )

    $values = @{}
    $view = [Microsoft.Win32.RegistryView]::Default
    if ([Environment]::Is64BitOperatingSystem) { $view = [Microsoft.Win32.RegistryView]::Registry64 }
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey($Hive, $view)
    try
    {
        $key = $base.OpenSubKey($SubKey, $false)
        if ($null -eq $key) { return $values }
        try
        {
            foreach ($name in $key.GetValueNames()) { $values[$name] = $key.GetValue($name) }
        }
        finally { $key.Dispose() }
    }
    finally { $base.Dispose() }
    return $values
}

function Read-DLUAPolicyFile
{
    # Parsed, never dot-sourced or executed: SafeGetValue accepts only literal data.
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [string]$Path)

    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    if ($errors -and $errors.Count -gt 0) { throw ('Test tray policy file does not parse: {0}' -f $Path) }
    $table = $ast.Find({ $args[0] -is [System.Management.Automation.Language.HashtableAst] }, $false)
    if ($null -eq $table) { return @{} }
    return $table.SafeGetValue()
}

function Get-DLUATrayPolicy
{
    <#
        .SYNOPSIS
            Effective tray values this script needs, each with its source.

        .DESCRIPTION
            DEADLOAD_TEST_TRAYPOLICY (path to a .psd1) replaces every registry layer when it is
            set, so tests can prove the Disabled path without writing HKLM. It is a test seam
            only: a value that is not a readable .psd1 fails the action instead of silently
            falling back to the registry.
    #>
    [CmdletBinding()]
    param ()

    $layers = New-Object 'System.Collections.Generic.List[object]'
    $testPolicy = $env:DEADLOAD_TEST_TRAYPOLICY
    if ($testPolicy)
    {
        Write-Verbose ('Tray policy from the test override {0}; registry not read.' -f $testPolicy)
        $layers.Add(@{ Source = 'TestOverride'; Values = (Read-DLUAPolicyFile -Path $testPolicy) })
    }
    else
    {
        $layers.Add(@{ Source = 'Policy'; Values = (Read-DLUARegistryLayer -Hive LocalMachine -SubKey 'SOFTWARE\Policies\DeadLoad\Tray') })
        $layers.Add(@{ Source = 'UserPolicy'; Values = (Read-DLUARegistryLayer -Hive CurrentUser -SubKey 'SOFTWARE\Policies\DeadLoad\Tray') })
        $layers.Add(@{ Source = 'Local'; Values = (Read-DLUARegistryLayer -Hive LocalMachine -SubKey 'SOFTWARE\DeadLoad\Tray') })
    }

    $effective = [ordered]@{}
    $sources = [ordered]@{}
    foreach ($name in $script:TrayDefaults.Keys)
    {
        $effective[$name] = $script:TrayDefaults[$name]
        $sources[$name] = 'Default'
        foreach ($layer in $layers)
        {
            if (-not $layer.Values.ContainsKey($name)) { continue }
            $converted = ConvertTo-DLUASetting -Name $name -Value $layer.Values[$name]
            if (-not $converted.Valid)
            {
                Write-Verbose ('Tray setting {0} from {1} ignored: invalid value.' -f $name, $layer.Source)
                continue
            }
            $effective[$name] = $converted.Value
            $sources[$name] = $layer.Source
            break
        }
        Write-Verbose ('Tray setting {0} = {1} ({2})' -f $name, $effective[$name], $sources[$name])
    }
    $effective['Sources'] = $sources
    return [pscustomobject]$effective
}

function Get-DLUASourceText
{
    # Where a tray value came from, for a message: never "your administrator" on a standalone PC.
    param ([string]$Source)

    if ($Source -eq 'Policy' -or $Source -eq 'UserPolicy') { return 'by Group Policy' }
    return 'in this computer''s settings'
}

function Write-DLUAEvent
{
    <#
        .SYNOPSIS
            Writes one Application event under the DeadLoad source, only when the installer
            registered it: WriteEntry on a missing source would try to create it, which a
            standard user cannot do and an admin must not do from here.
    #>
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory)] [int]$Id,
        [Parameter(Mandatory)] [string]$Message
    )

    try
    {
        if (-not [System.Diagnostics.EventLog]::SourceExists('DeadLoad'))
        {
            Write-Verbose 'Event source DeadLoad not registered; event not written.'
            return
        }
        [System.Diagnostics.EventLog]::WriteEntry('DeadLoad', $Message, [System.Diagnostics.EventLogEntryType]::Information, $Id)
    }
    catch
    {
        # A standard user may be unable to search every log; the action result still stands.
        Write-Verbose ('Event {0} not written: {1}' -f $Id, $_.Exception.Message)
    }
}

function ConvertTo-DLUAJson
{
    <#
        .SYNOPSIS
            One compact JSON line, non-ASCII escaped as \uXXXX so the result survives whatever
            code page the redirected stdout uses (a user name with accents in a path).
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [System.Collections.IDictionary]$Result)

    $json = ([pscustomobject]$Result) | ConvertTo-Json -Compress -Depth 3
    return [regex]::Replace($json, '[^\x00-\x7F]', { param($match) '\u{0:x4}' -f [int][char]$match.Value })
}

function Invoke-DLUACleanTemp
{
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [System.Collections.IDictionary]$Result)

    $parameters = @{ Mode = 'User' }
    if ($NoEventLog) { $parameters['NoEventLog'] = $true }
    $engineWarnings = $null
    # Warnings would reach stdout under -File; they are counted into the message instead.
    $summary = @(Invoke-DeadLoad @parameters -WarningAction SilentlyContinue -WarningVariable engineWarnings) | Select-Object -Last 1
    if ($null -eq $summary) { throw 'The engine returned no run summary.' }

    $freed = [int64]0
    if ($summary.PSObject.Properties['Totals'] -and $null -ne $summary.Totals -and $summary.Totals.PSObject.Properties['FreedBytes'])
    {
        $freed = [int64]$summary.Totals.FreedBytes
    }
    $reason = $null
    if ($summary.PSObject.Properties['Reason']) { $reason = [string]$summary.Reason }

    # Skipped (nothing to do) is a success from the user's point of view.
    switch ([string]$summary.Result)
    {
        'Partial' { $Result.Result = 'Partial' }
        'Failed' { $Result.Result = 'Failed' }
        'Disabled' { $Result.Result = 'Disabled' }
        default { $Result.Result = 'Success' }
    }
    $Result.FreedBytes = $freed

    $message = 'Freed {0} from your temp files.' -f (Format-DLUABytes -Bytes $freed)
    # "Freed 0 bytes" reads like a failure; say why nothing went instead.
    if ($freed -eq 0 -and $Result.Result -eq 'Success') { $message = 'No temp files were old enough to remove.' }
    elseif ($freed -eq 0) { $message = 'No temp files were removed.' }
    if ($Result.Result -eq 'Disabled') { $message = 'Cleanup is turned off on this computer.' }
    elseif ($Result.Result -eq 'Failed') { $message = 'Temp cleanup failed.' }
    if ($reason) { $message = '{0} ({1})' -f $message, $reason }
    if (@($engineWarnings).Count -gt 0) { $message = '{0} {1} warning(s).' -f $message, @($engineWarnings).Count }
    $Result.Message = $message
    Write-Verbose $message

    if (-not $NoEventLog)
    {
        Write-DLUAEvent -Id 4001 -Message ('User temp cleanup (tray): result {0}, freed {1} bytes. {2}' -f $Result.Result, $freed, $message)
    }
}

function Invoke-DLUACollectLogs
{
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory)] [System.Collections.IDictionary]$Result,
        [Parameter(Mandatory)] [pscustomobject]$Policy
    )

    $desktop = [Environment]::GetFolderPath('Desktop')
    $destination = $desktop
    $note = $null
    if ($Policy.SupportShare)
    {
        # An unreachable share is not an error: the user still gets a bundle on the Desktop.
        if ([System.IO.Directory]::Exists($Policy.SupportShare)) { $destination = $Policy.SupportShare }
        else { $note = 'The support share is not reachable, so the file was saved to your Desktop.' }
    }
    Write-Verbose ('Support bundle destination: {0}' -f $destination)

    $bundleWarnings = $null
    $zip = @(Export-DeadLoadSupportBundle -Days $Policy.CollectDays -Destination $destination -WarningAction SilentlyContinue -WarningVariable bundleWarnings) | Select-Object -Last 1
    if ($null -eq $zip) { throw 'No support bundle was created.' }

    $Result.Path = [string]$zip.FullName
    # "Not included: <file>" warnings are files left out; any other warning (the disk usage
    # summary, diagnostic.json) is a part of the bundle left out.
    $warnings = @($bundleWarnings | ForEach-Object { [string]$_ })
    $skipped = @($warnings | Where-Object { $_ -like 'Not included:*' }).Count
    $missingParts = $warnings.Count - $skipped
    if ($skipped -gt 0 -or $missingParts -gt 0)
    {
        $Result.Result = 'Partial'
        $parts = @()
        if ($skipped -gt 0) { $parts += ('{0} file(s) could not be included' -f $skipped) }
        if ($missingParts -gt 0) { $parts += 'the disk usage summary could not be added' }
        $message = 'Logs collected; {0}.' -f ($parts -join '; ')
    }
    else
    {
        $Result.Result = 'Success'
        $message = 'Logs collected.'
    }
    if ($note) { $message = '{0} {1}' -f $message, $note }
    $Result.Message = $message
    Write-Verbose $message
}

function Invoke-DLUAAnalyze
{
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [System.Collections.IDictionary]$Result)

    $parameters = @{}
    if ($AnalysisPath) { $parameters['Path'] = $AnalysisPath }
    if ($NoEventLog) { $parameters['NoEventLog'] = $true }
    $engineWarnings = $null
    $analysis = @(Invoke-DeadLoadAnalysis @parameters -WarningAction SilentlyContinue -WarningVariable engineWarnings) | Select-Object -Last 1
    if ($null -eq $analysis) { throw 'The engine returned no analysis.' }

    $Result.Path = [string]$analysis.Path
    $Result.AnalysisId = [string]$analysis.analysisId
    $Result.EstimatedBytes = [int64]$analysis.totals.estimatedBytes
    $Result.ItemCount = [int]$analysis.totals.itemCount
    switch ([string]$analysis.result)
    {
        'Disabled' { $Result.Result = 'Disabled'; $message = 'Cleanup is turned off on this computer.' }
        'Failed' { $Result.Result = 'Failed'; $message = 'The analysis failed.' }
        'Partial' { $Result.Result = 'Partial'; $message = 'The analysis stopped early: an estimated {0} in {1} item(s) found so far.' -f (Format-DLUABytes -Bytes $Result.EstimatedBytes), $Result.ItemCount }
        default { $Result.Result = 'Success'; $message = 'An estimated {0} in {1} item(s) can be cleaned.' -f (Format-DLUABytes -Bytes $Result.EstimatedBytes), $Result.ItemCount }
    }
    if ($analysis.reason -and $Result.Result -ne 'Success') { $message = '{0} ({1})' -f $message, $analysis.reason }
    if (@($engineWarnings).Count -gt 0) { $message = '{0} {1} warning(s).' -f $message, @($engineWarnings).Count }
    $Result.Message = $message
    Write-Verbose $message
}

function Invoke-DLUAClean
{
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [System.Collections.IDictionary]$Result)

    # powershell.exe -File passes "a,b" as one string; the engine splits it again.
    $ids = @($Categories | ForEach-Object { [string]$_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $parameters = @{ Category = $ids }
    if ($AnalysisPath) { $parameters['AnalysisPath'] = $AnalysisPath }
    if ($AnalysisId) { $parameters['AnalysisId'] = $AnalysisId }
    if ($NoEventLog) { $parameters['NoEventLog'] = $true }
    $engineWarnings = $null
    $cleanup = @(Invoke-DeadLoadCleanup @parameters -WarningAction SilentlyContinue -WarningVariable engineWarnings) | Select-Object -Last 1
    if ($null -eq $cleanup) { throw 'The engine returned no cleanup report.' }

    # No report is written for a refusal: Path stays null.
    if ($cleanup.Path) { $Result.Path = [string]$cleanup.Path }
    $Result.FreedBytes = [int64]$cleanup.freedBytes
    $Result.DeletedCount = [int]$cleanup.deletedCount
    $Result.SkippedCount = [int]$cleanup.skippedCount
    $freed = Format-DLUABytes -Bytes $Result.FreedBytes
    switch ([string]$cleanup.result)
    {
        'Refused' { $Result.Result = 'Refused'; $message = 'Nothing was deleted: {0}' -f $cleanup.reason }
        'Disabled' { $Result.Result = 'Disabled'; $message = 'Cleanup is turned off on this computer.' }
        'ReportOnly' { $Result.Result = 'ReportOnly'; $message = 'This was a measure-only run, so nothing was deleted.' }
        'Failed' { $Result.Result = 'Failed'; $message = 'The cleanup failed after recovering {0}. ({1})' -f $freed, $cleanup.reason }
        'Partial' { $Result.Result = 'Partial'; $message = 'Recovered {0}; {1} item(s) were skipped.' -f $freed, $Result.SkippedCount }
        default { $Result.Result = 'Success'; $message = 'Recovered {0}.' -f $freed }
    }
    if (@($engineWarnings).Count -gt 0) { $message = '{0} {1} warning(s).' -f $message, @($engineWarnings).Count }
    $Result.Message = $message
    Write-Verbose $message

    if (-not $NoEventLog -and $Result.Result -ne 'Refused')
    {
        Write-DLUAEvent -Id 4003 -Message ('User cleanup review (tray): result {0}, categories {1}, deleted {2}, skipped {3}, freed {4} bytes.' -f $Result.Result, ($ids -join ','), $Result.DeletedCount, $Result.SkippedCount, $Result.FreedBytes)
    }
}

function ConvertTo-DLUAText
{
    # One display string per value: lists joined with "; ", switches as 1 or 0.
    param ([AllowNull()] [object]$Value)

    if ($null -eq $Value) { return $null }
    if ($Value -is [string]) { return $Value }
    if ($Value -is [bool]) { if ($Value) { return '1' } return '0' }
    if ($Value -is [System.Collections.IEnumerable]) { return (@($Value | ForEach-Object { [string]$_ }) -join '; ') }
    return [string]$Value
}

function Invoke-DLUAConfiguration
{
    <#
        .SYNOPSIS
            Writes the effective configuration (Get-DeadLoadConfiguration -Trace) to a JSON file
            and reports its path: 300 and more rows do not belong on one stdout line.
    #>
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory)] [System.Collections.IDictionary]$Result,
        [AllowNull()] [object]$Module
    )

    $engineWarnings = $null
    $rows = @(Get-DeadLoadConfiguration -Trace -WarningAction SilentlyContinue -WarningVariable engineWarnings)
    $settings = New-Object 'System.Collections.Generic.List[object]'
    $rejected = 0
    foreach ($row in $rows)
    {
        $reason = $null
        if ($row.PSObject.Properties['Reason']) { $reason = [string]$row.Reason }
        $source = [string]$row.Source
        if ($source -like 'Rejected:*') { $rejected++ }
        $settings.Add([pscustomobject][ordered]@{ name = [string]$row.Name; value = (ConvertTo-DLUAText -Value $row.Value); source = $source; reason = $reason })
    }

    $engineVersion = $null
    if ($null -ne $Module) { $engineVersion = [string]$Module.Version }
    # What the Settings editor needs beside the values: the settings the window may change, with
    # the catalog's type and range, and the categories with their text and risk tier.
    $info = & $Module { Get-DLWindowSettingInfo }
    $document = [pscustomobject][ordered]@{
        schemaVersion = 1
        product       = 'DeadLoad'
        engineVersion = $engineVersion
        createdUtc    = [DateTime]::UtcNow.ToString('o')
        settings      = $settings.ToArray()
        editable      = @($info.Settings)
        categories    = @($info.Categories)
    }

    $target = $OutputPath
    if (-not $target) { $target = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'DeadLoad\configuration.json' }
    Write-DLUAJsonFile -Path $target -Document $document

    $Result.Path = $target
    $Result.EngineVersion = $engineVersion
    $Result.SettingCount = $settings.Count - $rejected
    $Result.RejectedCount = $rejected
    $Result.Result = 'Success'
    $message = '{0} setting(s) read; {1} value(s) ignored.' -f $Result.SettingCount, $rejected
    if (@($engineWarnings).Count -gt 0) { $message = '{0} {1} warning(s).' -f $message, @($engineWarnings).Count }
    $Result.Message = $message
    Write-Verbose $message
}

function Write-DLUAJsonFile
{
    <#
        .SYNOPSIS
            Writes a JSON document atomically (write then rename, so the window never reads half
            a file), UTF-8 without a byte order mark.

        .PARAMETER ParentMustExist
            The ApplySettings result: Initialize-DLUAResultFolder makes only the file's own folder.
    #>
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory)] [string]$Path,
        [Parameter(Mandatory)] [object]$Document,
        [switch]$ParentMustExist
    )

    $folder = Split-Path -Path $Path -Parent
    if ($ParentMustExist) { Initialize-DLUAResultFolder -Path $Path }
    elseif (-not [System.IO.Directory]::Exists($folder)) { [void][System.IO.Directory]::CreateDirectory($folder) }
    $temporary = $Path + '.tmp'
    [System.IO.File]::WriteAllText($temporary, ($Document | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding $false))
    if ([System.IO.File]::Exists($Path)) { [System.IO.File]::Replace($temporary, $Path, [NullString]::Value) }
    else { [System.IO.File]::Move($temporary, $Path) }
}

function Initialize-DLUAResultFolder
{
    # Makes the ApplySettings result file's own folder, never a missing parent above it: the
    # elevated action must not build a folder tree where the installer made none.
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [string]$Path)

    $folder = Split-Path -Path $Path -Parent
    if ([System.IO.Directory]::Exists($folder)) { return }
    if (-not [System.IO.Directory]::Exists((Split-Path -Path $folder -Parent)))
    {
        throw ('The result folder {0} cannot be created: its parent does not exist.' -f $folder)
    }
    [void][System.IO.Directory]::CreateDirectory($folder)
}

function ConvertFrom-DLUAChanges
{
    <#
        .SYNOPSIS
            Decodes -Changes (base64 of a UTF-8 JSON array) into the change objects. Anything
            else fails the whole request before a setting is touched.
    #>
    [CmdletBinding()]
    param ([AllowEmptyString()] [string]$Text)

    if (-not $Text) { throw 'No changes were passed (-Changes).' }
    if ($Text.Length -gt 65536) { throw 'The changes are longer than 64 KB.' }
    try
    {
        $bytes = [Convert]::FromBase64String($Text)
        $json = (New-Object System.Text.UTF8Encoding $false, $true).GetString($bytes)
    }
    catch { throw '-Changes is not base64 of UTF-8 text.' }
    if (-not $json.TrimStart().StartsWith('[')) { throw '-Changes is not a JSON array of changes.' }
    try { $parsed = ConvertFrom-Json -InputObject $json }
    catch { throw '-Changes is not a JSON array of changes.' }
    # Windows PowerShell 5.1 emits a JSON array as one object, PowerShell 7 enumerates it (and an
    # empty one as nothing); both end as one flat list here.
    $items = New-Object 'System.Collections.Generic.List[object]'
    foreach ($item in @($parsed)) { if ($null -ne $item) { $items.Add($item) } }
    return , $items.ToArray()
}

function Remove-DLUAOldResult
{
    # The result folder is the elevated account's; the user cannot remove what it wrote there,
    # so each Save prunes the tray's earlier result files (apply-<guid>.json) older than a day.
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [string]$Folder)

    try
    {
        if (-not [System.IO.Directory]::Exists($Folder)) { return }
        $cutoff = [DateTime]::UtcNow.AddDays(-1)
        foreach ($file in [System.IO.Directory]::GetFiles($Folder, 'apply-*.json'))
        {
            if ([System.IO.Path]::GetFileName($file) -notmatch '^apply-[0-9a-f]{32}\.json$') { continue }
            if ([System.IO.File]::GetLastWriteTimeUtc($file) -lt $cutoff) { [System.IO.File]::Delete($file) }
        }
    }
    catch
    {
        Write-Verbose ('Old settings results not pruned: {0}' -f $_.Exception.Message)
    }
}

function New-DLUAApplyDocument
{
    # The ApplySettings result file (docs/design/ENGINE-UI-CONTRACT.md section 11).
    param
    (
        [Parameter(Mandatory)] [System.Collections.IDictionary]$Result,
        [AllowNull()] [object]$Module,
        [AllowEmptyCollection()] [object[]]$Rows = @(),
        [AllowNull()] [object]$Schedule
    )

    $engineVersion = $null
    if ($null -ne $Module) { $engineVersion = [string]$Module.Version }
    $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    try { $account = $identity.Name }
    finally { $identity.Dispose() }
    return [pscustomobject][ordered]@{
        schemaVersion = 1
        product       = 'DeadLoad'
        engineVersion = $engineVersion
        createdUtc    = [DateTime]::UtcNow.ToString('o')
        account       = $account
        result        = $Result.Result
        message       = $Result.Message
        appliedCount  = $Result.AppliedCount
        rejectedCount = $Result.RejectedCount
        failedCount   = $Result.FailedCount
        schedule      = $Schedule
        changes       = @($Rows)
    }
}

function Invoke-DLUAApplySettings
{
    <#
        .SYNOPSIS
            The window's Save: applies the decoded changes through the engine (which checks
            elevation, the window's list, policy and the catalog itself), then writes the outcome
            of every change to -OutputPath.
    #>
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory)] [System.Collections.IDictionary]$Result,
        [Parameter(Mandatory)] [object]$Module,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Items
    )

    # The result folder comes first: a Save whose outcome cannot be reported changes nothing.
    if ($OutputPath) { Initialize-DLUAResultFolder -Path $OutputPath }
    $outcome = & $Module { param($List) Invoke-DLWindowSettingChange -Change $List } $Items
    $rows = @($outcome.Changes)
    $applied = @($rows | Where-Object { $_.status -eq 'Applied' -or $_.status -eq 'Unchanged' }).Count
    $rejected = @($rows | Where-Object { $_.status -eq 'Rejected' }).Count
    $failed = @($rows | Where-Object { $_.status -eq 'Failed' }).Count
    $Result.AppliedCount = $applied
    $Result.RejectedCount = $rejected
    $Result.FailedCount = $failed

    if ($rows.Count -eq 0) { $Result.Result = 'Refused'; $message = 'Nothing was saved: the request named no setting.' }
    elseif ($failed -gt 0) { $Result.Result = 'Failed'; $message = '{0} setting(s) saved; {1} could not be written; {2} rejected.' -f $applied, $failed, $rejected }
    elseif ($rejected -gt 0 -and $applied -gt 0) { $Result.Result = 'Partial'; $message = '{0} setting(s) saved; {1} rejected.' -f $applied, $rejected }
    elseif ($rejected -gt 0) { $Result.Result = 'Refused'; $message = 'Nothing was saved: {0} change(s) rejected.' -f $rejected }
    else { $Result.Result = 'Success'; $message = '{0} setting(s) saved.' -f $applied }
    if ($null -ne $outcome.Schedule -and -not $outcome.Schedule.ok) { $message = '{0} {1}' -f $message, $outcome.Schedule.message }
    $Result.Message = $message
    Write-Verbose $message

    if ($OutputPath)
    {
        Remove-DLUAOldResult -Folder (Split-Path -Path $OutputPath -Parent)
        Write-DLUAJsonFile -Path $OutputPath -Document (New-DLUAApplyDocument -Result $Result -Module $Module -Rows $rows -Schedule $outcome.Schedule) -ParentMustExist
        $Result.Path = $OutputPath
    }
}

function Format-DLUABytes
{
    param ([int64]$Bytes)

    if ($Bytes -ge 1GB) { return ('{0:N1} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N0} KB' -f ($Bytes / 1KB)) }
    return ('{0} bytes' -f $Bytes)
}

# The shape is fixed per action so the tray can rely on it.
$result = [ordered]@{ Action = $Action; Result = 'Failed'; Message = '' }
switch ($Action)
{
    'CollectLogs' { $result.Path = $null }
    'Analyze' { $result.Path = $null; $result.AnalysisId = $null; $result.EstimatedBytes = [int64]0; $result.ItemCount = 0 }
    'Clean' { $result.Path = $null; $result.FreedBytes = [int64]0; $result.DeletedCount = 0; $result.SkippedCount = 0 }
    'Configuration' { $result.Path = $null; $result.EngineVersion = $null; $result.SettingCount = 0; $result.RejectedCount = 0 }
    'ApplySettings' { $result.Path = $null; $result.AppliedCount = 0; $result.RejectedCount = 0; $result.FailedCount = 0 }
    default { $result.FreedBytes = [int64]0 }
}
$exitCode = 0
$module = $null

try
{
    $policy = $null
    $disabled = $false
    # Configuration only reads the effective configuration, policy included: no switch gates it.
    # ApplySettings runs elevated for an administrator who approved it; only AllowChangeSettings
    # gates it (D40), so a stale window, or the command line started by hand, cannot save what
    # the setting turned off.
    if ($Action -eq 'ApplySettings')
    {
        $policy = Get-DLUATrayPolicy
        if ([int]$policy.AllowChangeSettings -ne 1)
        {
            $disabled = $true
            $result.Result = 'Refused'
            $result.Message = 'Nothing was saved: changing settings in the DeadLoad window is turned off {0}. An administrator can still use Set-DeadLoadSetting.' -f (Get-DLUASourceText -Source $policy.Sources['AllowChangeSettings'])
            $exitCode = 2
            Write-Verbose ('ApplySettings refused: AllowChangeSettings 0 ({0}).' -f $policy.Sources['AllowChangeSettings'])
            # The tray reads the outcome from the file: an elevated process's stdout does not reach it.
            if ($OutputPath)
            {
                Write-DLUAJsonFile -Path $OutputPath -Document (New-DLUAApplyDocument -Result $result -Module $null) -ParentMustExist
                $result.Path = $OutputPath
            }
        }
    }
    elseif ($Action -ne 'Configuration')
    {
        $policy = Get-DLUATrayPolicy
        # The review flow cleans the user's own files, as CleanTemp does: one policy gates both.
        $allowName = 'Allow' + $Action
        if ($Action -eq 'Analyze' -or $Action -eq 'Clean') { $allowName = 'AllowCleanTemp' }
        if ([int]$policy.$allowName -ne 1)
        {
            $disabled = $true
            $result.Result = 'Disabled'
            $result.Message = 'This action is turned off {0}.' -f (Get-DLUASourceText -Source $policy.Sources[$allowName])
            Write-Verbose ('{0} disabled by {1}.' -f $Action, $policy.Sources[$allowName])
        }
    }
    if (-not $disabled)
    {
        # Decoded before the module loads: a malformed request changes nothing.
        $items = $null
        if ($Action -eq 'ApplySettings') { $items = ConvertFrom-DLUAChanges -Text $Changes }
        if (-not $ModulePath) { $ModulePath = Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) 'DeadLoad\DeadLoad.psd1' }
        $module = @(Import-Module -Name $ModulePath -ErrorAction Stop -Verbose:$false -PassThru) | Select-Object -First 1
        switch ($Action)
        {
            'CleanTemp' { Invoke-DLUACleanTemp -Result $result }
            'Analyze' { Invoke-DLUAAnalyze -Result $result }
            'Clean' { Invoke-DLUAClean -Result $result }
            'Configuration' { Invoke-DLUAConfiguration -Result $result -Module $module }
            'ApplySettings' { Invoke-DLUAApplySettings -Result $result -Module $module -Items $items }
            default { Invoke-DLUACollectLogs -Result $result -Policy $policy }
        }
        if ($result.Result -eq 'Refused' -or ($Action -eq 'ApplySettings' -and $result.Result -eq 'Partial')) { $exitCode = 2 }
        if ($Action -eq 'ApplySettings' -and $result.Result -eq 'Failed') { $exitCode = 1 }
    }
}
catch
{
    $result.Result = 'Failed'
    $result.Message = $_.Exception.Message
    Write-Verbose ('{0} failed: {1}' -f $Action, $_.Exception.Message)
    $exitCode = 1
    # The tray reads the outcome from the file (an elevated process's stdout does not reach
    # it), so a request that failed as a whole still says why there.
    if ($Action -eq 'ApplySettings' -and $OutputPath)
    {
        try
        {
            Write-DLUAJsonFile -Path $OutputPath -Document (New-DLUAApplyDocument -Result $result -Module $module) -ParentMustExist
            $result.Path = $OutputPath
        }
        catch { Write-Verbose ('Result file not written: {0}' -f $_.Exception.Message) }
    }
}

Write-Output (ConvertTo-DLUAJson -Result $result)
exit $exitCode
