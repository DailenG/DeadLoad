#Requires -Version 5.1
# D31 single version source: ModuleVersion in src\engine\DeadLoad\DeadLoad.psd1 is the only
# hand-edited product version. Every other declared version is derived from it or must equal it;
# the probe keeps its own SemVer.

BeforeAll {
    $script:RepoRoot = Split-Path -Path $PSScriptRoot -Parent

    function Import-TestDataFile
    {
        param ([string]$Path)
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
        $ast.Find({ param($node) $node -is [System.Management.Automation.Language.HashtableAst] }, $false).SafeGetValue()
    }

    $script:ModuleVersionText = [string](Import-TestDataFile -Path (Join-Path $script:RepoRoot 'src\engine\DeadLoad\DeadLoad.psd1')).ModuleVersion
    $script:ModuleVersion = [version]$script:ModuleVersionText
    $script:MajorMinor = '{0}.{1}' -f $script:ModuleVersion.Major, $script:ModuleVersion.Minor

    [xml]$script:Admx = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'policy\DeadLoad.admx'))
    [xml]$script:Adml = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'policy\en-US\DeadLoad.adml'))
    $script:Ns = New-Object System.Xml.XmlNamespaceManager $script:Admx.NameTable
    $script:Ns.AddNamespace('p', 'http://schemas.microsoft.com/GroupPolicy/2006/07/PolicyDefinitions')
}

Describe 'Product version' {

    It 'ModuleVersion is plain SemVer Major.Minor.Patch (no prerelease suffix)' {
        $script:ModuleVersionText | Should -Match '^\d+\.\d+\.\d+$'
    }

    It 'the Chocolatey nuspec version equals ModuleVersion' {
        [xml]$nuspec = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'packaging\chocolatey\deadload.nuspec'))
        [string]$nuspec.package.metadata.version | Should -Be $script:ModuleVersionText
    }

    It 'the tray project hard-codes no product version (Build.ps1 stamps it)' {
        [xml]$project = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src\tray\DeadLoadTray.csproj'))
        foreach ($name in 'Version', 'VersionPrefix', 'AssemblyVersion', 'FileVersion', 'InformationalVersion')
        {
            $values = @($project.Project.PropertyGroup | ForEach-Object { $_.$name } | Where-Object { $_ })
            foreach ($value in $values) { [string]$value | Should -Be '0.0.0' -Because ('{0} is a development default only' -f $name) }
        }
        [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'build\Build.ps1')) | Should -Match ([regex]::Escape("'-p:Version={0}' -f `$version"))
    }

    It 'the ADMX and ADML revision and minRequiredRevision are Major.Minor of ModuleVersion' {
        $script:Admx.policyDefinitions.revision | Should -Be $script:MajorMinor
        $script:Admx.policyDefinitions.resources.minRequiredRevision | Should -Be $script:MajorMinor
        $script:Adml.policyDefinitionResources.revision | Should -Be $script:MajorMinor
    }

    It 'every policy is supported from a DeadLoad version no newer than ModuleVersion' {
        $defined = @{}
        foreach ($definition in $script:Admx.SelectNodes('//p:supportedOn/p:definitions/p:definition', $script:Ns)) { $defined[$definition.GetAttribute('name')] = $true }
        $defined.Count | Should -BeGreaterThan 0
        foreach ($policy in $script:Admx.SelectNodes('//p:policies/p:policy', $script:Ns))
        {
            $ref = $policy.SelectSingleNode('p:supportedOn', $script:Ns).GetAttribute('ref')
            $ref | Should -Match '^deadload:SUPPORTED_DEADLOAD_\d+_\d+$' -Because $policy.GetAttribute('name')
            $name = $ref.Substring('deadload:'.Length)
            $defined.ContainsKey($name) | Should -BeTrue -Because $ref
            $parts = $name.Split('_')
            ([version]('{0}.{1}' -f $parts[2], $parts[3])) | Should -BeLessOrEqual ([version]$script:MajorMinor) -Because $policy.GetAttribute('name')
        }
    }

    It 'the website catalog documents the same product version' {
        $json = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'site\data\settings.json')) | ConvertFrom-Json
        $json.productVersion | Should -Be $script:MajorMinor
    }

    It 'the probe keeps its own SemVer, separate from the product version' {
        $probe = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'tools\Measure-AutodeskFootprint.ps1'))
        $match = [regex]::Match($probe, "(?m)^\`$script:ProbeVersion = '([^']+)'")
        $match.Success | Should -BeTrue
        $match.Groups[1].Value | Should -Match '^\d+\.\d+\.\d+$'
    }
}
