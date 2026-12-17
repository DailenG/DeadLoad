<#
.SYNOPSIS
Creates a DeadLoad diagnostic zip for support, as the signed-in user, without installing anything.

.DESCRIPTION
DeadLoad-Diagnostic-<version>.exe (ARCHITECTURE D41): build/Build.ps1 puts the signed
Measure-AutodeskFootprint.ps1 into this script as base64, with its sha256, and compiles the script
with ps2exe into a console x64 EXE with an asInvoker manifest (no elevation prompt). The setup and
the Chocolatey package install the same EXE as <InstallDir>\tools\DeadLoad-Diagnostic.exe, which
the Start menu entry "DeadLoad diagnostic" starts. At run time it:
  1. gives itself and its Windows PowerShell child the machine's module path: started from a
     PowerShell 7 shell it would inherit PowerShell 7's module folders, and Windows PowerShell
     cannot load PowerShell 7's security module (Get-AuthenticodeSignature lives there);
  2. creates a new folder in the user's own temporary folder (%TEMP%, which only that user and
     administrators can write to; it runs as the user, never as SYSTEM), writes the probe into it
     and reopens it read-only with write and delete sharing denied, so the file cannot change
     between the checks and the run;
  3. checks the probe: its sha256 must equal the one recorded at build time, this EXE's
     Authenticode signature must be Valid, and the probe's must be Valid with the same signer
     subject. Anything else is refused (exit 2) and the probe never runs. An unsigned EXE is
     refused too, unless it was built with build/Build.ps1 -AllowUnsignedDiagnostic (development
     builds only; never with -Release), which says so on every run;
  4. runs Measure-AutodeskFootprint.ps1 -Diagnostic with Windows PowerShell, in this console, with
     the user's own rights: read-only, no network, share-safe (docs/MEASUREMENTS.md);
  5. says where the zip is and what to do with it; when it owns its console (double-clicked, or
     started from the Start menu) it also opens the folder with the zip selected and waits for
     Enter, so the window does not vanish before the user has read it;
  6. deletes its folder (the probe file, then the empty folder; nothing else is ever in it).

.PARAMETER Destination
Folder for the zip. Default: the user's Desktop, or the Downloads folder when there is no Desktop.
A redirected standard input is read to its end by the ps2exe host before this script starts.

.NOTES
Exit codes: 0 the zip was written; 1 the diagnostic failed; 2 the probe was refused (checksum or
signature); 87 an argument was not understood or the destination does not exist; 69001 the probe
could not be written to the temporary folder.
#>
param
(
    [string]$Destination
)

$probeBase64 = '__DEADLOAD_DIAGNOSTIC_PROBE__'
$probeSha256 = '__DEADLOAD_DIAGNOSTIC_SHA256__'
# '1' only in a development build made with -AllowUnsignedDiagnostic.
$allowUnsigned = '__DEADLOAD_DIAGNOSTIC_ALLOW_UNSIGNED__'

$script:DLFeedbackUrl = 'https://github.com/DailenG/DeadLoad/issues/new?template=autocad-feedback.yml'
$script:DLReleasesUrl = 'https://github.com/DailenG/DeadLoad/releases'

