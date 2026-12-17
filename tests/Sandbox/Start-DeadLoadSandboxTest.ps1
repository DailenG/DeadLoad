<#
    .SYNOPSIS
        Runs the install acceptance (docs/OPERATIONS.md section 9) in Windows Sandbox, for the
        Chocolatey package and the setup EXE.

    .DESCRIPTION
        On the host: builds an upgrade one patch version above the current one (the .nupkg and
        the setup EXE) from a temporary copy of the working tree, so uncommitted changes are
        tested exactly as the install packages were built (the repository is not modified;
        tracked and untracked files are copied, ignored ones are not). It copies both packages,
        both setup EXEs, the upgrade build's diagnostic EXE (DeadLoad-Diagnostic.exe; with
        -NoSign built with -AllowUnsignedDiagnostic, so it runs unsigned, plus
        DeadLoad-Diagnostic-strict.exe, the same probe compiled without that switch, which must
        refuse to run), the local Chocolatey package and the in-sandbox scripts to
        out\sandbox\<stamp>\in, writes a .wsb that maps it read-only and maps
        out\sandbox\<stamp>\out writable, and opens the sandbox. Inside,
        Invoke-DeadLoadSandboxAcceptance.ps1 runs at logon and writes results.json, summary.txt
        and DONE to the out folder. The launcher waits for DONE, then closes the sandbox (which
        discards it) unless -KeepOpen is given, and returns the counts from summary.txt.

        Windows Sandbox does not start when a mapped folder is on a network or virtual drive, so
        when the repository is not on a local fixed disk the run folder is
        %LOCALAPPDATA%\DeadLoad-dev\sandbox\<stamp> instead (not %LOCALAPPDATA%\DeadLoad, which
        belongs to the installed product). If no sandbox session appears within 3
        minutes of opening the .wsb, the launcher stops with an error and closes nothing: a
        sandbox running then is not this run's.

    .PARAMETER Package
        The package to install first. Default: out\deadload.<ModuleVersion>.nupkg.

    .PARAMETER Setup
        The setup EXE to install first. Default: out\DeadLoad-<ModuleVersion>-Setup.exe.

    .PARAMETER NoSign
        Build the upgrade unsigned (the AllSigned and signature checks then fail). The upgrade's
        diagnostic EXE is then a development build (-AllowUnsignedDiagnostic), and a strict copy
        proves that an unsigned diagnostic refuses to run.

    .PARAMETER NoLaunch
        Prepare the run folder and .wsb only.

    .PARAMETER LegacyMsi
        The Get-FreeSpace 1.3.5.0 MSI to install before DeadLoad, so the legacy retirement runs
        against the real product. Without it the run seeds a stand-in folder.

    .PARAMETER TimeoutMinutes
        How long to wait for DONE before giving up (and closing the sandbox). Default 90.

    .PARAMETER KeepOpen
        Leave the sandbox running after the run, for inspection. Close its window when done.
#>
[CmdletBinding()]
param
(
    [string]$Package,
    [string]$Setup,
    [string]$LegacyMsi,
    [switch]$NoSign,
    [switch]$NoLaunch,
    [int]$TimeoutMinutes = 90,
    [switch]$KeepOpen
)

function Get-DLSandboxProcess
{
    # A sandbox is running while its VM or session exists. WindowsSandboxServer.exe can linger
    # alone after a sandbox closed and does not block a new one.
    Get-Process -Name 'WindowsSandbox', 'WindowsSandboxClient', 'WindowsSandboxRemoteSession', 'vmmemWindowsSandbox' -ErrorAction SilentlyContinue
}

function Stop-DLSandbox
{
    # Closing the window does not free the single sandbox slot at once: stop the session
    # processes, then wait for the VM memory process to exit. Needs no elevation.
    Get-Process -Name 'WindowsSandboxRemoteSession', 'WindowsSandboxServer', 'WindowsSandboxClient', 'WindowsSandbox' -ErrorAction SilentlyContinue |
        Stop-Process -Force -ErrorAction SilentlyContinue
    for ($i = 0; $i -lt 36; $i++)
    {
        if (-not (Get-Process -Name 'vmmemWindowsSandbox' -ErrorAction SilentlyContinue)) { return $true }
        Start-Sleep -Seconds 5
    }
    Write-Warning 'The Windows Sandbox VM (vmmemWindowsSandbox) is still shutting down after 3 minutes.'
    return $false
}

