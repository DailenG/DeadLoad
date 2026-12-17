#Requires -Version 5.1
# The diagnostic EXE (D41): the wrapper's signer check, its refusal of a changed or unsigned
# probe before anything runs, the run itself with a stand-in probe as the user, and the build's
# embedding of the probe. The compiled EXE is proven by Build.ps1 and tests\Sandbox.

BeforeAll {
    $script:RepoRoot = Split-Path -Path $PSScriptRoot -Parent
    $script:Wrapper = Join-Path $script:RepoRoot 'packaging\diagnostic\DeadLoad-Diagnostic.ps1'
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    Import-Module (Join-Path $script:RepoRoot 'build\DeadLoadSetup.psm1') -Force

    # The wrapper is compiled into the EXE, not imported: its functions are defined here from
    # its syntax tree, without running its main body.
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:Wrapper, [ref]$tokens, [ref]$errors)
    foreach ($function in $ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] })
    {
        . ([scriptblock]::Create(($function.Extent.Text -replace '^function\s+', 'function script:')))
    }

    function script:New-DLTestSignature
    {
        param ([string]$Status, [string]$Subject)
        $certificate = $null
        if ($Subject) { $certificate = [pscustomobject]@{ Subject = $Subject } }
        return [pscustomobject]@{ Status = $Status; SignerCertificate = $certificate }
    }

    function script:Get-DLTestSha256
    {
        param ([byte[]]$Bytes)
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try { return (([System.BitConverter]::ToString($sha.ComputeHash($Bytes))) -replace '-', '').ToLowerInvariant() }
        finally { $sha.Dispose() }
    }
}

Describe 'Diagnostic EXE: signer check' {

    It 'decides <Expected> for EXE <Exe>, probe <Probe>, development build <Allow>' -ForEach @(
        @{ Exe = 'Valid'; ExeSubject = 'CN=DeadLoad Test'; Probe = 'Valid'; ProbeSubject = 'CN=DeadLoad Test'; Allow = $false; Expected = 'run' }
        @{ Exe = 'Valid'; ExeSubject = 'CN=DeadLoad Test'; Probe = 'Valid'; ProbeSubject = 'CN=Someone Else'; Allow = $false; Expected = 'refuse' }
        @{ Exe = 'Valid'; ExeSubject = 'CN=DeadLoad Test'; Probe = 'NotSigned'; ProbeSubject = ''; Allow = $false; Expected = 'refuse' }
        @{ Exe = 'Valid'; ExeSubject = 'CN=DeadLoad Test'; Probe = 'HashMismatch'; ProbeSubject = 'CN=DeadLoad Test'; Allow = $false; Expected = 'refuse' }
        @{ Exe = 'Valid'; ExeSubject = 'CN=DeadLoad Test'; Probe = 'NotSigned'; ProbeSubject = ''; Allow = $true; Expected = 'refuse' }
        @{ Exe = 'NotSigned'; ExeSubject = ''; Probe = 'NotSigned'; ProbeSubject = ''; Allow = $false; Expected = 'refuse' }
        @{ Exe = 'NotSigned'; ExeSubject = ''; Probe = 'Valid'; ProbeSubject = 'CN=DeadLoad Test'; Allow = $false; Expected = 'refuse' }
        @{ Exe = 'HashMismatch'; ExeSubject = 'CN=DeadLoad Test'; Probe = 'Valid'; ProbeSubject = 'CN=DeadLoad Test'; Allow = $true; Expected = 'refuse' }
        @{ Exe = 'NotSigned'; ExeSubject = ''; Probe = 'NotSigned'; ProbeSubject = ''; Allow = $true; Expected = 'run' }
        @{ Exe = 'NotSigned'; ExeSubject = ''; Probe = 'HashMismatch'; ProbeSubject = 'CN=DeadLoad Test'; Allow = $true; Expected = 'refuse' }
    ) {
        $reason = Test-DLDiagnosticSignature -Exe (New-DLTestSignature -Status $Exe -Subject $ExeSubject) -Probe (New-DLTestSignature -Status $Probe -Subject $ProbeSubject) -AllowUnsigned $Allow
        if ($Expected -eq 'run') { $reason | Should -BeNullOrEmpty }
        else { $reason | Should -Not -BeNullOrEmpty }
    }
}