function Test-DLDiagnosticSignature
{
    # Whether the probe may run: $null when it may, otherwise the reason it may not. Only
    # Status and SignerCertificate.Subject are read, so the decision is testable without a
    # certificate. A Valid EXE always requires a Valid probe from the same signer subject (the
    # build signs both with one identity; the certificates themselves rotate daily). An unsigned
    # EXE is accepted only by a development build, and even then a probe whose signature is
    # broken (HashMismatch and the like) is refused.
    param
    (
        [Parameter(Mandatory)] [object]$Exe,
        [Parameter(Mandatory)] [object]$Probe,
        [bool]$AllowUnsigned
    )

    $exeStatus = [string]$Exe.Status
    $probeStatus = [string]$Probe.Status
    if ($exeStatus -eq 'Valid')
    {
        if ($probeStatus -ne 'Valid') { return ('the diagnostic script inside it has no valid signature ({0})' -f $probeStatus) }
        $exeSubject = [string]$Exe.SignerCertificate.Subject
        $probeSubject = [string]$Probe.SignerCertificate.Subject
        if (-not [string]::Equals($exeSubject, $probeSubject, [System.StringComparison]::Ordinal))
        {
            return ('the diagnostic script inside it is signed by "{0}", not by "{1}" like this program' -f $probeSubject, $exeSubject)
        }
        return $null
    }
    if ($AllowUnsigned -and $exeStatus -eq 'NotSigned')
    {
        if ($probeStatus -eq 'Valid' -or $probeStatus -eq 'NotSigned') { return $null }
        return ('the diagnostic script inside it has a broken signature ({0})' -f $probeStatus)
    }
    return ('this program has no valid signature ({0})' -f $exeStatus)
}

