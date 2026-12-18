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
$script:DLPackageSwitches = @('NoTray', 'ReportOnly', 'InstallAdmxLocally', 'PurgeData', 'ResetOptions')
# Apps and features entry the setup EXE writes (64-bit view; the installers refuse a 32-bit host).
$script:DLUninstallKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\DeadLoad'
# Machine locations Install-DLProduct changes. Module variables rather than literals in the
# sequence, so the tests can point one install at a %TEMP% sandbox and an HKCU test key.
$script:DLLocalKey = 'HKLM:\SOFTWARE\DeadLoad'
# The install options both packages remember for upgrades and repairs (ARCHITECTURE D45).
$script:DLSetupOptionsKey = 'HKLM:\SOFTWARE\DeadLoad\Setup'
$script:DLRememberedOptions = @('NoTray', 'InstallAdmxLocally')
$script:DLRunKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'
$script:DLRunValueName = 'DeadLoadTray'
$script:DLPolicyDefinitions = Join-Path $env:SystemRoot 'PolicyDefinitions'
# Where Windows keeps the deletes queued for the next restart (MoveFileEx, delay until reboot).
$script:DLSessionManagerKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager'
# Test-only failure and restart injection (Get-DLInstallTestHook); never set on a real machine.
$script:DLTestHookVariable = 'DEADLOAD_TEST_INSTALL_HOOK'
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
            NoTray, ReportOnly, InstallAdmxLocally, PurgeData and ResetOptions, plus Explicit:
            the names the administrator gave.

        .DESCRIPTION
            A bare switch (/NoTray) arrives as the string 'true'. Names are case-insensitive.
            An unknown name is a warning (a typo must not fail a fleet upgrade); an unreadable
            value is an error (a switch must never be guessed). ReportOnly is $null when not
            given, because /ReportOnly:0 (clear the local value) must differ from leaving an
            administrator's value alone; the others are $false when not given. Explicit tells a
            given /NoTray:false from an absent /NoTray: only a given value overrides the option
            an earlier install remembered (D45, Resolve-DLInstallOptions).
    #>
    [CmdletBinding()]
    param ([System.Collections.IDictionary]$Parameters = @{})

    $options = [ordered]@{}
    foreach ($name in $script:DLPackageSwitches) { $options[$name] = $false }
    $options['ReportOnly'] = $null
    $explicit = New-Object 'System.Collections.Generic.List[string]'

    foreach ($key in @($Parameters.Keys))
    {
        $match = $script:DLPackageSwitches | Where-Object { $_ -eq [string]$key } | Select-Object -First 1
        if (-not $match)
        {
            Write-Warning ('Unknown package parameter /{0} ignored. Known: /{1}' -f $key, ($script:DLPackageSwitches -join ', /'))
            continue
        }
        $value = $Parameters[$key]
        if (-not $explicit.Contains($match)) { $explicit.Add($match) }
        if ($value -is [bool]) { $options[$match] = $value; continue }
        $text = ([string]$value).Trim()
        if (@('', 'true', '1', 'yes') -contains $text) { $options[$match] = $true }
        elseif (@('false', '0', 'no') -contains $text) { $options[$match] = $false }
        else { throw ('Package parameter /{0} has an unreadable value: {1}' -f $match, $text) }
    }
    $options['Explicit'] = $explicit.ToArray()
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

        .PARAMETER Journal
            Install-DLProduct's rollback journal (D46). Each folder changed is added to it as
            soon as it is in place, and the previous copy is kept as <name>.old-<id> (an
            in-place update first copies the folder there) instead of being deleted, so
            Restore-DLPayload can put it back if a later step fails; Complete-DLPayload deletes
            the kept copies once the whole install succeeded.

        .OUTPUTS
            One row per folder: Folder, Path, Mode (Created, Replaced, InPlace, Missing, WhatIf)
            and Previous (the kept copy, with -Journal only).
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param
    (
        [Parameter(Mandatory)] [string]$Source,
        [Parameter(Mandatory)] [string]$Destination,
        [string[]]$Folder = @('engine', 'tray', 'policy', 'tools'),
        [System.Collections.Generic.List[object]]$Journal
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
                # The rename failed, so $old does not exist: with a journal, the current
                # content is copied there first, as the copy a rollback puts back.
                $previous = $null
                if ($null -ne $Journal)
                {
                    Copy-DLTree -Source $target -Destination $old
                    $previous = $old
                }
                Update-DLTreeInPlace -Source $staging -Destination $target
                [void](Remove-DLProductTree -Path $staging -Confirm:$false)
                $row = [pscustomobject]@{ Folder = $name; Path = $target; Mode = 'InPlace'; Previous = $previous }
                if ($null -ne $Journal) { $Journal.Add($row) }
                $row
                continue
            }
        }

        try { [System.IO.Directory]::Move($staging, $target) }
        catch
        {
            if ($old) { [System.IO.Directory]::Move($old, $target) }
            throw
        }
        $row = [pscustomobject]@{ Folder = $name; Path = $target; Mode = $mode; Previous = $null }
        if ($null -ne $Journal)
        {
            $row.Previous = $old
            $Journal.Add($row)
        }
        elseif ($old)
        {
            try { [void](Remove-DLProductTree -Path $old -Confirm:$false) }
            catch { Write-Warning ('Old copy kept at {0}: {1}' -f $old, $_.Exception.Message) }
        }
        $row
    }
}

function Restore-DLPayload
{
    <#
        .SYNOPSIS
            Puts back the program folders a failed install or upgrade changed (D46), from the
            rows Install-DLPayload added to the journal, newest first.

        .DESCRIPTION
            Created: the new folder is deleted (Remove-DLProductTree). Replaced: the new folder
            is renamed aside as <name>.new-<id> and the kept previous copy renamed back, then
            the new one is deleted; when the new folder cannot be renamed (a file in it is in
            use), the previous copy is written over it file by file (Update-DLTreeInPlace).
            InPlace: the previous copy is written back file by file. A kept copy that cannot be
            deleted stays as <name>.old-<id> or <name>.new-<id>, which the next install removes
            (Remove-DLStaleUpgradeItems). Throws on the first folder it cannot restore.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param ([Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.List[object]]$Journal)

    for ($i = $Journal.Count - 1; $i -ge 0; $i--)
    {
        $row = $Journal[$i]
        if (-not $PSCmdlet.ShouldProcess($row.Path, ('Restore the previous {0} folder' -f $row.Folder))) { continue }
        $leftover = $null
        if ($row.Mode -eq 'Created')
        {
            $leftover = $row.Path
        }
        elseif ($row.Mode -eq 'Replaced')
        {
            $aside = Join-Path (Split-Path -Path $row.Path -Parent) ('{0}.new-{1}' -f $row.Folder, [guid]::NewGuid().ToString('N'))
            $swapped = $false
            try
            {
                [System.IO.Directory]::Move($row.Path, $aside)
                $swapped = $true
            }
            catch { Write-Verbose ('{0} could not be renamed ({1}); restoring file by file.' -f $row.Path, $_.Exception.Message) }
            if ($swapped)
            {
                [System.IO.Directory]::Move($row.Previous, $row.Path)
                $leftover = $aside
            }
            else
            {
                Update-DLTreeInPlace -Source $row.Previous -Destination $row.Path
                $leftover = $row.Previous
            }
        }
        elseif ($row.Mode -eq 'InPlace' -and $row.Previous)
        {
            Update-DLTreeInPlace -Source $row.Previous -Destination $row.Path
            $leftover = $row.Previous
        }
        if ($leftover)
        {
            try { [void](Remove-DLProductTree -Path $leftover -Confirm:$false) }
            catch { Write-Warning ('Kept {0} (the next install removes it): {1}' -f $leftover, $_.Exception.Message) }
        }
        Write-Host ('{0}: restored ({1})' -f $row.Folder, $row.Mode)
    }
}

