<#
    .SYNOPSIS
        Builds DeadLoad-<version>-Setup.exe and DeadLoad-Diagnostic-<version>.exe for
        build/Build.ps1: fetches and checks the pinned PSAppDeployToolkit and ps2exe
        (build/setup.lock.psd1), assembles the PSADT package and compiles the setup wrapper
        (packaging/setup/DeadLoad-Setup.ps1) with the package inside, and the diagnostic wrapper
        (packaging/diagnostic/DeadLoad-Diagnostic.ps1) with the signed probe inside (D41).

    .DESCRIPTION
        Downloads go to the build cache: DEADLOAD_BUILD_CACHE when set, else <repo>\build\cache
        (gitignored). Nothing downloaded is trusted by name: the toolkit zip must match the pinned
        sha256 and the ps2exe scripts their pinned sha256, or the build stops. Signing is not done
        here; Build.ps1 signs the package's own scripts and the probe before New-DLSetupExe and
        New-DLDiagnosticExe embed them, and signs both EXEs after.

        Runs under PowerShell 7 and Windows PowerShell 5.1. ps2exe compiles with Windows
        PowerShell on its own when called from PowerShell 7.
#>

Set-StrictMode -Version 2.0

$script:DLRepoRoot = Split-Path -Path $PSScriptRoot -Parent
$script:DLPayloadToken = '__DEADLOAD_SETUP_PAYLOAD__'
$script:DLProbeToken = '__DEADLOAD_DIAGNOSTIC_PROBE__'
$script:DLProbeHashToken = '__DEADLOAD_DIAGNOSTIC_SHA256__'
$script:DLAllowUnsignedToken = '__DEADLOAD_DIAGNOSTIC_ALLOW_UNSIGNED__'

function Get-DLSetupLock
{
    # The pins, read as data (never executed).
    [CmdletBinding()]
    param ([string]$Path = (Join-Path $PSScriptRoot 'setup.lock.psd1'))

    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    if ($errors -and $errors.Count -gt 0) { throw ('Cannot parse {0}: {1}' -f $Path, $errors[0].Message) }
    return $ast.Find({ $args[0] -is [System.Management.Automation.Language.HashtableAst] }, $false).SafeGetValue()
}

function Get-DLBuildCache
{
    [CmdletBinding()]
    param ()

    $cache = $env:DEADLOAD_BUILD_CACHE
    if (-not $cache) { $cache = Join-Path $PSScriptRoot 'cache' }
    [void][System.IO.Directory]::CreateDirectory($cache)
    return $cache
}

function Get-DLFileSha256
{
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-DLToolkitArchive
{
    <#
        .SYNOPSIS
            The pinned PSAppDeployToolkit module zip, from the cache or downloaded into it, after
            its sha256 matched the pin. A mismatch is deleted and fails the build.
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [hashtable]$Lock, [string]$CachePath = (Get-DLBuildCache))

    $pin = $Lock.PSAppDeployToolkit
    $folder = Join-Path $CachePath 'PSAppDeployToolkit'
    [void][System.IO.Directory]::CreateDirectory($folder)
    $zip = Join-Path $folder ('{0}.zip' -f $pin.Sha256)
    if ([System.IO.File]::Exists($zip) -and (Get-DLFileSha256 -Path $zip) -eq $pin.Sha256) { return $zip }

    $partial = $zip + '.download'
    Write-Host ('Downloading PSAppDeployToolkit {0} from {1}' -f $pin.Version, $pin.Url)
    # Windows PowerShell 5.1 does not offer TLS 1.2 by default.
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
    $progress = $ProgressPreference
    $ProgressPreference = 'SilentlyContinue'
    try { Invoke-WebRequest -Uri $pin.Url -OutFile $partial -UseBasicParsing }
    finally { $ProgressPreference = $progress }
    $actual = Get-DLFileSha256 -Path $partial
    if ($actual -ne $pin.Sha256)
    {
        [System.IO.File]::Delete($partial)
        throw ('PSAppDeployToolkit {0}: sha256 {1} does not match the pin {2}; the download was deleted.' -f $pin.Version, $actual, $pin.Sha256)
    }
    if ([System.IO.File]::Exists($zip)) { [System.IO.File]::Delete($zip) }
    [System.IO.File]::Move($partial, $zip)
    return $zip
}