function Get-DLDiagnosticSha256
{
    # The sha256 of an open stream, read from its start.
    param ([Parameter(Mandatory)] [System.IO.Stream]$Stream)

    $Stream.Position = 0
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return (([System.BitConverter]::ToString($sha.ComputeHash($Stream))) -replace '-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}

function Resolve-DLDiagnosticDestination
{
    # The folder the zip goes to, as a full path that is safe to quote on a command line (a
    # trailing backslash would escape the closing quote). A given folder must exist; otherwise
    # the Desktop, then Downloads, then the profile folder itself.
    param ([string]$Destination, [string]$Desktop, [string]$UserProfile)

    if ($Destination)
    {
        $full = [System.IO.Path]::GetFullPath($Destination)
        if (-not [System.IO.Directory]::Exists($full)) { throw (New-Object System.ArgumentException ('The folder {0} does not exist.' -f $full)) }
    }
    else
    {
        $candidates = @($Desktop)
        if ($UserProfile) { $candidates += @((Join-Path $UserProfile 'Downloads'), $UserProfile) }
        $full = $candidates | Where-Object { $_ -and [System.IO.Directory]::Exists($_) } | Select-Object -First 1
        if (-not $full) { throw 'Found no Desktop, Downloads or profile folder to save the zip in. Use -Destination <folder>.' }
        $full = [System.IO.Path]::GetFullPath($full)
    }
    if ($full.EndsWith('\')) { $full += '.' }
    return $full
}

function Get-DLDiagnosticZips
{
    # The diagnostic zips in a folder, by name; the probe names each one by date and time.
    param ([Parameter(Mandatory)] [string]$Path)
    return @([System.IO.Directory]::GetFiles($Path, 'DeadLoad-diagnostic-*.zip') | ForEach-Object { [System.IO.Path]::GetFileName($_) })
}

function New-DLDiagnosticFolder
{
    # A new folder under Root, refused if the name exists or the result is a reparse point. Root
    # is the user's own %TEMP%: nobody but the user and administrators can write there.
    param ([Parameter(Mandatory)] [string]$Root)

    $path = Join-Path $Root ('DeadLoad-Diagnostic-{0}' -f [guid]::NewGuid().ToString('N'))
    if ([System.IO.Directory]::Exists($path) -or [System.IO.File]::Exists($path)) { throw ('{0} already exists.' -f $path) }
    $folder = [System.IO.Directory]::CreateDirectory($path)
    if (($folder.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { throw ('{0} is a reparse point.' -f $path) }
    return $folder.FullName
}

function Remove-DLDiagnosticFolder
{
    # The folder holds only the probe this program wrote: delete that file by full path, then
    # the folder when it is empty. Nothing is enumerated or followed.
    param ([Parameter(Mandatory)] [string]$Path, [Parameter(Mandatory)] [string]$File)

    try
    {
        if ([System.IO.File]::Exists($File)) { [System.IO.File]::Delete($File) }
        if ([System.IO.Directory]::Exists($Path)) { [System.IO.Directory]::Delete($Path, $false) }
    }
    catch { Write-Host ('Could not remove {0}: {1}' -f $Path, $_.Exception.Message) }
}

function Get-DLDiagnosticModulePath
{
    # The module path a powershell.exe started from Explorer gets (see step 1 in the help).
    param ([string]$MachineValue = [System.Environment]::GetEnvironmentVariable('PSModulePath', 'Machine'))

    if ([string]::IsNullOrWhiteSpace($MachineValue))
    {
        return ((Join-Path $env:ProgramFiles 'WindowsPowerShell\Modules') + ';' + (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\Modules'))
    }
    return $MachineValue
}

function Test-DLDiagnosticOwnsConsole
{
    # True when this process is alone in a console it was given (double-click, Start menu): only
    # then is there a person to wait for. A shell, a script or redirected output gets no pause.
    try
    {
        if ([System.Console]::IsInputRedirected -or [System.Console]::IsOutputRedirected) { return $false }
        Add-Type -Namespace DeadLoadDiagnostic -Name Native -MemberDefinition '[DllImport("kernel32.dll")] public static extern uint GetConsoleProcessList(uint[] list, uint count);'
        # System.UInt32[], not uint[]: Windows PowerShell 5.1 has no uint type accelerator.
        return ([int][DeadLoadDiagnostic.Native]::GetConsoleProcessList((New-Object 'System.UInt32[]' 8), 8) -eq 1)
    }
    catch { return $false }
}

function Invoke-DLDiagnosticMain
{
    # Every input is a parameter so the tests can run the whole sequence with a stand-in probe.
    param
    (
        [string]$Destination,
        [object[]]$Unbound = @(),
        [Parameter(Mandatory)] [string]$ProbeBase64,
        [Parameter(Mandatory)] [string]$ProbeSha256,
        [bool]$AllowUnsigned,
        [Parameter(Mandatory)] [string]$SelfPath,
        [string]$TempRoot = [System.IO.Path]::GetTempPath(),
        [string]$Desktop = [System.Environment]::GetFolderPath('Desktop'),
        [string]$UserProfile = $env:USERPROFILE,
        [string]$PowerShell = (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe')
    )

    if ($Unbound.Count -gt 0)
    {
        Write-Host ('Unknown argument: {0}. Accepted: -Destination <folder>.' -f ($Unbound -join ' '))
        return 87
    }
    try { $target = Resolve-DLDiagnosticDestination -Destination $Destination -Desktop $Desktop -UserProfile $UserProfile }
    catch [System.ArgumentException]
    {
        Write-Host $_.Exception.Message
        return 87
    }
    catch
    {
        Write-Host $_.Exception.Message
        return 1
    }

    $folder = $null
    $probe = $null
    try
    {
        try
        {
            $folder = New-DLDiagnosticFolder -Root $TempRoot
            $probe = Join-Path $folder 'Measure-AutodeskFootprint.ps1'
            [System.IO.File]::WriteAllBytes($probe, [System.Convert]::FromBase64String($ProbeBase64))
        }
        catch
        {
            Write-Host ('Cannot write the diagnostic script to {0}: {1}' -f $TempRoot, $_.Exception.Message)
            return 69001
        }

        # Held until the run ends: read sharing only, so the file checked is the file run.
        $lock = [System.IO.File]::Open($probe, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
        try
        {
            $refusal = $null
            $exeSignature = $null
            $actual = Get-DLDiagnosticSha256 -Stream $lock
            if ($actual -ne $ProbeSha256.ToLowerInvariant()) { $refusal = 'the diagnostic script inside it has changed (checksum mismatch)' }
            else
            {
                $exeSignature = Get-AuthenticodeSignature -LiteralPath $SelfPath
                $refusal = Test-DLDiagnosticSignature -Exe $exeSignature -Probe (Get-AuthenticodeSignature -LiteralPath $probe) -AllowUnsigned $AllowUnsigned
            }
            if ($refusal)
            {
                Write-Host ('Refused: {0}. Nothing was run. Download DeadLoad-Diagnostic again from {1} and run that copy.' -f $refusal, $script:DLReleasesUrl)
                return 2
            }
            if ([string]$exeSignature.Status -ne 'Valid')
            {
                Write-Host 'DEVELOPMENT BUILD: unsigned, signature check off (-AllowUnsignedDiagnostic). Not for distribution.'
            }

            Write-Host 'Measuring how much disk space Autodesk Revit, AutoCAD and Civil 3D use for you. This takes'
            Write-Host 'about two minutes. Nothing is changed or deleted, and nothing is sent anywhere.'
            $before = Get-DLDiagnosticZips -Path $target
            $arguments = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $probe), '-Diagnostic', '-Destination', ('"{0}"' -f $target))
            # In this console, so the user sees the probe's progress. Not Start-Process -Wait: it
            # also waits for any descendant. Reading Handle keeps ExitCode available after the wait.
            $process = Start-Process -FilePath $PowerShell -ArgumentList $arguments -WorkingDirectory $folder -NoNewWindow -PassThru
            $null = $process.Handle
            $process.WaitForExit()
            $code = $process.ExitCode
            $new = @(Get-DLDiagnosticZips -Path $target | Where-Object { $before -notcontains $_ })
            if ($code -ne 0 -or $new.Count -ne 1)
            {
                Write-Host ('The diagnostic did not finish (exit code {0}). Nothing was changed on this computer.' -f $code)
                return 1
            }
            $zip = Join-Path $target $new[0]
            Write-Host ''
            Write-Host ('Saved: {0}' -f $zip)
            Write-Host 'It holds no names: README.txt inside lists exactly what it contains.'
            Write-Host ('Attach it to the "AutoCAD / Civil 3D feedback" form at {0}' -f $script:DLFeedbackUrl)
            Write-Host 'or email it to whoever set up DeadLoad for you.'
            return [pscustomobject]@{ ExitCode = 0; Zip = $zip }
        }
        finally { $lock.Dispose() }
    }
    finally
    {
        if ($folder) { Remove-DLDiagnosticFolder -Path $folder -File $probe }
    }
}

# Before anything can load a module (Get-AuthenticodeSignature autoloads one); the probe's
# Windows PowerShell inherits it.
[System.Environment]::SetEnvironmentVariable('PSModulePath', (Get-DLDiagnosticModulePath), 'Process')
$ownsConsole = Test-DLDiagnosticOwnsConsole
$exitCode = 1
$zip = $null
try
{
    $selfPath = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    $info = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($selfPath)
    Write-Host ('DeadLoad diagnostic {0}.{1}.{2}' -f $info.ProductMajorPart, $info.ProductMinorPart, $info.ProductBuildPart)
    $result = Invoke-DLDiagnosticMain -Destination $Destination -Unbound @($args) -ProbeBase64 $probeBase64 -ProbeSha256 $probeSha256 -AllowUnsigned ($allowUnsigned -eq '1') -SelfPath $selfPath | Select-Object -Last 1
    if ($result -is [int]) { $exitCode = $result }
    else
    {
        $exitCode = $result.ExitCode
        $zip = $result.Zip
    }
}
catch { Write-Host ('The diagnostic failed: {0}' -f $_.Exception.Message) }
if ($ownsConsole)
{
    # Shows the user the file to send; explorer.exe returns at once.
    if ($zip) { Start-Process -FilePath (Join-Path $env:SystemRoot 'explorer.exe') -ArgumentList ('/select,"{0}"' -f $zip) }
    [void](Read-Host 'Press Enter to close this window')
}
exit $exitCode
