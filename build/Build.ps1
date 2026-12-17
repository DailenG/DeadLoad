<#
    .SYNOPSIS
        Builds the DeadLoad packages: tray build, policy templates, stage, sign, verify, the
        Chocolatey package and the setup EXE (ARCHITECTURE section 13, D29, PRD FR-21 and FR-22).

    .DESCRIPTION
        0. Reads the version: ModuleVersion in src\engine\DeadLoad\DeadLoad.psd1 is the only
           hand-edited version (D31). The nuspec must already equal it; the tray is stamped
           with it (-p:Version) and the policy templates derive their revision from it.
        1. Builds src\tray\DeadLoadTray.csproj with dotnet and the SDK pinned by global.json
           (skipped with -SkipTray).
        2. Generates the policy templates with build\New-DeadLoadAdmx.ps1 straight into the
           stage, so the package always matches the settings catalog and the repository's
           policy\ folder is never rewritten by a build (the committed copy is the fallback
           when the generator is absent).
        3. Stages <OutputPath>\stage: engine\DeadLoad (the module), engine\Start-DeadLoad.ps1,
           engine\Invoke-DeadLoadUserAction.ps1, tray\DeadLoadTray.exe (+ .config and any
           dll), policy\, tools\Measure-AutodeskFootprint.ps1 (the diagnostic the support
           bundle runs). With -StageOnly the build stops here.
        4. Assembles <OutputPath>\pack (a working copy of packaging\chocolatey plus the shared
           install module packaging\shared\DeadLoad.Install.psm1 in tools\, with the stage as
           tools\payload) so the repository is never dirtied. Assembles <OutputPath>\setup\package,
           the setup's PSAppDeployToolkit package (build\DeadLoadSetup.psm1): the deployment
           script and config from packaging\setup, the app icon, and PSAppDeployToolkit and
           ps2exe at the versions and sha256 pinned in build\setup.lock.psd1 (downloaded into
           the build cache, build\cache or DEADLOAD_BUILD_CACHE; this needs the network once).
        5. Signs every .ps1, .psm1, .psd1, .exe and .dll in the Chocolatey package (payload AND
           the Chocolatey scripts, FR-22) and the setup package's own scripts once, with the
           owner's code-signing-kit module (DailenG/code-signing-kit, module\TrustedSigning)
           when it is available and configured, then verifies each one twice
           (Test-TrustedSigningSignature and Get-AuthenticodeSignature Status Valid with a
           timestamp, one signer subject for all); any mismatch fails the build. The toolkit
           is shipped as its vendor signed it and is never re-signed. The kit is taken from
           DEADLOAD_SIGN_KIT (a kit checkout, as in the release workflow) or, on the owner's
           workstation, from an already imported or installed module named TrustedSigning
           that exports the kit's commands; Microsoft's unrelated public module of that name is
           not used. The signing target comes from DEADLOAD_SIGN_ACCOUNT, DEADLOAD_SIGN_ENDPOINT
           and DEADLOAD_SIGN_PROFILE when set, else from the kit's own AZURE_TRUSTED_SIGNING_*
           settings. Otherwise, or with -NoSign, it says UNSIGNED development build. This
           script never reads, prints or passes a credential.
        6. Diagnostic EXE (D41): the signed probe goes into packaging\diagnostic\DeadLoad-Diagnostic.ps1
           with its sha256, compiled with ps2exe into <OutputPath>\DeadLoad-Diagnostic-<v>.exe
           (console, x64, asInvoker, version resource <v>.0), signed and verified like the
           rest, then added to both packages' payload as tools\DeadLoad-Diagnostic.exe (the
           Start menu entry "DeadLoad diagnostic" starts it). It refuses to run unless it and
           the probe carry the same valid signer, so an unsigned build refuses too, unless built
           with -AllowUnsignedDiagnostic.
        7. Setup EXE: the signed payload and install module go into the setup package, which
           is zipped into packaging\setup\DeadLoad-Setup.ps1 and compiled with ps2exe into
           <OutputPath>\DeadLoad-<v>-Setup.exe (console, x64, requireAdministrator, version
           resource <v>.0); the EXE is then signed and verified like the rest.
        8. Runs choco pack into <OutputPath> when choco is on PATH.
        9. With -Release only: copies the release assets into <OutputPath>\release
           (DeadLoad-<v>-Setup.exe, DeadLoad-Diagnostic-<v>.exe, deadload.<v>.nupkg,
           DeadLoad-PolicyTemplates-<v>.zip, the signed Measure-AutodeskFootprint.ps1, the
           winget manifest for the setup EXE from build\New-DeadLoadWingetManifest.ps1, an
           UNSIGNED.txt marker when not signed) and writes SHA256SUMS.txt.

        Returns one summary object: Version, Signed, FileCount, StagePath, Package, Setup,
        Diagnostic, Missing, Commit (-Release only) and ReleasePath (-Release only).
        Runs under PowerShell 7; also under Windows PowerShell 5.1 where the tools allow.

    .PARAMETER Configuration
        dotnet build configuration for the tray (default Release).

    .PARAMETER OutputPath
        Build output folder (default <repo>\out, gitignored).

    .PARAMETER NoSign
        Skip signing even when the signing module is configured.

    .PARAMETER SkipTray
        Do not build or stage the tray (for machines without the .NET SDK, or before the tray
        project exists). The installer then leaves the tray out.

    .PARAMETER StageOnly
        Stop after staging: no signing, no packages (neither the .nupkg nor the setup EXE, so no
        download either).

    .PARAMETER Release
        Release build (used by .github/workflows/release.yml): refuses a dirty working tree
        and a HEAD that is not tagged v<ModuleVersion>, needs the tray and choco, stamps the
        commit into the tray (InformationalVersion <v>+<commit>) and into build.json at the
        payload root, and writes the release assets (the setup EXE included) with
        SHA256SUMS.txt.

    .PARAMETER AllowUnsignedDiagnostic
        Development builds only: the diagnostic EXE runs even though neither it nor its probe is
        signed (it says DEVELOPMENT BUILD on every run). Without it an unsigned build makes a
        diagnostic EXE that refuses to run. A signed EXE always checks its probe's signer,
        whatever this switch says. Refused with -Release.

    .EXAMPLE
        pwsh -NoProfile -File build\Build.ps1 -NoSign -SkipTray -StageOnly