function Complete-DLPayload
{
    # After a successful install: deletes the previous copies Install-DLPayload kept for a
    # rollback. One still in use (a running tray's folder) stays and goes at the next install.
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.List[object]]$Journal)

    foreach ($row in $Journal)
    {
        if (-not $row.Previous) { continue }
        try { [void](Remove-DLProductTree -Path $row.Previous -Confirm:$false) }
        catch { Write-Warning ('Old copy kept at {0}: {1}' -f $row.Previous, $_.Exception.Message) }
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
            Removes the package's Version, InstallPath and PolicyTemplates values; the key itself
            only when it is then empty, or with -Purge (local settings an administrator wrote
            survive an uninstall unless /PurgeData). Never touches SOFTWARE\Policies (GPO owns it).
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
    if (-not $PSCmdlet.ShouldProcess($Path, 'Remove Version, InstallPath and PolicyTemplates')) { return 'WhatIf' }
    foreach ($name in 'Version', 'InstallPath', 'PolicyTemplates') { Remove-ItemProperty -LiteralPath $Path -Name $name -ErrorAction SilentlyContinue }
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
            separate, user-impacting decision); 1641 (Windows Installer reports it started a
            restart, which /norestart should prevent) is success with a warning; anything else
            fails the install. Install-DLProduct passes 3010 and 1641 on as its RestartExitCode.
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
        1641
        {
            Write-Warning ('Legacy MSI {0} removed; Windows Installer reports that it started a restart (1641). DeadLoad itself never restarts the computer.' -f $ProductCode)
            return 'RemovedRestartInitiated'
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

function Get-DLOptionValue
{
    # One option of an options object, or Default when the object has no such property (an
    # object a caller built by hand; StrictMode would throw on the missing property).
    param ([Parameter(Mandatory)] [psobject]$Options, [Parameter(Mandatory)] [string]$Name, $Default = $null)

    # The comma keeps an empty Explicit list a list: returned bare, it would arrive as $null.
    $property = $Options.PSObject.Properties[$Name]
    if ($property) { return , $property.Value }
    return , $Default
}

function Read-DLSetupOptions
{
    <#
        .SYNOPSIS
            The install options an earlier install remembered (D45): NoTray and
            InstallAdmxLocally ($true or $false), ReportOnly ($true, $false, or $null when the
            administrator never chose it). $null when nothing is remembered.
    #>
    [CmdletBinding()]
    param ([string]$Path = $script:DLSetupOptionsKey)

    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $key = Get-Item -LiteralPath $Path
    $result = [ordered]@{}
    foreach ($name in @($script:DLRememberedOptions) + 'ReportOnly')
    {
        # A value of another type than DWORD is not one this module wrote: not remembered.
        $value = $key.GetValue($name)
        $result[$name] = $null
        if ($value -is [int]) { $result[$name] = ($value -ne 0) }
    }
    return [pscustomobject]$result
}

function Write-DLSetupOptions
{
    <#
        .SYNOPSIS
            Remembers the install options (D45) under HKLM\SOFTWARE\DeadLoad\Setup: NoTray and
            InstallAdmxLocally always (REG_DWORD 0 or 1), ReportOnly only when Record.ReportOnly
            is not $null (an explicit choice); otherwise an earlier ReportOnly value is removed.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param ([string]$Path = $script:DLSetupOptionsKey, [Parameter(Mandatory)] [psobject]$Record)

    if (-not $PSCmdlet.ShouldProcess($Path, 'Remember the install options')) { return }
    if (-not (Test-Path -LiteralPath $Path)) { $null = New-Item -Path $Path -Force }
    foreach ($name in $script:DLRememberedOptions)
    {
        $null = New-ItemProperty -LiteralPath $Path -Name $name -Value ([int][bool]$Record.$name) -PropertyType DWord -Force
    }
    if ($null -ne $Record.ReportOnly) { $null = New-ItemProperty -LiteralPath $Path -Name 'ReportOnly' -Value ([int][bool]$Record.ReportOnly) -PropertyType DWord -Force }
    elseif ($null -ne (Get-Item -LiteralPath $Path).GetValue('ReportOnly')) { Remove-ItemProperty -LiteralPath $Path -Name 'ReportOnly' }
}

function Remove-DLSetupOptions
{
    <#
        .SYNOPSIS
            Uninstall: forgets the remembered install options (D45), so a later install starts
            from its own arguments. Returns Removed, Absent or WhatIf.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param ([string]$Path = $script:DLSetupOptionsKey)

    if ($Path -match '\\Policies(\\|$)') { throw ('Refused: {0} is a policy key.' -f $Path) }
    if (-not (Test-Path -LiteralPath $Path)) { return 'Absent' }
    if (-not $PSCmdlet.ShouldProcess($Path, 'Forget the remembered install options')) { return 'WhatIf' }
    Remove-Item -LiteralPath $Path -Force
    return 'Removed'
}

function Get-DLInferredOptions
{
    # An upgrade from a version that remembered nothing (0.2.0 and earlier): NoTray when the
    # tray's Run value is missing, InstallAdmxLocally when DeadLoad.admx is in the local
    # PolicyDefinitions folder; what the previous install was given, read from what it left.
    [CmdletBinding()]
    param ([string]$RunKey = $script:DLRunKey, [string]$PolicyDefinitions = $script:DLPolicyDefinitions)

    $run = $null
    if (Test-Path -LiteralPath $RunKey) { $run = (Get-Item -LiteralPath $RunKey).GetValue($script:DLRunValueName) }
    return [pscustomobject]@{
        NoTray = ($null -eq $run)
        InstallAdmxLocally = [System.IO.File]::Exists((Join-Path $PolicyDefinitions 'DeadLoad.admx'))
        ReportOnly = $null
    }
}

function Resolve-DLInstallOptions
{
    <#
        .SYNOPSIS
            The options an install, upgrade or repair applies, and the record it leaves (D45).

        .DESCRIPTION
            NoTray and InstallAdmxLocally: an argument given in this run wins (Options.Explicit
            names them; an options object without Explicit counts as all given); otherwise the
            remembered value (Recorded), otherwise what the previous install left (Inferred, an
            upgrade from a version that remembered nothing), otherwise off. ResetOptions ignores
            the remembered and inferred values.

            ReportOnly: only an argument given in this run (or the setup's first-install
            question) changes the local value. A remembered ReportOnly is never applied again:
            after the install the local value is the live setting that the DeadLoad window and
            Set-DeadLoadSetting change, and an upgrade must not silently undo such a change. The
            record keeps the last explicit ReportOnly as the deployment's choice; ResetOptions
            drops it.

        .OUTPUTS
            NoTray, ReportOnly, InstallAdmxLocally, PurgeData (what Install-DLProduct applies),
            Source (per remembered option: Argument, Remembered, Inferred or Default) and Record
            (what Write-DLSetupOptions keeps).
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [psobject]$Options, [psobject]$Recorded, [psobject]$Inferred)

    $explicit = Get-DLOptionValue -Options $Options -Name 'Explicit' -Default $null
    $handBuilt = $null -eq $explicit
    $explicit = @($explicit)
    $reset = [bool](Get-DLOptionValue -Options $Options -Name 'ResetOptions' -Default $false)
    $reportOnly = Get-DLOptionValue -Options $Options -Name 'ReportOnly'

    $applied = [ordered]@{}
    $source = @{}
    foreach ($name in $script:DLRememberedOptions)
    {
        if ($handBuilt -or $explicit -contains $name)
        {
            $applied[$name] = [bool](Get-DLOptionValue -Options $Options -Name $name -Default $false)
            $source[$name] = 'Argument'
        }
        elseif (-not $reset -and $null -ne $Recorded -and $null -ne $Recorded.$name)
        {
            $applied[$name] = [bool]$Recorded.$name
            $source[$name] = 'Remembered'
        }
        elseif (-not $reset -and $null -ne $Inferred)
        {
            $applied[$name] = [bool]$Inferred.$name
            $source[$name] = 'Inferred'
        }
        else
        {
            $applied[$name] = $false
            $source[$name] = 'Default'
        }
    }

    $recordedReportOnly = $reportOnly
    if ($null -eq $recordedReportOnly -and -not $reset -and $null -ne $Recorded) { $recordedReportOnly = $Recorded.ReportOnly }
    return [pscustomobject]@{
        NoTray = $applied['NoTray']
        ReportOnly = $reportOnly
        InstallAdmxLocally = $applied['InstallAdmxLocally']
        PurgeData = [bool](Get-DLOptionValue -Options $Options -Name 'PurgeData' -Default $false)
        Source = $source
        Record = [pscustomobject]@{ NoTray = $applied['NoTray']; InstallAdmxLocally = $applied['InstallAdmxLocally']; ReportOnly = $recordedReportOnly }
    }
}

function Get-DLRegistrySnapshot
{
    # The values of one key (every value, or only -Name), with their kinds, for a rollback.
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [string]$Path, [string[]]$Name)

    $values = New-Object 'System.Collections.Generic.List[object]'
    $exists = Test-Path -LiteralPath $Path
    if ($exists)
    {
        $key = Get-Item -LiteralPath $Path
        foreach ($valueName in $key.GetValueNames())
        {
            if (-not $valueName) { continue }
            if ($Name -and $Name -notcontains $valueName) { continue }
            # Unexpanded: an ExpandString value must come back as it was written.
            $value = $key.GetValue($valueName, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            $values.Add([pscustomobject]@{ Name = $valueName; Kind = [string]$key.GetValueKind($valueName); Value = $value })
        }
    }
    return [pscustomobject]@{ Path = $Path; Exists = $exists; Name = $Name; Values = $values.ToArray() }
}

function Restore-DLRegistrySnapshot
{
    <#
        .SYNOPSIS
            Puts a key back as Get-DLRegistrySnapshot saw it.

        .DESCRIPTION
            With the snapshot's Name list only those values are restored (written back or
            removed): the key holds other settings, which are left alone; the key itself goes
            only when it did not exist before and is empty now. Without it the whole key is
            restored: values it did not have are removed, and a key that did not exist is
            deleted (such keys have no subkeys).
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param ([Parameter(Mandatory)] [psobject]$Snapshot)

    $path = $Snapshot.Path
    if (-not $PSCmdlet.ShouldProcess($path, 'Restore registry values')) { return }
    $saved = @{}
    foreach ($value in $Snapshot.Values) { $saved[$value.Name] = $value }

    if ($Snapshot.Name)
    {
        if ($saved.Count -gt 0 -and -not (Test-Path -LiteralPath $path)) { $null = New-Item -Path $path -Force }
        if (-not (Test-Path -LiteralPath $path)) { return }
        foreach ($name in $Snapshot.Name)
        {
            if ($saved.ContainsKey($name)) { $null = New-ItemProperty -LiteralPath $path -Name $name -Value $saved[$name].Value -PropertyType $saved[$name].Kind -Force }
            elseif (@((Get-Item -LiteralPath $path).GetValueNames()) -contains $name) { Remove-ItemProperty -LiteralPath $path -Name $name }
        }
        $key = Get-Item -LiteralPath $path
        if (-not $Snapshot.Exists -and $key.ValueCount -eq 0 -and $key.SubKeyCount -eq 0) { Remove-Item -LiteralPath $path -Force }
        return
    }

    if (-not $Snapshot.Exists)
    {
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
        return
    }
    if (-not (Test-Path -LiteralPath $path)) { $null = New-Item -Path $path -Force }
    foreach ($name in @((Get-Item -LiteralPath $path).GetValueNames()))
    {
        if ($name -and -not $saved.ContainsKey($name)) { Remove-ItemProperty -LiteralPath $path -Name $name }
    }
    foreach ($value in $Snapshot.Values) { $null = New-ItemProperty -LiteralPath $path -Name $value.Name -Value $value.Value -PropertyType $value.Kind -Force }
}

function Get-DLFileSnapshot
{
    # The content of files an install step may create or overwrite outside the program folder
    # (Start menu shortcuts, local policy templates), for a rollback. A reparse point is not
    # read, and Restore-DLFileSnapshot leaves it alone.
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Path)

    foreach ($file in $Path)
    {
        $bytes = $null
        $link = $false
        $written = $null
        if ([System.IO.File]::Exists($file))
        {
            $info = New-Object System.IO.FileInfo $file
            if (Test-DLReparsePoint -Item $info) { $link = $true }
            else
            {
                $bytes = [System.IO.File]::ReadAllBytes($file)
                $written = $info.LastWriteTimeUtc
            }
        }
        [pscustomobject]@{ Path = $file; Bytes = $bytes; Written = $written; Link = $link }
    }
}

