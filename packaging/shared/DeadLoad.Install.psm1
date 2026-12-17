<#
    .SYNOPSIS
        Install, upgrade and uninstall helpers shared by both DeadLoad packages: the Chocolatey
        package and the setup EXE (a PSAppDeployToolkit package).

    .DESCRIPTION
        Install-DLProduct and Uninstall-DLProduct hold the one install and uninstall sequence;
        chocolateyInstall.ps1, chocolateyUninstall.ps1 and the setup's Invoke-AppDeployToolkit.ps1
        only gather options and call them, so both packages install, upgrade and uninstall the
        same way. The step functions stay small so each can be unit tested against a %TEMP%
        sandbox or an HKCU test key: each takes the root path it changes as a parameter, and
        every state change is behind SupportsShouldProcess. build/Build.ps1 imports it for
        Get-DLManifestData, Copy-DLTree and Remove-DLProductTree.

        The build copies this file into the Chocolatey package (tools\) and into the setup
        package (SupportFiles\).

        Runs under Windows PowerShell 5.1 (Chocolatey, PSADT) and PowerShell 7 (build, tests).
#>

Set-StrictMode -Version 2.0

$script:DLLegacyProductCode = '{DCD33BCE-C996-4E9B-9044-B77CCCB33EAD}'
$script:DLDefaultUninstallRoots = @(
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
)
# Well-known SIDs, never account names: names are localized on non-English Windows.
$script:DLSidSystem = 'S-1-5-18'
$script:DLSidAdministrators = 'S-1-5-32-544'
$script:DLSidUsers = 'S-1-5-32-545'
$script:DLPackageSwitches = @('NoTray', 'ReportOnly', 'InstallAdmxLocally', 'PurgeData')
# Apps and features entry the setup EXE writes (64-bit view; the installers refuse a 32-bit host).
$script:DLUninstallKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\DeadLoad'
$script:DLSetupExeName = 'DeadLoad-Setup.exe'
$script:DLProjectUrl = 'https://github.com/DailenG/DeadLoad'
# The tray's switch that opens the DeadLoad window (docs/design/ENGINE-UI-CONTRACT.md section 12).
$script:DLTrayOpenSwitch = '--open'
$script:DLShortcutDescription = 'Open DeadLoad: free space, cleanup reports and settings.'
$script:DLDiagnosticShortcutDescription = 'Create a DeadLoad diagnostic: a zip for support that holds no names. No administrator rights needed.'
# Task Scheduler's result while a task has not run yet (SCHED_S_TASK_HAS_NOT_RUN).
$script:DLTaskHasNotRun = 267011

function Test-DLReparsePoint
{
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [System.IO.FileSystemInfo]$Item)
    return (($Item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
}

function Get-DLManifestData
{
    <#
        .SYNOPSIS
            Reads a .psd1 data file without executing it (Import-PowerShellDataFile does not
            exist on 5.1).
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [string]$Path)

    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    if ($errors -and $errors.Count -gt 0) { throw ('Cannot parse {0}: {1}' -f $Path, $errors[0].Message) }
    $table = $ast.Find({ $args[0] -is [System.Management.Automation.Language.HashtableAst] }, $false)
    if (-not $table) { throw ('No hashtable in {0}' -f $Path) }
    return $table.SafeGetValue()
}

function Get-DLPackageOptions
{
    <#
        .SYNOPSIS
            Normalizes Chocolatey package parameters (Get-PackageParameters output) into
            NoTray, ReportOnly, InstallAdmxLocally and PurgeData.

        .DESCRIPTION
            A bare switch (/NoTray) arrives as the string 'true'. Names are case-insensitive.
            An unknown name is a warning (a typo must not fail a fleet upgrade); an unreadable
            value is an error (a switch must never be guessed). ReportOnly is $null when not
            given, because /ReportOnly:0 (clear the local value) must differ from leaving an
            administrator's value alone; the others are $false when not given.
    #>
    [CmdletBinding()]
    param ([System.Collections.IDictionary]$Parameters = @{})

    $options = [ordered]@{}
    foreach ($name in $script:DLPackageSwitches) { $options[$name] = $false }
    $options['ReportOnly'] = $null

    foreach ($key in @($Parameters.Keys))
    {
        $match = $script:DLPackageSwitches | Where-Object { $_ -eq [string]$key } | Select-Object -First 1
        if (-not $match)
        {
            Write-Warning ('Unknown package parameter /{0} ignored. Known: /{1}' -f $key, ($script:DLPackageSwitches -join ', /'))
            continue
        }
        $value = $Parameters[$key]
        if ($value -is [bool]) { $options[$match] = $value; continue }
        $text = ([string]$value).Trim()
        if (@('', 'true', '1', 'yes') -contains $text) { $options[$match] = $true }
        elseif (@('false', '0', 'no') -contains $text) { $options[$match] = $false }
        else { throw ('Package parameter /{0} has an unreadable value: {1}' -f $match, $text) }
    }
    return [pscustomobject]$options
}

function Remove-DLProductTree
{
    <#
        .SYNOPSIS
            Deletes a folder tree DeadLoad (or the legacy product) owns, refusing the whole
            tree when the folder or anything below it is a reparse point.

        .DESCRIPTION
            The engine's rule (never recurse a target, never follow a link) protects user
            data. This is the one place a whole tree is removed, and only for folders the
            product itself created (install folder, its upgrade siblings, legacy install
            folders, build output). Walking first and refusing on any junction or symlink means
            a planted link can never redirect the delete outside the product folder. Files and
            folders are then deleted by full path, deepest first, without following anything.
            Returns $true when removed, $false when absent or WhatIf; throws on a refusal.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param ([Parameter(Mandatory)] [string]$Path)

    if (-not [System.IO.Directory]::Exists($Path)) { return $false }
    $root = New-Object System.IO.DirectoryInfo $Path
    if (Test-DLReparsePoint -Item $root) { throw ('Refused: {0} is a reparse point.' -f $Path) }

    $directories = New-Object 'System.Collections.Generic.List[string]'
    $files = New-Object 'System.Collections.Generic.List[string]'
    $stack = New-Object 'System.Collections.Generic.Stack[System.IO.DirectoryInfo]'
    $stack.Push($root)
    while ($stack.Count -gt 0)
    {
        $directory = $stack.Pop()
        $directories.Add($directory.FullName)
        foreach ($entry in $directory.GetFileSystemInfos())
        {
            if (Test-DLReparsePoint -Item $entry) { throw ('Refused: {0} contains the reparse point {1}.' -f $Path, $entry.FullName) }
            if ($entry -is [System.IO.DirectoryInfo]) { $stack.Push($entry) } else { $files.Add($entry.FullName) }
        }
    }

    if (-not $PSCmdlet.ShouldProcess($Path, 'Delete product folder')) { return $false }
    foreach ($file in $files)
    {
        [System.IO.File]::SetAttributes($file, [System.IO.FileAttributes]::Normal)
        [System.IO.File]::Delete($file)
    }
    # A parent is always listed before its children, so the reverse order is deepest first.
    for ($i = $directories.Count - 1; $i -ge 0; $i--) { [System.IO.Directory]::Delete($directories[$i], $false) }
    return $true
}

function Copy-DLTree
{
    # Copies a package folder; links in the source are skipped, never followed.
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [string]$Source, [Parameter(Mandatory)] [string]$Destination)

    $sourceRoot = (New-Object System.IO.DirectoryInfo $Source).FullName.TrimEnd('\')
    $stack = New-Object 'System.Collections.Generic.Stack[string]'
    $stack.Push($sourceRoot)
    while ($stack.Count -gt 0)
    {
        $directory = $stack.Pop()
        $target = $Destination + $directory.Substring($sourceRoot.Length)
        [void][System.IO.Directory]::CreateDirectory($target)
        foreach ($entry in (New-Object System.IO.DirectoryInfo $directory).GetFileSystemInfos())
        {
            if (Test-DLReparsePoint -Item $entry) { Write-Warning ('Skipped link in payload: {0}' -f $entry.FullName); continue }
            if ($entry -is [System.IO.DirectoryInfo]) { $stack.Push($entry.FullName); continue }
            # *.exe.ignore files only stop Chocolatey from shimming the exe; not product files.
            if ($entry.Name -like '*.exe.ignore') { continue }
            [System.IO.File]::Copy($entry.FullName, (Join-Path $target $entry.Name), $true)
        }
    }
}