function Import-DLPs2exe
{
    <#
        .SYNOPSIS
            Imports ps2exe at exactly the pinned version: an installed copy (CI installs it) or
            one saved from the PowerShell Gallery into the cache. Its scripts must match the
            pinned sha256.
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [hashtable]$Lock, [string]$CachePath = (Get-DLBuildCache))

    $pin = $Lock.Ps2exe
    $module = Get-Module -ListAvailable -Name ps2exe | Where-Object { [string]$_.Version -eq $pin.Version } | Select-Object -First 1
    if ($module) { $base = $module.ModuleBase }
    else
    {
        $saved = Join-Path $CachePath 'modules'
        $base = Join-Path $saved ('ps2exe\{0}' -f $pin.Version)
        if (-not [System.IO.Directory]::Exists($base))
        {
            Write-Host ('Saving ps2exe {0} from the PowerShell Gallery into {1}' -f $pin.Version, $saved)
            [void][System.IO.Directory]::CreateDirectory($saved)
            Save-Module -Name ps2exe -RequiredVersion $pin.Version -Path $saved -Repository PSGallery -ErrorAction Stop
        }
    }
    foreach ($name in @($pin.Sha256.Keys))
    {
        $file = Join-Path $base $name
        if (-not [System.IO.File]::Exists($file)) { throw ('ps2exe {0} at {1} has no {2}.' -f $pin.Version, $base, $name) }
        $actual = Get-DLFileSha256 -Path $file
        if ($actual -ne $pin.Sha256[$name]) { throw ('ps2exe {0}: {1} sha256 {2} does not match the pin {3}.' -f $pin.Version, $file, $actual, $pin.Sha256[$name]) }
    }
    Import-Module -Name (Join-Path $base 'ps2exe.psd1') -Force -Global
    Write-Host ('ps2exe {0} from {1}' -f $pin.Version, $base)
}

function New-DLSetupPackage
{
    <#
        .SYNOPSIS
            Assembles the PSADT package folder: the deployment script and config overrides from
            packaging\setup, Assets\AppIcon.png, the pinned toolkit (unmodified) and empty Files
            and SupportFiles, which Build.ps1 fills with the signed payload and install module.
    #>
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory)] [string]$Path,
        [Parameter(Mandatory)] [hashtable]$Lock,
        [Parameter(Mandatory)] [string]$ToolkitArchive,
        [string]$Source = (Join-Path $script:DLRepoRoot 'packaging\setup'),
        [string]$AppIcon = (Join-Path $script:DLRepoRoot 'design\brand\png\deadload-256.png')
    )

    foreach ($relative in 'Invoke-AppDeployToolkit.ps1', 'Config\config.psd1')
    {
        $target = Join-Path $Path $relative
        [void][System.IO.Directory]::CreateDirectory((Split-Path -Path $target -Parent))
        [System.IO.File]::Copy((Join-Path $Source $relative), $target, $true)
    }
    $assets = Join-Path $Path 'Assets'
    [void][System.IO.Directory]::CreateDirectory($assets)
    [System.IO.File]::Copy($AppIcon, (Join-Path $assets 'AppIcon.png'), $true)
    foreach ($name in 'Files', 'SupportFiles') { [void][System.IO.Directory]::CreateDirectory((Join-Path $Path $name)) }

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [System.IO.Compression.ZipFile]::ExtractToDirectory($ToolkitArchive, $Path)
    $manifest = Join-Path $Path 'PSAppDeployToolkit\PSAppDeployToolkit.psd1'
    if (-not [System.IO.File]::Exists($manifest)) { throw ('{0} did not unpack to PSAppDeployToolkit\.' -f $ToolkitArchive) }
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($manifest, [ref]$tokens, [ref]$errors)
    $toolkitVersion = [string]$ast.Find({ $args[0] -is [System.Management.Automation.Language.HashtableAst] }, $false).SafeGetValue().ModuleVersion
    if ($toolkitVersion -ne $Lock.PSAppDeployToolkit.Version) { throw ('The toolkit zip holds PSAppDeployToolkit {0}, not {1}.' -f $toolkitVersion, $Lock.PSAppDeployToolkit.Version) }
    if (-not [System.IO.File]::Exists((Join-Path $Path 'PSAppDeployToolkit\COPYING.Lesser'))) { throw 'The toolkit zip carries no COPYING.Lesser (LGPL-3.0 requires it in the package).' }
}