#>
[CmdletBinding()]
param
(
    [string]$Configuration = 'Release',
    [string]$OutputPath,
    [switch]$NoSign,
    [switch]$SkipTray,
    [switch]$StageOnly,
    [switch]$Release,
    [switch]$AllowUnsignedDiagnostic
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$repoRoot = Split-Path -Path $PSScriptRoot -Parent
if (-not $OutputPath) { $OutputPath = Join-Path $repoRoot 'out' }
# Against the PowerShell location, not the process directory GetFullPath would use.
$OutputPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath)
$packagingRoot = Join-Path $repoRoot 'packaging\chocolatey'
$installModule = Join-Path $repoRoot 'packaging\shared\DeadLoad.Install.psm1'
$nuspecPath = Join-Path $packagingRoot 'deadload.nuspec'
$engineSource = Join-Path $repoRoot 'src\engine'
$trayProject = Join-Path $repoRoot 'src\tray\DeadLoadTray.csproj'
$admxGenerator = Join-Path $PSScriptRoot 'New-DeadLoadAdmx.ps1'
$stage = Join-Path $OutputPath 'stage'
$pack = Join-Path $OutputPath 'pack'
$trayBuild = Join-Path $OutputPath 'tray'
$setupWork = Join-Path $OutputPath 'setup'
$setupPackage = Join-Path $setupWork 'package'
$signableExtensions = @('.ps1', '.psm1', '.psd1', '.exe', '.dll')

Import-Module $installModule -Force
Import-Module (Join-Path $PSScriptRoot 'DeadLoadSetup.psm1') -Force

function Get-DLBuildFiles
{
    # Files under a folder, by full path; the stage and pack are build output with no links.
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [string]$Path)

    return @([System.IO.Directory]::GetFiles($Path, '*', [System.IO.SearchOption]::AllDirectories) | Sort-Object)
}

function Reset-DLBuildFolder
{
    # Build output folders are recreated from scratch so nothing stale reaches a package.
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [string]$Path)

    [void](Remove-DLProductTree -Path $Path -Confirm:$false)
    [void][System.IO.Directory]::CreateDirectory($Path)
}