function Restore-DLFileSnapshot
{
    <#
        .SYNOPSIS
            Puts files back as Get-DLFileSnapshot saw them: the saved content is written under a
            temporary name in the same folder and renamed into place, with its old write time; a
            file that still has the saved content is left alone; a file that did not exist is
            deleted by its full path. Reparse points (the file or its folder) are refused.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param ([Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Snapshot)

    foreach ($entry in $Snapshot)
    {
        if ($entry.Link) { continue }
        if (-not $PSCmdlet.ShouldProcess($entry.Path, 'Restore the file')) { continue }
        $folder = Split-Path -Path $entry.Path -Parent
        if ([System.IO.Directory]::Exists($folder) -and (Test-DLReparsePoint -Item (New-Object System.IO.DirectoryInfo $folder))) { throw ('Refused: {0} is a reparse point.' -f $folder) }
        $exists = [System.IO.File]::Exists($entry.Path)
        if ($exists -and (Test-DLReparsePoint -Item (New-Object System.IO.FileInfo $entry.Path))) { throw ('Refused: {0} is a reparse point.' -f $entry.Path) }
        if ($null -eq $entry.Bytes)
        {
            if ($exists) { [System.IO.File]::Delete($entry.Path) }
            continue
        }
        if ($exists -and (New-Object System.IO.FileInfo $entry.Path).Length -eq $entry.Bytes.Length)
        {
            # Small files (shortcuts, policy templates): comparing their Base64 text is enough.
            if ([System.Convert]::ToBase64String([System.IO.File]::ReadAllBytes($entry.Path)) -eq [System.Convert]::ToBase64String([byte[]]$entry.Bytes)) { continue }
        }
        [void][System.IO.Directory]::CreateDirectory($folder)
        $temporary = Join-Path $folder ('{0}.{1}.dltmp' -f [System.IO.Path]::GetFileName($entry.Path), [guid]::NewGuid().ToString('N'))
        try
        {
            [System.IO.File]::WriteAllBytes($temporary, [byte[]]$entry.Bytes)
            [System.IO.File]::SetLastWriteTimeUtc($temporary, $entry.Written)
            if ($exists) { [System.IO.File]::Replace($temporary, $entry.Path, [NullString]::Value) }
            else { [System.IO.File]::Move($temporary, $entry.Path) }
        }
        finally
        {
            if ([System.IO.File]::Exists($temporary)) { [System.IO.File]::Delete($temporary) }
        }
    }
}

function Test-DLEventSource
{
    # The one place the event source is looked up for a rollback, so tests can replace it
    # (SourceExists needs administrator rights: it scans every log, including Security).
    [CmdletBinding()]
    param ([string]$Source = 'DeadLoad')

    return [System.Diagnostics.EventLog]::SourceExists($Source)
}

function Get-DLInstallTestHook
{
    <#
        .SYNOPSIS
            The test path of the install (tests\Packaging.Tests.ps1 and tests\Sandbox only):
            DEADLOAD_TEST_INSTALL_HOOK=<version>:<action> in the installer's environment.

        .DESCRIPTION
            Fail: the install of exactly <version> fails after every step but the tray start,
            to prove the rollback (D46). 3010 or 1641: it reports that restart code as if a step
            had, to prove the exit code pass-through (no restart is started either way). The
            version must equal the version being installed, so a value left behind cannot touch
            any other install; a value in another form is ignored with a warning. Nothing sets
            this variable outside the tests. Returns the action, or $null.
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [string]$Version)

    $value = [System.Environment]::GetEnvironmentVariable($script:DLTestHookVariable)
    if (-not $value) { return $null }
    if ($value -notmatch '^(\d+\.\d+\.\d+):(Fail|3010|1641)$')
    {
        Write-Warning ('{0}={1} is not <version>:Fail, <version>:3010 or <version>:1641; ignored.' -f $script:DLTestHookVariable, $value)
        return $null
    }
    if ($Matches[1] -ne $Version) { return $null }
    Write-Warning ('Test hook {0}={1} is set: this install of {2} will {3}.' -f $script:DLTestHookVariable, $value, $Version, $(if ($Matches[2] -eq 'Fail') { 'fail and roll back' } else { 'report restart code ' + $Matches[2] }))
    return $Matches[2]
}