function Test-DLSetupExe
{
    <#
        .SYNOPSIS
            What an EXE of the build must be: the product version in its version resource, the
            requested execution level in its manifest (requireAdministrator for the setup,
            asInvoker for the diagnostic) and an x64 image. Returns the problems found.
    #>
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory)] [string]$Path,
        [Parameter(Mandatory)] [string]$Version,
        [ValidateSet('requireAdministrator', 'asInvoker')] [string]$ExecutionLevel = 'requireAdministrator'
    )

    $problems = New-Object 'System.Collections.Generic.List[string]'
    $info = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($Path)
    $expected = '{0}.0' -f $Version
    if ($info.FileVersion -ne $expected) { $problems.Add(('FileVersion {0}, not {1}' -f $info.FileVersion, $expected)) }
    if ($info.ProductVersion -ne $expected) { $problems.Add(('ProductVersion {0}, not {1}' -f $info.ProductVersion, $expected)) }
    if ($info.ProductName -ne 'DeadLoad') { $problems.Add(('ProductName {0}' -f $info.ProductName)) }
    if ($info.CompanyName -ne 'DeadLoad') { $problems.Add(('CompanyName {0}' -f $info.CompanyName)) }
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    # The manifest is an RT_MANIFEST resource in UTF-8 text.
    $text = [System.Text.Encoding]::ASCII.GetString($bytes)
    if ($text -notmatch ('level=.{0}.' -f $ExecutionLevel)) { $problems.Add(('no {0} manifest' -f $ExecutionLevel)) }
    $peOffset = [System.BitConverter]::ToInt32($bytes, 0x3C)
    $machine = [System.BitConverter]::ToUInt16($bytes, $peOffset + 4)
    if ($machine -ne 0x8664) { $problems.Add(('machine 0x{0:X4}, not x64 (0x8664)' -f $machine)) }
    return , $problems.ToArray()
}

function New-DLSetupExe
{
    <#
        .SYNOPSIS
            Zips the package folder, embeds it in the wrapper as base64 and compiles a console
            x64 EXE that requires administrator rights. Console, not -noConsole: shells and RMM
            agents then wait for it and get its exit code. Returns the EXE path.
    #>
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory)] [string]$PackagePath,
        [Parameter(Mandatory)] [string]$WorkPath,
        [Parameter(Mandatory)] [string]$OutputFile,
        [Parameter(Mandatory)] [string]$Version,
        [string]$Wrapper = (Join-Path $script:DLRepoRoot 'packaging\setup\DeadLoad-Setup.ps1'),
        [string]$IconFile = (Join-Path $script:DLRepoRoot 'design\brand\deadload.ico'),
        [string]$License = (Join-Path $script:DLRepoRoot 'LICENSE')
    )

    [void][System.IO.Directory]::CreateDirectory($WorkPath)
    $zip = Join-Path $WorkPath 'package.zip'
    if ([System.IO.File]::Exists($zip)) { [System.IO.File]::Delete($zip) }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [System.IO.Compression.ZipFile]::CreateFromDirectory($PackagePath, $zip, [System.IO.Compression.CompressionLevel]::Optimal, $false)

    $template = [System.IO.File]::ReadAllText($Wrapper)
    $quoted = "'{0}'" -f $script:DLPayloadToken
    if ($template.IndexOf($quoted, [System.StringComparison]::Ordinal) -lt 0) { throw ('{0} has no {1} placeholder.' -f $Wrapper, $quoted) }
    $wrapperScript = Join-Path $WorkPath 'DeadLoad-Setup.ps1'
    $base64 = [System.Convert]::ToBase64String([System.IO.File]::ReadAllBytes($zip))
    [System.IO.File]::WriteAllText($wrapperScript, $template.Replace($quoted, ("'{0}'" -f $base64)), (New-Object System.Text.UTF8Encoding($false)))
    Write-Host ('Setup package: {0:N1} MB zipped' -f ((New-Object System.IO.FileInfo $zip).Length / 1MB))

    Invoke-DLPs2exe -InputFile $wrapperScript -OutputFile $OutputFile -Version $Version -Title 'DeadLoad Setup' -Description ('DeadLoad {0} Setup' -f $Version) -RequireAdmin -IconFile $IconFile -License $License
    return $OutputFile
}

