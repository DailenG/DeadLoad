<#
    .SYNOPSIS
        Writes the winget manifest of the setup EXE (multi-file, schema 1.28.0): version,
        installer and default locale (en-US), as the community repository expects them.

    .DESCRIPTION
        Everything is derived: the version from ModuleVersion (D31) unless -Version is given,
        the installer URL from the GitHub release asset of that version, the sha256 from the
        setup EXE itself (-InstallerPath) or from a published SHA256SUMS.txt (-Sha256Sums), and
        the switches and expected return codes from the setup's documented arguments and exit
        codes (packaging/setup/DeadLoad-Setup.ps1; tests/Winget.Tests.ps1 keeps them in step).
        build/Build.ps1 -Release writes the files into the release assets; the owner submits
        them to microsoft/winget-pkgs (docs/RELEASING.md). Nothing here touches the network.

        Writes <OutputPath>\DeadLoad.DeadLoad.yaml, DeadLoad.DeadLoad.installer.yaml and
        DeadLoad.DeadLoad.locale.en-US.yaml (UTF-8 without BOM, LF) and returns their paths.

    .PARAMETER Version
        Package version. Default: ModuleVersion in src\engine\DeadLoad\DeadLoad.psd1.

    .PARAMETER InstallerPath
        The setup EXE whose sha256 goes into the manifest (the release asset itself).

    .PARAMETER Sha256Sums
        A SHA256SUMS.txt of the release (sha256sum format) holding DeadLoad-<Version>-Setup.exe,
        for a release whose EXE is not at hand.

    .PARAMETER InstallerUrl
        Default: https://github.com/DailenG/DeadLoad/releases/download/v<Version>/DeadLoad-<Version>-Setup.exe

    .PARAMETER OutputPath
        Folder for the three files (created when missing). In the community repository they go
        to manifests\d\DeadLoad\DeadLoad\<Version>\.

    .EXAMPLE
        pwsh -NoProfile -File build\New-DeadLoadWingetManifest.ps1 -Version 0.2.0 -Sha256Sums .\SHA256SUMS.txt -OutputPath out\winget\0.2.0