Describe 'Diagnostic EXE: the run' {

    BeforeEach {
        $script:Sandbox = New-DLSandbox
        $script:Temp = Join-Path $script:Sandbox.Root 'Temp'
        $script:Desktop = Join-Path $script:Sandbox.Root 'Desktop'
        $script:Marker = Join-Path $script:Sandbox.Root 'probe-ran.txt'
        [void][System.IO.Directory]::CreateDirectory($script:Temp)
        [void][System.IO.Directory]::CreateDirectory($script:Desktop)
        # A stand-in probe: records that it ran and writes a zip where the real one would.
        $text = @(
            'param ([switch]$Diagnostic, [string]$Destination)'
            ('[System.IO.File]::WriteAllText(''{0}'', ''ran'')' -f $script:Marker)
            '$zip = Join-Path $Destination ''DeadLoad-diagnostic-20261217-120000.zip'''
            '[System.IO.File]::WriteAllText($zip, ''zip'')'
            '$zip'
        ) -join "`r`n"
        $script:ProbeBytes = [System.Text.Encoding]::ASCII.GetBytes($text)
        $script:Arguments = @{
            ProbeBase64 = [System.Convert]::ToBase64String($script:ProbeBytes)
            ProbeSha256 = Get-DLTestSha256 -Bytes $script:ProbeBytes
            TempRoot    = $script:Temp
            Desktop     = $script:Desktop
            UserProfile = $script:Sandbox.Root
        }
        # An unsigned stand-in for the EXE itself: a script, which Authenticode reads as
        # NotSigned (random bytes would read as UnknownError, a different refusal).
        $script:UnsignedExe = Join-Path $script:Sandbox.Root 'DeadLoad-Diagnostic.ps1'
        [System.IO.File]::WriteAllText($script:UnsignedExe, "# unsigned`r`n")
    }
    AfterEach { Remove-DLSandbox -Sandbox $script:Sandbox }

    It 'refuses an unsigned build before running anything, and cleans up' {
        (Get-AuthenticodeSignature -LiteralPath $script:UnsignedExe).Status | Should -Be 'NotSigned'
        $result = Invoke-DLDiagnosticMain @script:Arguments -SelfPath $script:UnsignedExe -AllowUnsigned $false 6>$null
        $result | Should -Be 2
        Test-Path -LiteralPath $script:Marker | Should -BeFalse
        @([System.IO.Directory]::GetFileSystemEntries($script:Temp)).Count | Should -Be 0
        @([System.IO.Directory]::GetFiles($script:Desktop)).Count | Should -Be 0
    }

    It 'refuses a probe that changed after the build (checksum), even in a development build' {
        $script:Arguments.ProbeSha256 = Get-DLTestSha256 -Bytes ([System.Text.Encoding]::ASCII.GetBytes('the probe as built'))
        $result = Invoke-DLDiagnosticMain @script:Arguments -SelfPath $script:UnsignedExe -AllowUnsigned $true 6>$null
        $result | Should -Be 2
        Test-Path -LiteralPath $script:Marker | Should -BeFalse
        @([System.IO.Directory]::GetFileSystemEntries($script:Temp)).Count | Should -Be 0
    }

    It 'refuses an unsigned probe beside a signed EXE, even in a development build' {
        # Windows PowerShell is signed (catalog), so it stands in for a signed EXE here.
        $signed = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        (Get-AuthenticodeSignature -LiteralPath $signed).Status | Should -Be 'Valid'
        $result = Invoke-DLDiagnosticMain @script:Arguments -SelfPath $signed -AllowUnsigned $true 6>$null
        $result | Should -Be 2
        Test-Path -LiteralPath $script:Marker | Should -BeFalse
    }

    It 'runs the probe as the user in a development build: zip on the Desktop, temporary folder gone' {
        $result = Invoke-DLDiagnosticMain @script:Arguments -SelfPath $script:UnsignedExe -AllowUnsigned $true 6>$null
        $result.ExitCode | Should -Be 0
        $result.Zip | Should -Be (Join-Path $script:Desktop 'DeadLoad-diagnostic-20261217-120000.zip')
        Test-Path -LiteralPath $result.Zip | Should -BeTrue
        Test-Path -LiteralPath $script:Marker | Should -BeTrue
        @([System.IO.Directory]::GetFileSystemEntries($script:Temp)).Count | Should -Be 0
    }

    It 'uses Downloads when there is no Desktop, and a given destination over both' {
        $downloads = Join-Path $script:Sandbox.Root 'Downloads'
        [void][System.IO.Directory]::CreateDirectory($downloads)
        Resolve-DLDiagnosticDestination -Desktop (Join-Path $script:Sandbox.Root 'NoDesktop') -UserProfile $script:Sandbox.Root | Should -Be $downloads
        Resolve-DLDiagnosticDestination -Destination $script:Temp -Desktop $script:Desktop -UserProfile $script:Sandbox.Root | Should -Be $script:Temp
    }

    It 'never ends a destination with a backslash that would escape the closing quote' {
        $root = [System.IO.Path]::GetPathRoot($script:Temp)
        Resolve-DLDiagnosticDestination -Destination $root | Should -Be ($root + '.')
    }

    It 'exits 87 for an unknown argument or a destination that does not exist, before writing anything' {
        Invoke-DLDiagnosticMain @script:Arguments -SelfPath $script:UnsignedExe -Unbound @('-Bogus') 6>$null | Should -Be 87
        Invoke-DLDiagnosticMain @script:Arguments -SelfPath $script:UnsignedExe -Destination (Join-Path $script:Sandbox.Root 'Missing') 6>$null | Should -Be 87
        @([System.IO.Directory]::GetFileSystemEntries($script:Temp)).Count | Should -Be 0
    }
}