# Version: the package version is the engine version, and the nuspec must already say so
# (a silent rewrite here would let the committed nuspec drift).
$version = [string](Get-DLManifestData -Path (Join-Path $engineSource 'DeadLoad\DeadLoad.psd1')).ModuleVersion
[xml]$nuspec = [System.IO.File]::ReadAllText($nuspecPath)
$nuspecVersion = [string]$nuspec.package.metadata.version
if ($nuspecVersion -ne $version)
{
    throw ('deadload.nuspec version {0} does not match the engine ModuleVersion {1}.' -f $nuspecVersion, $version)
}
Write-Host ('DeadLoad {0}' -f $version)

function Invoke-DLGit
{
    # One git command in the repository; output lines, or a terminating error naming the command.
    param ([Parameter(Mandatory)] [string[]]$Argument)

    $output = @(& git -C $repoRoot @Argument 2>$null)
    if ($LASTEXITCODE -ne 0) { throw ('git {0} failed with exit code {1}.' -f ($Argument -join ' '), $LASTEXITCODE) }
    return $output
}

$commit = $null
if ($Release)
{
    if ($StageOnly -or $SkipTray) { throw '-Release builds the full package: it cannot be combined with -StageOnly or -SkipTray.' }
    if ($AllowUnsignedDiagnostic) { throw '-Release cannot be combined with -AllowUnsignedDiagnostic: a released diagnostic must check its signer.' }
    if (-not (Get-Command -Name git -CommandType Application -ErrorAction SilentlyContinue)) { throw '-Release needs git on PATH.' }
    $dirty = @(Invoke-DLGit -Argument @('status', '--porcelain', '--untracked-files=normal'))
    if ($dirty.Count -gt 0) { throw ("-Release refuses a dirty working tree:`n  " + ($dirty -join "`n  ")) }
    $tag = 'v' + $version
    $tagged = @(Invoke-DLGit -Argument @('tag', '--points-at', 'HEAD'))
    if ($tagged -notcontains $tag) { throw ('-Release needs HEAD tagged {0} (ModuleVersion); HEAD has: {1}.' -f $tag, $(if ($tagged.Count -gt 0) { $tagged -join ', ' } else { 'no tag' })) }
    $commit = [string]@(Invoke-DLGit -Argument @('rev-parse', 'HEAD'))[0]
    Write-Host ('Release build of {0} at {1}.' -f $tag, $commit)
}

$missing = New-Object 'System.Collections.Generic.List[string]'

# 1. Tray.
$trayFiles = @()
if ($SkipTray)
{
    Write-Host 'Tray: skipped (-SkipTray).'
}
else
{
    if (-not (Test-Path -LiteralPath $trayProject)) { throw ('{0} not found. Use -SkipTray to build without the tray.' -f $trayProject) }
    $dotnet = Get-Command -Name dotnet -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $dotnet) { throw 'dotnet is not on PATH. Install the .NET SDK or use -SkipTray.' }
    Reset-DLBuildFolder -Path $trayBuild
    # The version comes from the engine manifest so the tray's About page and file version can
    # never drift from it; the csproj carries only a 0.0.0 development default.
    $dotnetArguments = @('build', $trayProject, '-c', $Configuration, '-o', $trayBuild, '--nologo', ('-p:Version={0}' -f $version))
    if ($commit) { $dotnetArguments += @(('-p:SourceRevisionId={0}' -f $commit), '-p:ContinuousIntegrationBuild=true') }
    & $dotnet.Source @dotnetArguments
    if ($LASTEXITCODE -ne 0) { throw ('dotnet build failed with exit code {0}.' -f $LASTEXITCODE) }
    $trayExe = Join-Path $trayBuild 'DeadLoadTray.exe'
    if (-not (Test-Path -LiteralPath $trayExe)) { throw ('dotnet build produced no {0}.' -f $trayExe) }
    $trayVersion = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($trayExe).ProductVersion
    if ($trayVersion -notlike ($version + '*')) { throw ('The tray says version {0}, not {1}.' -f $trayVersion, $version) }
    # The exe, its .config and any dependency; never pdb or xml documentation.
    $trayFiles = @((New-Object System.IO.DirectoryInfo $trayBuild).GetFiles() | Where-Object { $_.Name -like '*.exe' -or $_.Name -like '*.exe.config' -or $_.Name -like '*.dll' })
}

