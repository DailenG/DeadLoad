<#
.SYNOPSIS
Detects DeadLoad for Intune Win32 apps, RMM tools and scripts: detected (exit 0 and one line on
STDOUT) when DeadLoad MinimumVersion or later is installed; not detected (exit 1, nothing on
STDOUT) otherwise.

.DESCRIPTION
The detection rule (docs/admin/DEPLOYMENT.md): DeadLoad MinimumVersion or later is installed when
  1. the installed engine %ProgramFiles%\DeadLoad\engine\DeadLoad\DeadLoad.psd1 exists and its
     ModuleVersion is MinimumVersion or later, and
  2. an install record names MinimumVersion or later: the Apps and features entry
     HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\DeadLoad, value DisplayVersion (the
     setup EXE writes it), or HKLM\SOFTWARE\DeadLoad, value Version (both packages write it; the
     only record of a Chocolatey install, which has no Apps and features entry).
An uninstall removes the engine, the entry and the Version value; a failed install or upgrade
rolls all three back to the previous version (ARCHITECTURE D46). The rule is therefore false after
an uninstall and true after an install, upgrade or repair; the key HKLM\SOFTWARE\DeadLoad alone
proves nothing, because local settings stay after an uninstall.

Reads the 64-bit registry view and the 64-bit Program Files folder also from a 32-bit PowerShell
(Intune runs detection scripts as 32-bit processes unless told otherwise). Writes nothing else to
STDOUT and changes nothing.

.PARAMETER MinimumVersion
The version you deploy (Major.Minor.Patch). Intune runs a detection script without arguments: set
the default below to the version of the setup EXE in the Intune app. Empty: any version.

.PARAMETER InstallPath
Default: DeadLoad under the 64-bit Program Files folder. For tests.

.PARAMETER UninstallKey
Default: the Apps and features entry. For tests.

.PARAMETER LocalKey
Default: SOFTWARE\DeadLoad. For tests.

.PARAMETER Hive
Default: LocalMachine. For tests.

.EXAMPLE
powershell.exe -NoProfile -ExecutionPolicy Bypass -File Test-DeadLoadInstalled.ps1 -MinimumVersion <version>
#>
param
(
    # Intune: set this to the version you deploy, as Major.Minor.Patch.
    [string]$MinimumVersion = '',
    [string]$InstallPath,
    [string]$UninstallKey = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\DeadLoad',
    [string]$LocalKey = 'SOFTWARE\DeadLoad',
    [string]$Hive = 'LocalMachine'
)

function ConvertTo-DLVersion
{
    # $null for anything that is not a version, so a damaged value never counts as installed.
    param ([object]$Text)

    $version = $null
    if ($null -eq $Text) { return $null }
    if ([System.Version]::TryParse(([string]$Text).Trim(), [ref]$version)) { return $version }
    return $null
}

function Read-DLRegistryValue
{
    param ([Microsoft.Win32.RegistryKey]$Root, [string]$Path, [string]$Name)

    $key = $Root.OpenSubKey($Path)
    if ($null -eq $key) { return $null }
    try { return $key.GetValue($Name) }
    finally { $key.Dispose() }
}

$minimum = New-Object System.Version 0, 0
if ($MinimumVersion)
{
    $minimum = ConvertTo-DLVersion -Text $MinimumVersion
    if ($null -eq $minimum)
    {
        [Console]::Error.WriteLine(('MinimumVersion {0} is not a version (Major.Minor.Patch).' -f $MinimumVersion))
        exit 2
    }
}

try
{
    if (-not $InstallPath)
    {
        # ProgramW6432 is the 64-bit Program Files folder in a 32-bit process too.
        $programFiles = $env:ProgramW6432
        if (-not $programFiles) { $programFiles = $env:ProgramFiles }
        $InstallPath = Join-Path $programFiles 'DeadLoad'
    }
    $manifest = Join-Path $InstallPath 'engine\DeadLoad\DeadLoad.psd1'
    if (-not [System.IO.File]::Exists($manifest)) { exit 1 }
    # Read as text, never imported: detection must not load the product.
    $match = [regex]::Match([System.IO.File]::ReadAllText($manifest), "(?m)^\s*ModuleVersion\s*=\s*'([^']+)'")
    $engine = $null
    if ($match.Success) { $engine = ConvertTo-DLVersion -Text $match.Groups[1].Value }
    if ($null -eq $engine -or $engine -lt $minimum) { exit 1 }

    $root = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]$Hive, [Microsoft.Win32.RegistryView]::Registry64)
    try
    {
        $entry = ConvertTo-DLVersion -Text (Read-DLRegistryValue -Root $root -Path $UninstallKey -Name 'DisplayVersion')
        $local = ConvertTo-DLVersion -Text (Read-DLRegistryValue -Root $root -Path $LocalKey -Name 'Version')
    }
    finally { $root.Dispose() }

    $record = $null
    if ($null -ne $entry -and $entry -ge $minimum) { $record = 'Apps and features entry {0}' -f $entry }
    elseif ($null -ne $local -and $local -ge $minimum) { $record = 'HKLM\SOFTWARE\DeadLoad Version {0}' -f $local }
    if (-not $record) { exit 1 }
    Write-Output ('DeadLoad {0} is installed ({1}).' -f $engine, $record)
    exit 0
}
catch
{
    # Not detected; the reason goes to STDERR, never STDOUT (Intune reads any STDOUT as detected).
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