function Update-DLTreeInPlace
{
    <#
        Fallback when a folder cannot be swapped because a file in it is in use (a running
        tray holds DeadLoadTray.exe open; closing it would interrupt the user). A file in use
        can still be renamed, so it is moved aside as *.dlold-<id> and the new copy written;
        the leftover goes at the next install or upgrade.
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [string]$Source, [Parameter(Mandatory)] [string]$Destination)

    $sourceRoot = (New-Object System.IO.DirectoryInfo $Source).FullName.TrimEnd('\')
    $destinationRoot = (New-Object System.IO.DirectoryInfo $Destination).FullName.TrimEnd('\')
    $wanted = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $stack = New-Object 'System.Collections.Generic.Stack[string]'
    $stack.Push($sourceRoot)
    while ($stack.Count -gt 0)
    {
        $directory = $stack.Pop()
        $relativeDirectory = $directory.Substring($sourceRoot.Length)
        [void]$wanted.Add($relativeDirectory)
        [void][System.IO.Directory]::CreateDirectory($destinationRoot + $relativeDirectory)
        foreach ($entry in (New-Object System.IO.DirectoryInfo $directory).GetFileSystemInfos())
        {
            if ($entry -is [System.IO.DirectoryInfo]) { $stack.Push($entry.FullName); continue }
            $relative = $entry.FullName.Substring($sourceRoot.Length)
            [void]$wanted.Add($relative)
            $target = $destinationRoot + $relative
            try { [System.IO.File]::Copy($entry.FullName, $target, $true) }
            catch
            {
                $aside = '{0}.dlold-{1}' -f $target, [guid]::NewGuid().ToString('N')
                [System.IO.File]::Move($target, $aside)
                [System.IO.File]::Copy($entry.FullName, $target, $true)
                Write-Warning ('{0} was in use; the old copy stays as {1} until the next install.' -f $target, $aside)
            }
        }
    }

    # Files the new payload no longer has; links are never entered.
    $stack.Push($destinationRoot)
    while ($stack.Count -gt 0)
    {
        $directory = $stack.Pop()
        foreach ($entry in (New-Object System.IO.DirectoryInfo $directory).GetFileSystemInfos())
        {
            if (Test-DLReparsePoint -Item $entry) { continue }
            $relative = $entry.FullName.Substring($destinationRoot.Length)
            if ($entry -is [System.IO.DirectoryInfo]) { $stack.Push($entry.FullName); continue }
            if ($wanted.Contains($relative) -or $entry.Name -match '\.dlold-[0-9a-f]{32}$') { continue }
            try { [System.IO.File]::Delete($entry.FullName) }
            catch
            {
                [System.IO.File]::Move($entry.FullName, ('{0}.dlold-{1}' -f $entry.FullName, [guid]::NewGuid().ToString('N')))
            }
        }
    }
}

function Remove-DLStaleUpgradeItems
{
    # Leftovers of an interrupted or in-use upgrade: <folder>.new-<id> and <folder>.old-<id>
    # siblings, and *.dlold-<id> files inside the installed folders.
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [string]$Destination, [Parameter(Mandatory)] [string[]]$Folder)

    $pattern = '^({0})\.(new|old)-[0-9a-f]{{32}}$' -f (($Folder | ForEach-Object { [regex]::Escape($_) }) -join '|')
    foreach ($entry in (New-Object System.IO.DirectoryInfo $Destination).GetDirectories())
    {
        if ($entry.Name -notmatch $pattern) { continue }
        try { [void](Remove-DLProductTree -Path $entry.FullName -Confirm:$false) }
        catch { Write-Warning ('Could not remove {0}: {1}' -f $entry.FullName, $_.Exception.Message) }
    }
    foreach ($name in $Folder)
    {
        $root = Join-Path $Destination $name
        if (-not [System.IO.Directory]::Exists($root)) { continue }
        $stack = New-Object 'System.Collections.Generic.Stack[string]'
        $stack.Push($root)
        while ($stack.Count -gt 0)
        {
            foreach ($entry in (New-Object System.IO.DirectoryInfo $stack.Pop()).GetFileSystemInfos())
            {
                if (Test-DLReparsePoint -Item $entry) { continue }
                if ($entry -is [System.IO.DirectoryInfo]) { $stack.Push($entry.FullName); continue }
                if ($entry.Name -notmatch '\.dlold-[0-9a-f]{32}$') { continue }
                try { [System.IO.File]::Delete($entry.FullName) } catch { Write-Verbose ('Still in use: {0}' -f $entry.FullName) }
            }
        }
    }
}

function Install-DLPayload
{
    <#
        .SYNOPSIS
            Installs the package payload folders (engine, tray, policy, tools) into the install folder.

        .DESCRIPTION
            Each folder is copied to a <name>.new-<id> sibling first and then swapped in by
            two renames, so a task starting mid-upgrade sees either the old or the new engine,
            never a half-copied one. Folders missing from the source are left as they are;
            anything else in the destination (and ProgramData, which this never touches) is
            kept. When a folder cannot be renamed because a file in it is in use, it is updated
            file by file instead (Update-DLTreeInPlace). Idempotent.

        .OUTPUTS
            One row per folder: Folder, Path, Mode (Created, Replaced, InPlace, Missing, WhatIf).
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param
    (
        [Parameter(Mandatory)] [string]$Source,
        [Parameter(Mandatory)] [string]$Destination,
        [string[]]$Folder = @('engine', 'tray', 'policy', 'tools')
    )

    if (-not [System.IO.Directory]::Exists($Source)) { throw ('Payload not found: {0}' -f $Source) }
    if ($PSCmdlet.ShouldProcess($Destination, 'Create install folder'))
    {
        [void][System.IO.Directory]::CreateDirectory($Destination)
        Remove-DLStaleUpgradeItems -Destination $Destination -Folder $Folder
    }

    foreach ($name in $Folder)
    {
        $from = Join-Path $Source $name
        $target = Join-Path $Destination $name
        if (-not [System.IO.Directory]::Exists($from))
        {
            Write-Verbose ('Payload has no {0} folder; {1} left as it is.' -f $name, $target)
            [pscustomobject]@{ Folder = $name; Path = $target; Mode = 'Missing' }
            continue
        }
        if (-not $PSCmdlet.ShouldProcess($target, ('Install {0} from {1}' -f $name, $from)))
        {
            [pscustomobject]@{ Folder = $name; Path = $target; Mode = 'WhatIf' }
            continue
        }

        $id = [guid]::NewGuid().ToString('N')
        $staging = Join-Path $Destination ('{0}.new-{1}' -f $name, $id)
        Copy-DLTree -Source $from -Destination $staging

        $mode = 'Created'
        $old = $null
        if ([System.IO.Directory]::Exists($target))
        {
            if (Test-DLReparsePoint -Item (New-Object System.IO.DirectoryInfo $target)) { throw ('Refused: {0} is a reparse point.' -f $target) }
            $old = Join-Path $Destination ('{0}.old-{1}' -f $name, $id)
            try
            {
                [System.IO.Directory]::Move($target, $old)
                $mode = 'Replaced'
            }
            catch
            {
                Write-Verbose ('{0} could not be swapped ({1}); updating in place.' -f $target, $_.Exception.Message)
                Update-DLTreeInPlace -Source $staging -Destination $target
                [void](Remove-DLProductTree -Path $staging -Confirm:$false)
                [pscustomobject]@{ Folder = $name; Path = $target; Mode = 'InPlace' }
                continue
            }
        }

        try { [System.IO.Directory]::Move($staging, $target) }
        catch
        {
            if ($old) { [System.IO.Directory]::Move($old, $target) }
            throw
        }
        if ($old)
        {
            try { [void](Remove-DLProductTree -Path $old -Confirm:$false) }
            catch { Write-Warning ('Old copy kept at {0}: {1}' -f $old, $_.Exception.Message) }
        }
        [pscustomobject]@{ Folder = $name; Path = $target; Mode = $mode }
    }
}

function Set-DLDirectorySecurity
{
    # DirectoryInfo.SetAccessControl is an instance method on .NET Framework and an extension
    # method (invisible to PowerShell) on .NET Core.
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [string]$Path, [Parameter(Mandatory)] [System.Security.AccessControl.DirectorySecurity]$Security)

    $info = New-Object System.IO.DirectoryInfo $Path
    $extensions = 'System.IO.FileSystemAclExtensions' -as [type]
    if ($extensions) { $extensions::SetAccessControl($info, $Security) } else { $info.SetAccessControl($Security) }
}

function Set-DLDataAcl
{
    <#
        .SYNOPSIS
            Creates the data folder (%ProgramData%\DeadLoad) with its protected ACL: inheritance
            broken, SYSTEM and Administrators full control, Users read and execute, owner
            Administrators (SR-8: nothing the engine reads is user-writable).

        .PARAMETER OwnerSid
            Owner to set (default Administrators). Empty leaves the owner as it is. Tests pass
            their own SID because a non-elevated token may not assign Administrators.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param
    (
        [Parameter(Mandatory)] [string]$Path,
        [AllowEmptyString()] [string]$OwnerSid = 'S-1-5-32-544'
    )

    if (-not $PSCmdlet.ShouldProcess($Path, 'Create folder and apply protected ACL')) { return }
    $info = [System.IO.Directory]::CreateDirectory($Path)
    if (Test-DLReparsePoint -Item $info) { throw ('Refused: {0} is a reparse point.' -f $Path) }

    $security = New-Object System.Security.AccessControl.DirectorySecurity
    $security.SetAccessRuleProtection($true, $false)
    $inherit = [System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
    $propagation = [System.Security.AccessControl.PropagationFlags]::None
    $allow = [System.Security.AccessControl.AccessControlType]::Allow
    $grants = @(
        @($script:DLSidSystem, [System.Security.AccessControl.FileSystemRights]::FullControl),
        @($script:DLSidAdministrators, [System.Security.AccessControl.FileSystemRights]::FullControl),
        @($script:DLSidUsers, [System.Security.AccessControl.FileSystemRights]::ReadAndExecute)
    )
    foreach ($grant in $grants)
    {
        $sid = New-Object System.Security.Principal.SecurityIdentifier $grant[0]
        $security.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule ($sid, $grant[1], $inherit, $propagation, $allow)))
    }
    if ($OwnerSid) { $security.SetOwner((New-Object System.Security.Principal.SecurityIdentifier $OwnerSid)) }
    Set-DLDirectorySecurity -Path $info.FullName -Security $security
}

function Register-DLEventSource
{
    # Needs administrator rights: SourceExists scans every log, including Security.
    [CmdletBinding(SupportsShouldProcess)]
    param ([string]$Source = 'DeadLoad', [string]$LogName = 'Application')

    if ([System.Diagnostics.EventLog]::SourceExists($Source))
    {
        $current = [System.Diagnostics.EventLog]::LogNameFromSourceName($Source, '.')
        if ($current -ne $LogName) { Write-Warning ('Event source {0} is registered to {1}, not {2}.' -f $Source, $current, $LogName) }
        return 'Present'
    }
    if (-not $PSCmdlet.ShouldProcess($Source, ('Register event source in {0}' -f $LogName))) { return 'WhatIf' }
    [System.Diagnostics.EventLog]::CreateEventSource($Source, $LogName)
    return 'Registered'
}