# 2 and 3. Stage.
Reset-DLBuildFolder -Path $stage
$stageEngine = Join-Path $stage 'engine'
Copy-DLTree -Source (Join-Path $engineSource 'DeadLoad') -Destination (Join-Path $stageEngine 'DeadLoad')
foreach ($script in 'Start-DeadLoad.ps1', 'Invoke-DeadLoadUserAction.ps1')
{
    $from = Join-Path $engineSource $script
    if (Test-Path -LiteralPath $from) { [System.IO.File]::Copy($from, (Join-Path $stageEngine $script), $true) }
    else
    {
        Write-Warning ('{0} does not exist yet; it is not in the stage.' -f $from)
        $missing.Add(('engine\{0}' -f $script))
    }
}

# The footprint probe installs to <InstallDir>\tools, where Export-DeadLoadSupportBundle looks
# for it; it is signed with the rest of the payload.
$probeSource = Join-Path $repoRoot 'tools\Measure-AutodeskFootprint.ps1'
if (Test-Path -LiteralPath $probeSource)
{
    $stageTools = Join-Path $stage 'tools'
    [void][System.IO.Directory]::CreateDirectory($stageTools)
    [System.IO.File]::Copy($probeSource, (Join-Path $stageTools 'Measure-AutodeskFootprint.ps1'), $true)
}
else
{
    Write-Warning ('{0} does not exist; the support bundle will carry no diagnostic.' -f $probeSource)
    $missing.Add('tools\Measure-AutodeskFootprint.ps1')
}

if ($trayFiles.Count -gt 0)
{
    $stageTray = Join-Path $stage 'tray'
    [void][System.IO.Directory]::CreateDirectory($stageTray)
    foreach ($file in $trayFiles) { [System.IO.File]::Copy($file.FullName, (Join-Path $stageTray $file.Name), $true) }
}

$stagePolicy = Join-Path $stage 'policy'
if (Test-Path -LiteralPath $admxGenerator)
{
    [void](& $admxGenerator -OutputPath $stagePolicy)
}
elseif (Test-Path -LiteralPath (Join-Path $repoRoot 'policy\DeadLoad.admx'))
{
    Write-Warning ('{0} not found; staging the committed policy templates.' -f $admxGenerator)
    Copy-DLTree -Source (Join-Path $repoRoot 'policy') -Destination $stagePolicy
}
else
{
    Write-Warning 'No policy templates: neither the generator nor policy\DeadLoad.admx exists.'
    $missing.Add('policy\DeadLoad.admx')
}

