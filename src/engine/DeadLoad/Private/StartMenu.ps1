function Repair-DLStartMenuEntry
{
    <#
        .SYNOPSIS
            D38: keeps one all-users Start menu entry in repair while its exe is installed:
            recreated when missing or when its target, arguments or icon differ.

        .DESCRIPTION
            The same shortcuts the installers write (Set-DLStartMenuShortcut and
            Get-DLStartMenuEntry in packaging\shared\DeadLoad.Install.psm1, which the engine
            does not ship with):
              DeadLoad             tray\DeadLoadTray.exe --open, the tray folder as working
                                   directory;
              DeadLoad diagnostic  tools\DeadLoad-Diagnostic.exe (D41, asInvoker: it runs as
                                   the signed-in user with no elevation prompt), the tools
                                   folder as working directory;
            each with its exe's icon.

            The all-users Start menu is writable only by administrators and SYSTEM, so no
            user-writable path is involved; a folder or shortcut that is a reparse point is
            still refused (section 8). Written under a temporary name in the same folder and
            renamed into place, so a half-written shortcut never appears.

        .OUTPUTS
            NotInstalled, Current, Created or Repaired. Throws on a refusal or a failed write.
    #>
    param
    (
        [Parameter(Mandatory)] [ValidateSet('DeadLoad', 'Diagnostic')] [string]$Entry,
        [string]$InstallPath,
        [Parameter(Mandatory)] [string]$Path
    )

    if (-not $InstallPath) { return 'NotInstalled' }
    if ($Entry -eq 'Diagnostic')
    {
        $workingDirectory = Join-Path $InstallPath 'tools'
        $exe = Join-Path $workingDirectory 'DeadLoad-Diagnostic.exe'
        $arguments = ''
        $description = 'Create a DeadLoad diagnostic: a zip for support that holds no names. No administrator rights needed.'
    }
    else
    {
        $workingDirectory = Join-Path $InstallPath 'tray'
        $exe = Join-Path $workingDirectory 'DeadLoadTray.exe'
        $arguments = '--open'
        $description = 'Open DeadLoad: free space, cleanup reports and settings.'
    }
    if (-not [System.IO.File]::Exists($exe)) { return 'NotInstalled' }
    $icon = '{0},0' -f $exe
    $folder = Split-Path -Path $Path -Parent
    if (-not [System.IO.Directory]::Exists($folder)) { throw ('{0} does not exist.' -f $folder) }
    if (([System.IO.File]::GetAttributes($folder) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { throw ('Refused: {0} is a reparse point.' -f $folder) }

    $shell = New-Object -ComObject 'WScript.Shell'
    try
    {
        $mode = 'Created'
        if ([System.IO.File]::Exists($Path))
        {
            if (([System.IO.File]::GetAttributes($Path) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { throw ('Refused: {0} is a reparse point.' -f $Path) }
            $current = $shell.CreateShortcut($Path)
            $same = [string]::Equals([string]$current.TargetPath, $exe, [System.StringComparison]::OrdinalIgnoreCase) -and
                [string]::Equals([string]$current.Arguments, $arguments, [System.StringComparison]::OrdinalIgnoreCase) -and
                [string]::Equals([string]$current.IconLocation, $icon, [System.StringComparison]::OrdinalIgnoreCase)
            [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($current)
            if ($same) { return 'Current' }
            $mode = 'Repaired'
        }
        # WScript.Shell saves only names that end in .lnk.
        $temporary = Join-Path $folder ('DeadLoad.{0}.tmp.lnk' -f [guid]::NewGuid().ToString('N'))
        try
        {
            $link = $shell.CreateShortcut($temporary)
            $link.TargetPath = $exe
            $link.Arguments = $arguments
            $link.IconLocation = $icon
            $link.WorkingDirectory = $workingDirectory
            $link.Description = $description
            $link.Save()
            [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($link)
            # [NullString]: PowerShell would pass $null as an empty path, which Replace refuses.
            if ([System.IO.File]::Exists($Path)) { [System.IO.File]::Replace($temporary, $Path, [NullString]::Value) }
            else { [System.IO.File]::Move($temporary, $Path) }
        }
        finally
        {
            if ([System.IO.File]::Exists($temporary)) { [System.IO.File]::Delete($temporary) }
        }
        return $mode
    }
    finally
    {
        [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($shell)
    }
}

function Repair-DLStartMenuShortcut
{
    <#
        .SYNOPSIS
            D38: the Maintenance run keeps both all-users Start menu entries, "DeadLoad" and
            "DeadLoad diagnostic", in repair while DeadLoad is installed (InstallPath in
            HKLM\SOFTWARE\DeadLoad and the entry's exe present). Product upkeep, not cleanup: the
            caller runs it in report-only mode too, never under -WhatIf.

        .OUTPUTS
            One line for the run log, e.g. "DeadLoad Current; DeadLoad diagnostic Created". An
            entry that cannot be repaired is reported as "failed (<reason>)" without stopping the
            other.
    #>
    param
    (
        [string]$InstallPath = [string](Get-DLRegistryKeyValues -Root Local)['InstallPath'],
        [string]$Folder = [Environment]::GetFolderPath([Environment+SpecialFolder]::CommonPrograms)
    )

    $parts = foreach ($entry in @(@('DeadLoad', 'DeadLoad.lnk'), @('Diagnostic', 'DeadLoad diagnostic.lnk')))
    {
        $label = [System.IO.Path]::GetFileNameWithoutExtension($entry[1])
        try { '{0} {1}' -f $label, (Repair-DLStartMenuEntry -Entry $entry[0] -InstallPath $InstallPath -Path (Join-Path $Folder $entry[1])) }
        catch { '{0} failed ({1})' -f $label, $_.Exception.Message }
    }
    return ($parts -join '; ')
}