Describe 'Diagnostic EXE: build' {

    BeforeEach { $script:Sandbox = New-DLSandbox }
    AfterEach { Remove-DLSandbox -Sandbox $script:Sandbox }

    It 'embeds the probe byte for byte with its sha256, and allows unsigned only when asked' {
        $probe = Join-Path $script:RepoRoot 'tools\Measure-AutodeskFootprint.ps1'
        $bytes = [System.IO.File]::ReadAllBytes($probe)
        foreach ($allow in $false, $true)
        {
            $text = New-DLDiagnosticScript -Probe $probe -AllowUnsigned $allow
            $tokens = $null
            $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$errors)
            @($errors).Count | Should -Be 0
            $values = @{}
            foreach ($assignment in $ast.FindAll({ $args[0] -is [System.Management.Automation.Language.AssignmentStatementAst] }, $false))
            {
                $name = $assignment.Left.Extent.Text
                if (@('$probeBase64', '$probeSha256', '$allowUnsigned') -contains $name) { $values[$name] = $assignment.Right.Expression.Value }
            }
            [System.Convert]::ToBase64String($bytes) | Should -BeExactly $values['$probeBase64']
            $values['$probeSha256'] | Should -BeExactly (Get-DLTestSha256 -Bytes $bytes)
            $values['$allowUnsigned'] | Should -BeExactly $(if ($allow) { '1' } else { '0' })
        }
    }

    It 'refuses a wrapper that lost a placeholder' {
        $wrapper = Join-Path $script:Sandbox.Root 'wrapper.ps1'
        [System.IO.File]::WriteAllText($wrapper, ([System.IO.File]::ReadAllText($script:Wrapper)).Replace("'__DEADLOAD_DIAGNOSTIC_SHA256__'", "''"))
        { New-DLDiagnosticScript -Probe $script:Wrapper -Wrapper $wrapper } | Should -Throw '*__DEADLOAD_DIAGNOSTIC_SHA256__*'
    }
}