if ($commit)
{
    # Provenance: which commit this payload was built from (REL-12). Plain JSON, not signed.
    $buildInfo = '{{"product":"DeadLoad","version":"{0}","commit":"{1}","tag":"v{0}"}}' -f $version, $commit
    [System.IO.File]::WriteAllText((Join-Path $stage 'build.json'), ($buildInfo + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
}

$stagedFiles = @(Get-DLBuildFiles -Path $stage)
Write-Host ('Staged {0} files in {1}:' -f $stagedFiles.Count, $stage)
foreach ($file in $stagedFiles) { Write-Host ('  {0}' -f $file.Substring($stage.Length + 1)) }

if ($StageOnly)
{
    Write-Host 'Stopped after staging (-StageOnly): not signed, not packed.'
    return [pscustomobject]@{ Version = $version; Signed = $false; FileCount = $stagedFiles.Count; StagePath = $stage; Package = $null; Setup = $null; Diagnostic = $null; Missing = @($missing); Commit = $commit; ReleasePath = $null }
}

# 4. Package working copies. Chocolatey: the nuspec, the Chocolatey scripts, the shared install
#    module and the stage as tools\payload.
Reset-DLBuildFolder -Path $pack
[System.IO.File]::Copy($nuspecPath, (Join-Path $pack 'deadload.nuspec'), $true)
Copy-DLTree -Source (Join-Path $packagingRoot 'tools') -Destination (Join-Path $pack 'tools')
[System.IO.File]::Copy($installModule, (Join-Path $pack 'tools\DeadLoad.Install.psm1'), $true)
$payload = Join-Path $pack 'tools\payload'
Copy-DLTree -Source $stage -Destination $payload
# Chocolatey shims every exe in a package onto PATH unless a <name>.exe.ignore sits beside it;
# the tray must not be on PATH. The installer skips these markers.
foreach ($exe in @(Get-DLBuildFiles -Path $payload | Where-Object { $_ -like '*.exe' }))
{
    [System.IO.File]::WriteAllText(($exe + '.ignore'), '')
}

# Setup: the PSADT package without payload yet, after the pinned tools are in hand (fails fast,
# before anything is signed).
$setupLock = Get-DLSetupLock
Import-DLPs2exe -Lock $setupLock
$toolkitArchive = Get-DLToolkitArchive -Lock $setupLock
Reset-DLBuildFolder -Path $setupWork
New-DLSetupPackage -Path $setupPackage -Lock $setupLock -ToolkitArchive $toolkitArchive

# 5. Sign and verify. The setup's own scripts are signed here with the Chocolatey package; the
#    payload and install module it embeds are the copies signed in pack\tools.
$signed = $false
$signable = @(Get-DLBuildFiles -Path (Join-Path $pack 'tools') | Where-Object { $signableExtensions -contains [System.IO.Path]::GetExtension($_).ToLowerInvariant() })
$signable += @((Join-Path $setupPackage 'Invoke-AppDeployToolkit.ps1'), (Join-Path $setupPackage 'Config\config.psd1'))
$subjects = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)

function Invoke-DLSignAndVerify
{
    # Signs each file once with the kit, then verifies each twice (the kit's
    # Test-TrustedSigningSignature, and Get-AuthenticodeSignature Valid with a timestamp); every
    # signer subject goes into $subjects, which must hold exactly one for the whole build.
    param ([Parameter(Mandatory)] [string[]]$Path)

    Write-Host ('Signing {0} files.' -f $Path.Count)
    foreach ($file in $Path) { [void](Invoke-TrustedSigning -Path $file) }
    $failures = New-Object 'System.Collections.Generic.List[string]'
    foreach ($file in $Path)
    {
        try { [void]$subjects.Add([string](Test-TrustedSigningSignature -Path $file)) }
        catch { $failures.Add(('{0}: {1}' -f $file, $_.Exception.Message)); continue }
        $signature = Get-AuthenticodeSignature -FilePath $file
        if ($signature.Status -ne 'Valid') { $failures.Add(('{0}: Get-AuthenticodeSignature {1}' -f $file, $signature.Status)) }
        # Artifact Signing leaf certificates last about three days; without a countersignature
        # every signature stops validating after that (REL-06).
        elseif (-not $signature.TimeStamperCertificate) { $failures.Add(('{0}: no timestamp' -f $file)) }
        else { [void]$subjects.Add([string]$signature.SignerCertificate.Subject) }
    }
    if ($subjects.Count -gt 1) { $failures.Add(('More than one signer subject: {0}' -f (@($subjects) -join ' | '))) }
    if ($failures.Count -gt 0) { throw ("Signature verification failed:`n  " + ($failures -join "`n  ")) }
    Write-Host ('Signed and verified {0} files; signer {1}.' -f $Path.Count, (@($subjects) -join ''))
}

$signingReady = $false
if ($NoSign)
{
    Write-Host 'Signing: skipped (-NoSign).'
}
else
{
    # The kit's commands, by name; the public Gallery module called TrustedSigning exports
    # only Invoke-TrustedSigning with other parameters, so it never qualifies.
    $kitCommands = @('Test-TrustedSigningConfiguration', 'Invoke-TrustedSigning', 'Test-TrustedSigningSignature')
    $signingModule = $null
    try
    {
        if ($env:DEADLOAD_SIGN_KIT)
        {
            $kitManifest = Join-Path $env:DEADLOAD_SIGN_KIT 'module\TrustedSigning\TrustedSigning.psd1'
            if (-not (Test-Path -LiteralPath $kitManifest)) { throw ('DEADLOAD_SIGN_KIT holds no module\TrustedSigning: {0}' -f $env:DEADLOAD_SIGN_KIT) }
            $signingModule = Import-Module -Name $kitManifest -MinimumVersion 1.1.0 -Force -PassThru -ErrorAction Stop
        }
        else
        {
            $signingModule = Get-Module -Name TrustedSigning | Select-Object -First 1
            if (-not $signingModule) { $signingModule = Import-Module -Name TrustedSigning -PassThru -ErrorAction Stop }
        }
        $absent = @($kitCommands | Where-Object { -not $signingModule.ExportedCommands.ContainsKey($_) })
        if ($absent.Count -gt 0)
        {
            Write-Host ('Signing: module {0} {1} is not the code-signing kit (no {2}).' -f $signingModule.Name, $signingModule.Version, ($absent -join ', '))
            $signingModule = $null
        }
    }
    catch
    {
        Write-Host ('Signing: the code-signing kit is not available ({0}).' -f $_.Exception.Message)
        $signingModule = $null
    }
    if ($signingModule)
    {
        # Release workflow names map onto the kit's; an unset name leaves the kit's own setting.
        foreach ($pair in @(@('DEADLOAD_SIGN_ACCOUNT', 'AZURE_TRUSTED_SIGNING_ACCOUNT'), @('DEADLOAD_SIGN_ENDPOINT', 'AZURE_TRUSTED_SIGNING_ENDPOINT'), @('DEADLOAD_SIGN_PROFILE', 'AZURE_TRUSTED_SIGNING_PROFILE')))
        {
            $value = [Environment]::GetEnvironmentVariable($pair[0], 'Process')
            if ($value) { [Environment]::SetEnvironmentVariable($pair[1], $value, 'Process') }
        }
        # Returns the NAMES of missing environment variables, never a value, as ONE array
        # (return , $missing): enumerating it first makes an empty array count as zero.
        $notConfigured = @(Test-TrustedSigningConfiguration | ForEach-Object { $_ } | Where-Object { $_ })
        if ($notConfigured.Count -eq 0) { $signingReady = $true }
        else { Write-Host ('Signing: not configured; missing {0}.' -f ($notConfigured -join ', ')) }
    }
}

if ($signingReady)
{
    Invoke-DLSignAndVerify -Path $signable
    $signed = $true
}
else
{
    Write-Warning 'UNSIGNED development build: not for deployment (FR-22 requires every script and binary signed; AllSigned refuses it).'
}

# 6. Diagnostic EXE from the probe as signed in the package, then signed itself, then into the
#    payload both packages install (before the setup package copies the payload).
$diagnosticFile = $null
$signedProbe = Join-Path $payload 'tools\Measure-AutodeskFootprint.ps1'
if (Test-Path -LiteralPath $signedProbe)
{
    $diagnosticWork = Join-Path $OutputPath 'diagnostic'
    Reset-DLBuildFolder -Path $diagnosticWork
    $diagnosticArguments = @{ Probe = $signedProbe; WorkPath = $diagnosticWork; OutputFile = (Join-Path $OutputPath ('DeadLoad-Diagnostic-{0}.exe' -f $version)); Version = $version }
    if ($AllowUnsignedDiagnostic) { $diagnosticArguments.AllowUnsigned = $true }
    $diagnosticFile = New-DLDiagnosticExe @diagnosticArguments
    if ($signingReady) { Invoke-DLSignAndVerify -Path @($diagnosticFile) }
    elseif ($AllowUnsignedDiagnostic) { Write-Warning 'The diagnostic EXE is a DEVELOPMENT BUILD: unsigned, and its signature check is off (-AllowUnsignedDiagnostic).' }
    else { Write-Warning 'The diagnostic EXE is unsigned and refuses to run (it requires its own signer on its probe); build with -AllowUnsignedDiagnostic to try it on a test machine.' }
    $installedDiagnostic = Join-Path $payload 'tools\DeadLoad-Diagnostic.exe'
    [System.IO.File]::Copy($diagnosticFile, $installedDiagnostic, $true)
    [System.IO.File]::WriteAllText(($installedDiagnostic + '.ignore'), '')
    Write-Host ('Diagnostic: {0}' -f $diagnosticFile)
}
else
{
    Write-Warning 'The package carries no tools\Measure-AutodeskFootprint.ps1; no diagnostic EXE was built.'
    $missing.Add('DeadLoad-Diagnostic.exe')
}

# 7. Setup EXE from the signed files, then signed itself.
Copy-DLTree -Source $payload -Destination (Join-Path $setupPackage 'Files')
[System.IO.File]::Copy((Join-Path $pack 'tools\DeadLoad.Install.psm1'), (Join-Path $setupPackage 'SupportFiles\DeadLoad.Install.psm1'), $true)
$setupFile = New-DLSetupExe -PackagePath $setupPackage -WorkPath $setupWork -OutputFile (Join-Path $OutputPath ('DeadLoad-{0}-Setup.exe' -f $version)) -Version $version
if ($signingReady) { Invoke-DLSignAndVerify -Path @($setupFile) }
Write-Host ('Setup: {0}' -f $setupFile)

# 8. Pack.
$packageFile = $null
$choco = Get-Command -Name choco -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if ($choco)
{
    & $choco.Source pack (Join-Path $pack 'deadload.nuspec') --outputdirectory $OutputPath --limit-output
    if ($LASTEXITCODE -ne 0) { throw ('choco pack failed with exit code {0}.' -f $LASTEXITCODE) }
    $packageFile = Join-Path $OutputPath ('deadload.{0}.nupkg' -f $version)
    if (-not (Test-Path -LiteralPath $packageFile)) { throw ('choco pack reported success but {0} is missing.' -f $packageFile) }
}
else
{
    Write-Warning ('choco is not on PATH; the package folder is ready at {0} but no .nupkg was made.' -f $pack)
}

# 9. Release assets and checksums.
$releaseFolder = $null
if ($Release)
{
    if (-not $packageFile) { throw '-Release needs choco on PATH to produce the .nupkg.' }
    $releaseFolder = Join-Path $OutputPath 'release'
    Reset-DLBuildFolder -Path $releaseFolder
    [System.IO.File]::Copy($packageFile, (Join-Path $releaseFolder ([System.IO.Path]::GetFileName($packageFile))), $true)
    $releaseSetup = Join-Path $releaseFolder ([System.IO.Path]::GetFileName($setupFile))
    [System.IO.File]::Copy($setupFile, $releaseSetup, $true)
    # The probe as signed in the package, so the release asset and the installed copy match.
    if (-not (Test-Path -LiteralPath $signedProbe)) { throw 'The package carries no tools\Measure-AutodeskFootprint.ps1.' }
    [System.IO.File]::Copy($signedProbe, (Join-Path $releaseFolder 'Measure-AutodeskFootprint.ps1'), $true)
    [System.IO.File]::Copy($diagnosticFile, (Join-Path $releaseFolder ([System.IO.Path]::GetFileName($diagnosticFile))), $true)
    # The winget manifest names the setup EXE by its release download URL and sha256; the owner
    # submits it to the community repository after publishing (docs/RELEASING.md).
    [void](& (Join-Path $PSScriptRoot 'New-DeadLoadWingetManifest.ps1') -Version $version -InstallerPath $releaseSetup -OutputPath $releaseFolder)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $policyZip = Join-Path $releaseFolder ('DeadLoad-PolicyTemplates-{0}.zip' -f $version)
    [System.IO.Compression.ZipFile]::CreateFromDirectory((Join-Path $payload 'policy'), $policyZip, [System.IO.Compression.CompressionLevel]::Optimal, $false)
    if (-not $signed)
    {
        [System.IO.File]::WriteAllText((Join-Path $releaseFolder 'UNSIGNED.txt'), ('UNSIGNED build of DeadLoad {0} ({1}): signing was not configured. Not for deployment.' -f $version, $commit) + "`r`n")
    }
    $sums = foreach ($asset in @(Get-DLBuildFiles -Path $releaseFolder))
    {
        # sha256sum format: lowercase hash, two spaces, file name.
        '{0}  {1}' -f (Get-FileHash -LiteralPath $asset -Algorithm SHA256).Hash.ToLowerInvariant(), [System.IO.Path]::GetFileName($asset)
    }
    [System.IO.File]::WriteAllText((Join-Path $releaseFolder 'SHA256SUMS.txt'), (($sums -join "`n") + "`n"))
    Write-Host ('Release assets in {0}:' -f $releaseFolder)
    foreach ($line in $sums) { Write-Host ('  {0}' -f $line) }
}

$packFiles = @(Get-DLBuildFiles -Path $pack)
Write-Host ('Summary: version {0}; signed {1}; {2} files; package {3}; setup {4}; diagnostic {5}' -f $version, $(if ($signed) { 'yes' } else { 'no' }), $packFiles.Count, $(if ($packageFile) { $packageFile } else { '(none)' }), $setupFile, $(if ($diagnosticFile) { $diagnosticFile } else { '(none)' }))
if ($missing.Count -gt 0) { Write-Host ('Missing from this build: {0}' -f ($missing -join ', ')) }

[pscustomobject]@{ Version = $version; Signed = $signed; FileCount = $packFiles.Count; StagePath = $stage; Package = $packageFile; Setup = $setupFile; Diagnostic = $diagnosticFile; Missing = @($missing); Commit = $commit; ReleasePath = $releaseFolder }
