function Repair-DLStartMenuShortcut
{
    <#
        .SYNOPSIS
            D38: the Maintenance run keeps the all-users Start menu shortcut "DeadLoad" in repair
            while DeadLoad is installed (InstallPath in HKLM\SOFTWARE\DeadLoad and the tray exe
            present): recreated when missing or when its target, arguments or icon differ.

        .DESCRIPTION
            The same shortcut the installers write (Set-DLStartMenuShortcut in
            packaging\shared\DeadLoad.Install.psm1, which the engine does not ship with): the tray
            exe with --open, its icon, the tray folder as working directory. Product upkeep, not
            cleanup: the caller runs it in report-only mode too, never under -WhatIf.

            The all-users Start menu is writable only by administrators and SYSTEM, so no
            user-writable path is involved; a folder or shortcut that is a reparse point is
            still refused (section 8). Written under a temporary name in the same folder and
            renamed into place, so a half-written shortcut never appears.

        .OUTPUTS
            NotInstalled, Current, Created or Repaired. Throws on a refusal or a failed write.
    #>
    param
    (
        [string]$InstallPath = [string](Get-DLRegistryKeyValues -Root Local)['InstallPath'],
        [string]$Path = (Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::CommonPrograms)) 'DeadLoad.lnk')
    )

    if (-not $InstallPath) { return 'NotInstalled' }
    $trayFolder = Join-Path $InstallPath 'tray'
    $exe = Join-Path $trayFolder 'DeadLoadTray.exe'
    if (-not [System.IO.File]::Exists($exe)) { return 'NotInstalled' }
    $arguments = '--open'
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
            $link.WorkingDirectory = $trayFolder
            $link.Description = 'Open DeadLoad: free space, cleanup reports and settings.'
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
