<#
    .SYNOPSIS
        Runs Pester 5+ in the current host. Called by Invoke-Tests.ps1 once per host.

    .DESCRIPTION
        Loads exactly Pester 5.7.1 (the version CI installs) when it is present, so a newer or
        preinstalled Pester can never decide the result; otherwise the highest Pester 5.x or
        later, with a warning.

        When the environment variable DEADLOAD_TEST_RESULTS names a folder, the results are
        also written there as NUnit XML, one file per host (pester-ps<major>.<minor>.xml), for
        CI to upload.
#>
[CmdletBinding()]
param
(
    [Parameter(Mandatory)] [string]$Path,
    [string]$TestName
)

$ErrorActionPreference = 'Stop'
$pinned = [version]'5.7.1'
$available = @(Get-Module -ListAvailable -Name Pester | Where-Object { $_.Version -ge [version]'5.0' } | Sort-Object -Property Version -Descending)
$pester = $available | Where-Object { $_.Version -eq $pinned } | Select-Object -First 1
if (-not $pester)
{
    $pester = $available | Select-Object -First 1
    if (-not $pester) { throw 'Pester 5 or later is required.' }
    Write-Warning ('Pester {0} is not installed; using Pester {1}.' -f $pinned, $pester.Version)
}
Import-Module $pester.Path -Force

$configuration = New-PesterConfiguration
$configuration.Run.Path = @($Path -split ';')
$configuration.Run.PassThru = $true
$configuration.Output.Verbosity = 'Normal'
if ($TestName) { $configuration.Filter.FullName = @('*' + $TestName + '*') }
if ($env:DEADLOAD_TEST_RESULTS)
{
    [void][System.IO.Directory]::CreateDirectory($env:DEADLOAD_TEST_RESULTS)
    $configuration.TestResult.Enabled = $true
    $configuration.TestResult.OutputFormat = 'NUnitXml'
    $configuration.TestResult.OutputPath = Join-Path $env:DEADLOAD_TEST_RESULTS ('pester-ps{0}.{1}.xml' -f $PSVersionTable.PSVersion.Major, $PSVersionTable.PSVersion.Minor)
}

$result = Invoke-Pester -Configuration $configuration
'PowerShell {0}, Pester {1}: {2} passed, {3} failed, {4} skipped' -f $PSVersionTable.PSVersion, $pester.Version, $result.PassedCount, $result.FailedCount, $result.SkippedCount
if ($result.FailedCount -gt 0 -or $result.Result -ne 'Passed') { exit 1 }
exit 0