function Unregister-DLEventSource
{
    [CmdletBinding(SupportsShouldProcess)]
    param ([string]$Source = 'DeadLoad')

    if (-not [System.Diagnostics.EventLog]::SourceExists($Source)) { return 'Absent' }
    if (-not $PSCmdlet.ShouldProcess($Source, 'Remove event source')) { return 'WhatIf' }
    [System.Diagnostics.EventLog]::DeleteEventSource($Source)
    return 'Removed'
}

function Set-DLLocalRegistry
{
    <#
        .SYNOPSIS
            Writes the package's local values under HKLM\SOFTWARE\DeadLoad: Version and
            InstallPath (REG_SZ), and the ReportOnly package parameter: $true writes
            ReportOnly = 1 (REG_DWORD), $false (/ReportOnly:0) removes the local value so runs
            act again unless policy says otherwise, $null (not given) leaves an existing value
            alone: an administrator may have set it outside the package.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param
    (
        [string]$Path = 'HKLM:\SOFTWARE\DeadLoad',
        [Parameter(Mandatory)] [string]$Version,
        [Parameter(Mandatory)] [string]$InstallPath,
        [Nullable[bool]]$ReportOnly
    )

    if (-not $PSCmdlet.ShouldProcess($Path, 'Write Version, InstallPath and package options')) { return }
    if (-not (Test-Path -LiteralPath $Path)) { $null = New-Item -Path $Path -Force }
    $null = New-ItemProperty -LiteralPath $Path -Name 'Version' -Value $Version -PropertyType String -Force
    $null = New-ItemProperty -LiteralPath $Path -Name 'InstallPath' -Value $InstallPath -PropertyType String -Force
    if ($ReportOnly -eq $true) { $null = New-ItemProperty -LiteralPath $Path -Name 'ReportOnly' -Value 1 -PropertyType DWord -Force }
    elseif ($ReportOnly -eq $false -and $null -ne (Get-Item -LiteralPath $Path).GetValue('ReportOnly')) { Remove-ItemProperty -LiteralPath $Path -Name 'ReportOnly' }
}

function Remove-DLLocalRegistry
{
    <#
        .SYNOPSIS
            Removes the package's Version and InstallPath values; the key itself only when it is
            then empty, or with -Purge (local settings an administrator wrote survive an
            uninstall unless /PurgeData). Never touches SOFTWARE\Policies (GPO owns it).
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param ([string]$Path = 'HKLM:\SOFTWARE\DeadLoad', [switch]$Purge)

    if ($Path -match '\\Policies(\\|$)') { throw ('Refused: {0} is a policy key.' -f $Path) }
    if (-not (Test-Path -LiteralPath $Path)) { return 'Absent' }
    if ($Purge)
    {
        if (-not $PSCmdlet.ShouldProcess($Path, 'Remove key and every local setting')) { return 'WhatIf' }
        Remove-Item -LiteralPath $Path -Recurse -Force
        return 'Purged'
    }
    if (-not $PSCmdlet.ShouldProcess($Path, 'Remove Version and InstallPath')) { return 'WhatIf' }
    foreach ($name in 'Version', 'InstallPath') { Remove-ItemProperty -LiteralPath $Path -Name $name -ErrorAction SilentlyContinue }
    $key = Get-Item -LiteralPath $Path
    if ($key.ValueCount -eq 0 -and $key.SubKeyCount -eq 0)
    {
        Remove-Item -LiteralPath $Path -Force
        return 'Removed'
    }
    return 'Kept'
}

function Set-DLTrayRunKey
{
    [CmdletBinding(SupportsShouldProcess)]
    param
    (
        [string]$Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run',
        [string]$Name = 'DeadLoadTray',
        [Parameter(Mandatory)] [string]$ExePath
    )

    if (-not $PSCmdlet.ShouldProcess(('{0}\{1}' -f $Path, $Name), 'Start the tray at sign-in')) { return }
    if (-not (Test-Path -LiteralPath $Path)) { $null = New-Item -Path $Path -Force }
    # Quoted: the path has a space (Program Files) and an unquoted Run value is a hijack risk.
    $null = New-ItemProperty -LiteralPath $Path -Name $Name -Value ('"{0}"' -f $ExePath) -PropertyType String -Force
}

function Remove-DLTrayRunKey
{
    [CmdletBinding(SupportsShouldProcess)]
    param
    (
        [string]$Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run',
        [string]$Name = 'DeadLoadTray'
    )

    if (-not (Test-Path -LiteralPath $Path)) { return 'Absent' }
    $value = Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction SilentlyContinue
    if (-not $value) { return 'Absent' }
    if (-not $PSCmdlet.ShouldProcess(('{0}\{1}' -f $Path, $Name), 'Remove tray start at sign-in')) { return 'WhatIf' }
    Remove-ItemProperty -LiteralPath $Path -Name $Name
    return 'Removed'
}

function Get-DLStartMenuShortcutPath
{
    # The all-users Start menu (%ProgramData%\Microsoft\Windows\Start Menu\Programs): only
    # administrators and SYSTEM can write there.
    param ([ValidateSet('DeadLoad', 'Diagnostic')] [string]$Entry = 'DeadLoad')

    $name = 'DeadLoad.lnk'
    if ($Entry -eq 'Diagnostic') { $name = 'DeadLoad diagnostic.lnk' }
    return (Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::CommonPrograms)) $name)
}

function Get-DLStartMenuEntry
{
    # What each Start menu entry points at. "DeadLoad": the tray with --open (opens the window,
    # starting the tray when it is not running). "DeadLoad diagnostic": the diagnostic EXE (D41),
    # which runs asInvoker, so it runs as the signed-in user without an elevation prompt.
    param ([Parameter(Mandatory)] [string]$InstallPath, [ValidateSet('DeadLoad', 'Diagnostic')] [string]$Entry = 'DeadLoad')

    if ($Entry -eq 'Diagnostic')
    {
        $folder = Join-Path $InstallPath 'tools'
        $exe = Join-Path $folder 'DeadLoad-Diagnostic.exe'
        $arguments = ''
        $description = $script:DLDiagnosticShortcutDescription
    }
    else
    {
        $folder = Join-Path $InstallPath 'tray'
        $exe = Join-Path $folder 'DeadLoadTray.exe'
        $arguments = $script:DLTrayOpenSwitch
        $description = $script:DLShortcutDescription
    }
    return [pscustomobject]@{ Target = $exe; Arguments = $arguments; Icon = ('{0},0' -f $exe); WorkingDirectory = $folder; Description = $description }
}