$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..\..')).Path
$manifest = Join-Path $repo 'src\engine\DeadLoad\DeadLoad.psd1'
$version = [version](Test-ModuleManifest -Path $manifest).Version
$upgrade = '{0}.{1}.{2}' -f $version.Major, $version.Minor, ($version.Build + 1)
if (-not $Package) { $Package = Join-Path $repo ('out\deadload.{0}.nupkg' -f $version) }
if (-not $Setup) { $Setup = Join-Path $repo ('out\DeadLoad-{0}-Setup.exe' -f $version) }
foreach ($file in $Package, $Setup)
{
    if (-not (Test-Path -LiteralPath $file)) { throw ('{0} not found; run build\Build.ps1 first.' -f $file) }
}
if ($LegacyMsi -and -not (Test-Path -LiteralPath $LegacyMsi)) { throw ('Legacy MSI {0} not found.' -f $LegacyMsi) }
$chocolatey = Join-Path $env:ProgramData 'chocolatey\lib\chocolatey\chocolatey.nupkg'
if (-not (Test-Path -LiteralPath $chocolatey)) { throw ('{0} not found: Chocolatey must be installed on the host.' -f $chocolatey) }
$sandbox = Join-Path $env:SystemRoot 'System32\WindowsSandbox.exe'
if (-not $NoLaunch -and -not (Test-Path -LiteralPath $sandbox)) { throw 'Windows Sandbox is not enabled on this machine.' }
if (-not $NoLaunch -and @(Get-DLSandboxProcess).Count -gt 0) { throw 'A Windows Sandbox is already running; only one can run at a time. Close it first.' }

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$localRepo = $false
if (-not $repo.StartsWith('\\')) { $localRepo = ([IO.DriveInfo]::new([IO.Path]::GetPathRoot($repo)).DriveType -eq [IO.DriveType]::Fixed) }
if ($localRepo) { $run = Join-Path $repo ('out\sandbox\{0}' -f $stamp) }
else { $run = Join-Path $env:LOCALAPPDATA ('DeadLoad-dev\sandbox\{0}' -f $stamp) }
$in = Join-Path $run 'in'
$out = Join-Path $run 'out'
New-Item -ItemType Directory -Path $in, $out -Force | Out-Null
if ($LegacyMsi) { Copy-Item -LiteralPath $LegacyMsi -Destination (Join-Path $in 'get-freespace.msi') }

# Upgrade build: a copy of the working tree (what git tracks plus untracked files it does not
# ignore), version bumped in the two places Build.ps1 requires to match, built straight into
# the run folder. The build cache is shared so the pinned downloads are not fetched again.
$copy = Join-Path ([IO.Path]::GetTempPath()) ('deadload-upgrade-{0}' -f [guid]::NewGuid().ToString('N').Substring(0, 8))
$files = @(& git -C $repo ls-files --cached --others --exclude-standard)
if ($LASTEXITCODE -ne 0) { throw 'git ls-files failed.' }
$previousCache = $env:DEADLOAD_BUILD_CACHE
try
{
    foreach ($relative in $files)
    {
        $source = Join-Path $repo $relative
        if (-not [IO.File]::Exists($source)) { continue }
        $target = Join-Path $copy $relative
        [void][IO.Directory]::CreateDirectory((Split-Path -Path $target -Parent))
        [IO.File]::Copy($source, $target, $true)
    }
    $bumps = @(
        @{ Path = Join-Path $copy 'src\engine\DeadLoad\DeadLoad.psd1'; Pattern = "(ModuleVersion\s*=\s*')[^']+(')" }
        @{ Path = Join-Path $copy 'packaging\chocolatey\deadload.nuspec'; Pattern = '(<version>)[^<]+(</version>)' }
    )
    foreach ($bump in $bumps)
    {
        $text = [IO.File]::ReadAllText($bump.Path)
        $bumped = [regex]::Replace($text, $bump.Pattern, ('${1}' + $upgrade + '${2}'))
        if ($bumped -eq $text) { throw ('Version not found in {0}.' -f $bump.Path) }
        [IO.File]::WriteAllText($bump.Path, $bumped, (New-Object Text.UTF8Encoding($false)))
    }
    if (-not $env:DEADLOAD_BUILD_CACHE) { $env:DEADLOAD_BUILD_CACHE = Join-Path $repo 'build\cache' }
    $build = @{ OutputPath = (Join-Path $run 'build') }
    if ($NoSign) { $build['NoSign'] = $true; $build['AllowUnsignedDiagnostic'] = $true }
    $summary = & (Join-Path $copy 'build\Build.ps1') @build | Select-Object -Last 1
    if (-not $summary.Package) { throw 'The upgrade build made no package.' }
    if (-not $summary.Setup) { throw 'The upgrade build made no setup EXE.' }
    if (-not $summary.Diagnostic) { throw 'The upgrade build made no diagnostic EXE.' }
    Copy-Item -LiteralPath $summary.Package, $summary.Setup -Destination $in
    Copy-Item -LiteralPath $summary.Diagnostic -Destination (Join-Path $in 'DeadLoad-Diagnostic.exe')
    if ($NoSign)
    {
        # The same unsigned probe, compiled without -AllowUnsignedDiagnostic (ps2exe comes from
        # the build cache the build just used).
        $probe = Join-Path $run 'build\pack\tools\payload\tools\Measure-AutodeskFootprint.ps1'
        Import-Module (Join-Path $copy 'build\DeadLoadSetup.psm1') -Force
        Import-DLPs2exe -Lock (Get-DLSetupLock)
        [void](New-DLDiagnosticExe -Probe $probe -WorkPath (Join-Path $run 'build\diagnostic-strict') -OutputFile (Join-Path $in 'DeadLoad-Diagnostic-strict.exe') -Version $upgrade)
    }
}
finally
{
    $env:DEADLOAD_BUILD_CACHE = $previousCache
    # The product's own link-refusing tree delete, never a recursive Remove-Item.
    Import-Module (Join-Path $repo 'packaging\shared\DeadLoad.Install.psm1') -Force
    [void](Remove-DLProductTree -Path $copy -Confirm:$false)
}

