#Requires -Version 5.1
# The winget manifest of the setup EXE (build/New-DeadLoadWingetManifest.ps1): every field that
# can drift is derived and checked here: the version from ModuleVersion, the installer URL and
# sha256 from the release asset, the switches from what the setup accepts, and the expected
# return codes from the exit codes the setup documents. Written to %TEMP% sandboxes only.

BeforeDiscovery {
    $script:HasWinget = [bool](Get-Command -Name winget -CommandType Application -ErrorAction SilentlyContinue)
}

BeforeAll {
    $script:RepoRoot = Split-Path -Path $PSScriptRoot -Parent
    $script:Generator = Join-Path $script:RepoRoot 'build\New-DeadLoadWingetManifest.ps1'
    $script:SetupWrapper = Join-Path $script:RepoRoot 'packaging\setup\DeadLoad-Setup.ps1'
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    Import-Module (Join-Path $script:RepoRoot 'packaging\shared\DeadLoad.Install.psm1') -Force
    $script:Version = [string](Get-DLManifestData -Path (Join-Path $script:RepoRoot 'src\engine\DeadLoad\DeadLoad.psd1')).ModuleVersion

    # The setup wrapper's argument check, defined from its syntax tree without running it.
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:SetupWrapper, [ref]$tokens, [ref]$errors)
    $function = $ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -eq 'ConvertTo-DLSetupArgumentList' }
    . ([scriptblock]::Create(($function.Extent.Text -replace '^function\s+', 'function script:')))
    $script:SetupHelp = $ast.GetHelpContent()

    function script:Read-DLTestManifest
    {
        # Top-level "Key: value" lines of one manifest file, plus the raw lines.
        param ([Parameter(Mandatory)] [string]$Path)
        $lines = [System.IO.File]::ReadAllLines($Path)
        $values = @{}
        foreach ($line in $lines) { if ($line -match '^([A-Za-z]+): (.+)$') { $values[$Matches[1]] = $Matches[2] } }
        return [pscustomobject]@{ Values = $values; Lines = $lines; Text = [System.IO.File]::ReadAllText($Path) }
    }
}