function Set-DLStartMenuShortcut
{
    <#
        .SYNOPSIS
            Creates or repairs a Start menu entry: "DeadLoad" (the tray exe with --open, which
            opens the DeadLoad window) or "DeadLoad diagnostic" (tools\DeadLoad-Diagnostic.exe);
            each with its exe's icon and folder as working directory.

        .DESCRIPTION
            Recreated when missing or when its target, arguments or icon differ; left alone
            otherwise. Written under a temporary name in the same folder and renamed into place,
            so a half-written shortcut never appears. Refuses a folder or shortcut that is a
            reparse point. The engine's Maintenance run keeps the same shortcuts in repair
            (Repair-DLStartMenuShortcut in the engine).

        .OUTPUTS
            Created, Repaired, Current or WhatIf.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param
    (
        [Parameter(Mandatory)] [string]$InstallPath,
        [ValidateSet('DeadLoad', 'Diagnostic')] [string]$Entry = 'DeadLoad',
        [string]$Path
    )

    if (-not $Path) { $Path = Get-DLStartMenuShortcutPath -Entry $Entry }
    $spec = Get-DLStartMenuEntry -InstallPath $InstallPath -Entry $Entry
    $exe = $spec.Target
    $icon = $spec.Icon
    $folder = Split-Path -Path $Path -Parent
    if ([System.IO.Directory]::Exists($folder) -and (Test-DLReparsePoint -Item (Get-Item -LiteralPath $folder -Force)))
    {
        throw ('Refused: {0} is a reparse point.' -f $folder)
    }
    $shell = New-Object -ComObject 'WScript.Shell'
    try
    {
        $mode = 'Created'
        if ([System.IO.File]::Exists($Path))
        {
            if (Test-DLReparsePoint -Item (Get-Item -LiteralPath $Path -Force)) { throw ('Refused: {0} is a reparse point.' -f $Path) }
            $current = $shell.CreateShortcut($Path)
            $same = [string]::Equals([string]$current.TargetPath, $exe, [System.StringComparison]::OrdinalIgnoreCase) -and
                [string]::Equals([string]$current.Arguments, $spec.Arguments, [System.StringComparison]::OrdinalIgnoreCase) -and
                [string]::Equals([string]$current.IconLocation, $icon, [System.StringComparison]::OrdinalIgnoreCase)
            [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($current)
            if ($same) { return 'Current' }
            $mode = 'Repaired'
        }
        if (-not $PSCmdlet.ShouldProcess($Path, 'Write the Start menu shortcut')) { return 'WhatIf' }
        if (-not [System.IO.Directory]::Exists($folder)) { [void][System.IO.Directory]::CreateDirectory($folder) }
        # WScript.Shell saves only names that end in .lnk.
        $temporary = Join-Path $folder ('DeadLoad.{0}.tmp.lnk' -f [guid]::NewGuid().ToString('N'))
        try
        {
            $link = $shell.CreateShortcut($temporary)
            $link.TargetPath = $exe
            $link.Arguments = $spec.Arguments
            $link.IconLocation = $icon
            $link.WorkingDirectory = $spec.WorkingDirectory
            $link.Description = $spec.Description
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

function Remove-DLStartMenuShortcut
{
    <#
        .OUTPUTS
            Removed, Absent, Refused (a reparse point is never deleted) or WhatIf.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param ([ValidateSet('DeadLoad', 'Diagnostic')] [string]$Entry = 'DeadLoad', [string]$Path)

    if (-not $Path) { $Path = Get-DLStartMenuShortcutPath -Entry $Entry }
    if (-not [System.IO.File]::Exists($Path)) { return 'Absent' }
    if (Test-DLReparsePoint -Item (Get-Item -LiteralPath $Path -Force)) { return 'Refused' }
    if (-not $PSCmdlet.ShouldProcess($Path, 'Remove the Start menu shortcut')) { return 'WhatIf' }
    [System.IO.File]::Delete($Path)
    return 'Removed'
}

# Terminal Services session lookup for Get-DLConsoleUser (compiled on first use).
$script:DLSessionsSource = @'
using System;
using System.Runtime.InteropServices;
namespace DeadLoadInstall
{
    public static class Sessions
    {
        [DllImport("kernel32.dll")] private static extern uint WTSGetActiveConsoleSessionId();
        [DllImport("wtsapi32.dll", SetLastError = true)] private static extern bool WTSEnumerateSessions(IntPtr server, int reserved, int version, out IntPtr info, out int count);
        [DllImport("wtsapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern bool WTSQuerySessionInformation(IntPtr server, int sessionId, int infoClass, out IntPtr buffer, out int bytes);
        [DllImport("wtsapi32.dll")] private static extern void WTSFreeMemory(IntPtr memory);

        [StructLayout(LayoutKind.Sequential)]
        private struct SessionInfo
        {
            public int SessionId;
            public IntPtr WinStationName;
            public int State;
        }

        private const int StateActive = 0;
        private const int InfoUserName = 5;
        private const int InfoDomainName = 7;

        // DOMAIN\user signed in to a session, or null.
        public static string Account(int sessionId)
        {
            string user = Query(sessionId, InfoUserName);
            if (string.IsNullOrEmpty(user)) { return null; }
            string domain = Query(sessionId, InfoDomainName);
            return string.IsNullOrEmpty(domain) ? user : domain + "\\" + user;
        }

        private static string Query(int sessionId, int infoClass)
        {
            IntPtr buffer;
            int bytes;
            if (!WTSQuerySessionInformation(IntPtr.Zero, sessionId, infoClass, out buffer, out bytes)) { return null; }
            try { return Marshal.PtrToStringUni(buffer); }
            finally { WTSFreeMemory(buffer); }
        }

        // The console session when a user is signed in there; else the one active session with
        // a user when there is exactly one; else -1.
        public static int Find()
        {
            uint console = WTSGetActiveConsoleSessionId();
            // Nested conditions: the repository's scripts carry no chain operators, embedded C# included.
            if (console != 0xFFFFFFFF)
            {
                if (Account((int)console) != null) { return (int)console; }
            }
            IntPtr info;
            int count;
            if (!WTSEnumerateSessions(IntPtr.Zero, 0, 1, out info, out count)) { return -1; }
            int found = -1;
            int active = 0;
            try
            {
                int size = Marshal.SizeOf(typeof(SessionInfo));
                for (int i = 0; i < count; i++)
                {
                    var session = (SessionInfo)Marshal.PtrToStructure(new IntPtr(info.ToInt64() + ((long)i * size)), typeof(SessionInfo));
                    if (session.SessionId == 0) { continue; }
                    if (session.State != StateActive) { continue; }
                    if (Account(session.SessionId) == null) { continue; }
                    active++;
                    found = session.SessionId;
                }
            }
            finally { WTSFreeMemory(info); }
            return active == 1 ? found : -1;
        }
    }
}
'@

function Get-DLConsoleUser
{
    <#
        .SYNOPSIS
            The user signed in at the console: Name (DOMAIN\user), Sid ($null when the name does
            not translate) and SessionId; $null when nobody is signed in.

        .DESCRIPTION
            Without a console user (a virtual machine used over Remote Desktop, Windows Sandbox),
            the user of the one active session, when exactly one is active; never a pick among
            several (a Remote Desktop Session Host): nothing is started there.
    #>
    [CmdletBinding()]
    param ()

    if (-not ('DeadLoadInstall.Sessions' -as [type])) { Add-Type -TypeDefinition $script:DLSessionsSource }
    $sessionId = [DeadLoadInstall.Sessions]::Find()
    if ($sessionId -lt 0) { return $null }
    $name = [DeadLoadInstall.Sessions]::Account($sessionId)
    if (-not $name) { return $null }
    $sid = $null
    try { $sid = (New-Object System.Security.Principal.NTAccount $name).Translate([System.Security.Principal.SecurityIdentifier]).Value }
    catch { Write-Verbose ('{0} does not translate to a SID; the task names the account instead.' -f $name) }
    return [pscustomobject]@{ Name = $name; Sid = $sid; SessionId = $sessionId }
}

function Start-DLTrayForUser
{
    <#
        .SYNOPSIS
            Starts the tray for the user signed in at the console, never elevated: the icon only,
            or with -OpenWindow the DeadLoad window too (a running tray opens its window).

        .DESCRIPTION
            The installers run as SYSTEM (RMM, Intune) or as an elevated administrator (a
            double-click after UAC, an elevated shell); a process they start directly would run
            as SYSTEM or with the administrator's full token. So the tray is started by a one-time
            scheduled task for the console user: logon type Interactive (their session, no
            password stored) and run level Limited (their filtered token when they are an
            administrator). The task is registered, started, and deleted once its instance runs;
            deleting a task does not stop the process it started.

            Why not the alternatives: PSAppDeployToolkit's Start-ADTProcessAsUser takes the user's
            token with WTSQueryUserToken, which needs SeTcbPrivilege (SYSTEM only), so it fails
            from an elevated administrator and when the approving administrator is not the
            signed-in user; the Chocolatey package has no toolkit at all. Asking Explorer to start
            it (the shell's ShellExecute) works only from the signed-in user's own process, never
            from SYSTEM. The scheduled task works the same from SYSTEM and from any administrator.

            Nobody signed in at the console: nothing is started (the Run value starts the tray at
            the next sign-in). The tray already running in the user's session: nothing more
            without -OpenWindow; with it, the new instance hands the request to the running one
            and exits.

        .OUTPUTS
            NoUser, AlreadyRunning, Started, OpenRequested (a running tray was asked to open its
            window), WhatIf. Throws when the task cannot be created or does not start.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param
    (
        [Parameter(Mandatory)] [string]$TrayExe,
        [switch]$OpenWindow,
        [psobject]$User = (Get-DLConsoleUser),
        [int]$TimeoutSeconds = 30
    )

    if (-not $User) { return 'NoUser' }
    $running = $false
    if ($null -ne $User.SessionId)
    {
        $running = @(Get-Process -Name ([System.IO.Path]::GetFileNameWithoutExtension($TrayExe)) -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -eq $User.SessionId }).Count -gt 0
    }
    if ($running -and -not $OpenWindow) { return 'AlreadyRunning' }
    if (-not $PSCmdlet.ShouldProcess($User.Name, ('Start {0} in the user''s session' -f $TrayExe))) { return 'WhatIf' }

    $userId = $User.Sid
    if (-not $userId) { $userId = $User.Name }
    $arguments = ''
    if ($OpenWindow) { $arguments = '<Arguments>{0}</Arguments>' -f $script:DLTrayOpenSwitch }
    $escape = { param([string]$Text) [System.Security.SecurityElement]::Escape($Text) }
    # InteractiveToken: the user's own session token, no password stored; LeastPrivilege: their
    # filtered token when they are an administrator. No time limit (the tray runs for the whole
    # session), on battery too, at normal priority (a task's default, 7, is below normal).
    $xml = @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.4" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo><Description>Starts the DeadLoad tray once for the signed-in user; deleted right after.</Description></RegistrationInfo>
  <Principals><Principal id="User"><UserId>$(& $escape $userId)</UserId><LogonType>InteractiveToken</LogonType><RunLevel>LeastPrivilege</RunLevel></Principal></Principals>
  <Settings>
    <MultipleInstancesPolicy>Parallel</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowStartOnDemand>true</AllowStartOnDemand>
    <Enabled>true</Enabled>
    <ExecutionTimeLimit>PT0S</ExecutionTimeLimit>
    <Priority>4</Priority>
  </Settings>
  <Actions Context="User"><Exec><Command>$(& $escape $TrayExe)</Command>$arguments<WorkingDirectory>$(& $escape (Split-Path -Path $TrayExe -Parent))</WorkingDirectory></Exec></Actions>
</Task>
"@
    # Schedule.Service directly: the ScheduledTasks cmdlets go through CIM and took about a
    # minute for this in Windows Sandbox.
    $service = New-Object -ComObject 'Schedule.Service'
    $service.Connect()
    $root = $service.GetFolder('\')
    $name = 'DeadLoadTrayStart-{0}' -f [guid]::NewGuid().ToString('N')
    # 6 = create or update; 3 = interactive token.
    $task = $root.RegisterTask($name, $xml, 6, $userId, $null, 3, $null)
    try
    {
        [void]$task.Run($null)
        $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
        $started = $false
        do
        {
            Start-Sleep -Milliseconds 250
            # 4 = running; a start that already ended (the --open hand-off) has a result.
            $started = ($task.State -eq 4) -or ([int64]$task.LastTaskResult -ne $script:DLTaskHasNotRun)
        } while (-not $started -and [DateTime]::UtcNow -lt $deadline)
        if (-not $started) { throw ('The one-time task for {0} did not start within {1} s.' -f $User.Name, $TimeoutSeconds) }
    }
    finally
    {
        # Deleting the task does not stop the tray it started.
        try { $root.DeleteTask($name, 0) }
        catch { Write-Warning ('Could not delete the one-time task \{0}: {1}' -f $name, $_.Exception.Message) }
    }
    if ($running) { return 'OpenRequested' }
    return 'Started'
}

function Get-DLEffectiveModeText
{
    <#
        .SYNOPSIS
            How the installed DeadLoad runs, in one sentence fragment for the installers' last
            line: "runs in report-only mode ..." or "cleans up on its schedule", and whether Group
            Policy decides it. Reads the effective configuration through the installed engine.
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [string]$InstallPath)

    Import-Module (Join-Path $InstallPath 'engine\DeadLoad\DeadLoad.psd1') -Force
    $trace = @(Get-DeadLoadConfiguration -Trace)
    $enabled = $trace | Where-Object { $_.Name -eq 'Enabled' } | Select-Object -First 1
    $reportOnly = $trace | Where-Object { $_.Name -eq 'ReportOnly' } | Select-Object -First 1
    if ($enabled -and [int]$enabled.Value -ne 1)
    {
        $text = 'is turned off: scheduled runs change nothing'
        $source = $enabled.Source
    }
    elseif ($reportOnly -and [int]$reportOnly.Value -eq 1)
    {
        $text = 'runs in report-only mode: it measures and reports, and deletes nothing'
        $source = $reportOnly.Source
    }
    else
    {
        $text = 'cleans up on its schedule'
        $source = $(if ($reportOnly) { $reportOnly.Source } else { 'Default' })
    }
    # Says who decides it: an administrator sees at once whether a local change would hold.
    if ([string]$source -like '*Policy') { $text += ' (set by Group Policy)' }
    elseif ([string]$source -eq 'Local') { $text += ' (set on this computer; Group Policy does not set it)' }
    else { $text += ' (the default; Group Policy does not set it)' }
    return $text
}

function Install-DLAdmx
{
    <#
        .SYNOPSIS
            Copies DeadLoad.admx and every language's DeadLoad.adml into a PolicyDefinitions
            folder (local store; a domain uses the central store, see docs/OPERATIONS.md).
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param
    (
        [Parameter(Mandatory)] [string]$Source,
        [string]$Destination = (Join-Path $env:SystemRoot 'PolicyDefinitions')
    )

    if (-not [System.IO.Directory]::Exists($Source)) { throw ('Policy templates not found: {0}' -f $Source) }
    foreach ($admx in (New-Object System.IO.DirectoryInfo $Source).GetFiles('*.admx'))
    {
        $target = Join-Path $Destination $admx.Name
        if ($PSCmdlet.ShouldProcess($target, 'Copy ADMX'))
        {
            [void][System.IO.Directory]::CreateDirectory($Destination)
            [System.IO.File]::Copy($admx.FullName, $target, $true)
            $target
        }
    }
    foreach ($language in (New-Object System.IO.DirectoryInfo $Source).GetDirectories())
    {
        if (Test-DLReparsePoint -Item $language) { continue }
        foreach ($adml in $language.GetFiles('*.adml'))
        {
            $target = Join-Path (Join-Path $Destination $language.Name) $adml.Name
            if ($PSCmdlet.ShouldProcess($target, 'Copy ADML'))
            {
                [void][System.IO.Directory]::CreateDirectory((Join-Path $Destination $language.Name))
                [System.IO.File]::Copy($adml.FullName, $target, $true)
                $target
            }
        }
    }
}

function Find-DLLegacyInstall
{
    <#
        .SYNOPSIS
            The legacy Get-FreeSpace MSI's uninstall entries (FR-23), in both registry views.
    #>
    [CmdletBinding()]
    param
    (
        [string]$ProductCode = $script:DLLegacyProductCode,
        [string[]]$UninstallRoots = $script:DLDefaultUninstallRoots
    )

    foreach ($root in $UninstallRoots)
    {
        $key = Join-Path $root $ProductCode
        if (-not (Test-Path -LiteralPath $key)) { continue }
        $item = Get-ItemProperty -LiteralPath $key
        $names = @($item.PSObject.Properties | ForEach-Object { $_.Name })
        $displayName = $null
        $displayVersion = $null
        if ($names -contains 'DisplayName') { $displayName = $item.DisplayName }
        if ($names -contains 'DisplayVersion') { $displayVersion = $item.DisplayVersion }
        [pscustomobject]@{ ProductCode = $ProductCode; Key = $key; DisplayName = $displayName; DisplayVersion = $displayVersion }
    }
}

function Invoke-DLMsiExec
{
    # The one place msiexec runs, so tests can replace it.
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [string[]]$Arguments)

    $msiexec = Join-Path $env:SystemRoot 'System32\msiexec.exe'
    $process = Start-Process -FilePath $msiexec -ArgumentList $Arguments -Wait -PassThru -WindowStyle Hidden
    return $process.ExitCode
}

function Uninstall-DLLegacyMsi
{
    <#
        .SYNOPSIS
            Silently uninstalls the legacy MSI. 0 and 1605 (not installed) are success; 3010
            (restart required) is success with a warning and no restart (a restart is a
            separate, user-impacting decision); anything else fails the install.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param
    (
        [string]$ProductCode = $script:DLLegacyProductCode,
        [string]$LogPath
    )

    $arguments = @('/x', $ProductCode, '/qn', '/norestart')
    if ($LogPath) { $arguments += @('/l*v', ('"{0}"' -f $LogPath)) }
    if (-not $PSCmdlet.ShouldProcess($ProductCode, ('msiexec.exe {0}' -f ($arguments -join ' ')))) { return 'WhatIf' }
    $code = Invoke-DLMsiExec -Arguments $arguments
    switch ($code)
    {
        0 { return 'Removed' }
        1605 { return 'NotInstalled' }
        3010
        {
            Write-Warning ('Legacy MSI {0} removed; Windows reports a restart is required (3010). No restart was started.' -f $ProductCode)
            return 'RemovedRestartRequired'
        }
        default { throw ('msiexec /x {0} failed with exit code {1}.' -f $ProductCode, $code) }
    }
}

function Remove-DLLegacyFolder
{
    <#
        .SYNOPSIS
            Removes a legacy Get-FreeSpace install folder left behind by the MSI.

        .DESCRIPTION
            A whole-tree removal is acceptable here only because the folder is the legacy
            product's own install folder, not a cleanup target; Remove-DLProductTree first
            checks the folder and every subfolder and refuses everything when any of them is a
            reparse point, so a link can never carry the delete elsewhere. A refusal is a
            warning: the remnant is harmless, the new install must not fail on it.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param ([Parameter(Mandatory)] [string]$Path)

    if (-not [System.IO.Directory]::Exists($Path)) { return 'Absent' }
    try
    {
        if (Remove-DLProductTree -Path $Path) { return 'Removed' }
        return 'WhatIf'
    }
    catch
    {
        Write-Warning ('Legacy folder kept: {0}' -f $_.Exception.Message)
        return 'Refused'
    }
}

function Get-DLLegacyTask
{
    <#
        .SYNOPSIS
            Legacy scheduled tasks to remove: in the root folder only, name containing
            FreeSpace, AND an exec action that runs a Get-FreeSpace script. A name match alone
            is never enough.

        .PARAMETER Task
            Task rows (Name, Path, Actions with Path and Arguments) to judge; default reads the
            root task folder through the Task Scheduler COM API (read-only).
    #>
    [CmdletBinding()]
    param ([object[]]$Task)

    if (-not $PSBoundParameters.ContainsKey('Task'))
    {
        $service = New-Object -ComObject 'Schedule.Service'
        $service.Connect()
        $Task = foreach ($registered in @($service.GetFolder('\').GetTasks(1)))
        {
            $actions = foreach ($action in @($registered.Definition.Actions))
            {
                # Type 0 is an exec action; the others (mail, message, COM handler) run no script.
                if ($action.Type -eq 0) { [pscustomobject]@{ Path = [string]$action.Path; Arguments = [string]$action.Arguments } }
            }
            [pscustomobject]@{ Name = [string]$registered.Name; Path = [string]$registered.Path; Actions = @($actions) }
        }
    }

    foreach ($candidate in @($Task))
    {
        if ($null -eq $candidate) { continue }
        if ($candidate.Path -ne ('\' + $candidate.Name)) { continue }
        if ($candidate.Name -notlike '*FreeSpace*') { continue }
        $runsLegacy = $false
        foreach ($action in @($candidate.Actions))
        {
            if ($null -eq $action) { continue }
            if (('{0} {1}' -f $action.Path, $action.Arguments) -match 'Get-FreeSpace') { $runsLegacy = $true }
        }
        if ($runsLegacy) { $candidate }
    }
}

function Remove-DLLegacyTask
{
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param ([Parameter(Mandatory)] [object[]]$Task)

    $root = $null
    foreach ($candidate in $Task)
    {
        if (-not $PSCmdlet.ShouldProcess($candidate.Path, 'Delete legacy scheduled task')) { continue }
        if (-not $root)
        {
            $service = New-Object -ComObject 'Schedule.Service'
            $service.Connect()
            $root = $service.GetFolder('\')
        }
        $root.DeleteTask($candidate.Name, 0)
        $candidate.Path
    }
}

function Find-DLLegacyChocolateyPackage
{
    <#
        .SYNOPSIS
            Chocolatey packages that installed the legacy Get-FreeSpace (FR-23), by what they
            are rather than a fixed id: deployments used their own feeds and ids.

        .DESCRIPTION
            A package folder under <ChocolateyInstall>\lib qualifies when its id is
            get-freespace (or getfreespace, get_freespace, get.freespace), its nuspec title is
            Get-FreeSpace, or a script in it names the legacy ProductCode or get-freespace.msi.
            DeadLoad's own package never qualifies; a folder that is a reparse point is skipped.
            Read-only.
    #>
    [CmdletBinding()]
    param
    (
        [string]$LibPath,
        [string]$ProductCode = $script:DLLegacyProductCode
    )

    if (-not $LibPath)
    {
        if (-not $env:ChocolateyInstall) { return }
        $LibPath = Join-Path $env:ChocolateyInstall 'lib'
    }
    if (-not [System.IO.Directory]::Exists($LibPath)) { return }
    $code = $ProductCode.Trim('{', '}')

    foreach ($folder in @([System.IO.DirectoryInfo]::new($LibPath).GetDirectories()))
    {
        if (Test-DLReparsePoint -Item $folder) { continue }
        $nuspecs = @($folder.GetFiles('*.nuspec'))
        if ($nuspecs.Count -eq 0) { continue }
        $id = $folder.Name
        $title = $null
        $version = $null
        try
        {
            [xml]$document = [System.IO.File]::ReadAllText($nuspecs[0].FullName)
            $metadata = $document.package.metadata
            if ($metadata.id) { $id = [string]$metadata.id }
            if ($metadata.title) { $title = [string]$metadata.title }
            if ($metadata.version) { $version = [string]$metadata.version }
        }
        catch { Write-Verbose ('Unreadable nuspec {0}: {1}' -f $nuspecs[0].FullName, $_.Exception.Message) }
        if ($id -eq 'deadload') { continue }

        $reason = $null
        if ($id -match '^get[-_.]?freespace$') { $reason = 'id' }
        elseif ($title -eq 'Get-FreeSpace') { $reason = 'title' }
        else
        {
            foreach ($script in @($folder.GetFiles('*.ps1', [System.IO.SearchOption]::AllDirectories)))
            {
                $text = [System.IO.File]::ReadAllText($script.FullName)
                if ($text.IndexOf($code, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -or
                    $text.IndexOf('get-freespace.msi', [System.StringComparison]::OrdinalIgnoreCase) -ge 0)
                {
                    $reason = 'script'
                    break
                }
            }
        }
        if ($reason) { [pscustomobject]@{ Id = $id; Version = $version; Title = $title; Path = $folder.FullName; MatchedBy = $reason } }
    }
}

function Remove-DLLegacyChocolateyPackage
{
    <#
        .SYNOPSIS
            Drops Chocolatey's record of a legacy Get-FreeSpace package once the product itself
            is gone, so choco upgrade all cannot reinstall it beside DeadLoad.

        .DESCRIPTION
            choco uninstall <id> -n --skip-autouninstaller -y: -n skips the package's own
            uninstall script and the auto-uninstaller is skipped too, because the MSI was
            already removed by Uninstall-DLLegacyMsi; only the record goes. A failure is a
            warning: the stale record must not fail the DeadLoad install.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param
    (
        [Parameter(Mandatory)] [string]$Id,
        [string]$ChocoPath
    )

    if (-not $ChocoPath)
    {
        if (-not $env:ChocolateyInstall) { Write-Warning ('Chocolatey not found; record {0} kept.' -f $Id); return 'Kept' }
        $ChocoPath = Join-Path $env:ChocolateyInstall 'bin\choco.exe'
    }
    $arguments = @('uninstall', $Id, '-n', '--skip-autouninstaller', '-y', '--limit-output')
    if (-not $PSCmdlet.ShouldProcess($Id, ('choco {0}' -f ($arguments -join ' ')))) { return 'WhatIf' }
    $output = & $ChocoPath @arguments 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0)
    {
        Write-Warning ('choco uninstall {0} -n exited {1}; the Chocolatey record is kept: {2}' -f $Id, $LASTEXITCODE, $output.Trim())
        return 'Kept'
    }
    return 'Removed'
}

function Get-DLFolderSizeKB
{
    # Apps and features shows EstimatedSize in KB; links are neither entered nor counted.
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [string]$Path)

    if (-not [System.IO.Directory]::Exists($Path)) { return 0 }
    [int64]$bytes = 0
    $stack = New-Object 'System.Collections.Generic.Stack[System.IO.DirectoryInfo]'
    $stack.Push((New-Object System.IO.DirectoryInfo $Path))
    while ($stack.Count -gt 0)
    {
        foreach ($entry in $stack.Pop().GetFileSystemInfos())
        {
            if (Test-DLReparsePoint -Item $entry) { continue }
            if ($entry -is [System.IO.DirectoryInfo]) { $stack.Push($entry) } else { $bytes += $entry.Length }
        }
    }
    return [int][math]::Ceiling($bytes / 1KB)
}

function Set-DLUninstallEntry
{
    <#
        .SYNOPSIS
            Writes the Apps and features entry of a setup EXE install, or refreshes the version
            and size of an existing one.

        .DESCRIPTION
            With -SetupExe (the copy in <InstallPath>\setup) every value is written: display
            values, NoModify and NoRepair, and the two uninstall commands that run that copy
            (UninstallString interactive, QuietUninstallString silent for RMM tools). Without it
            (a Chocolatey install, which has its own record) only an existing entry is touched:
            DisplayVersion and EstimatedSize, so Apps and features never shows an older version
            than the one installed. Returns Written, Updated, Absent or WhatIf.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param
    (
        [string]$Path = $script:DLUninstallKey,
        [Parameter(Mandatory)] [string]$Version,
        [Parameter(Mandatory)] [string]$InstallPath,
        [string]$SetupExe
    )

    $size = Get-DLFolderSizeKB -Path $InstallPath
    if (-not $SetupExe)
    {
        if (-not (Test-Path -LiteralPath $Path)) { return 'Absent' }
        if (-not $PSCmdlet.ShouldProcess($Path, 'Update DisplayVersion and EstimatedSize')) { return 'WhatIf' }
        $null = New-ItemProperty -LiteralPath $Path -Name 'DisplayVersion' -Value $Version -PropertyType String -Force
        $null = New-ItemProperty -LiteralPath $Path -Name 'EstimatedSize' -Value $size -PropertyType DWord -Force
        return 'Updated'
    }

    if (-not $PSCmdlet.ShouldProcess($Path, 'Write the Apps and features entry')) { return 'WhatIf' }
    if (-not (Test-Path -LiteralPath $Path)) { $null = New-Item -Path $Path -Force }
    $icon = Join-Path $InstallPath 'tray\DeadLoadTray.exe'
    if (-not [System.IO.File]::Exists($icon)) { $icon = $SetupExe }
    # Quoted: the path has a space (Program Files) and an unquoted command line is a hijack risk.
    $command = '"{0}" -DeploymentType Uninstall -DeployMode {1}'
    $strings = [ordered]@{
        DisplayName          = 'DeadLoad'
        DisplayVersion       = $Version
        Publisher            = 'DeadLoad'
        InstallLocation      = $InstallPath
        DisplayIcon          = $icon
        URLInfoAbout         = $script:DLProjectUrl
        UninstallString      = ($command -f $SetupExe, 'Interactive')
        QuietUninstallString = ($command -f $SetupExe, 'Silent')
    }
    foreach ($name in $strings.Keys) { $null = New-ItemProperty -LiteralPath $Path -Name $name -Value $strings[$name] -PropertyType String -Force }
    $dwords = [ordered]@{ EstimatedSize = $size; NoModify = 1; NoRepair = 1 }
    foreach ($name in $dwords.Keys) { $null = New-ItemProperty -LiteralPath $Path -Name $name -Value $dwords[$name] -PropertyType DWord -Force }
    return 'Written'
}

function Remove-DLUninstallEntry
{
    # Any uninstall removes the entry, a Chocolatey one included: the product it describes is
    # gone either way, and an entry pointing at a deleted setup copy could not be removed by hand.
    [CmdletBinding(SupportsShouldProcess)]
    param ([string]$Path = $script:DLUninstallKey)

    if (-not (Test-Path -LiteralPath $Path)) { return 'Absent' }
    if (-not $PSCmdlet.ShouldProcess($Path, 'Remove the Apps and features entry')) { return 'WhatIf' }
    Remove-Item -LiteralPath $Path -Force
    return 'Removed'
}

function Register-DLDeleteAtRestart
{
    # The one place a file is queued for deletion at the next restart (MoveFileEx with no
    # destination, MOVEFILE_DELAY_UNTIL_REBOOT), so tests can replace it.
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [string]$Path)

    if (-not ('DeadLoadInstall.RestartDelete' -as [type]))
    {
        # IntPtr, not string: PowerShell passes $null to a string parameter as "", and MoveFileEx
        # then reads an empty destination instead of "delete".
        Add-Type -Namespace DeadLoadInstall -Name RestartDelete -MemberDefinition '[DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] public static extern bool MoveFileEx(string existingFileName, System.IntPtr newFileName, int flags);'
    }
    if (-not [DeadLoadInstall.RestartDelete]::MoveFileEx($Path, [System.IntPtr]::Zero, 4))
    {
        throw (New-Object System.ComponentModel.Win32Exception ([System.Runtime.InteropServices.Marshal]::GetLastWin32Error()))
    }
}

function Install-DLSetupCopy
{
    <#
        .SYNOPSIS
            Copies the setup EXE to <Destination>\DeadLoad-Setup.exe, the file the Apps and
            features commands run.

        .DESCRIPTION
            Nothing is copied when the copy there is already identical: a setup run from that
            copy relaunches from a temporary copy of itself, and the original waits for it, so it
            is in use and cannot be overwritten. A different copy in use is renamed aside
            (*.dlold-<id>, a running image can be renamed but not deleted) and goes at a later
            install. Returns Path and Mode (Created, Replaced, Current or WhatIf).
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param ([Parameter(Mandatory)] [string]$Source, [Parameter(Mandatory)] [string]$Destination)

    $target = Join-Path $Destination $script:DLSetupExeName
    if (-not $PSCmdlet.ShouldProcess($target, ('Copy the setup from {0}' -f $Source))) { return [pscustomobject]@{ Path = $target; Mode = 'WhatIf' } }
    $folder = [System.IO.Directory]::CreateDirectory($Destination)
    if (Test-DLReparsePoint -Item $folder) { throw ('Refused: {0} is a reparse point.' -f $Destination) }
    foreach ($stale in $folder.GetFiles('*.dlold-*'))
    {
        try { [System.IO.File]::Delete($stale.FullName) } catch { Write-Verbose ('Still in use: {0}' -f $stale.FullName) }
    }

    if (-not [System.IO.File]::Exists($target))
    {
        [System.IO.File]::Copy($Source, $target, $false)
        return [pscustomobject]@{ Path = $target; Mode = 'Created' }
    }
    if ((Get-FileHash -LiteralPath $Source -Algorithm SHA256).Hash -eq (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash)
    {
        return [pscustomobject]@{ Path = $target; Mode = 'Current' }
    }
    try { [System.IO.File]::Copy($Source, $target, $true) }
    catch
    {
        [System.IO.File]::Move($target, ('{0}.dlold-{1}' -f $target, [guid]::NewGuid().ToString('N')))
        [System.IO.File]::Copy($Source, $target, $false)
    }
    return [pscustomobject]@{ Path = $target; Mode = 'Replaced' }
}

function Remove-DLSetupCopy
{
    <#
        .SYNOPSIS
            Removes <InstallPath>\setup, the setup EXE's copy of itself.

        .DESCRIPTION
            An uninstall started from Apps and features runs that copy, which relaunches itself
            from a temporary folder and waits to return the exit code: the copy is still running
            here. A running image cannot be deleted but can be renamed, so it is moved to
            AsideFolder (the temporary folder, same volume) and queued for deletion at the next
            restart, and the folder goes. When even the move fails, the file is queued where it
            is. A failed queueing is a warning, not a failed uninstall: the leftover is harmless.
            Returns Absent, Removed, MovedForRestart, DeleteAtRestart or WhatIf.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param ([Parameter(Mandatory)] [string]$Path, [string]$AsideFolder = [System.IO.Path]::GetTempPath())

    if (-not [System.IO.Directory]::Exists($Path)) { return 'Absent' }
    $folder = New-Object System.IO.DirectoryInfo $Path
    if (Test-DLReparsePoint -Item $folder) { throw ('Refused: {0} is a reparse point.' -f $Path) }
    if (-not $PSCmdlet.ShouldProcess($Path, 'Remove the setup copy')) { return 'WhatIf' }

    $result = 'Removed'
    foreach ($file in $folder.GetFiles())
    {
        try
        {
            [System.IO.File]::SetAttributes($file.FullName, [System.IO.FileAttributes]::Normal)
            [System.IO.File]::Delete($file.FullName)
        }
        catch
        {
            $aside = Join-Path $AsideFolder ('DeadLoad-Setup-{0}.dlold' -f [guid]::NewGuid().ToString('N'))
            $moved = $false
            try
            {
                [System.IO.File]::Move($file.FullName, $aside)
                $moved = $true
            }
            catch { Write-Verbose ('{0} cannot be moved: {1}' -f $file.FullName, $_.Exception.Message) }
            $pending = $file.FullName
            if ($moved) { $pending = $aside }
            $queued = $true
            try { Register-DLDeleteAtRestart -Path $pending }
            catch
            {
                $queued = $false
                Write-Warning ('{0} could not be queued for deletion at the next restart ({1}); delete it by hand.' -f $pending, $_.Exception.Message)
            }
            if ($moved)
            {
                if ($result -eq 'Removed') { $result = 'MovedForRestart' }
                if ($queued) { Write-Host ('{0} is in use; moved to {1} and deleted at the next restart.' -f $file.FullName, $aside) }
            }
            else
            {
                $result = 'DeleteAtRestart'
                if ($queued) { Write-Warning ('{0} is in use; it is deleted at the next restart.' -f $file.FullName) }
            }
        }
    }
    if ($result -ne 'DeleteAtRestart') { [System.IO.Directory]::Delete($Path, $false) }
    return $result
}

function Install-DLProduct
{
    <#
        .SYNOPSIS
            Installs or upgrades DeadLoad from a payload folder: the one install sequence of both
            packages (chocolateyInstall.ps1 and the setup's Invoke-AppDeployToolkit.ps1).

        .DESCRIPTION
            Every step is idempotent; an upgrade re-runs the same sequence:
              1. retire the legacy Get-FreeSpace product (MSI, folders, tasks, Chocolatey record)
                 first, so its tasks cannot run against a half-installed DeadLoad;
              2. swap the payload folders (engine, tray, policy, tools) into InstallPath;
              3. data folder with the protected ACL (content kept);
              4. event source;
              5. HKLM\SOFTWARE\DeadLoad Version, InstallPath and the ReportOnly option;
              6. tray Run value (a running tray is never stopped: it keeps the old image until
                 the user signs in again) and the all-users Start menu shortcuts "DeadLoad"
                 and "DeadLoad diagnostic" (created, or repaired when their target, arguments
                 or icon differ; the diagnostic entry removed when the payload has no
                 diagnostic EXE);
              7. optional local policy templates;
              8. scheduled tasks, created or replaced by the installed engine;
              9. Apps and features: with -SetupExe the setup copies itself to
                 <InstallPath>\setup and writes the entry; without it an existing entry only
                 gets the new version (Set-DLUninstallEntry);
             10. the tray started for the user signed in at the console (-StartTray), never
                 elevated (Start-DLTrayForUser), unless Options.NoTray.
            The last host line says how DeadLoad now runs (report-only or cleanup on its
            schedule, and whether Group Policy decides it), so an unattended install that ends
            in cleanup mode shows it.
            Progress lines go to the host (Write-Host): Chocolatey shows only host output, and
            the setup redirects the information stream into its log. Never touches the content
            of DataPath or HKLM\SOFTWARE\Policies\DeadLoad.

        .PARAMETER Options
            Get-DLPackageOptions output (NoTray, ReportOnly, InstallAdmxLocally, PurgeData).

        .PARAMETER StartTray
            None (default), Icon (start the tray if it is not running: silent installs and
            Chocolatey) or Window (start it and open the DeadLoad window, or have the running
            tray open it: interactive installs).

        .OUTPUTS
            Version, InstallPath, TrayExe ($null when the tray is not installed), UninstallEntry
            (Written, Updated, Absent), Shortcut, TrayStart (Start-DLTrayForUser's answer,
            Skipped or Failed), Mode (the sentence fragment of the last line).
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param
    (
        [Parameter(Mandatory)] [string]$Payload,
        [Parameter(Mandatory)] [psobject]$Options,
        [string]$InstallPath = (Join-Path $env:ProgramFiles 'DeadLoad'),
        [string]$DataPath = (Join-Path $env:ProgramData 'DeadLoad'),
        [string]$SetupExe,
        [ValidateSet('None', 'Icon', 'Window')] [string]$StartTray = 'None'
    )

    # A 32-bit host on 64-bit Windows would write the WOW6432Node registry view and the x86
    # Program Files folder, where neither the engine nor the tasks look.
    if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess)
    {
        throw 'DeadLoad must be installed from a 64-bit PowerShell host on 64-bit Windows.'
    }
    $version = [string](Get-DLManifestData -Path (Join-Path $Payload 'engine\DeadLoad\DeadLoad.psd1')).ModuleVersion
    if (-not $PSCmdlet.ShouldProcess($InstallPath, ('Install DeadLoad {0}' -f $version))) { return }
    if ($Options.PurgeData) { Write-Host 'PurgeData applies to uninstall only; ignored.' }

    # 1. Legacy Get-FreeSpace.
    foreach ($entry in @(Find-DLLegacyInstall))
    {
        Write-Host ('Removing legacy {0} {1} ({2})' -f $entry.DisplayName, $entry.DisplayVersion, $entry.ProductCode)
        $msiLog = Join-Path $env:TEMP 'DeadLoad-legacy-msi-uninstall.log'
        $result = Uninstall-DLLegacyMsi -ProductCode $entry.ProductCode -LogPath $msiLog -Confirm:$false
        Write-Host ('Legacy MSI: {0} (log {1})' -f $result, $msiLog)
        break
    }
    $legacyFolders = @(Join-Path $env:ProgramFiles 'Get-FreeSpace')
    if (${env:ProgramFiles(x86)}) { $legacyFolders += Join-Path ${env:ProgramFiles(x86)} 'Get-FreeSpace' }
    foreach ($folder in $legacyFolders)
    {
        $result = Remove-DLLegacyFolder -Path $folder -Confirm:$false
        if ($result -ne 'Absent') { Write-Host ('Legacy folder {0}: {1}' -f $folder, $result) }
    }
    $legacyTasks = @(Get-DLLegacyTask)
    if ($legacyTasks.Count -gt 0)
    {
        foreach ($removed in @(Remove-DLLegacyTask -Task $legacyTasks -Confirm:$false)) { Write-Host ('Legacy task removed: {0}' -f $removed) }
    }
    # The product is gone; drop Chocolatey's record of a package that installed it, or choco
    # upgrade all would put it back beside DeadLoad.
    foreach ($package in @(Find-DLLegacyChocolateyPackage))
    {
        $result = Remove-DLLegacyChocolateyPackage -Id $package.Id -Confirm:$false
        Write-Host ('Legacy Chocolatey package {0} {1} (matched by {2}): {3}' -f $package.Id, $package.Version, $package.MatchedBy, $result)
    }

    # 2. Program files.
    foreach ($row in @(Install-DLPayload -Source $Payload -Destination $InstallPath -Confirm:$false))
    {
        Write-Host ('{0}: {1}' -f $row.Folder, $row.Mode)
    }

    # 3 and 4. Data folder and event source.
    Set-DLDataAcl -Path $DataPath -Confirm:$false
    Write-Host ('Event source DeadLoad: {0}' -f (Register-DLEventSource -Confirm:$false))

    # 5. Local registry values the engine and support read.
    Set-DLLocalRegistry -Version $version -InstallPath $InstallPath -ReportOnly $Options.ReportOnly -Confirm:$false
    if ($Options.ReportOnly -eq $true) { Write-Host 'ReportOnly = 1 set in HKLM\SOFTWARE\DeadLoad.' }
    elseif ($Options.ReportOnly -eq $false) { Write-Host 'Local ReportOnly value cleared in HKLM\SOFTWARE\DeadLoad (policy, if set, still applies).' }

    # 6. Tray at sign-in and the Start menu shortcut.
    $trayExe = Join-Path $InstallPath 'tray\DeadLoadTray.exe'
    $trayInstalled = [System.IO.File]::Exists($trayExe)
    if ($Options.NoTray)
    {
        Write-Host ('Tray Run value: {0}' -f (Remove-DLTrayRunKey -Confirm:$false))
    }
    elseif ($trayInstalled)
    {
        Set-DLTrayRunKey -ExePath $trayExe -Confirm:$false
    }
    else
    {
        Write-Warning ('{0} is not in this package; the tray is not started at sign-in.' -f $trayExe)
    }
    # The Start menu entry opens the window whatever /NoTray says: it is the user's own request.
    $shortcut = 'Skipped'
    if ($trayInstalled)
    {
        try { $shortcut = Set-DLStartMenuShortcut -InstallPath $InstallPath -Confirm:$false }
        catch
        {
            $shortcut = 'Failed'
            Write-Warning ('Start menu shortcut not written: {0}' -f $_.Exception.Message)
        }
        Write-Host ('Start menu shortcut {0}: {1}' -f (Get-DLStartMenuShortcutPath), $shortcut)
    }
    # The diagnostic entry needs no tray: it starts tools\DeadLoad-Diagnostic.exe (D41). A
    # payload without that EXE (a build without the probe) must not leave an entry pointing
    # at nothing.
    $diagnosticPath = Get-DLStartMenuShortcutPath -Entry Diagnostic
    if ([System.IO.File]::Exists((Get-DLStartMenuEntry -InstallPath $InstallPath -Entry Diagnostic).Target))
    {
        try { $diagnosticShortcut = Set-DLStartMenuShortcut -InstallPath $InstallPath -Entry Diagnostic -Confirm:$false }
        catch
        {
            $diagnosticShortcut = 'Failed'
            Write-Warning ('Start menu shortcut not written: {0}' -f $_.Exception.Message)
        }
    }
    else { $diagnosticShortcut = Remove-DLStartMenuShortcut -Entry Diagnostic -Confirm:$false }
    Write-Host ('Start menu shortcut {0}: {1}' -f $diagnosticPath, $diagnosticShortcut)

    # 7. Optional local policy templates (domains normally use the central store).
    if ($Options.InstallAdmxLocally)
    {
        foreach ($file in @(Install-DLAdmx -Source (Join-Path $InstallPath 'policy') -Confirm:$false)) { Write-Host ('Policy template: {0}' -f $file) }
    }

    # 8. Scheduled tasks, created or replaced by the installed engine itself.
    Import-Module (Join-Path $InstallPath 'engine\DeadLoad\DeadLoad.psd1') -Force
    foreach ($row in @(Sync-DeadLoadSchedule -Register -InstallPath $InstallPath -Confirm:$false))
    {
        Write-Host ('Task {0}: {1}' -f $row.Name, $row.Action)
    }

    # 9. Apps and features.
    if ($SetupExe)
    {
        $copy = Install-DLSetupCopy -Source $SetupExe -Destination (Join-Path $InstallPath 'setup') -Confirm:$false
        Write-Host ('Setup copy {0}: {1}' -f $copy.Path, $copy.Mode)
        $entry = Set-DLUninstallEntry -Version $version -InstallPath $InstallPath -SetupExe $copy.Path -Confirm:$false
    }
    else
    {
        $entry = Set-DLUninstallEntry -Version $version -InstallPath $InstallPath -Confirm:$false
    }
    if ($entry -ne 'Absent') { Write-Host ('Apps and features entry: {0}' -f $entry) }

    # 10. The tray for the signed-in user. Not fatal: the Run value starts it at the next sign-in.
    $trayStart = 'Skipped'
    if ($StartTray -ne 'None' -and $trayInstalled -and -not $Options.NoTray)
    {
        try
        {
            $trayStart = Start-DLTrayForUser -TrayExe $trayExe -OpenWindow:($StartTray -eq 'Window') -Confirm:$false
            $said = @{
                NoUser = 'nobody is signed in at the console; it starts at the next sign-in'
                AlreadyRunning = 'already running for the signed-in user'
                Started = 'started for the signed-in user'
                OpenRequested = 'already running; asked it to open the DeadLoad window'
            }
            Write-Host ('Tray: {0}.' -f $said[[string]$trayStart])
        }
        catch
        {
            $trayStart = 'Failed'
            Write-Warning ('The tray could not be started for the signed-in user; it starts at the next sign-in: {0}' -f $_.Exception.Message)
        }
    }

    $mode = 'is installed'
    try { $mode = Get-DLEffectiveModeText -InstallPath $InstallPath }
    catch { Write-Warning ('The effective mode could not be read: {0}' -f $_.Exception.Message) }
    Write-Host ('DeadLoad {0} installed in {1} and {2}.' -f $version, $InstallPath, $mode)
    $installedTray = $null
    if ($trayInstalled) { $installedTray = $trayExe }
    return [pscustomobject]@{ Version = $version; InstallPath = $InstallPath; TrayExe = $installedTray; UninstallEntry = $entry; Shortcut = $shortcut; DiagnosticShortcut = $diagnosticShortcut; TrayStart = $trayStart; Mode = $mode }
}

function Uninstall-DLProduct
{
    <#
        .SYNOPSIS
            Uninstalls DeadLoad: the one uninstall sequence of both packages.

        .DESCRIPTION
            Removes the scheduled tasks (first, so no run starts while files go), the tray Run
            value, the Start menu shortcuts, the event source, the setup copy, the program folder,
            the Apps and features entry and the package's local registry values. DataPath (reports,
            logs) and any other local settings stay unless Options.PurgeData.
            HKLM\SOFTWARE\Policies\DeadLoad belongs to Group Policy and is never touched. A tray
            still running in a user session holds its exe open; it is never stopped here (that
            would interrupt the user): the rest goes and
            the leftover is reported.

        .OUTPUTS
            InstallPath, Removed (the program folder is gone), DataPath, Purged.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param
    (
        [Parameter(Mandatory)] [psobject]$Options,
        [string]$InstallPath = (Join-Path $env:ProgramFiles 'DeadLoad'),
        [string]$DataPath = (Join-Path $env:ProgramData 'DeadLoad')
    )

    if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess)
    {
        throw 'DeadLoad must be uninstalled from a 64-bit PowerShell host on 64-bit Windows.'
    }
    if (-not $PSCmdlet.ShouldProcess($InstallPath, 'Uninstall DeadLoad')) { return }

    # The engine owns the task layout.
    $engineManifest = Join-Path $InstallPath 'engine\DeadLoad\DeadLoad.psd1'
    if (Test-Path -LiteralPath $engineManifest)
    {
        Import-Module $engineManifest -Force
        foreach ($row in @(Sync-DeadLoadSchedule -Remove -Confirm:$false)) { Write-Host ('Task {0}: {1}' -f $row.Name, $row.Action) }
        Remove-Module -Name DeadLoad -Force -ErrorAction SilentlyContinue
    }
    else
    {
        Write-Warning ('{0} not found; scheduled tasks in \DeadLoad\ were not removed.' -f $engineManifest)
    }

    Write-Host ('Tray Run value: {0}' -f (Remove-DLTrayRunKey -Confirm:$false))
    Write-Host ('Start menu shortcut: {0}' -f (Remove-DLStartMenuShortcut -Confirm:$false))
    Write-Host ('Start menu shortcut DeadLoad diagnostic: {0}' -f (Remove-DLStartMenuShortcut -Entry Diagnostic -Confirm:$false))
    Write-Host ('Event source DeadLoad: {0}' -f (Unregister-DLEventSource -Confirm:$false))

    $setupResult = Remove-DLSetupCopy -Path (Join-Path $InstallPath 'setup') -Confirm:$false
    if ($setupResult -ne 'Absent') { Write-Host ('Setup copy: {0}' -f $setupResult) }
    try
    {
        if (Remove-DLProductTree -Path $InstallPath -Confirm:$false) { Write-Host ('Removed {0}' -f $InstallPath) }
    }
    catch
    {
        Write-Warning ('{0} not fully removed ({1}). Remove it after the users sign out.' -f $InstallPath, $_.Exception.Message)
    }

    $entry = Remove-DLUninstallEntry -Confirm:$false
    if ($entry -ne 'Absent') { Write-Host ('Apps and features entry: {0}' -f $entry) }
    Write-Host ('HKLM\SOFTWARE\DeadLoad: {0}' -f (Remove-DLLocalRegistry -Purge:$Options.PurgeData -Confirm:$false))

    $purged = $false
    if ($Options.PurgeData)
    {
        if (Remove-DLProductTree -Path $DataPath -Confirm:$false) { Write-Host ('Removed {0}' -f $DataPath) }
        $purged = $true
    }
    else
    {
        Write-Host ('{0} kept (reports and logs). Uninstall with PurgeData to remove it.' -f $DataPath)
    }
    return [pscustomobject]@{ InstallPath = $InstallPath; Removed = (-not [System.IO.Directory]::Exists($InstallPath)); DataPath = $DataPath; Purged = $purged }
}

Export-ModuleMember -Function Get-DLManifestData, Get-DLPackageOptions, Remove-DLProductTree, Copy-DLTree, Install-DLPayload,
    Set-DLDataAcl, Register-DLEventSource, Unregister-DLEventSource, Set-DLLocalRegistry, Remove-DLLocalRegistry,
    Set-DLTrayRunKey, Remove-DLTrayRunKey, Get-DLStartMenuShortcutPath, Set-DLStartMenuShortcut, Remove-DLStartMenuShortcut,
    Get-DLConsoleUser, Start-DLTrayForUser, Get-DLEffectiveModeText, Install-DLAdmx, Find-DLLegacyInstall, Uninstall-DLLegacyMsi,
    Remove-DLLegacyFolder, Get-DLLegacyTask, Remove-DLLegacyTask, Find-DLLegacyChocolateyPackage,
    Remove-DLLegacyChocolateyPackage, Set-DLUninstallEntry, Remove-DLUninstallEntry, Install-DLSetupCopy,
    Remove-DLSetupCopy, Install-DLProduct, Uninstall-DLProduct