function Clear-DLPendingDelete
{
    <#
        .SYNOPSIS
            Cancels the deletes queued for the next restart under the install folder, so a
            reinstall before that restart is not deleted by it.

        .DESCRIPTION
            An uninstall queues a file it cannot remove (in use) for deletion at the next restart
            (PendingFileRenameOperations, MoveFileEx with MOVEFILE_DELAY_UNTIL_REBOOT), sometimes
            where it is, under %ProgramFiles%\DeadLoad. Installing again before that restart would
            let Windows delete the new copy at the restart. The value is a list of pairs: source,
            then target; an empty target means delete. Only the delete pairs whose source is the
            install folder or below it (with or without the \??\ prefix, any case) are removed;
            every other pair is kept exactly, in order. The value is written back (REG_MULTI_SZ)
            only when something was removed; a list with an odd number of entries is not one
            Windows wrote and is left alone. Returns the number of deletes cancelled.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param
    (
        [Parameter(Mandatory)] [string]$InstallPath,
        [string]$Path = $script:DLSessionManagerKey,
        [string]$Name = 'PendingFileRenameOperations'
    )

    if (-not (Test-Path -LiteralPath $Path)) { return 0 }
    $key = Get-Item -LiteralPath $Path
    if (@($key.GetValueNames()) -notcontains $Name) { return 0 }
    $entries = @($key.GetValue($Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames))
    if ($entries.Count % 2 -ne 0)
    {
        Write-Warning ('{0}\{1} has an odd number of entries; left as it is.' -f $Path, $Name)
        return 0
    }
    $root = [System.IO.Path]::GetFullPath($InstallPath).TrimEnd('\')
    $kept = New-Object 'System.Collections.Generic.List[string]'
    $removed = 0
    for ($i = 0; $i -lt $entries.Count; $i += 2)
    {
        $source = [string]$entries[$i]
        $target = [string]$entries[$i + 1]
        $plain = $source
        if ($plain.StartsWith('\??\')) { $plain = $plain.Substring(4) }
        $under = [string]::Equals($plain.TrimEnd('\'), $root, [System.StringComparison]::OrdinalIgnoreCase) -or
            $plain.StartsWith($root + '\', [System.StringComparison]::OrdinalIgnoreCase)
        if ($target -eq '' -and $under)
        {
            $removed++
            continue
        }
        $kept.Add($source)
        $kept.Add($target)
    }
    if ($removed -eq 0) { return 0 }
    if (-not $PSCmdlet.ShouldProcess(('{0}\{1}' -f $Path, $Name), ('Cancel {0} delete(s) at restart under {1}' -f $removed, $root))) { return 0 }
    if ($kept.Count -eq 0) { Remove-ItemProperty -LiteralPath $Path -Name $Name }
    else { $null = New-ItemProperty -LiteralPath $Path -Name $Name -Value $kept.ToArray() -PropertyType MultiString -Force }
    Write-Host ('Deletes queued for the next restart under {0} cancelled: {1}' -f $root, $removed)
    return $removed
}

function Merge-DLRestartCode
{
    # 1641 (a restart was started) outranks 3010 (a restart is required), which outranks 0.
    param ([int]$Current, [int]$Code)

    if ($Current -eq 1641 -or $Code -eq 1641) { return 1641 }
    if ($Current -eq 3010 -or $Code -eq 3010) { return 3010 }
    return 0
}

function New-DLInstallState
{
    # What Install-DLProduct snapshots before it changes anything a rollback must put back
    # (D46); the steps add to it as they go (payload journal, policy templates, setup copy).
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [string]$InstallPath, [Parameter(Mandatory)] [string]$DataPath, [string]$PreviousVersion)

    $files = New-Object 'System.Collections.Generic.List[object]'
    foreach ($entry in 'DeadLoad', 'Diagnostic') { foreach ($row in @(Get-DLFileSnapshot -Path @(Get-DLStartMenuShortcutPath -Entry $entry))) { $files.Add($row) } }
    return [pscustomobject]@{
        InstallPath = $InstallPath
        DataPath = $DataPath
        PreviousVersion = $PreviousVersion
        InstallFolderExisted = [System.IO.Directory]::Exists($InstallPath)
        DataFolderExisted = [System.IO.Directory]::Exists($DataPath)
        EventSourceExisted = [bool](Test-DLEventSource)
        LocalValues = Get-DLRegistrySnapshot -Path $script:DLLocalKey -Name 'Version', 'InstallPath', 'ReportOnly', 'PolicyTemplates'
        SetupOptions = Get-DLRegistrySnapshot -Path $script:DLSetupOptionsKey
        RunValue = Get-DLRegistrySnapshot -Path $script:DLRunKey -Name $script:DLRunValueName
        UninstallEntry = Get-DLRegistrySnapshot -Path $script:DLUninstallKey
        Files = $files
        Payload = New-Object 'System.Collections.Generic.List[object]'
        TasksChanged = $false
        SetupCopyChanged = $false
        SetupFolderExisted = $false
        SetupBackup = $null
    }
}

function Restore-DLInstall
{
    <#
        .SYNOPSIS
            Rolls a failed install, upgrade or repair back to the state New-DLInstallState saw
            (D46): the previous version keeps working, and a first install leaves nothing.

        .DESCRIPTION
            In order: the Apps and features entry and the setup copy; on a first install the
            tasks the new engine registered (removed by that engine before its files go); the
            program folders (Restore-DLPayload); on an upgrade the tasks, registered again by
            the restored engine; the Start menu shortcuts and local policy templates; the tray
            Run value, the remembered options and the Version, InstallPath and ReportOnly local
            values; and what a first install created: the event source, the data folder and
            the install folder. Each part is tried on its own, so one failure does not stop the
            rest; what could not be restored is named in one warning. Never throws: the caller
            rethrows the error that caused the rollback.
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [psobject]$State)

    $failed = New-Object 'System.Collections.Generic.List[string]'
    $attempt = {
        param ([string]$What, [scriptblock]$Action)
        try { & $Action }
        catch
        {
            $failed.Add($What)
            Write-Warning ('Rollback: {0} not restored: {1}' -f $What, $_.Exception.Message)
        }
    }
    $installPath = $State.InstallPath
    $setupFolder = Join-Path $installPath 'setup'

    & $attempt 'Apps and features entry' { Restore-DLRegistrySnapshot -Snapshot $State.UninstallEntry -Confirm:$false }
    if ($State.SetupCopyChanged)
    {
        & $attempt 'setup copy' {
            if ($State.SetupBackup)
            {
                [void](Install-DLSetupCopy -Source (Join-Path $State.SetupBackup $script:DLSetupExeName) -Destination $setupFolder -Confirm:$false)
                [void](Remove-DLProductTree -Path $State.SetupBackup -Confirm:$false)
            }
            elseif (-not $State.SetupFolderExisted) { [void](Remove-DLSetupCopy -Path $setupFolder -Confirm:$false) }
        }
    }
    if ($State.TasksChanged -and -not $State.PreviousVersion)
    {
        & $attempt 'scheduled tasks' { [void](Sync-DeadLoadSchedule -Remove -Confirm:$false) }
    }
    & $attempt 'program folders' { Restore-DLPayload -Journal $State.Payload -Confirm:$false }
    if ($State.TasksChanged -and $State.PreviousVersion)
    {
        & $attempt 'scheduled tasks' {
            Import-Module (Join-Path $installPath 'engine\DeadLoad\DeadLoad.psd1') -Force
            [void](Sync-DeadLoadSchedule -Register -InstallPath $installPath -Confirm:$false)
        }
    }
    if (-not $State.PreviousVersion) { Remove-Module -Name DeadLoad -Force -ErrorAction SilentlyContinue }
    & $attempt 'Start menu shortcuts and policy templates' { Restore-DLFileSnapshot -Snapshot $State.Files.ToArray() -Confirm:$false }
    & $attempt 'tray Run value' { Restore-DLRegistrySnapshot -Snapshot $State.RunValue -Confirm:$false }
    & $attempt 'remembered install options' { Restore-DLRegistrySnapshot -Snapshot $State.SetupOptions -Confirm:$false }
    & $attempt 'HKLM\SOFTWARE\DeadLoad values' { Restore-DLRegistrySnapshot -Snapshot $State.LocalValues -Confirm:$false }
    if (-not $State.EventSourceExisted)
    {
        & $attempt 'event source' { if (Test-DLEventSource) { [void](Unregister-DLEventSource -Confirm:$false) } }
    }
    if (-not $State.DataFolderExisted)
    {
        & $attempt 'data folder' { [void](Remove-DLProductTree -Path $State.DataPath -Confirm:$false) }
    }
    if (-not $State.InstallFolderExisted -and [System.IO.Directory]::Exists($installPath))
    {
        # Empty by now; a folder that is not empty keeps what this install did not put there.
        & $attempt 'install folder' { [System.IO.Directory]::Delete($installPath, $false) }
    }

    $was = 'DeadLoad is not installed, as before'
    if ($State.PreviousVersion) { $was = 'DeadLoad {0} is installed as before' -f $State.PreviousVersion }
    if ($failed.Count -gt 0) { Write-Warning ('Rolled back, except: {0}. {1} otherwise.' -f ($failed -join ', '), $was) }
    else { Write-Host ('Rolled back: {0}.' -f $was) }
}

function Install-DLProduct
{
    <#
        .SYNOPSIS
            Installs, upgrades or repairs DeadLoad from a payload folder: the one install
            sequence of both packages (chocolateyInstall.ps1 and the setup's
            Invoke-AppDeployToolkit.ps1).

        .DESCRIPTION
            Every step is idempotent; an upgrade or repair re-runs the same sequence:
              1. retire the legacy Get-FreeSpace product (MSI, folders, tasks, Chocolatey record)
                 first, so its tasks cannot run against a half-installed DeadLoad;
              then resolve the options: this run's arguments, else the options the last
              install remembered in HKLM\SOFTWARE\DeadLoad\Setup (D45, Resolve-DLInstallOptions);
              2. swap the payload folders (engine, tray, policy, tools) into InstallPath;
              3. data folder with the protected ACL (content kept);
              4. event source;
              5. HKLM\SOFTWARE\DeadLoad Version, InstallPath and an explicit ReportOnly, and the
                 remembered options;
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
                 elevated (Start-DLTrayForUser), unless NoTray.
            Steps 2 to 9 roll back when one of them fails (D46, Restore-DLInstall): the previous
            version's files, tasks, registry values, Apps and features entry, setup copy and
            shortcuts are put back (a first install removes what it added), and the error is
            thrown again, so both packages exit non-zero. The legacy retirement is not undone.
            The last host line says how DeadLoad now runs (report-only or cleanup on its
            schedule, and whether Group Policy decides it), so an unattended install that ends
            in cleanup mode shows it.
            Progress lines go to the host (Write-Host): Chocolatey shows only host output, and
            the setup redirects the information stream into its log. Never touches the content
            of DataPath or HKLM\SOFTWARE\Policies\DeadLoad. Never restarts the computer.

        .PARAMETER Options
            Get-DLPackageOptions output (NoTray, ReportOnly, InstallAdmxLocally, PurgeData,
            ResetOptions, Explicit).

        .PARAMETER StartTray
            None (default), Icon (start the tray if it is not running: silent installs and
            Chocolatey) or Window (start it and open the DeadLoad window, or have the running
            tray open it: interactive installs).

        .OUTPUTS
            Version, PreviousVersion, InstallPath, TrayExe ($null when the tray is not
            installed), UninstallEntry (Written, Updated, Absent), Shortcut, DiagnosticShortcut,
            TrayStart (Start-DLTrayForUser's answer, Skipped or Failed), Mode (the sentence
            fragment of the last line), Options (Resolve-DLInstallOptions output) and
            RestartExitCode: 0, or 3010 / 1641 when a step reported that Windows needs a restart
            (the packages pass it on as their exit code; nothing restarts the computer).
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
    if (Get-DLOptionValue -Options $Options -Name 'PurgeData' -Default $false) { Write-Host 'PurgeData applies to uninstall only; ignored.' }
    $hook = Get-DLInstallTestHook -Version $version
    $restartCode = 0

    # 1. Legacy Get-FreeSpace.
    foreach ($entry in @(Find-DLLegacyInstall))
    {
        Write-Host ('Removing legacy {0} {1} ({2})' -f $entry.DisplayName, $entry.DisplayVersion, $entry.ProductCode)
        $msiLog = Join-Path $env:TEMP 'DeadLoad-legacy-msi-uninstall.log'
        $result = Uninstall-DLLegacyMsi -ProductCode $entry.ProductCode -LogPath $msiLog -Confirm:$false
        Write-Host ('Legacy MSI: {0} (log {1})' -f $result, $msiLog)
        if ($result -eq 'RemovedRestartRequired') { $restartCode = Merge-DLRestartCode -Current $restartCode -Code 3010 }
        elseif ($result -eq 'RemovedRestartInitiated') { $restartCode = Merge-DLRestartCode -Current $restartCode -Code 1641 }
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

    # The options of this run: its arguments, else what the last install remembered (D45).
    $engineManifest = Join-Path $InstallPath 'engine\DeadLoad\DeadLoad.psd1'
    $previousVersion = $null
    if ([System.IO.File]::Exists($engineManifest))
    {
        try { $previousVersion = [string](Get-DLManifestData -Path $engineManifest).ModuleVersion }
        catch { Write-Warning ('The installed engine manifest cannot be read: {0}' -f $_.Exception.Message) }
    }
    $recorded = Read-DLSetupOptions -Path $script:DLSetupOptionsKey
    $inferred = $null
    if ($null -eq $recorded -and $previousVersion) { $inferred = Get-DLInferredOptions }
    $resolved = Resolve-DLInstallOptions -Options $Options -Recorded $recorded -Inferred $inferred
    foreach ($name in $script:DLRememberedOptions)
    {
        $from = $resolved.Source[$name]
        if ($from -eq 'Remembered') { Write-Host ('{0}: {1}, remembered from the last install.' -f $name, $resolved.$name) }
        elseif ($from -eq 'Inferred') { Write-Host ('{0}: {1}, as the previous install was set up.' -f $name, $resolved.$name) }
    }

    # An earlier uninstall may have queued files in the install folder for deletion at the next
    # restart; that restart must not delete what this install puts there.
    [void](Clear-DLPendingDelete -InstallPath $InstallPath -Confirm:$false)

    # From here on a failed step rolls everything back to this snapshot (D46).
    $state = New-DLInstallState -InstallPath $InstallPath -DataPath $DataPath -PreviousVersion $previousVersion
    $trayExe = Join-Path $InstallPath 'tray\DeadLoadTray.exe'
    try
    {
        # 2. Program files; the previous copies are kept until the whole install succeeded.
        foreach ($row in @(Install-DLPayload -Source $Payload -Destination $InstallPath -Journal $state.Payload -Confirm:$false))
        {
            Write-Host ('{0}: {1}' -f $row.Folder, $row.Mode)
        }

        # 3 and 4. Data folder and event source.
        Set-DLDataAcl -Path $DataPath -Confirm:$false
        Write-Host ('Event source DeadLoad: {0}' -f (Register-DLEventSource -Confirm:$false))

        # 5. Local registry values the engine and support read, and the remembered options.
        Set-DLLocalRegistry -Path $script:DLLocalKey -Version $version -InstallPath $InstallPath -ReportOnly $resolved.ReportOnly -Confirm:$false
        if ($resolved.ReportOnly -eq $true) { Write-Host 'ReportOnly = 1 set in HKLM\SOFTWARE\DeadLoad.' }
        elseif ($resolved.ReportOnly -eq $false) { Write-Host 'Local ReportOnly value cleared in HKLM\SOFTWARE\DeadLoad (policy, if set, still applies).' }
        Write-DLSetupOptions -Path $script:DLSetupOptionsKey -Record $resolved.Record -Confirm:$false

        # 6. Tray at sign-in and the Start menu shortcut.
        $trayInstalled = [System.IO.File]::Exists($trayExe)
        if ($resolved.NoTray)
        {
            Write-Host ('Tray Run value: {0}' -f (Remove-DLTrayRunKey -Path $script:DLRunKey -Name $script:DLRunValueName -Confirm:$false))
        }
        elseif ($trayInstalled)
        {
            Set-DLTrayRunKey -Path $script:DLRunKey -Name $script:DLRunValueName -ExePath $trayExe -Confirm:$false
        }
        else
        {
            Write-Warning ('{0} is not in this package; the tray is not started at sign-in.' -f $trayExe)
        }
        # The Start menu entry opens the window whatever NoTray says: it is the user's own request.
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
        if ($resolved.InstallAdmxLocally)
        {
            $policy = Join-Path $InstallPath 'policy'
            $targets = @(foreach ($admx in (New-Object System.IO.DirectoryInfo $policy).GetFiles('*.admx')) { Join-Path $script:DLPolicyDefinitions $admx.Name })
            foreach ($language in (New-Object System.IO.DirectoryInfo $policy).GetDirectories())
            {
                if (Test-DLReparsePoint -Item $language) { continue }
                foreach ($adml in $language.GetFiles('*.adml')) { $targets += Join-Path (Join-Path $script:DLPolicyDefinitions $language.Name) $adml.Name }
            }
            foreach ($row in @(Get-DLFileSnapshot -Path $targets)) { $state.Files.Add($row) }
            $templates = @(Install-DLAdmx -Source $policy -Destination $script:DLPolicyDefinitions -Confirm:$false)
            foreach ($file in $templates) { Write-Host ('Policy template: {0}' -f $file) }
            # The uninstall removes only the copies whose hash was recorded or matches the package (D44).
            Add-DLAdmxRecord -File $templates -Destination $script:DLPolicyDefinitions -Path $script:DLLocalKey -Confirm:$false
        }

        # 8. Scheduled tasks, created or replaced by the installed engine itself.
        $state.TasksChanged = $true
        Import-Module $engineManifest -Force
        foreach ($row in @(Sync-DeadLoadSchedule -Register -InstallPath $InstallPath -Confirm:$false))
        {
            Write-Host ('Task {0}: {1}' -f $row.Name, $row.Action)
        }

        # 9. Apps and features.
        if ($SetupExe)
        {
            $setupFolder = Join-Path $InstallPath 'setup'
            $setupCopy = Join-Path $setupFolder $script:DLSetupExeName
            $state.SetupFolderExisted = [System.IO.Directory]::Exists($setupFolder)
            if ($state.SetupFolderExisted) { Remove-DLStaleUpgradeItems -Destination $InstallPath -Folder 'setup' }
            # A different previous copy is kept beside it until the install succeeded: the
            # restored Apps and features entry runs it.
            if ([System.IO.File]::Exists($setupCopy) -and (Get-FileHash -LiteralPath $SetupExe -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $setupCopy -Algorithm SHA256).Hash)
            {
                $backup = Join-Path $InstallPath ('setup.old-{0}' -f [guid]::NewGuid().ToString('N'))
                [void][System.IO.Directory]::CreateDirectory($backup)
                [System.IO.File]::Copy($setupCopy, (Join-Path $backup $script:DLSetupExeName), $false)
                $state.SetupBackup = $backup
            }
            $state.SetupCopyChanged = $true
            $copy = Install-DLSetupCopy -Source $SetupExe -Destination $setupFolder -Confirm:$false
            Write-Host ('Setup copy {0}: {1}' -f $copy.Path, $copy.Mode)
            $entry = Set-DLUninstallEntry -Path $script:DLUninstallKey -Version $version -InstallPath $InstallPath -SetupExe $copy.Path -Confirm:$false
        }
        else
        {
            $entry = Set-DLUninstallEntry -Path $script:DLUninstallKey -Version $version -InstallPath $InstallPath -Confirm:$false
        }
        if ($entry -ne 'Absent') { Write-Host ('Apps and features entry: {0}' -f $entry) }

        if ($hook -eq 'Fail') { throw ('Test hook {0}: forced failure after every install step.' -f $script:DLTestHookVariable) }
    }
    catch
    {
        $failure = $_
        Write-Warning ('Installing DeadLoad {0} failed: {1} Rolling back.' -f $version, $failure.Exception.Message)
        Restore-DLInstall -State $state
        throw $failure
    }
    Complete-DLPayload -Journal $state.Payload
    if ($state.SetupBackup)
    {
        try { [void](Remove-DLProductTree -Path $state.SetupBackup -Confirm:$false) }
        catch { Write-Warning ('Previous setup copy kept at {0}: {1}' -f $state.SetupBackup, $_.Exception.Message) }
    }
    if ($hook -eq '3010' -or $hook -eq '1641') { $restartCode = Merge-DLRestartCode -Current $restartCode -Code ([int]$hook) }

    # 10. The tray for the signed-in user. Not fatal: the Run value starts it at the next sign-in.
    $trayStart = 'Skipped'
    if ($StartTray -ne 'None' -and $trayInstalled -and -not $resolved.NoTray)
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

    if ($restartCode -ne 0) { Write-Host ('Windows reports that a restart is needed to finish (exit code {0}). DeadLoad does not restart the computer; restart it when convenient.' -f $restartCode) }
    $mode = 'is installed'
    try { $mode = Get-DLEffectiveModeText -InstallPath $InstallPath }
    catch { Write-Warning ('The effective mode could not be read: {0}' -f $_.Exception.Message) }
    Write-Host ('DeadLoad {0} installed in {1} and {2}.' -f $version, $InstallPath, $mode)
    $installedTray = $null
    if ($trayInstalled) { $installedTray = $trayExe }
    return [pscustomobject]@{
        Version = $version; PreviousVersion = $previousVersion; InstallPath = $InstallPath; TrayExe = $installedTray; UninstallEntry = $entry
        Shortcut = $shortcut; DiagnosticShortcut = $diagnosticShortcut; TrayStart = $trayStart; Mode = $mode; Options = $resolved; RestartExitCode = $restartCode
    }
}

function Add-DLAdmxRecord
{
    <#
        .SYNOPSIS
            Records the SHA-256 of each policy template /InstallAdmxLocally wrote, so the
            uninstall can tell DeadLoad's own copies from anything else (D44).

        .DESCRIPTION
            HKLM\SOFTWARE\DeadLoad PolicyTemplates (REG_MULTI_SZ), one "<sha256> <path relative
            to PolicyDefinitions>" per entry, added to what earlier installs recorded: an upgrade
            without /InstallAdmxLocally leaves the older copies in place, and they must still be
            recognized as DeadLoad's at uninstall.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param
    (
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$File,
        [string]$Destination = (Join-Path $env:SystemRoot 'PolicyDefinitions'),
        [string]$Path = 'HKLM:\SOFTWARE\DeadLoad'
    )

    if ($File.Count -eq 0) { return }
    $prefix = $Destination.TrimEnd('\') + '\'
    $entries = New-Object 'System.Collections.Generic.List[string]'
    if (Test-Path -LiteralPath $Path)
    {
        foreach ($entry in @((Get-Item -LiteralPath $Path).GetValue('PolicyTemplates'))) { if ($entry) { $entries.Add([string]$entry) } }
    }
    foreach ($written in $File)
    {
        if (-not $written.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        $entry = '{0} {1}' -f (Get-FileHash -LiteralPath $written -Algorithm SHA256).Hash, $written.Substring($prefix.Length)
        if (-not $entries.Contains($entry)) { $entries.Add($entry) }
    }
    if (-not $PSCmdlet.ShouldProcess($Path, 'Record the policy templates written')) { return }
    if (-not (Test-Path -LiteralPath $Path)) { $null = New-Item -Path $Path -Force }
    $null = New-ItemProperty -LiteralPath $Path -Name 'PolicyTemplates' -Value ([string[]]$entries.ToArray()) -PropertyType MultiString -Force
}

function Remove-DLAdmx
{
    <#
        .SYNOPSIS
            Removes the policy templates /InstallAdmxLocally put in the local PolicyDefinitions
            folder, only DeadLoad's own copies (D44).

        .DESCRIPTION
            DeadLoad.admx and each <language>\DeadLoad.adml are DeadLoad's own copy when their
            SHA-256 is that of the same file in the installed package (Source) or one an install
            recorded (Record, Add-DLAdmxRecord). Anything else stays: other products' templates,
            and a DeadLoad template an administrator placed or replaced (a newer version kept to
            manage other computers). The language files go only when the ADMX goes or is
            already gone, because the Group Policy editor reports an error for an ADMX whose
            language file is missing. Language folders belong to Windows and are never removed;
            a domain's central store is never touched. Links are never followed or deleted.

        .OUTPUTS
            One row per DeadLoad template found: Path, Result (Removed, Kept, WhatIf), Reason.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param
    (
        [string]$Source,
        [string]$Destination = (Join-Path $env:SystemRoot 'PolicyDefinitions'),
        [AllowEmptyCollection()] [string[]]$Record = @()
    )

    if (-not [System.IO.Directory]::Exists($Destination)) { return }
    # Relative path -> the hashes of DeadLoad's own copies of it.
    $known = @{}
    foreach ($entry in @($Record))
    {
        if (-not $entry) { continue }
        $hash, $relative = ([string]$entry).Split([char[]]' ', 2)
        if (-not $relative) { continue }
        if (-not $known.ContainsKey($relative)) { $known[$relative] = @() }
        $known[$relative] += $hash.ToUpperInvariant()
    }
    $candidates = New-Object 'System.Collections.Generic.List[string]'
    $candidates.Add('DeadLoad.admx')
    foreach ($language in (New-Object System.IO.DirectoryInfo $Destination).GetDirectories())
    {
        if (Test-DLReparsePoint -Item $language) { continue }
        $candidates.Add((Join-Path $language.Name 'DeadLoad.adml'))
    }
    foreach ($relative in $candidates)
    {
        if (-not $Source) { break }
        $packaged = Join-Path $Source $relative
        if (-not [System.IO.File]::Exists($packaged)) { continue }
        if (-not $known.ContainsKey($relative)) { $known[$relative] = @() }
        $known[$relative] += (Get-FileHash -LiteralPath $packaged -Algorithm SHA256).Hash
    }

    $admxKept = $false
    foreach ($relative in $candidates)
    {
        $path = Join-Path $Destination $relative
        if (-not [System.IO.File]::Exists($path)) { continue }
        $reason = $null
        if (Test-DLReparsePoint -Item (New-Object System.IO.FileInfo $path)) { $reason = 'a link' }
        elseif ($admxKept) { $reason = 'DeadLoad.admx is kept' }
        elseif (-not $known.ContainsKey($relative) -or $known[$relative] -notcontains (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash) { $reason = 'not the copy DeadLoad installed' }
        if ($reason)
        {
            if ($relative -eq 'DeadLoad.admx') { $admxKept = $true }
            [pscustomobject]@{ Path = $path; Result = 'Kept'; Reason = $reason }
            continue
        }
        if (-not $PSCmdlet.ShouldProcess($path, 'Remove the policy template'))
        {
            [pscustomobject]@{ Path = $path; Result = 'WhatIf'; Reason = $null }
            continue
        }
        [System.IO.File]::SetAttributes($path, [System.IO.FileAttributes]::Normal)
        [System.IO.File]::Delete($path)
        [pscustomobject]@{ Path = $path; Result = 'Removed'; Reason = $null }
    }
}

function Get-DLTrayProcess
{
    # Every running DeadLoadTray, all sessions: the one place they are read, so tests can
    # replace it.
    [CmdletBinding()]
    param ()

    return @(Get-Process -Name 'DeadLoadTray' -ErrorAction SilentlyContinue)
}

function Send-DLTrayExitRequest
{
    <#
        .SYNOPSIS
            Asks the tray in each session to exit by setting that session's exit event, which
            the tray creates and waits on (src/tray/InstallWatch.cs, D43).

        .DESCRIPTION
            The tray creates the event as Local\<name>, in its own session's namespace; from
            SYSTEM or another session that is Session\<id>\<name> (session 0 has no namespace of
            its own: its Local\ is Global\). The tray lets SYSTEM and Administrators set it, and
            nothing more. A session without the event has no tray, or a tray from before 0.3.0.

        .OUTPUTS
            One row per session: SessionId, Result (Signaled, NoEvent, Denied).
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [int[]]$SessionId, [string]$EventName = 'DeadLoadTray.Exit')

    foreach ($id in @($SessionId | Sort-Object -Unique))
    {
        $name = 'Session\{0}\{1}' -f $id, $EventName
        if ($id -eq 0) { $name = 'Global\{0}' -f $EventName }
        $result = 'Signaled'
        $signal = $null
        try
        {
            $signal = [System.Threading.EventWaitHandle]::OpenExisting($name)
            [void]$signal.Set()
        }
        catch [System.Threading.WaitHandleCannotBeOpenedException] { $result = 'NoEvent' }
        catch [System.UnauthorizedAccessException] { $result = 'Denied' }
        finally { if ($signal) { $signal.Dispose() } }
        [pscustomobject]@{ SessionId = $id; Result = $result }
    }
}

function Stop-DLTray
{
    <#
        .SYNOPSIS
            Closes every running DeadLoad tray before the uninstall removes its files, the
            graceful way first (D43).

        .DESCRIPTION
            Each session's tray is asked to exit (Send-DLTrayExitRequest) and given GraceSeconds:
            it hides its icon, closes its window and ends, as after its own Exit item. A tray of
            this install still running after that (one from before 0.3.0, which has no exit
            event, or one that hangs) is then stopped: the product it belongs to is going away,
            and its running image would otherwise hold the folder. A DeadLoadTray started from
            anywhere else (a development build) is never stopped, nor one whose path cannot be
            read; those are reported as still running.

        .OUTPUTS
            Running, Exited (left when asked), Stopped, Remaining (still running), Signals.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param ([Parameter(Mandatory)] [string]$InstallPath, [int]$GraceSeconds = 10)

    $trays = @(Get-DLTrayProcess)
    $summary = [ordered]@{ Running = $trays.Count; Exited = 0; Stopped = 0; Remaining = 0; Signals = @() }
    if ($trays.Count -eq 0) { return [pscustomobject]$summary }
    if (-not $PSCmdlet.ShouldProcess(('{0} DeadLoad tray(s)' -f $trays.Count), 'Ask to exit, then stop'))
    {
        $summary.Remaining = $trays.Count
        return [pscustomobject]$summary
    }
    $summary.Signals = @(Send-DLTrayExitRequest -SessionId @($trays | ForEach-Object { $_.SessionId }))

    # By id, not by handle: waiting on another user's process needs rights an administrator
    # (not SYSTEM) may not have.
    $alive = { param($Tray) @(Get-Process -Id $Tray.Id -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -eq $Tray.ProcessName }).Count -gt 0 }
    $deadline = [DateTime]::UtcNow.AddSeconds($GraceSeconds)
    do
    {
        $running = @($trays | Where-Object { & $alive $_ })
        if ($running.Count -eq 0) { break }
        Start-Sleep -Milliseconds 250
    } while ([DateTime]::UtcNow -lt $deadline)
    $summary.Exited = $trays.Count - $running.Count

    $prefix = $InstallPath.TrimEnd('\') + '\'
    foreach ($tray in $running)
    {
        $path = $null
        $process = Get-CimInstance -ClassName Win32_Process -Filter ('ProcessId = {0}' -f $tray.Id) -ErrorAction SilentlyContinue
        if ($process) { $path = [string]$process.ExecutablePath }
        if (-not $path -or -not $path.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase))
        {
            $summary.Remaining++
            continue
        }
        try
        {
            Stop-Process -Id $tray.Id -Force -ErrorAction Stop
            $summary.Stopped++
        }
        catch
        {
            Write-Warning ('The tray (process {0}) did not exit and could not be stopped: {1}' -f $tray.Id, $_.Exception.Message)
            $summary.Remaining++
        }
    }
    return [pscustomobject]$summary
}

function Remove-DLInstallTree
{
    <#
        .SYNOPSIS
            Removes the install folder so that no half-removed engine stays behind (D43): every
            file is deleted, or, when in use, moved aside and deleted at the next restart.

        .DESCRIPTION
            The folder is walked first and refused whole when it or anything below it is a
            reparse point, as Remove-DLProductTree does. The engine's entry points (its module
            manifest and module, and the two scripts the tasks and the tray start) are deleted
            first, so whatever might remain cannot be started. A file that cannot be deleted (a
            running image, a scanner holding it) is renamed into AsideFolder (same volume, as
            DeadLoad-<id>.dlold) and queued for deletion at the next restart; one that cannot
            even be renamed is queued where it is, and so are the folders it keeps from being
            removed, after it and deepest first. Folders are otherwise removed only when empty.
            A failed queueing is a warning naming the file to delete by hand.

        .OUTPUTS
            Path, Result (Absent, Removed, MovedForRestart: the folder is gone and what was in
            use waits in AsideFolder, PendingRestart: files in use stay in the folder until the
            next restart, WhatIf) and Pending (the paths queued for the restart).
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param ([Parameter(Mandatory)] [string]$Path, [string]$AsideFolder = [System.IO.Path]::GetTempPath())

    $row = [ordered]@{ Path = $Path; Result = 'Absent'; Pending = @() }
    if (-not [System.IO.Directory]::Exists($Path)) { return [pscustomobject]$row }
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
    if (-not $PSCmdlet.ShouldProcess($Path, 'Delete the install folder'))
    {
        $row.Result = 'WhatIf'
        return [pscustomobject]$row
    }

    $entryPoints = @('engine\DeadLoad\DeadLoad.psd1', 'engine\DeadLoad\DeadLoad.psm1', 'engine\Start-DeadLoad.ps1', 'engine\Invoke-DeadLoadUserAction.ps1') | ForEach-Object { Join-Path $root.FullName $_ }
    $ordered = @($files | Where-Object { $entryPoints -contains $_ }) + @($files | Where-Object { $entryPoints -notcontains $_ })
    $pending = New-Object 'System.Collections.Generic.List[string]'
    $queue = {
        param ([string]$Target)
        try
        {
            Register-DLDeleteAtRestart -Path $Target
            $pending.Add($Target)
        }
        catch { Write-Warning ('{0} could not be queued for deletion at the next restart ({1}); delete it by hand.' -f $Target, $_.Exception.Message) }
    }
    $moved = 0
    $inPlace = 0
    foreach ($file in $ordered)
    {
        try
        {
            [System.IO.File]::SetAttributes($file, [System.IO.FileAttributes]::Normal)
            [System.IO.File]::Delete($file)
            continue
        }
        catch { Write-Verbose ('{0} is in use: {1}' -f $file, $_.Exception.Message) }
        # A running image cannot be deleted but can be renamed, on the same volume.
        $aside = Join-Path $AsideFolder ('DeadLoad-{0}.dlold' -f [guid]::NewGuid().ToString('N'))
        try
        {
            [System.IO.File]::Move($file, $aside)
            $moved++
            & $queue $aside
        }
        catch
        {
            $inPlace++
            & $queue $file
        }
    }
    # A parent is always listed before its children, so the reverse order is deepest first.
    $kept = 0
    for ($i = $directories.Count - 1; $i -ge 0; $i--)
    {
        try { [System.IO.Directory]::Delete($directories[$i], $false) }
        catch
        {
            $kept++
            & $queue $directories[$i]
        }
    }
    $row.Result = 'Removed'
    if ($inPlace -gt 0 -or $kept -gt 0) { $row.Result = 'PendingRestart' }
    elseif ($moved -gt 0) { $row.Result = 'MovedForRestart' }
    $row.Pending = $pending.ToArray()
    return [pscustomobject]$row
}

function Get-DLUserProfile
{
    # Local user profiles (local, domain and Microsoft Entra accounts) from the ProfileList:
    # Sid and Path. The one place profiles are read, so tests can replace it.
    [CmdletBinding()]
    param ()

    $seen = @{}
    foreach ($key in @(Get-ChildItem -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList' -ErrorAction SilentlyContinue))
    {
        $sid = $key.PSChildName
        if ($sid -notmatch '^S-1-(5-21|12-1)-[0-9-]+$') { continue }
        $path = [string]$key.GetValue('ProfileImagePath')
        if (-not $path) { continue }
        $path = [Environment]::ExpandEnvironmentVariables($path)
        if ($seen.ContainsKey($path)) { continue }
        $seen[$path] = $true
        [pscustomobject]@{ Sid = $sid; Path = $path }
    }
}

function Remove-DLUserDataFolder
{
    <#
        .SYNOPSIS
            Removes one profile's %LOCALAPPDATA%\DeadLoad (PurgeData, D44), acting as SYSTEM in a
            folder the user owns.

        .DESCRIPTION
            The folder holds that user's cleanup review (analysis.json and last-cleanup.json
            list full paths of their files), the reports and logs of their own runs, the window's
            configuration.json and the tray's tray-state.json. The user can write anywhere in it,
            so a path checked and then deleted could be swapped for a link in between. The tree
            is listed first and refused whole when the profile folder, AppData, Local, the
            DeadLoad folder or anything below is a reparse point; nothing is deleted then. Every
            act then goes through the engine's SafeTree (D32, loaded by importing the installed
            engine): each folder from the profile folder down is opened by handle without
            following a reparse point and held so it cannot be renamed or replaced, and each
            file is deleted through its own handle after the same checks. A file in use (the
            user is signed in and has it open) is skipped and reported; folders are removed only
            when empty.

        .OUTPUTS
            Path, Result (Absent, Removed, Partial, Refused, WhatIf), Reason.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param ([Parameter(Mandatory)] [string]$ProfilePath)

    $root = Join-Path $ProfilePath 'AppData\Local\DeadLoad'
    $row = [ordered]@{ Path = $root; Result = 'Absent'; Reason = $null }
    if (-not [System.IO.Directory]::Exists($root)) { return [pscustomobject]$row }
    if (-not ('DeadLoad.Native.SafeTree' -as [type])) { throw 'The engine''s SafeTree is not loaded: import the installed engine first.' }

    foreach ($component in $ProfilePath, (Join-Path $ProfilePath 'AppData'), (Join-Path $ProfilePath 'AppData\Local'), $root)
    {
        if (Test-DLReparsePoint -Item (New-Object System.IO.DirectoryInfo $component))
        {
            $row.Result = 'Refused'
            $row.Reason = '{0} is a reparse point' -f $component
            return [pscustomobject]$row
        }
    }
    $directories = New-Object 'System.Collections.Generic.List[string]'
    $files = New-Object 'System.Collections.Generic.List[string]'
    $stack = New-Object 'System.Collections.Generic.Stack[System.IO.DirectoryInfo]'
    $stack.Push((New-Object System.IO.DirectoryInfo $root))
    while ($stack.Count -gt 0)
    {
        $directory = $stack.Pop()
        $directories.Add($directory.FullName)
        foreach ($entry in $directory.GetFileSystemInfos())
        {
            if (Test-DLReparsePoint -Item $entry)
            {
                $row.Result = 'Refused'
                $row.Reason = '{0} is a reparse point' -f $entry.FullName
                return [pscustomobject]$row
            }
            if ($entry -is [System.IO.DirectoryInfo]) { $stack.Push($entry) } else { $files.Add($entry.FullName) }
        }
    }
    if (-not $PSCmdlet.ShouldProcess($root, 'Delete the per-user DeadLoad folder'))
    {
        $row.Result = 'WhatIf'
        return [pscustomobject]$row
    }

    # SafeTree reports a refused act as SafeTreeException with a Reason; the method call wraps it.
    $reasonOf = {
        param ($ErrorRecord)
        $exception = $ErrorRecord.Exception
        while ($exception)
        {
            if ($exception.GetType().FullName -eq 'DeadLoad.Native.SafeTreeException') { return [string]$exception.Reason }
            $exception = $exception.InnerException
        }
        return 'Failed'
    }
    $skipped = 0
    $tree = New-Object DeadLoad.Native.SafeTree ($ProfilePath, $root)
    try
    {
        foreach ($file in $files)
        {
            $handle = $null
            try
            {
                $handle = $tree.OpenFile($file, [DeadLoad.Native.SafeTree]::AccessDelete, [DeadLoad.Native.SafeTree]::ShareNone)
                [DeadLoad.Native.SafeTree]::Delete($handle)
            }
            catch
            {
                $reason = & $reasonOf $_
                # Gone already is what was wanted; in use is a skip; anything else stops here.
                if ($reason -eq 'Missing') { continue }
                if ($reason -eq 'Locked')
                {
                    $skipped++
                    continue
                }
                $row.Result = 'Refused'
                $row.Reason = '{0}: {1}' -f $reason, $_.Exception.Message
                return [pscustomobject]$row
            }
            finally { if ($handle) { $handle.Dispose() } }
        }
        for ($i = $directories.Count - 1; $i -ge 0; $i--)
        {
            try { [void]$tree.RemoveDirectory($directories[$i]) }
            catch
            {
                $reason = & $reasonOf $_
                if ($reason -eq 'Missing') { continue }
                $row.Result = 'Refused'
                $row.Reason = '{0}: {1}' -f $reason, $_.Exception.Message
                return [pscustomobject]$row
            }
        }
    }
    finally { $tree.Dispose() }

    $row.Result = 'Removed'
    if ([System.IO.Directory]::Exists($root))
    {
        $row.Result = 'Partial'
        $row.Reason = '{0} file(s) in use' -f $skipped
    }
    return [pscustomobject]$row
}

# Registry link check for Remove-DLUserRegistry (compiled on first use). No chain operators:
# the repository's scripts carry none, embedded C# included.
$script:DLRegistryLinkSource = @'
using System;
using System.Runtime.InteropServices;
namespace DeadLoadInstall
{
    public static class RegistryLink
    {
        [DllImport("advapi32.dll", CharSet = CharSet.Unicode)] private static extern int RegOpenKeyExW(IntPtr key, string subKey, int options, int access, out IntPtr result);
        [DllImport("advapi32.dll", CharSet = CharSet.Unicode)] private static extern int RegQueryValueExW(IntPtr key, string name, IntPtr reserved, out int type, IntPtr data, ref int size);
        [DllImport("advapi32.dll")] private static extern int RegCloseKey(IntPtr key);

        private const int OpenLink = 0x8;       // REG_OPTION_OPEN_LINK: the key itself, not its target
        private const int QueryValue = 0x101;   // KEY_QUERY_VALUE | KEY_WOW64_64KEY

        // 1: the key is a registry link (it carries SymbolicLinkValue); 0: a plain key; -1: absent.
        public static int State(bool users, string subKey)
        {
            IntPtr hive = new IntPtr(users ? unchecked((int)0x80000003) : unchecked((int)0x80000001));
            IntPtr key;
            int status = RegOpenKeyExW(hive, subKey, OpenLink, QueryValue, out key);
            if (status == 2) { return -1; }
            if (status != 0) { throw new System.ComponentModel.Win32Exception(status); }
            try
            {
                int type;
                int size = 0;
                status = RegQueryValueExW(key, "SymbolicLinkValue", IntPtr.Zero, out type, IntPtr.Zero, ref size);
                if (status == 0) { return 1; }
                if (status == 234) { return 1; }
                return 0;
            }
            finally { RegCloseKey(key); }
        }
    }
}
'@

function Remove-DLUserRegistry
{
    <#
        .SYNOPSIS
            Removes what the tray writes to one loaded user hive (PurgeData, D44): the value
            FirstRunDismissed in SOFTWARE\DeadLoad\Tray (D30), then SOFTWARE\DeadLoad\Tray and
            SOFTWARE\DeadLoad when they are empty.

        .DESCRIPTION
            Only that value is deleted and only empty keys are removed, never a key tree; a key
            on the way that is a registry link is refused, because the user can write their own
            hive and a link would carry the delete elsewhere. SOFTWARE\Policies\DeadLoad belongs
            to Group Policy and is never touched. Hives of users who are not signed in are not
            loaded: loading one would lock it against that user's next sign-in.

        .PARAMETER Hive
            Users (HKEY_USERS, Root = the SID) or CurrentUser (tests: Root = a test key).

        .OUTPUTS
            Removed, Kept (the key holds other values), Absent, Refused, WhatIf.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param
    (
        [Parameter(Mandatory)] [string]$Root,
        [ValidateSet('Users', 'CurrentUser')] [string]$Hive = 'Users'
    )

    if (-not ('DeadLoadInstall.RegistryLink' -as [type])) { Add-Type -TypeDefinition $script:DLRegistryLinkSource }
    $users = $Hive -eq 'Users'
    $software = '{0}\SOFTWARE' -f $Root
    $product = '{0}\DeadLoad' -f $software
    $tray = '{0}\Tray' -f $product
    foreach ($path in $software, $product, $tray)
    {
        $state = [DeadLoadInstall.RegistryLink]::State($users, $path)
        if ($state -lt 0) { return 'Absent' }
        if ($state -gt 0) { return 'Refused' }
    }
    if (-not $PSCmdlet.ShouldProcess(('{0}\{1}' -f $Hive, $tray), 'Remove DeadLoad''s per-user tray values')) { return 'WhatIf' }

    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::$Hive, [Microsoft.Win32.RegistryView]::Registry64)
    try
    {
        $key = $base.OpenSubKey($tray, $true)
        if (-not $key) { return 'Absent' }
        try
        {
            $key.DeleteValue('FirstRunDismissed', $false)
            $empty = $key.ValueCount -eq 0 -and $key.SubKeyCount -eq 0
        }
        finally { $key.Dispose() }
        if (-not $empty) { return 'Kept' }
        $parent = $base.OpenSubKey($product, $true)
        try
        {
            $parent.DeleteSubKey('Tray', $false)
            $empty = $parent.ValueCount -eq 0 -and $parent.SubKeyCount -eq 0
        }
        finally { $parent.Dispose() }
        if (-not $empty) { return 'Kept' }
        $parent = $base.OpenSubKey($software, $true)
        try { $parent.DeleteSubKey('DeadLoad', $false) }
        finally { $parent.Dispose() }
        return 'Removed'
    }
    finally { $base.Dispose() }
}

function Remove-DLUserData
{
    <#
        .SYNOPSIS
            PurgeData for every local profile (D44): its %LOCALAPPDATA%\DeadLoad
            (Remove-DLUserDataFolder) and, when the user's hive is loaded (signed in), the tray's
            per-user values (Remove-DLUserRegistry). A failure in one profile never stops the
            others.

        .OUTPUTS
            One row per profile: Sid, Folder (Remove-DLUserDataFolder's Result), Reason,
            Registry (Remove-DLUserRegistry's answer, NotLoaded or Failed).
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param ([object[]]$UserProfile = @(Get-DLUserProfile))

    foreach ($entry in @($UserProfile))
    {
        if ($null -eq $entry) { continue }
        $folder = 'Failed'
        $reason = $null
        try
        {
            $result = Remove-DLUserDataFolder -ProfilePath $entry.Path -WhatIf:$WhatIfPreference -Confirm:$false
            $folder = $result.Result
            $reason = $result.Reason
        }
        catch { $reason = $_.Exception.Message }

        $registry = 'NotLoaded'
        $loaded = [Microsoft.Win32.Registry]::Users.OpenSubKey($entry.Sid)
        if ($loaded)
        {
            $loaded.Dispose()
            try { $registry = Remove-DLUserRegistry -Root $entry.Sid -WhatIf:$WhatIfPreference -Confirm:$false }
            catch
            {
                $registry = 'Failed'
                Write-Warning ('Per-user values of {0} not removed: {1}' -f $entry.Sid, $_.Exception.Message)
            }
        }
        [pscustomobject]@{ Sid = $entry.Sid; Folder = $folder; Reason = $reason; Registry = $registry }
    }
}

function Uninstall-DLProduct
{
    <#
        .SYNOPSIS
            Uninstalls DeadLoad: the one uninstall sequence of both packages.

        .DESCRIPTION
            In order (D43):
              1. the scheduled tasks, first, so no run starts while files go (the installed
                 engine removes them; importing it also loads the SafeTree step 7 uses);
              2. the tray Run value and the Start menu shortcuts, so nothing starts the tray
                 again;
              3. every running tray, all sessions: asked to exit through its session's exit
                 event, stopped only when it has not left after a grace period (Stop-DLTray);
              4. the event source and the local policy templates /InstallAdmxLocally copied,
                 only DeadLoad's own copies (Remove-DLAdmx, D44);
              5. the setup copy and the program folder (Remove-DLInstallTree): a file still in
                 use is moved aside or left for the next restart to delete, never half an
                 engine;
              6. the Apps and features entry and the package's local registry values;
              7. with Options.PurgeData: DataPath, every local profile's %LOCALAPPDATA%\DeadLoad
                 and the tray's per-user values in the hives of signed-in users
                 (Remove-DLUserData, D44). Without it, DataPath, local settings and the per-user
                 folders stay, and the last lines say so.
            HKLM\SOFTWARE\Policies\DeadLoad and HKCU\SOFTWARE\Policies\DeadLoad belong to Group
            Policy and are never touched. Host lines name profiles by SID, never by user name.

        .OUTPUTS
            InstallPath, Removed (the program folder is gone), PendingRestart (files in use stay
            in it until the next restart deletes them), Trays (Stop-DLTray's summary), DataPath,
            Purged, UserData (Remove-DLUserData's rows; empty without PurgeData).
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

    # 1. Tasks. The engine owns the task layout.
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

    # 2. Nothing may start the tray again.
    Write-Host ('Tray Run value: {0}' -f (Remove-DLTrayRunKey -Confirm:$false))
    Write-Host ('Start menu shortcut: {0}' -f (Remove-DLStartMenuShortcut -Confirm:$false))
    Write-Host ('Start menu shortcut DeadLoad diagnostic: {0}' -f (Remove-DLStartMenuShortcut -Entry Diagnostic -Confirm:$false))

    # 3. Running trays, every session.
    $trays = Stop-DLTray -InstallPath $InstallPath -Confirm:$false
    if ($trays.Running -gt 0)
    {
        Write-Host ('Tray: {0} running; {1} exited when asked, {2} stopped, {3} still running.' -f $trays.Running, $trays.Exited, $trays.Stopped, $trays.Remaining)
    }

    # 4. Event source and local policy templates, while the package's copies are still there to
    # compare with.
    Write-Host ('Event source DeadLoad: {0}' -f (Unregister-DLEventSource -Confirm:$false))
    $record = @()
    if (Test-Path -LiteralPath 'HKLM:\SOFTWARE\DeadLoad') { $record = @((Get-Item -LiteralPath 'HKLM:\SOFTWARE\DeadLoad').GetValue('PolicyTemplates')) }
    foreach ($row in @(Remove-DLAdmx -Source (Join-Path $InstallPath 'policy') -Record $record -Confirm:$false))
    {
        $said = $row.Result
        if ($row.Reason) { $said = '{0} ({1})' -f $row.Result, $row.Reason }
        Write-Host ('Policy template {0}: {1}' -f $row.Path, $said)
    }

    # 5. Setup copy and program folder.
    $setupResult = Remove-DLSetupCopy -Path (Join-Path $InstallPath 'setup') -Confirm:$false
    if ($setupResult -ne 'Absent') { Write-Host ('Setup copy: {0}' -f $setupResult) }
    $pendingRestart = $false
    try
    {
        $tree = Remove-DLInstallTree -Path $InstallPath -Confirm:$false
        switch ($tree.Result)
        {
            'Removed' { Write-Host ('Removed {0}' -f $InstallPath) }
            'MovedForRestart' { Write-Host ('Removed {0}; {1} file(s) in use were moved aside and are deleted at the next restart.' -f $InstallPath, $tree.Pending.Count) }
            'PendingRestart'
            {
                $pendingRestart = $true
                Write-Warning ('{0}: files in use stay until the next restart, which deletes them and the folder ({1} queued). The tasks and the Run value are gone, so nothing starts from it.' -f $InstallPath, $tree.Pending.Count)
            }
        }
    }
    catch
    {
        Write-Warning ('{0} not removed ({1}). Remove it by hand.' -f $InstallPath, $_.Exception.Message)
    }

    # 6. Apps and features and the local registry values.
    $entry = Remove-DLUninstallEntry -Confirm:$false
    if ($entry -ne 'Absent') { Write-Host ('Apps and features entry: {0}' -f $entry) }
    Write-Host ('Remembered install options: {0}' -f (Remove-DLSetupOptions -Confirm:$false))
    Write-Host ('HKLM\SOFTWARE\DeadLoad: {0}' -f (Remove-DLLocalRegistry -Purge:$Options.PurgeData -Confirm:$false))

    # 7. Data.
    $purged = $false
    $userData = @()
    if ($Options.PurgeData)
    {
        if (Remove-DLProductTree -Path $DataPath -Confirm:$false) { Write-Host ('Removed {0}' -f $DataPath) }
        $purged = $true
        if ('DeadLoad.Native.SafeTree' -as [type])
        {
            $userData = @(Remove-DLUserData -Confirm:$false)
            foreach ($row in $userData)
            {
                $said = $row.Folder
                if ($row.Reason) { $said = '{0} ({1})' -f $row.Folder, $row.Reason }
                Write-Host ('Per-user data of {0}: folder {1}; tray values {2}' -f $row.Sid, $said, $row.Registry)
            }
        }
        else
        {
            Write-Warning 'The per-user %LOCALAPPDATA%\DeadLoad folders were not removed: the installed engine, whose safe delete they need, was not found.'
        }
    }
    else
    {
        Write-Host ('{0} kept (reports and logs). Uninstall with PurgeData to remove it.' -f $DataPath)
        Write-Host 'Each user''s %LOCALAPPDATA%\DeadLoad kept (their cleanup review, which lists file paths, and their own reports). Uninstall with PurgeData to remove it.'
    }
    return [pscustomobject]@{
        InstallPath = $InstallPath; Removed = (-not [System.IO.Directory]::Exists($InstallPath)); PendingRestart = $pendingRestart
        Trays = $trays; DataPath = $DataPath; Purged = $purged; UserData = $userData
    }
}

Export-ModuleMember -Function Get-DLManifestData, Get-DLPackageOptions, Remove-DLProductTree, Copy-DLTree, Install-DLPayload,
    Set-DLDataAcl, Register-DLEventSource, Unregister-DLEventSource, Set-DLLocalRegistry, Remove-DLLocalRegistry,
    Set-DLTrayRunKey, Remove-DLTrayRunKey, Get-DLStartMenuShortcutPath, Set-DLStartMenuShortcut, Remove-DLStartMenuShortcut,
    Get-DLConsoleUser, Start-DLTrayForUser, Get-DLEffectiveModeText, Install-DLAdmx, Find-DLLegacyInstall, Uninstall-DLLegacyMsi,
    Remove-DLLegacyFolder, Get-DLLegacyTask, Remove-DLLegacyTask, Find-DLLegacyChocolateyPackage,
    Remove-DLLegacyChocolateyPackage, Set-DLUninstallEntry, Remove-DLUninstallEntry, Install-DLSetupCopy,
    Remove-DLSetupCopy, Install-DLProduct, Uninstall-DLProduct,
    Add-DLAdmxRecord, Remove-DLAdmx, Send-DLTrayExitRequest, Stop-DLTray, Remove-DLInstallTree, Remove-DLUserDataFolder,
    Remove-DLUserRegistry, Remove-DLUserData,
    Read-DLSetupOptions, Write-DLSetupOptions, Remove-DLSetupOptions, Resolve-DLInstallOptions, Restore-DLPayload, Complete-DLPayload,
    Clear-DLPendingDelete