Describe 'winget manifest' {

    BeforeAll {
        $script:Sandbox = New-DLSandbox
        $script:Setup = Join-Path $script:Sandbox.Root ('DeadLoad-{0}-Setup.exe' -f $script:Version)
        New-DLTestFile -Path $script:Setup -Bytes 2048 | Out-Null
        $script:Out = Join-Path $script:Sandbox.Root 'manifest'
        $script:Files = @(& $script:Generator -InstallerPath $script:Setup -OutputPath $script:Out)
        $script:VersionFile = Read-DLTestManifest -Path (Join-Path $script:Out 'DeadLoad.DeadLoad.yaml')
        $script:Installer = Read-DLTestManifest -Path (Join-Path $script:Out 'DeadLoad.DeadLoad.installer.yaml')
        $script:Locale = Read-DLTestManifest -Path (Join-Path $script:Out 'DeadLoad.DeadLoad.locale.en-US.yaml')
    }
    AfterAll { Remove-DLSandbox -Sandbox $script:Sandbox }

    It 'writes the three files of a multi-file manifest and returns their paths' {
        @($script:Files | ForEach-Object { [System.IO.Path]::GetFileName($_) }) | Should -Be @('DeadLoad.DeadLoad.yaml', 'DeadLoad.DeadLoad.installer.yaml', 'DeadLoad.DeadLoad.locale.en-US.yaml')
    }

    It 'gives every file the identifier, ModuleVersion as the package version and one schema version' {
        foreach ($file in $script:VersionFile, $script:Installer, $script:Locale)
        {
            $file.Values['PackageIdentifier'] | Should -BeExactly 'DeadLoad.DeadLoad'
            $file.Values['PackageVersion'] | Should -BeExactly $script:Version
            $file.Values['ManifestVersion'] | Should -BeExactly '1.28.0'
            $file.Text | Should -Match ('winget-manifest\.[a-zA-Z]+\.1\.28\.0\.schema\.json')
        }
        $script:VersionFile.Values['ManifestType'] | Should -BeExactly 'version'
        $script:Installer.Values['ManifestType'] | Should -BeExactly 'installer'
        $script:Locale.Values['ManifestType'] | Should -BeExactly 'defaultLocale'
    }

    It 'points at the release asset of ModuleVersion with its sha256' {
        $script:Installer.Text | Should -Match ('(?m)^  InstallerUrl: https://github\.com/DailenG/DeadLoad/releases/download/v{0}/DeadLoad-{0}-Setup\.exe$' -f [regex]::Escape($script:Version))
        $script:Installer.Text | Should -Match ('(?m)^  InstallerSha256: {0}$' -f (Get-FileHash -LiteralPath $script:Setup -Algorithm SHA256).Hash)
    }

    It 'describes a machine-wide exe installer that needs elevation, as the setup EXE is' {
        $script:Installer.Values['InstallerType'] | Should -BeExactly 'exe'
        $script:Installer.Values['Scope'] | Should -BeExactly 'machine'
        $script:Installer.Values['ElevationRequirement'] | Should -BeExactly 'elevationRequired'
        $script:Installer.Text | Should -Match '(?m)^- Architecture: x64$'
        $script:Locale.Values['License'] | Should -BeExactly 'MIT'
    }

    It 'uses only switches the setup accepts: <Name> is <Expected>' -ForEach @(
        @{ Name = 'Silent'; Expected = '-DeployMode Silent' }
        @{ Name = 'SilentWithProgress'; Expected = '-DeployMode NonInteractive' }
        @{ Name = 'Interactive'; Expected = '-DeployMode Interactive' }
        @{ Name = 'Repair'; Expected = '-DeploymentType Repair' }
    ) {
        $line = @($script:Installer.Lines | Where-Object { $_ -match ('^  {0}: ' -f $Name) })
        $line.Count | Should -Be 1
        $value = ($line[0] -replace ('^  {0}: ' -f $Name), '').Trim("'")
        $value | Should -BeExactly $Expected
        $parts = $value -split ' '
        $splat = @{ $parts[0].TrimStart('-') = $parts[1] }
        (ConvertTo-DLSetupArgumentList @splat) -join ' ' | Should -BeExactly $Expected
    }

    It 'maps every non-zero exit code the setup documents, and no other, to a winget response' {
        $notes = $script:SetupHelp.Notes
        $notes | Should -Match 'Exit codes:'
        $documented = @([regex]::Matches(($notes -replace '\s+', ' '), '(?:Exit codes: |; )(\d+) ') | ForEach-Object { [int]$_.Groups[1].Value } | Where-Object { $_ -ne 0 } | Sort-Object)
        $documented.Count | Should -BeGreaterThan 3
        $manifest = @([regex]::Matches($script:Installer.Text, '(?m)^- InstallerReturnCode: (\d+)$') | ForEach-Object { [int]$_.Groups[1].Value } | Sort-Object)
        $manifest | Should -Be $documented
        @([regex]::Matches($script:Installer.Text, '(?m)^  ReturnResponse: [a-zA-Z]+$')).Count | Should -Be $documented.Count
    }

    It 'reads the sha256 from a release SHA256SUMS.txt for a given version' {
        $sums = Join-Path $script:Sandbox.Root 'SHA256SUMS.txt'
        $hash = 'ab' * 32
        [System.IO.File]::WriteAllText($sums, ("{0}  DeadLoad-0.2.0-Setup.exe`n{1}  deadload.0.2.0.nupkg`n" -f $hash, ('cd' * 32)))
        $out = Join-Path $script:Sandbox.Root 'from-sums'
        [void](& $script:Generator -Version '0.2.0' -Sha256Sums $sums -OutputPath $out)
        $installer = Read-DLTestManifest -Path (Join-Path $out 'DeadLoad.DeadLoad.installer.yaml')
        $installer.Values['PackageVersion'] | Should -BeExactly '0.2.0'
        $installer.Text | Should -Match ('(?m)^  InstallerSha256: {0}$' -f $hash.ToUpperInvariant())
        $installer.Text | Should -Match '(?m)^  InstallerUrl: https://github\.com/DailenG/DeadLoad/releases/download/v0\.2\.0/DeadLoad-0\.2\.0-Setup\.exe$'
        { & $script:Generator -Version '0.3.0' -Sha256Sums $sums -OutputPath $out } | Should -Throw '*DeadLoad-0.3.0-Setup.exe*'
    }

    It 'passes winget validate' -Skip:(-not $script:HasWinget) {
        $output = & winget validate --manifest $script:Out --disable-interactivity 2>&1 | Out-String
        $exit = $LASTEXITCODE
        # 0x8A150028 is "succeeded with warnings". A winget older than the manifest schema warns
        # only that the schema header URL is unknown to it (GitHub runner images lag behind);
        # every other warning still fails.
        $warnings = @($output -split "`r?`n" | Where-Object { $_ -match '^Manifest Warning:' })
        $schemaOnly = $warnings.Count -gt 0 -and @($warnings | Where-Object { $_ -notmatch 'schema header URL does not match the expected pattern' }).Count -eq 0
        ($exit -eq 0 -or ($exit -eq -1978335192 -and $schemaOnly)) | Should -BeTrue -Because ('exit {0}: {1}' -f $exit, $output)
    }
}