function Invoke-DLPs2exe
{
    # Compiles one wrapper into a console x64 EXE with the product's version resource, then
    # checks the result. Without -RequireAdmin the compiler's default manifest applies, which
    # requests asInvoker: no elevation prompt, and no installer-detection heuristics either.
    param
    (
        [Parameter(Mandatory)] [string]$InputFile,
        [Parameter(Mandatory)] [string]$OutputFile,
        [Parameter(Mandatory)] [string]$Version,
        [Parameter(Mandatory)] [string]$Title,
        [Parameter(Mandatory)] [string]$Description,
        [switch]$RequireAdmin,
        [Parameter(Mandatory)] [string]$IconFile,
        [Parameter(Mandatory)] [string]$License
    )

    $copyright = @([System.IO.File]::ReadAllLines($License) | Where-Object { $_ -match '^Copyright ' } | Select-Object -First 1)
    if ([System.IO.File]::Exists($OutputFile)) { [System.IO.File]::Delete($OutputFile) }
    $ps2exeArguments = @{
        inputFile   = $InputFile
        outputFile  = $OutputFile
        x64         = $true
        iconFile    = $IconFile
        title       = $Title
        description = $Description
        product     = 'DeadLoad'
        company     = 'DeadLoad'
        version     = ('{0}.0' -f $Version)
    }
    if ($RequireAdmin) { $ps2exeArguments.requireAdmin = $true }
    if ($copyright.Count -gt 0) { $ps2exeArguments.copyright = $copyright[0] }
    $output = Invoke-ps2exe @ps2exeArguments *>&1 | Out-String
    if (-not [System.IO.File]::Exists($OutputFile)) { throw ("ps2exe made no {0}:`n{1}" -f $OutputFile, $output) }
    $level = 'asInvoker'
    if ($RequireAdmin) { $level = 'requireAdministrator' }
    $problems = Test-DLSetupExe -Path $OutputFile -Version $Version -ExecutionLevel $level
    if ($problems.Count -gt 0) { throw ('{0}: {1}' -f $OutputFile, ($problems -join '; ')) }
}

function New-DLDiagnosticScript
{
    <#
        .SYNOPSIS
            The diagnostic wrapper's text with the probe put in: the probe's bytes as base64,
            their sha256, and whether an unsigned build may run (development builds only).
            Fails when a placeholder is missing, so a renamed one cannot ship an empty probe.
    #>
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory)] [string]$Probe,
        [bool]$AllowUnsigned,
        [string]$Wrapper = (Join-Path $script:DLRepoRoot 'packaging\diagnostic\DeadLoad-Diagnostic.ps1')
    )

    $text = [System.IO.File]::ReadAllText($Wrapper)
    $bytes = [System.IO.File]::ReadAllBytes($Probe)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $hash = (([System.BitConverter]::ToString($sha.ComputeHash($bytes))) -replace '-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
    $allow = '0'
    if ($AllowUnsigned) { $allow = '1' }
    $values = [ordered]@{
        $script:DLProbeToken         = [System.Convert]::ToBase64String($bytes)
        $script:DLProbeHashToken     = $hash
        $script:DLAllowUnsignedToken = $allow
    }
    foreach ($token in $values.Keys)
    {
        $quoted = "'{0}'" -f $token
        if ($text.IndexOf($quoted, [System.StringComparison]::Ordinal) -lt 0) { throw ('{0} has no {1} placeholder.' -f $Wrapper, $quoted) }
        $text = $text.Replace($quoted, ("'{0}'" -f $values[$token]))
    }
    return $text
}

function New-DLDiagnosticExe
{
    <#
        .SYNOPSIS
            Compiles DeadLoad-Diagnostic-<version>.exe (D41): the diagnostic wrapper with the
            given probe inside (the copy already signed for the package), a console x64 EXE that
            runs asInvoker. Build.ps1 signs it after. Returns the EXE path.
    #>
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory)] [string]$Probe,
        [Parameter(Mandatory)] [string]$WorkPath,
        [Parameter(Mandatory)] [string]$OutputFile,
        [Parameter(Mandatory)] [string]$Version,
        [switch]$AllowUnsigned,
        [string]$Wrapper = (Join-Path $script:DLRepoRoot 'packaging\diagnostic\DeadLoad-Diagnostic.ps1'),
        [string]$IconFile = (Join-Path $script:DLRepoRoot 'design\brand\deadload.ico'),
        [string]$License = (Join-Path $script:DLRepoRoot 'LICENSE')
    )

    [void][System.IO.Directory]::CreateDirectory($WorkPath)
    $wrapperScript = Join-Path $WorkPath 'DeadLoad-Diagnostic.ps1'
    $text = New-DLDiagnosticScript -Probe $Probe -AllowUnsigned ([bool]$AllowUnsigned) -Wrapper $Wrapper
    [System.IO.File]::WriteAllText($wrapperScript, $text, (New-Object System.Text.UTF8Encoding($false)))
    Invoke-DLPs2exe -InputFile $wrapperScript -OutputFile $OutputFile -Version $Version -Title 'DeadLoad diagnostic' -Description ('DeadLoad {0} diagnostic' -f $Version) -IconFile $IconFile -License $License
    return $OutputFile
}

Export-ModuleMember -Function Get-DLSetupLock, Get-DLBuildCache, Get-DLToolkitArchive, Import-DLPs2exe, New-DLSetupPackage, Test-DLSetupExe, New-DLSetupExe,
    New-DLDiagnosticScript, New-DLDiagnosticExe