#>
[CmdletBinding(DefaultParameterSetName = 'Installer')]
[OutputType([string])]
param
(
    [string]$Version,

    [Parameter(Mandatory, ParameterSetName = 'Installer')]
    [string]$InstallerPath,

    [Parameter(Mandatory, ParameterSetName = 'Sums')]
    [string]$Sha256Sums,

    [string]$InstallerUrl,

    [Parameter(Mandatory)]
    [string]$OutputPath
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$repoRoot = Split-Path -Path $PSScriptRoot -Parent
$manifestVersion = '1.28.0'
$identifier = 'DeadLoad.DeadLoad'

if (-not $Version)
{
    Import-Module (Join-Path $repoRoot 'packaging\shared\DeadLoad.Install.psm1') -Force
    $Version = [string](Get-DLManifestData -Path (Join-Path $repoRoot 'src\engine\DeadLoad\DeadLoad.psd1')).ModuleVersion
}
if ($Version -notmatch '^\d+\.\d+\.\d+$') { throw ('Version {0} is not Major.Minor.Patch.' -f $Version) }
$setupName = 'DeadLoad-{0}-Setup.exe' -f $Version
if (-not $InstallerUrl) { $InstallerUrl = 'https://github.com/DailenG/DeadLoad/releases/download/v{0}/{1}' -f $Version, $setupName }

if ($PSCmdlet.ParameterSetName -eq 'Installer')
{
    $sha256 = (Get-FileHash -LiteralPath $InstallerPath -Algorithm SHA256).Hash
}
else
{
    $pattern = '^([0-9a-fA-F]{{64}})\s+\*?{0}$' -f [regex]::Escape($setupName)
    $line = @([System.IO.File]::ReadAllLines($Sha256Sums) | Where-Object { $_ -match $pattern } | Select-Object -First 1)
    if ($line.Count -eq 0) { throw ('{0} has no line for {1}.' -f $Sha256Sums, $setupName) }
    $sha256 = ([regex]::Match($line[0], $pattern)).Groups[1].Value
}
$sha256 = $sha256.ToUpperInvariant()

# The setup's own non-zero exit codes (DeadLoad-Setup.ps1 .NOTES), each with the response winget
# shows. 1618 is PSADT's code for a prompt that timed out; the prompt that can time out is the
# one asking to close the running tray, hence "in use". String keys: an ordered dictionary
# indexed by an integer returns the entry at that position, not the entry with that key.
$returnCodes = [ordered]@{
    '3010'  = 'rebootRequiredToFinish'
    '1641'  = 'rebootInitiated'
    '1602'  = 'cancelledByUser'
    '1618'  = 'packageInUse'
    '60001' = 'contactSupport'
    '60008' = 'contactSupport'
    '87'    = 'invalidParameter'
    '69001' = 'contactSupport'
}

function ConvertTo-DLYamlScalar
{
    # Plain when YAML reads it back as the same string, single-quoted otherwise (a leading
    # dash or percent sign, or ": " inside, would change the meaning).
    param ([Parameter(Mandatory)] [string]$Value)
    if ($Value -match '^[A-Za-z0-9][A-Za-z0-9 ._/:\\()+,=?-]*$' -and $Value -notmatch ': ' -and $Value -notmatch '\s$') { return $Value }
    return ("'{0}'" -f $Value.Replace("'", "''"))
}

function Write-DLManifestFile
{
    param ([Parameter(Mandatory)] [string]$Name, [Parameter(Mandatory)] [string]$Type, [Parameter(Mandatory)] [string[]]$Body)

    $lines = @(
        '# Created by build/New-DeadLoadWingetManifest.ps1'
        ('# yaml-language-server: $schema=https://aka.ms/winget-manifest.{0}.{1}.schema.json' -f $Type, $manifestVersion)
        ''
        ('PackageIdentifier: {0}' -f $identifier)
        ('PackageVersion: {0}' -f $Version)
    ) + $Body + @(
        ('ManifestType: {0}' -f $Type)
        ('ManifestVersion: {0}' -f $manifestVersion)
    )
    $path = Join-Path $OutputPath $Name
    [System.IO.File]::WriteAllText($path, (($lines -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))
    return $path
}

$OutputPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath)
[void][System.IO.Directory]::CreateDirectory($OutputPath)

$versionBody = @('DefaultLocale: en-US')

# silent and silentWithProgress install unattended (silentWithProgress is winget's default and
# shows PSADT's progress, never a prompt); -i gets the setup's own dialogs. winget repair
# reinstalls the same version. The EXE's manifest requires administrator rights.
$installerBody = @(
    'InstallerType: exe'
    'Scope: machine'
    'InstallModes:'
    '- interactive'
    '- silent'
    '- silentWithProgress'
    'InstallerSwitches:'
    ('  Silent: {0}' -f (ConvertTo-DLYamlScalar '-DeployMode Silent'))
    ('  SilentWithProgress: {0}' -f (ConvertTo-DLYamlScalar '-DeployMode NonInteractive'))
    ('  Interactive: {0}' -f (ConvertTo-DLYamlScalar '-DeployMode Interactive'))
    ('  Repair: {0}' -f (ConvertTo-DLYamlScalar '-DeploymentType Repair'))
    'ExpectedReturnCodes:'
)
foreach ($code in $returnCodes.Keys)
{
    $installerBody += @(('- InstallerReturnCode: {0}' -f $code), ('  ReturnResponse: {0}' -f $returnCodes[$code]))
}
$installerBody += @(
    'UpgradeBehavior: install'
    'ElevationRequirement: elevationRequired'
    'RepairBehavior: installer'
    'ProductCode: DeadLoad'
    'AppsAndFeaturesEntries:'
    '- DisplayName: DeadLoad'
    '  Publisher: DeadLoad'
    ('  DisplayVersion: {0}' -f $Version)
    '  ProductCode: DeadLoad'
    'InstallationMetadata:'
    ('  DefaultInstallLocation: {0}' -f (ConvertTo-DLYamlScalar '%ProgramFiles%\DeadLoad'))
    'Installers:'
    '- Architecture: x64'
    ('  InstallerUrl: {0}' -f (ConvertTo-DLYamlScalar $InstallerUrl))
    ('  InstallerSha256: {0}' -f $sha256)
)

$localeBody = @(
    'PackageLocale: en-US'
    'Publisher: DeadLoad'
    'PublisherUrl: https://github.com/DailenG/DeadLoad'
    'PublisherSupportUrl: https://github.com/DailenG/DeadLoad/issues'
    'PackageName: DeadLoad'
    'PackageUrl: https://github.com/DailenG/DeadLoad'
    'License: MIT'
    'LicenseUrl: https://github.com/DailenG/DeadLoad/blob/main/LICENSE'
    ('ShortDescription: {0}' -f (ConvertTo-DLYamlScalar 'Transparent disk cleanup for Autodesk Revit and AutoCAD workstations.'))
    ('Description: {0}' -f (ConvertTo-DLYamlScalar 'DeadLoad manages disk space used by Autodesk Revit and AutoCAD on Windows workstations: journals, worker logs, crash dumps, web, graphics and accelerator caches, autosave and temp leftovers, installer extracts and crash reports. It runs unattended from its own scheduled tasks with log-management style retention, treats Revit journals as records, is configured by Group Policy or its own window, and offers report-only mode.'))
    'Moniker: deadload'
    'Tags:'
    '- autocad'
    '- cleanup'
    '- disk-space'
    '- group-policy'
    '- revit'
    '- temp-files'
    ('ReleaseNotesUrl: https://github.com/DailenG/DeadLoad/releases/tag/v{0}' -f $Version)
)

Write-DLManifestFile -Name ('{0}.yaml' -f $identifier) -Type 'version' -Body $versionBody
Write-DLManifestFile -Name ('{0}.installer.yaml' -f $identifier) -Type 'installer' -Body $installerBody
Write-DLManifestFile -Name ('{0}.locale.en-US.yaml' -f $identifier) -Type 'defaultLocale' -Body $localeBody