Copy-Item -LiteralPath $Package -Destination $in
Copy-Item -LiteralPath $Setup -Destination (Join-Path $in ('DeadLoad-{0}-Setup.exe' -f $version))
Copy-Item -LiteralPath $chocolatey -Destination (Join-Path $in 'chocolatey.nupkg')
foreach ($name in 'Invoke-DeadLoadSandboxAcceptance.ps1', 'Invoke-DeadLoadSandboxStandardUser.ps1')
{
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination $in
}
# The documented detection script (docs/admin/DEPLOYMENT.md), as administrators run it.
Copy-Item -LiteralPath (Join-Path $repo 'packaging\detection\Test-DeadLoadInstalled.ps1') -Destination $in

$command = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\DeadLoadTest\in\Invoke-DeadLoadSandboxAcceptance.ps1 -InstallVersion {0} -UpgradeVersion {1}' -f $version, $upgrade
$wsb = @"
<Configuration>
  <MemoryInMB>4096</MemoryInMB>
  <MappedFolders>
    <MappedFolder><HostFolder>$in</HostFolder><SandboxFolder>C:\DeadLoadTest\in</SandboxFolder><ReadOnly>true</ReadOnly></MappedFolder>
    <MappedFolder><HostFolder>$out</HostFolder><SandboxFolder>C:\DeadLoadTest\out</SandboxFolder><ReadOnly>false</ReadOnly></MappedFolder>
  </MappedFolders>
  <LogonCommand><Command>$command</Command></LogonCommand>
</Configuration>
"@
$wsbPath = Join-Path $run 'DeadLoad.wsb'
[IO.File]::WriteAllText($wsbPath, $wsb, (New-Object Text.UTF8Encoding($false)))

Write-Host ('Install {0}, upgrade {1}; run folder {2}' -f $version, $upgrade, $run)
if ($NoLaunch)
{
    return [pscustomobject]@{ RunPath = $run; Results = $out; InstallVersion = [string]$version; UpgradeVersion = $upgrade; Wsb = $wsbPath }
}
Start-Process -FilePath $sandbox -ArgumentList ('"{0}"' -f $wsbPath)
$session = $false
for ($i = 0; $i -lt 36 -and -not $session; $i++)
{
    Start-Sleep -Seconds 5
    $session = [bool](Get-Process -Name 'WindowsSandboxRemoteSession', 'WindowsSandboxClient' -ErrorAction SilentlyContinue)
}
if (-not $session) { throw ('The sandbox did not start within 3 minutes of opening {0}. Nothing was closed.' -f $wsbPath) }

$done = Join-Path $out 'DONE'
$deadline = (Get-Date).AddMinutes($TimeoutMinutes)
while (-not (Test-Path -LiteralPath $done) -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 15 }
$finished = Test-Path -LiteralPath $done
if (-not $finished) { Write-Warning ('The run did not finish within {0} minutes. Partial results: {1}' -f $TimeoutMinutes, $out) }

$closed = $null
if ($KeepOpen) { Write-Host 'Sandbox left open (-KeepOpen); close its window when done (everything inside is discarded).' }
else { $closed = Stop-DLSandbox }

$summaryPath = Join-Path $out 'summary.txt'
$counts = $null
if (Test-Path -LiteralPath $summaryPath)
{
    $summary = @(Get-Content -LiteralPath $summaryPath)
    $summary | ForEach-Object { Write-Host $_ }
    if ($summary.Count -gt 0 -and $summary[0] -match '(\d+) checks, (\d+) passed, (\d+) failed') { $counts = $Matches }
}
[pscustomobject]@{
    RunPath = $run; Results = $out; Summary = $summaryPath; InstallVersion = [string]$version; UpgradeVersion = $upgrade; Wsb = $wsbPath
    Finished = $finished; Checks = $(if ($counts) { [int]$counts[1] } else { $null })
    Passed = $(if ($counts) { [int]$counts[2] } else { $null }); Failed = $(if ($counts) { [int]$counts[3] } else { $null })
    SandboxClosed = $closed
}
