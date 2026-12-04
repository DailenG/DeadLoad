#Requires -Version 5.1
<#
    .SYNOPSIS
        Read-only inventory of the disk footprint of Autodesk Revit, AutoCAD, Civil 3D and
        shared Autodesk components on one workstation.

    .DESCRIPTION
        Produces the measurements DeadLoad's built-in categories are designed against:
        which folders exist per product year, how big they are, how old their contents are,
        which file types they hold, which products are installed, which Autodesk processes
        run under which profile, the Revit.ini journal and cache settings, and the AutoCAD
        MOVEBAK folder (AcetMoveBak) of every release and product with a summary of the .bak
        files directly in it.

        Strictly read-only and offline. It enumerates folders and reads registry values and
        Revit.ini files; it never writes, deletes, moves, loads a registry hive, opens a file
        for writing or touches the network (a MOVEBAK folder on a UNC path or a network drive
        is reported, not read). The only writes are the optional -OutFile and the -Diagnostic
        zip.

        Safety while enumerating:
        - Reparse points (junctions, symbolic links, cloud placeholders) are counted and
          never traversed, so a planted junction cannot redirect the walk.
        - Desktop Connector workspaces (DC, ACCDocs, BIM 360) and other user data folders
          are reported by existence only and never traversed.
        - Each root has a time budget; a truncated root says so.

        Run elevated or as SYSTEM to see every profile. Run as a normal user to see only
        your own profile; other profiles then show access errors.

        Paths in the output are tokenized ({UserProfile}, {LocalAppData}, {AppData},
        {Temp}, {ProgramData}, {WindowsTemp}, {SystemDrive}) and profiles are reported by
        alias (P1, P2, ...). %USERPROFILE%, %LOCALAPPDATA%, %APPDATA% and %TEMP% in a
        registry value expand against the profile that owns the value, not the account
        running the probe. Raw output still contains the computer name, profile SIDs and
        journal file names; keep it out of source control (measurements/raw/ is ignored).
        -ShareSafe removes those as well.

    .PARAMETER MaxDepth
        How many folder levels below each root get their own row in the tree summaries.
        Deeper content is still counted in its ancestors.

    .PARAMETER MinRowBytes
        Rows below depth 1 smaller than this are folded into their ancestors (counted, not
        listed). Installed content libraries hold thousands of small folders; listing them
        all makes the output too large for RMM consoles that keep about 100 KB of output.

    .PARAMETER RootTimeBudgetSeconds
        Maximum time spent walking any single root before it is marked truncated
        (default 120, or 30 with -Diagnostic).

    .PARAMETER TotalTimeBudgetSeconds
        Maximum time for the whole run. Each root gets at most an equal share of the time
        left (and never more than RootTimeBudgetSeconds), so a slow profile cannot starve the
        roots measured after it. The default (240) fits RMM script runners with a 300 second
        limit; -Diagnostic defaults to 90.

    .PARAMETER OutFile
        Also write the JSON to this path. Without it, JSON goes to the output stream only
        (with -Diagnostic, the zip path does).

    .PARAMETER CurrentUserOnly
        Measure only the profile of the account running the probe (plus the machine-wide
        locations), reading its settings from HKEY_CURRENT_USER.

    .PARAMETER ShareSafe
        Output that can be shared outside the organization: no computer, domain or user
        name, no SID, and no file names. Folder names that are not standard Autodesk or
        Windows structure (projects, hubs, models, other people) become {h:xxxxxxxx}, an
        HMAC with a key made up for this run: the same name gets the same code within one
        output, and the code cannot be turned back into the name or matched across runs.
        Unusual file extensions become (other); journal file name shapes keep only the
        standard parts.

    .PARAMETER Diagnostic
        For end users: implies -CurrentUserOnly and -ShareSafe, shortens the time budget,
        and writes DeadLoad-diagnostic-<yyyyMMdd-HHmmss>.zip (footprint.json and a
        README.txt describing what is inside and what was removed) to -Destination. The
        output stream carries only the zip path. Runs as a normal user; no admin needed.

    .PARAMETER Destination
        Folder for the -Diagnostic zip (default: the user's Desktop).

    .EXAMPLE
        powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Measure-AutodeskFootprint.ps1 -OutFile C:\Windows\Temp\dl-probe.json

        Run from an elevated prompt or an RMM SYSTEM context; collect the JSON afterwards.

    .EXAMPLE
        powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Measure-AutodeskFootprint.ps1 -Diagnostic

        Run as the user from the folder holding the script; the zip lands on the Desktop.

    .NOTES
        Part of DeadLoad (docs/MEASUREMENTS.md describes how results are recorded).
        Windows PowerShell 5.1 and PowerShell 7. 7-bit ASCII only.
        Test seam (tests/Diagnostic.Tests.ps1), honored only with -CurrentUserOnly or
        -Diagnostic: DEADLOAD_TEST_PROBEPROFILE replaces the profile folder and
        DEADLOAD_TEST_PROBEHIVE (a registry provider path) replaces HKEY_CURRENT_USER.
#>
[CmdletBinding()]
[OutputType([string])]
param
(
    [ValidateRange(1, 6)]
    [int]$MaxDepth = 3,

    [ValidateRange(0, 1099511627776)]
    [int64]$MinRowBytes = 1MB,

    [ValidateRange(5, 3600)]
    [int]$RootTimeBudgetSeconds = 120,

    [ValidateRange(30, 36000)]
    [int]$TotalTimeBudgetSeconds = 240,

    [string]$OutFile,

    [switch]$CurrentUserOnly,

    [switch]$ShareSafe,

    [switch]$Diagnostic,

    # Folder for the -Diagnostic zip; the Desktop default is resolved in the body.
    [string]$Destination
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:ProbeVersion = '1.2.0'

if ($Diagnostic)
{
    $CurrentUserOnly = [switch]$true
    $ShareSafe = [switch]$true
    # A user waits at a console: a shorter run that still reaches every root.
    if (-not $PSBoundParameters.ContainsKey('TotalTimeBudgetSeconds')) { $TotalTimeBudgetSeconds = 90 }
    if (-not $PSBoundParameters.ContainsKey('RootTimeBudgetSeconds')) { $RootTimeBudgetSeconds = 30 }
    if (-not $Destination) { $Destination = [Environment]::GetFolderPath('Desktop') }
    # Fail before measuring rather than after a minute and a half.
    if (-not $Destination -or -not [System.IO.Directory]::Exists($Destination)) { throw ('Destination folder not found: {0}' -f $Destination) }
}
$script:ShareSafe = [bool]$ShareSafe

$script:Now = [datetime]::UtcNow
$script:Deadline = $script:Now.AddSeconds($TotalTimeBudgetSeconds)
# Set once the number of roots is known; each walk takes a fair share of the time left.
$script:RootsRemaining = 1

# Share-safe names: a random key per run, so a hidden name cannot be confirmed by hashing a
# guess, and the same name maps to the same code within one output.
$script:HiddenNames = @{}
$script:Hmac = $null
# Path tokens the probe writes; only these count as a token in share-safe output, so a folder
# literally named {Something} is still hidden.
$script:TokenPattern = '^(\{(?:UserProfile|LocalAppData|AppData|Temp|ProgramData|WindowsTemp|SystemDrive|SystemRoot|ProgramFiles|ProgramFilesX86|UNC)\})$'
if ($script:ShareSafe)
{
    $hashKey = New-Object byte[] 32
    $random = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $random.GetBytes($hashKey) } finally { $random.Dispose() }
    $script:Hmac = New-Object System.Security.Cryptography.HMACSHA256 -ArgumentList (, $hashKey)
}

# Words that make up standard Autodesk and Windows folder names (observed in the field
# measurements). A folder name made only of these, numbers and versions is structure and is
# kept; any other name is hidden in share-safe output.
$script:SafeWords = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
foreach ($word in @(
        'autodesk', 'adsk', 'revit', 'autocad', 'acad', 'rvt', 'c3d', 'civil', '3d', 'navisworks', 'manage', 'simulate',
        'freedom', 'realdwg', 'dwg', 'trueview', 'fabrication', 'cadmep', 'estmep', 'camduct', 'robot', 'structural',
        'structure', 'analysis', 'extension', 'extensions', 'integration', 'inventor', 'server', 'advance', 'steel',
        'connections', 'architecture', 'mep', 'mechanical', 'electrical', 'plant', 'map', 'raster', 'lt', 'desktop',
        'connector', 'desktopconnector', 'app', 'apps', 'application', 'applications', 'genuine', 'service', 'services',
        'identity', 'manager', 'licensing', 'license', 'agent', 'component', 'components', 'single', 'sign', 'on',
        'shared', 'common', 'data', 'content', 'contents', 'for', 'and', 'english', 'us', 'uk', 'imperial', 'metric',
        'update', 'updates', 'hotfix', 'securityfix', 'security', 'cer', 'windows', 'win', 'bit', 'geospatial',
        'coordinate', 'systems', 'user', 'samples', 'sample', 'web', 'mobile', 'save', 'to', 'bundle', 'bim', '360',
        'interoperability', 'tools', 'tool', 'issues', 'addon', 'db', 'link', 'access', 'installer', 'installers',
        'uninstallers', 'install', 'collaboration', 'cache', 'cloud', 'models', 'dynamo', 'core', 'worksharing',
        'monitor', 'library', 'libraries', 'material', 'materials', 'express', 'help', 'offline', 'family', 'families',
        'templates', 'template', 'support', 'plot', 'styles', 'plotters', 'fonts', 'settings', 'logs', 'log', 'temp',
        'tmp', 'journals', 'journal', 'backups', 'backup', 'bak', 'movebak', 'archive', 'sdk', 'adp', 'adpsdk', 'odis',
        'adodis', 'program', 'files', 'programdata', 'appdata', 'local', 'locallow', 'roaming', 'users', 'public',
        'default', 'documents', 'downloads', 'microsoft', 'packages', 'package', 'plugins', 'plug', 'ins', 'addins',
        'applicationplugins', 'applicationaddins', 'profiles', 'graphics', 'graphicscache', 'assets', 'bin', 'gallery',
        'metadata', 'configuration', 'diagnostics', 'macros', 'colorbooks', 'startup', 'reports', 'crashdumps',
        'crashpad', 'recovery', 'autosave', 'savefiles', 'ifc', 'exporter', 'cobie', 'accelerator', 'revitaccelerator',
        'revitworker', 'analytics', 'webview2', 'ebwebview', 'webbrowsercontrol', 'cefcache', 'paccache',
        'collaborationcache', 'userdatacache', 'browsercache', 'interprocess', 'remotedata', 'webservices',
        'adskappmanager', 'acngen', 'acd', 'activityinsights', 'addinprocessids', 'adix', 'adlm', 'admigrator',
        'adsklicensingagent', 'adsklicensingservice', 'adsso', 'aecgd', 'cadmanagerctrlutility', 'cdx', 'clm',
        'diagoutputdir', 'egm', 'etransmit', 'idsdk', 'im', 'iht', 'licensinganalyticsclient', 'mc3', 'revitservertool',
        'rex', 'wd2', 'wi', 'workflowsettings', 'dc', 'accdocs', 'onedrive', 'rx', 'revitapplication',
        'adskidentitymanager', 'adskaccess', 'sendminidmp', 'ini', 'enu', 'deu', 'fra', 'ita', 'esp', 'jpn', 'kor',
        'chs', 'cht', 'ptb', 'rus', 'plk', 'csy', 'hun', 'ptg', 'nld', 'sve', 'dan', 'nor', 'fin', 'trk',
        'get', 'freespace'
    ))
{
    [void]$script:SafeWords.Add($word)
}

# File extensions kept as they are in share-safe output; others become (other) because a
# dotted file name can put a name where the extension is expected.
$script:SafeExtensions = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
foreach ($extension in @(
        '(none)', '.txt', '.log', '.dmp', '.tmp', '.bak', '.dwg', '.dwl', '.dwl2', '.dwt', '.dws', '.dxf', '.rvt', '.rfa',
        '.rte', '.rft', '.rws', '.ini', '.xml', '.json', '.html', '.htm', '.css', '.js', '.zip', '.cab', '.msi', '.msp',
        '.exe', '.dll', '.sys', '.dat', '.db', '.sqlite', '.sqlite3', '.ldb', '.mdb', '.pb', '.png', '.jpg', '.jpeg',
        '.gif', '.bmp', '.svg', '.ico', '.pdf', '.csv', '.err', '.etl', '.evtx', '.lock', '.cache', '.bin', '.pak',
        '.config', '.manifest', '.cat', '.ps1', '.psm1', '.psd1', '.bat', '.cmd', '.vbs', '.lnk', '.url', '.nwc',
        '.nwd', '.nwf', '.ifc', '.sat', '.cfg', '.pgp', '.pc3', '.pmp', '.ctb', '.stb', '.lin', '.pat', '.shx', '.ttf',
        '.otf', '.mnr', '.cuix', '.arx', '.crx', '.dbx', '.lsp', '.fas', '.vlx', '.idx', '.gz', '.tar', '.woff', '.woff2',
        '.map', '.yml', '.yaml', '.nupkg', '.msix', '.appx', '.mui', '.tlb', '.pdb', '.chm', '.lic', '.data', '.info',
        '.old', '.new', '.partial', '.abbrev', '.acdsgccache', '.adsklib', '.sv$', '.ac$', '.dll_', '.blob', '.ldf',
        '.mdf', '.resources', '.pri', '.xaml', '.dwfx', '.dwf', '.rcp', '.rcs', '.nwcache'
    ))
{
    [void]$script:SafeExtensions.Add($extension)
}

# Process names (without .exe) whose owners matter for the per-profile process guard.
$script:ProcessPatterns = @(
    'Revit*', 'RevitWorker*', 'RevitAccelerator*', 'acad*', 'AcEventSync*', 'AcQMod*',
    'DesktopConnector*', 'Roamer*', 'Navisworks*', 'dwgviewr*', 'AdskAccess*', 'AdskLicensing*',
    'AdSSO*', 'AdODIS*', 'senddmp*', 'AdskIdentityManager*'
)

# File name patterns counted separately in temp folders and Autodesk trees.
$script:TempPatterns = @(
    '*.sv$', '*.ac$', '*.dwl', '*.dwl2', '*.bak', '*.err', '*.dmp', '*.log', '*.tmp',
    '*adsk*', '*autodesk*', '*revit*', '*acad*', '*odis*', '*cer*', '*.rvt', '*.rfa', '*.dwg'
)

#region Helpers

function ConvertTo-ProbeToken
{
    <#
        .SYNOPSIS
            Replaces known path prefixes with tokens so output carries no profile names.
    #>
    param
    (
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Path,

        # Ordered list of @(prefix, token); longest prefixes first.
        [object[]]$Map
    )

    if ([string]::IsNullOrEmpty($Path)) { return $Path }

    $tokenized = $Path
    foreach ($pair in $Map)
    {
        $prefix = [string]$pair[0]
        if ($prefix -and $Path.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase))
        {
            $tokenized = ([string]$pair[1]) + $Path.Substring($prefix.Length)
            break
        }
    }

    # Every path and setting value the probe emits passes here, so share-safe output holds
    # its guarantee however deep in a tree a name sits.
    if ($script:ShareSafe) { return ConvertTo-ProbeSafeValue -Value $tokenized }
    return $tokenized
}

function Get-ProbeHiddenName
{
    # Same name (any case, as Windows compares) gives the same code within one run.
    param ([Parameter(Mandatory)] [string]$Name)

    $key = $Name.ToUpperInvariant()
    if (-not $script:HiddenNames.ContainsKey($key))
    {
        $digest = $script:Hmac.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($key))
        $script:HiddenNames[$key] = '{h:' + ([System.BitConverter]::ToString($digest, 0, 4) -replace '-', '').ToLowerInvariant() + '}'
    }
    return $script:HiddenNames[$key]
}

function Test-ProbeStructuralName
{
    # True for standard Autodesk and Windows folder names: tokens, %VARIABLES%, culture names,
    # and names made only of known words, numbers and versions ("Autodesk Revit 2024.1 Update",
    # "C3D 2025", "R25.0", "enu").
    param ([AllowEmptyString()] [string]$Name)

    if ($Name -match $script:TokenPattern -or $Name -match '^\{h:[0-9a-f]{8}\}$') { return $true }
    if ($Name -match '^%[A-Za-z0-9_()]+%$') { return $true }
    if ($Name -cmatch '^[a-z]{2}-[A-Z]{2}$') { return $true }

    foreach ($token in ($Name -split '[\s._\-()+,]+'))
    {
        if (-not $token) { continue }
        if ($token -match '^(v?\d+|\d+bit|r\d+|x64|x86|win64|win32)$') { continue }
        if ($script:SafeWords.Contains($token)) { continue }
        return $false
    }
    return $true
}

function ConvertTo-ProbeSafeName
{
    param ([AllowEmptyString()] [AllowNull()] [string]$Name)

    if ([string]::IsNullOrEmpty($Name)) { return $Name }
    if (Test-ProbeStructuralName -Name $Name) { return $Name }
    return Get-ProbeHiddenName -Name $Name
}

function ConvertTo-ProbeSafePath
{
    # Keeps the root (token, drive letter) and structural segments; every other segment is
    # hidden. A UNC server and share are hidden together.
    param ([Parameter(Mandatory)] [string]$Path)

    $prefix = ''
    $rest = $Path
    if ($Path -match ($script:TokenPattern.TrimEnd('$') + '(.*)$'))
    {
        $prefix = $Matches[1]
        $rest = $Matches[2]
    }
    elseif ($Path -match '^(?:\\\\|//)([^\\/]+)[\\/]?([^\\/]*)(.*)$')
    {
        $prefix = '{UNC}\' + (Get-ProbeHiddenName -Name ('{0}\{1}' -f $Matches[1], $Matches[2]))
        $rest = $Matches[3]
    }
    elseif ($Path -match '^([A-Za-z]:)(.*)$')
    {
        $prefix = $Matches[1]
        $rest = $Matches[2]
    }

    $builder = New-Object System.Text.StringBuilder $prefix
    foreach ($part in [regex]::Split($rest, '([\\/])'))
    {
        if ($part -eq '\' -or $part -eq '/' -or $part -eq '') { [void]$builder.Append($part); continue }
        [void]$builder.Append((ConvertTo-ProbeSafeName -Name $part))
    }
    return $builder.ToString()
}

function ConvertTo-ProbeSafeValue
{
    # Paths by segment; plain numbers and switches as they are; any other text is hidden.
    param ([AllowEmptyString()] [AllowNull()] [string]$Value)

    if ([string]::IsNullOrEmpty($Value)) { return $Value }
    if ($Value -match '[\\/]' -or $Value -match '^[A-Za-z]:') { return ConvertTo-ProbeSafePath -Path $Value }
    if ($Value -match '^\s*(-?\d+([.,]\d+)*|true|false|yes|no|on|off)\s*$') { return $Value }
    return ConvertTo-ProbeSafeName -Name $Value
}

function ConvertTo-ProbeSafeExtension
{
    param ([string]$Extension)

    if (-not $script:ShareSafe) { return $Extension }
    if ($script:SafeExtensions.Contains($Extension)) { return $Extension }
    # Numbered and marker extensions (.001, .sv$, .tmp1) carry no name.
    if ($Extension -match '^\.(\d+|[a-z]{0,4}\d+|[a-z0-9]*[$~#][a-z0-9]*)$') { return $Extension }
    return '(other)'
}

function ConvertTo-ProbeSafeShape
{
    <#
        .SYNOPSIS
            Journal folder name shapes (digits already collapsed to N) with every run of
            non-standard parts hidden as one code: "<model>_N-N-N.rvt" keeps "_N-N-N.rvt".
    #>
    param ([string]$Shape)

    if (-not $script:ShareSafe) { return $Shape }

    $builder = New-Object System.Text.StringBuilder
    $pending = ''
    $pendingDelimiter = ''
    foreach ($part in [regex]::Split($Shape, '([._\- ]+)'))
    {
        if ($part -eq '') { continue }
        if ($part -match '^[._\- ]+$')
        {
            if ($pending) { $pendingDelimiter += $part } else { [void]$builder.Append($part) }
            continue
        }

        $stem = $part -creplace 'N$', ''
        $standard = ($part -ceq 'N') -or ($stem -and $script:SafeWords.Contains($stem)) -or $script:SafeExtensions.Contains('.' + $part) -or
            (@('worker', 'dump', 'copy', 'txt', 'dmp', 'abbrev', 'slog') -contains $stem)
        if ($standard)
        {
            if ($pending)
            {
                [void]$builder.Append((Get-ProbeHiddenName -Name $pending)).Append($pendingDelimiter)
                $pending = ''
                $pendingDelimiter = ''
            }
            [void]$builder.Append($part)
        }
        elseif ($pending)
        {
            $pending += $pendingDelimiter + $part
            $pendingDelimiter = ''
        }
        else { $pending = $part }
    }
    if ($pending) { [void]$builder.Append((Get-ProbeHiddenName -Name $pending)).Append($pendingDelimiter) }
    return $builder.ToString()
}

function Get-ProbeMachineMap
{
    $systemTemp = Join-Path $env:SystemRoot 'Temp'
    return @(
        , @($systemTemp, '{WindowsTemp}')
        , @($env:ProgramData, '{ProgramData}')
        , @(${env:ProgramFiles(x86)}, '{ProgramFilesX86}')
        , @($env:ProgramFiles, '{ProgramFiles}')
        , @($env:SystemRoot, '{SystemRoot}')
        , @($env:SystemDrive, '{SystemDrive}')
    )
}

function Get-ProbeProfileMap
{
    param ([string]$ProfilePath)

    return @(
        , @((Join-Path $ProfilePath 'AppData\Local\Temp'), '{Temp}')
        , @((Join-Path $ProfilePath 'AppData\Local'), '{LocalAppData}')
        , @((Join-Path $ProfilePath 'AppData\Roaming'), '{AppData}')
        , @($ProfilePath, '{UserProfile}')
    ) + (Get-ProbeMachineMap)
}

function Get-ProbeAgeBucket
{
    # Buckets match the retention windows under discussion (1, 7, 30, 90 days).
    param ([datetime]$StampUtc)

    $days = ($script:Now - $StampUtc).TotalDays
    if ($days -lt 1) { return 'Under1d' }
    if ($days -lt 7) { return 'From1to7d' }
    if ($days -lt 30) { return 'From7to30d' }
    if ($days -lt 90) { return 'From30to90d' }
    return 'Over90d'
}

function Format-ProbeTime
{
    # ISO 8601 text: Windows PowerShell 5.1 would otherwise serialize dates as \/Date(ms)\/.
    param ([AllowNull()] [object]$Value)

    if ($null -eq $Value) { return $null }
    return ([datetime]$Value).ToUniversalTime().ToString('o')
}

function New-ProbeStat
{
    return @{
        Files          = [int64]0
        Bytes          = [int64]0
        Directories    = [int64]0
        ReparsePoints  = [int64]0
        Errors         = [int64]0
        Truncated      = $false
        OldestWrite    = $null
        NewestWrite    = $null
        NewestAccess   = $null
        Extensions     = @{}
        AgeBytes       = @{ Under1d = [int64]0; From1to7d = [int64]0; From7to30d = [int64]0; From30to90d = [int64]0; Over90d = [int64]0 }
        PatternCounts  = @{}
    }
}

function Add-ProbeFile
{
    <#
        .SYNOPSIS
            Adds one file to every summary row that contains it (its ancestors down to the
            row depth). Per-file values are computed once.
    #>
    param ([object[]]$Stats, [System.IO.FileInfo]$File, [string[]]$Patterns)

    $length = [int64]$File.Length
    $write = $File.LastWriteTimeUtc
    $create = $File.CreationTimeUtc
    $access = $File.LastAccessTimeUtc

    # Age by the newer of write and create: a copied-in old file is new to this machine.
    $stamp = $write
    if ($create -gt $stamp) { $stamp = $create }
    $bucket = Get-ProbeAgeBucket -StampUtc $stamp

    $extension = $File.Extension.ToLowerInvariant()
    if (-not $extension) { $extension = '(none)' }

    $matchedPatterns = @(foreach ($pattern in $Patterns) { if ($File.Name -like $pattern) { $pattern } })

    foreach ($stat in $Stats)
    {
        $stat.Files++
        $stat.Bytes += $length

        if ($null -eq $stat.OldestWrite -or $write -lt $stat.OldestWrite) { $stat.OldestWrite = $write }
        if ($null -eq $stat.NewestWrite -or $write -gt $stat.NewestWrite) { $stat.NewestWrite = $write }
        if ($null -eq $stat.NewestAccess -or $access -gt $stat.NewestAccess) { $stat.NewestAccess = $access }

        $stat.AgeBytes[$bucket] += $length

        if (-not $stat.Extensions.ContainsKey($extension)) { $stat.Extensions[$extension] = @([int64]0, [int64]0) }
        $stat.Extensions[$extension][0]++
        $stat.Extensions[$extension][1] += $length

        foreach ($pattern in $matchedPatterns)
        {
            if (-not $stat.PatternCounts.ContainsKey($pattern)) { $stat.PatternCounts[$pattern] = @([int64]0, [int64]0) }
            $stat.PatternCounts[$pattern][0]++
            $stat.PatternCounts[$pattern][1] += $length
        }
    }
}

function ConvertTo-ProbeRecord
{
    param ([hashtable]$Stat, [string]$Path, [int]$Depth)

    $top = @(
        $Stat.Extensions.GetEnumerator() |
            Sort-Object -Property { $_.Value[1] } -Descending |
            Select-Object -First 6 |
            ForEach-Object { '{0}:{1}:{2}' -f (ConvertTo-ProbeSafeExtension -Extension $_.Key), $_.Value[0], $_.Value[1] }
    )

    $patterns = [ordered]@{}
    foreach ($key in @($Stat.PatternCounts.Keys | Sort-Object))
    {
        $patterns[$key] = '{0}:{1}' -f $Stat.PatternCounts[$key][0], $Stat.PatternCounts[$key][1]
    }

    return [pscustomobject][ordered]@{
        Path           = $Path
        Depth          = $Depth
        Files          = $Stat.Files
        Bytes          = $Stat.Bytes
        MB             = [math]::Round($Stat.Bytes / 1MB, 1)
        Directories    = $Stat.Directories
        ReparsePoints  = $Stat.ReparsePoints
        Errors         = $Stat.Errors
        Truncated      = $Stat.Truncated
        OldestWriteUtc = Format-ProbeTime $Stat.OldestWrite
        NewestWriteUtc = Format-ProbeTime $Stat.NewestWrite
        NewestAccessUtc = Format-ProbeTime $Stat.NewestAccess
        AgeBytes       = [pscustomobject]$Stat.AgeBytes
        TopExtensions  = $top
        Patterns       = [pscustomobject]$patterns
    }
}

function Invoke-ProbeWalk
{
    <#
        .SYNOPSIS
            Walks a tree with an explicit stack (no recursion, so deep temp trees cannot
            hit the PowerShell call depth limit) and fills one stat per folder at or above
            RowDepth. Each folder carries the list of stats it contributes to.
    #>
    param
    (
        [System.IO.DirectoryInfo]$Root,
        [int]$RowDepth,
        [datetime]$DeadlineUtc,
        [string[]]$Patterns
    )

    $rows = New-Object 'System.Collections.Generic.List[object]'
    $stack = New-Object 'System.Collections.Generic.Stack[object]'
    $stack.Push(@($Root, 0, @()))
    $truncated = $false

    while ($stack.Count -gt 0)
    {
        $frame = $stack.Pop()
        $directory = [System.IO.DirectoryInfo]$frame[0]
        $depth = [int]$frame[1]
        $stats = [object[]]$frame[2]

        if ($depth -le $RowDepth)
        {
            $own = New-ProbeStat
            $rows.Add(@($directory.FullName, $depth, $own))
            $stats = $stats + @(, $own)
        }

        foreach ($stat in $stats) { $stat.Directories++ }

        if ([datetime]::UtcNow -gt $DeadlineUtc)
        {
            $truncated = $true
            break
        }

        $children = $null
        try
        {
            $children = $directory.GetFileSystemInfos()
        }
        catch
        {
            foreach ($stat in $stats) { $stat.Errors++ }
            continue
        }

        foreach ($child in $children)
        {
            # Never follow a junction, symlink or cloud placeholder: count it and move on.
            if (($child.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
            {
                foreach ($stat in $stats) { $stat.ReparsePoints++ }
                continue
            }

            if ($child -is [System.IO.DirectoryInfo])
            {
                $stack.Push(@($child, ($depth + 1), $stats))
            }
            else
            {
                Add-ProbeFile -Stats $stats -File $child -Patterns $Patterns
            }
        }
    }

    # A deadline leaves part of the tree uncounted; every row may be short, so flag all.
    if ($truncated -or $stack.Count -gt 0)
    {
        foreach ($row in $rows) { $row[2].Truncated = $true }
    }

    # Comma keeps the list whole; a single row would otherwise unroll into its fields.
    return , $rows
}

function Measure-ProbeTree
{
    <#
        .SYNOPSIS
            Summarizes a folder tree: one row per folder down to RowDepth, totals in the
            first row (depth 0). Returns $null when the root is absent.
    #>
    param
    (
        [string]$Path,
        [int]$RowDepth,
        [object[]]$Map,
        [string[]]$Patterns = @()
    )

    # Every planned root consumes its slot, present or not, so later shares stay fair.
    $share = ([math]::Max(0.0, ($script:Deadline - [datetime]::UtcNow).TotalSeconds)) / [math]::Max(1, $script:RootsRemaining)
    $script:RootsRemaining = [math]::Max(1, $script:RootsRemaining - 1)

    if (-not $Path) { return $null }

    $root = New-Object System.IO.DirectoryInfo $Path
    if (-not $root.Exists) { return $null }

    $token = ConvertTo-ProbeToken -Path $root.FullName -Map $Map
    if (($root.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
    {
        return [pscustomobject]@{ Root = $token; IsReparsePoint = $true; BudgetSeconds = 0; ElapsedSeconds = 0; Rows = @() }
    }

    $budget = [math]::Min([double]$RootTimeBudgetSeconds, $share)
    $started = [datetime]::UtcNow
    $walked = Invoke-ProbeWalk -Root $root -RowDepth $RowDepth -DeadlineUtc ($started.AddSeconds($budget)) -Patterns $Patterns
    $folded = 0
    $rows = @(
        foreach ($row in $walked)
        {
            if ($row[1] -gt 1 -and $row[2].Bytes -lt $MinRowBytes)
            {
                $folded++
                continue
            }
            ConvertTo-ProbeRecord -Stat $row[2] -Path (ConvertTo-ProbeToken -Path $row[0] -Map $Map) -Depth $row[1]
        }
    )

    return [pscustomobject]@{
        Root           = $token
        IsReparsePoint = $false
        BudgetSeconds  = [math]::Round($budget, 1)
        ElapsedSeconds = [math]::Round(([datetime]::UtcNow - $started).TotalSeconds, 1)
        FoldedRows     = $folded
        Rows           = @($rows | Sort-Object -Property Path)
    }
}

function Get-ProbeDirectoryState
{
    # Existence and reparse state only; used for folders that must never be traversed.
    param ([string]$Path, [object[]]$Map)

    $item = New-Object System.IO.DirectoryInfo $Path
    return [pscustomobject]@{
        Path           = ConvertTo-ProbeToken -Path $Path -Map $Map
        Exists         = $item.Exists
        IsReparsePoint = ($item.Exists -and (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0))
    }
}

#endregion

#region Collectors

function Get-ProbeMachine
{
    $lastAccessRaw = $null
    try
    {
        $lastAccessRaw = [int64](Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem' -Name 'NtfsDisableLastAccessUpdate').NtfsDisableLastAccessUpdate
    }
    catch
    {
        $lastAccessRaw = $null
    }

    $os = $null
    try { $os = Get-CimInstance -ClassName Win32_OperatingSystem } catch { $os = $null }

    $drive = New-Object System.IO.DriveInfo ($env:SystemDrive)
    $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object System.Security.Principal.WindowsPrincipal $identity

    $osCaption = $null
    $osBuild = $null
    if ($os)
    {
        $osCaption = $os.Caption
        $osBuild = $os.BuildNumber
    }

    return [pscustomobject][ordered]@{
        Computer                    = $(if ($script:ShareSafe) { $null } else { $env:COMPUTERNAME })
        OS                          = $osCaption
        OSBuild                     = $osBuild
        PowerShell                  = $PSVersionTable.PSVersion.ToString()
        # A 32-bit host on 64-bit Windows sees WOW6432Node and SysWOW64, not the real values.
        Process64Bit                = [Environment]::Is64BitProcess
        OS64Bit                     = [Environment]::Is64BitOperatingSystem
        RootTimeBudgetSeconds       = $RootTimeBudgetSeconds
        TotalTimeBudgetSeconds      = $TotalTimeBudgetSeconds
        MinRowBytes                 = $MinRowBytes
        RunAsSystem                 = $identity.IsSystem
        Elevated                    = $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
        NtfsDisableLastAccessUpdate = $lastAccessRaw
        LastAccessTracking          = ($null -eq $lastAccessRaw -or (($lastAccessRaw -band 1) -eq 0))
        SystemDrive                 = $env:SystemDrive
        SystemDriveSizeBytes        = $drive.TotalSize
        SystemDriveFreeBytes        = $drive.AvailableFreeSpace
    }
}

function Get-ProbeProfile
{
    # ProfileList rather than C:\Users\*: catches profiles stored elsewhere and skips the
    # service accounts that have no Autodesk data.
    $list = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList'
    $index = 0
    foreach ($key in @(Get-ChildItem -Path $list | Sort-Object -Property PSChildName))
    {
        $sid = $key.PSChildName
        if ($sid -notmatch '^S-1-(5-21|12-1)-') { continue }

        $path = $null
        try { $path = [Environment]::ExpandEnvironmentVariables((Get-ItemProperty -Path $key.PSPath -Name 'ProfileImagePath').ProfileImagePath) } catch { $path = $null }
        if (-not $path) { continue }

        $index++
        [pscustomobject]@{
            Alias  = 'P{0}' -f $index
            Sid    = $sid
            Path   = $path
            Exists = (Test-Path -LiteralPath $path -PathType Container)
            Loaded = (Test-Path -LiteralPath ('Registry::HKEY_USERS\{0}' -f $sid))
            # Read in place when loaded; a hive is never loaded.
            Hive   = 'Registry::HKEY_USERS\{0}' -f $sid
        }
    }
}

function Get-ProbeCurrentProfile
{
    # The account running the probe, read through HKEY_CURRENT_USER. The test seam swaps in
    # a sandbox profile folder and registry key.
    $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $path = [Environment]::GetFolderPath('UserProfile')
    $hive = 'Registry::HKEY_CURRENT_USER'
    if ($env:DEADLOAD_TEST_PROBEPROFILE) { $path = $env:DEADLOAD_TEST_PROBEPROFILE }
    if ($env:DEADLOAD_TEST_PROBEHIVE) { $hive = $env:DEADLOAD_TEST_PROBEHIVE }

    return [pscustomobject]@{
        Alias  = 'P1'
        Sid    = $identity.User.Value
        Path   = $path
        Exists = (Test-Path -LiteralPath $path -PathType Container)
        Loaded = $true
        Hive   = $hive
    }
}

function Get-ProbeInstalledProduct
{
    $roots = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
    )
    $map = Get-ProbeMachineMap

    foreach ($root in $roots)
    {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        foreach ($key in @(Get-ChildItem -Path $root))
        {
            $values = $null
            try { $values = Get-ItemProperty -Path $key.PSPath } catch { continue }
            # A key with no values yields nothing at all, not an empty object.
            if ($null -eq $values) { continue }

            $names = @($values.PSObject.Properties | ForEach-Object { $_.Name })
            $publisher = if ($names -contains 'Publisher') { [string]$values.Publisher } else { '' }
            $displayName = if ($names -contains 'DisplayName') { [string]$values.DisplayName } else { '' }
            if ($publisher -notlike 'Autodesk*' -and $displayName -notlike '*Autodesk*') { continue }

            [pscustomobject][ordered]@{
                DisplayName     = $displayName
                DisplayVersion  = if ($names -contains 'DisplayVersion') { [string]$values.DisplayVersion } else { $null }
                InstallDate     = if ($names -contains 'InstallDate') { [string]$values.InstallDate } else { $null }
                InstallLocation = if ($names -contains 'InstallLocation') { ConvertTo-ProbeToken -Path ([string]$values.InstallLocation) -Map $map } else { $null }
                InstallSource   = if ($names -contains 'InstallSource') { ConvertTo-ProbeToken -Path ([string]$values.InstallSource) -Map $map } else { $null }
                KeyName         = $key.PSChildName
                View            = if ($root -like '*WOW6432Node*') { 'x86' } else { 'x64' }
            }
        }
    }
}

function Get-ProbeAutoCadRelease
{
    # HKLM:\SOFTWARE\Autodesk\AutoCAD\R<n>\ACAD-<id>:<lcid> maps the R-number in user
    # folder names to a product and year without guessing.
    $root = 'HKLM:\SOFTWARE\Autodesk\AutoCAD'
    if (-not (Test-Path -LiteralPath $root)) { return }

    $map = Get-ProbeMachineMap
    foreach ($release in @(Get-ChildItem -Path $root))
    {
        foreach ($product in @(Get-ChildItem -Path $release.PSPath -ErrorAction SilentlyContinue))
        {
            $values = $null
            try { $values = Get-ItemProperty -Path $product.PSPath } catch { continue }
            if ($null -eq $values) { $names = @() }
            else { $names = @($values.PSObject.Properties | ForEach-Object { $_.Name }) }

            [pscustomobject][ordered]@{
                Release     = $release.PSChildName
                ProductKey  = $product.PSChildName
                ProductName = if ($names -contains 'ProductName') { [string]$values.ProductName } else { $null }
                Language    = if ($names -contains 'Language') { [string]$values.Language } else { $null }
                AcadLocation = if ($names -contains 'AcadLocation') { ConvertTo-ProbeToken -Path ([string]$values.AcadLocation) -Map $map } else { $null }
            }
        }
    }
}

function Get-ProbeProcess
{
    param ([object[]]$Profiles)

    $aliasBySid = @{}
    $mapBySid = @{}
    foreach ($userProfile in $Profiles)
    {
        $aliasBySid[$userProfile.Sid] = $userProfile.Alias
        $mapBySid[$userProfile.Sid] = Get-ProbeProfileMap -ProfilePath $userProfile.Path
    }
    $machineMap = Get-ProbeMachineMap

    $processes = @()
    try { $processes = @(Get-CimInstance -ClassName Win32_Process) } catch { return }

    foreach ($process in $processes)
    {
        $name = [System.IO.Path]::GetFileNameWithoutExtension([string]$process.Name)
        $matched = $false
        foreach ($pattern in $script:ProcessPatterns)
        {
            if ($name -like $pattern) { $matched = $true; break }
        }
        if (-not $matched -and [string]$process.ExecutablePath -notlike '*\Autodesk*') { continue }

        $ownerSid = $null
        try
        {
            $owner = Invoke-CimMethod -InputObject $process -MethodName GetOwnerSid
            $ownerSid = $owner.Sid
        }
        catch
        {
            $ownerSid = $null
        }

        $owner = 'unknown'
        $map = $machineMap
        if ($ownerSid -and $aliasBySid.ContainsKey($ownerSid))
        {
            $owner = $aliasBySid[$ownerSid]
            # An add-in or updater can run from the owner's profile; keep the user name out.
            $map = $mapBySid[$ownerSid]
        }
        elseif ($ownerSid)
        {
            $owner = $ownerSid
            # Share-safe: service accounts by name, any other account anonymous.
            if ($script:ShareSafe)
            {
                $owner = 'OtherUser'
                if ($ownerSid -eq 'S-1-5-18') { $owner = 'SYSTEM' }
                elseif ($ownerSid -eq 'S-1-5-19') { $owner = 'LocalService' }
                elseif ($ownerSid -eq 'S-1-5-20') { $owner = 'NetworkService' }
            }
        }

        [pscustomobject][ordered]@{
            Name           = [string]$process.Name
            ExecutablePath = ConvertTo-ProbeToken -Path ([string]$process.ExecutablePath) -Map $map
            Owner          = $owner
            SessionId      = $process.SessionId
        }
    }
}

function Get-ProbeRevitJournal
{
    <#
        .SYNOPSIS
            Classifies the top-level files of each Revit Journals folder so the journal
            category's include patterns are based on observed names, not assumptions.
    #>
    param ([string]$LocalAppData, [object[]]$Map)

    $revitRoot = Join-Path $LocalAppData 'Autodesk\Revit'
    if (-not (Test-Path -LiteralPath $revitRoot)) { return }

    foreach ($versionDir in @(Get-ChildItem -LiteralPath $revitRoot -Directory -Force -ErrorAction SilentlyContinue))
    {
        if (($versionDir.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }

        $journals = Join-Path $versionDir.FullName 'Journals'
        $dir = New-Object System.IO.DirectoryInfo $journals
        if (-not $dir.Exists) { continue }
        if (($dir.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
        {
            [pscustomobject]@{ Path = ConvertTo-ProbeToken -Path $journals -Map $Map; IsReparsePoint = $true }
            continue
        }

        $classes = [ordered]@{}
        $shapes = @{}
        $sizes = New-Object 'System.Collections.Generic.List[int64]'
        # Session numbers show pruning: a range far wider than the file count means
        # something (Revit's journal shelf or a cleanup tool) removed journals.
        $numberMin = $null
        $numberMax = $null
        $journalAges = [ordered]@{ Under1d = 0; From1to7d = 0; From7to30d = 0; From30to90d = 0; Over90d = 0 }
        $files = @()
        try { $files = @($dir.GetFiles()) } catch { $files = @() }

        foreach ($file in $files)
        {
            $class = 'Other'
            if ($file.Name -match '^journal\.(\d+)\.txt$')
            {
                $class = 'Journal'
                $sizes.Add([int64]$file.Length)
                $number = [int64]$Matches[1]
                if ($null -eq $numberMin -or $number -lt $numberMin) { $numberMin = $number }
                if ($null -eq $numberMax -or $number -gt $numberMax) { $numberMax = $number }
                $journalAges[(Get-ProbeAgeBucket -StampUtc $file.LastWriteTimeUtc)]++
            }
            elseif ($file.Name -match '\.dmp$') { $class = 'Dump' }
            elseif ($file.Name -match 'worker') { $class = 'WorkerLog' }

            if (-not $classes.Contains($class))
            {
                # Key is Files, not Count: on a dictionary .Count is the key count.
                $classes[$class] = [ordered]@{ Files = 0; Bytes = [int64]0; OldestWriteUtc = $null; NewestWriteUtc = $null }
            }
            $entry = $classes[$class]
            $entry['Files']++
            $entry['Bytes'] += [int64]$file.Length
            if ($null -eq $entry['OldestWriteUtc'] -or $file.LastWriteTimeUtc -lt $entry['OldestWriteUtc']) { $entry['OldestWriteUtc'] = $file.LastWriteTimeUtc }
            if ($null -eq $entry['NewestWriteUtc'] -or $file.LastWriteTimeUtc -gt $entry['NewestWriteUtc']) { $entry['NewestWriteUtc'] = $file.LastWriteTimeUtc }

            # Name shape with digit runs collapsed, e.g. journal.N.N.dmp, so naming
            # conventions are visible without listing every file.
            $shape = ConvertTo-ProbeSafeShape -Shape ([regex]::Replace($file.Name, '\d+', 'N'))
            if (-not $shapes.ContainsKey($shape)) { $shapes[$shape] = 0 }
            $shapes[$shape]++
        }

        $subdirs = @()
        try { $subdirs = @($dir.GetDirectories() | ForEach-Object { if ($script:ShareSafe) { ConvertTo-ProbeSafeName -Name $_.Name } else { $_.Name } }) } catch { $subdirs = @() }

        $sorted = @($sizes | Sort-Object)
        $median = $null
        if ($sorted.Count -gt 0) { $median = $sorted[[int][math]::Floor($sorted.Count / 2)] }

        foreach ($entry in @($classes.Values))
        {
            $entry['OldestWriteUtc'] = Format-ProbeTime $entry['OldestWriteUtc']
            $entry['NewestWriteUtc'] = Format-ProbeTime $entry['NewestWriteUtc']
        }

        [pscustomobject][ordered]@{
            Path            = ConvertTo-ProbeToken -Path $journals -Map $Map
            IsReparsePoint  = $false
            Classes         = [pscustomobject]$classes
            NameShapes      = [pscustomobject]$shapes
            JournalBytesMin = if ($sorted.Count -gt 0) { $sorted[0] } else { $null }
            JournalBytesMedian = $median
            JournalBytesMax = if ($sorted.Count -gt 0) { $sorted[-1] } else { $null }
            JournalNumberMin = $numberMin
            JournalNumberMax = $numberMax
            JournalAgeCounts = [pscustomobject]$journalAges
            Subdirectories  = $subdirs
        }
    }
}

function Get-ProbeRevitIni
{
    <#
        .SYNOPSIS
            Reads journal and cache related keys from each Revit.ini without changing it.
    #>
    param ([string[]]$Paths, [object[]]$Map)

    foreach ($path in $Paths)
    {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }

        $lines = @()
        try { $lines = @(Get-Content -LiteralPath $path) } catch { continue }

        $section = ''
        $keys = New-Object 'System.Collections.Generic.List[string]'
        foreach ($line in $lines)
        {
            if ($line -match '^\s*\[(.+)\]\s*$') { $section = $Matches[1]; continue }
            if ($line -match '^\s*([^=;]*(Journal|Cache|Shelf)[^=]*)=(.*)$')
            {
                $keys.Add(('[{0}] {1}={2}' -f $section, $Matches[1].Trim(), (ConvertTo-ProbeToken -Path $Matches[3].Trim() -Map $Map)))
            }
        }

        [pscustomobject]@{
            Path = ConvertTo-ProbeToken -Path $path -Map $Map
            Keys = $keys.ToArray()
        }
    }
}

function Get-ProbeRegistryValue
{
    # Named values of one key, tokenized; absent key or value is reported as absent.
    param ([string]$Path, [string[]]$Names, [object[]]$Map)

    $values = [ordered]@{ Key = $Path; Exists = $false }
    if (-not (Test-Path -LiteralPath $Path)) { return [pscustomobject]$values }

    $values.Exists = $true
    $item = $null
    try { $item = Get-ItemProperty -LiteralPath $Path } catch { $item = $null }
    foreach ($name in $Names)
    {
        $value = $null
        if ($item -and ($item.PSObject.Properties.Name -contains $name))
        {
            $value = ConvertTo-ProbeToken -Path ([string]$item.$name) -Map $Map
        }
        $values[$name] = $value
    }
    return [pscustomobject]$values
}

function New-ProbeCount
{
    # Count, bytes and ages of a set of files; filled by Add-ProbeCount, never holds a name.
    return [ordered]@{
        Files          = 0
        Bytes          = [int64]0
        OldestWriteUtc = $null
        NewestWriteUtc = $null
        AgeCounts      = [ordered]@{ Under1d = 0; From1to7d = 0; From7to30d = 0; From30to90d = 0; Over90d = 0 }
        AgeBytes       = [ordered]@{ Under1d = [int64]0; From1to7d = [int64]0; From7to30d = [int64]0; From30to90d = [int64]0; Over90d = [int64]0 }
    }
}

function Add-ProbeCount
{
    param ([System.Collections.IDictionary]$Count, [System.IO.FileInfo]$File)

    $length = [int64]$File.Length
    $write = $File.LastWriteTimeUtc
    $bucket = Get-ProbeAgeBucket -StampUtc $write
    $Count['Files']++
    $Count['Bytes'] += $length
    if ($null -eq $Count['OldestWriteUtc'] -or $write -lt $Count['OldestWriteUtc']) { $Count['OldestWriteUtc'] = $write }
    if ($null -eq $Count['NewestWriteUtc'] -or $write -gt $Count['NewestWriteUtc']) { $Count['NewestWriteUtc'] = $write }
    $Count['AgeCounts'][$bucket]++
    $Count['AgeBytes'][$bucket] += $length
}

function ConvertTo-ProbeCountRecord
{
    param ([System.Collections.IDictionary]$Count)

    return [pscustomobject][ordered]@{
        Files          = $Count['Files']
        Bytes          = $Count['Bytes']
        OldestWriteUtc = Format-ProbeTime $Count['OldestWriteUtc']
        NewestWriteUtc = Format-ProbeTime $Count['NewestWriteUtc']
        AgeCounts      = [pscustomobject]$Count['AgeCounts']
        AgeBytes       = [pscustomobject]$Count['AgeBytes']
    }
}

function Get-ProbeSideDeadline
{
    # Folders read outside the tree walks (MOVEBAK, Revit user files) get a small slice of
    # the time left, so a huge folder cannot starve the roots measured after it.
    $left = ($script:Deadline - [datetime]::UtcNow).TotalSeconds
    return [datetime]::UtcNow.AddSeconds([math]::Max(1.0, [math]::Min(15.0, $left / 4)))
}

function Get-ProbeOfflineState
{
    # Why a folder must not be read: a UNC path or network drive (the probe never uses the
    # network) or a relative path. $null when it is a local absolute path.
    param ([Parameter(Mandatory)] [string]$Path)

    if ($Path -match '^(\\\\|//)') { return 'Remote' }
    if ($Path -notmatch '^[A-Za-z]:\\') { return 'NotAnAbsolutePath' }
    try
    {
        if ((New-Object System.IO.DriveInfo ($Path.Substring(0, 1))).DriveType -eq [System.IO.DriveType]::Network) { return 'Remote' }
    }
    catch
    {
        return $_.Exception.GetType().Name
    }
    return $null
}

function Expand-ProbeProfileVariable
{
    <#
        .SYNOPSIS
            Expands %VARIABLES% in a setting against the profile that owns it: per-user
            variables come from that profile's folders, never from the account running the
            probe (SYSTEM has its own %LOCALAPPDATA%). Unknown names stay as they are.
    #>
    param ([AllowEmptyString()] [AllowNull()] [string]$Value, [Parameter(Mandatory)] [string]$ProfilePath)

    if (-not $Value) { return $Value }
    $local = Join-Path $ProfilePath 'AppData\Local'
    $variables = @{
        'USERPROFILE'       = $ProfilePath
        'LOCALAPPDATA'      = $local
        'APPDATA'           = Join-Path $ProfilePath 'AppData\Roaming'
        'TEMP'              = Join-Path $local 'Temp'
        'TMP'               = Join-Path $local 'Temp'
        'SYSTEMDRIVE'       = $env:SystemDrive
        'SYSTEMROOT'        = $env:SystemRoot
        'WINDIR'            = $env:SystemRoot
        'PROGRAMDATA'       = $env:ProgramData
        'ALLUSERSPROFILE'   = $env:ProgramData
        'PROGRAMFILES'      = $env:ProgramFiles
        'PROGRAMFILES(X86)' = ${env:ProgramFiles(x86)}
        'PUBLIC'            = $env:PUBLIC
    }

    $builder = New-Object System.Text.StringBuilder
    $last = 0
    foreach ($match in [regex]::Matches($Value, '%([^%\\/]+)%'))
    {
        [void]$builder.Append($Value, $last, $match.Index - $last)
        $name = $match.Groups[1].Value
        if ($variables.ContainsKey($name) -and $variables[$name]) { [void]$builder.Append($variables[$name]) }
        else { [void]$builder.Append($match.Value) }
        $last = $match.Index + $match.Length
    }
    [void]$builder.Append($Value.Substring($last))
    return $builder.ToString()
}

function Get-ProbeBakFolder
{
    <#
        .SYNOPSIS
            Count, size and ages of the *.bak files directly in one MOVEBAK folder, never
            their names. A network path is reported without being read; a reparse point is
            not entered.
    #>
    param ([Parameter(Mandatory)] [string]$Path, [object[]]$Map)

    $record = [ordered]@{
        Path           = ConvertTo-ProbeToken -Path $Path -Map $Map
        Exists         = $false
        IsReparsePoint = $false
        Remote         = $false
        Truncated      = $false
        Error          = $null
        Bak            = $null
    }

    $offline = Get-ProbeOfflineState -Path $Path
    if ($offline -eq 'Remote') { $record.Remote = $true }
    elseif ($offline) { $record.Error = $offline }
    if ($offline) { return [pscustomobject]$record }

    $directory = New-Object System.IO.DirectoryInfo $Path
    if (-not $directory.Exists) { return [pscustomobject]$record }
    $record.Exists = $true
    if (($directory.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
    {
        $record.IsReparsePoint = $true
        return [pscustomobject]$record
    }

    $count = New-ProbeCount
    $deadline = Get-ProbeSideDeadline
    try
    {
        foreach ($file in $directory.EnumerateFiles('*.bak'))
        {
            # The *.bak filter also matches longer extensions through 8.3 names.
            if ($file.Extension -ne '.bak') { continue }
            if (($file.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
            Add-ProbeCount -Count $count -File $file
            if ([datetime]::UtcNow -gt $deadline)
            {
                $record.Truncated = $true
                break
            }
        }
    }
    catch
    {
        # The exception type only: a message can quote the path.
        $record.Error = $_.Exception.GetType().Name
    }
    $record.Bak = ConvertTo-ProbeCountRecord -Count $count
    return [pscustomobject]$record
}

function Get-ProbeMoveBak
{
    <#
        .SYNOPSIS
            The AutoCAD MOVEBAK folder (AcetMoveBak under FixedProfile\General, written by
            the Express Tools MOVEBAK command) of every release and product in one user hive,
            with a summary of the .bak files in it. Civil 3D and the other AutoCAD-based
            products share the AutoCAD key, so they are covered too. A loaded hive is read in
            place; a hive is never loaded.
    #>
    param ([Parameter(Mandatory)] [pscustomobject]$UserProfile, [object[]]$Map)

    if (-not $UserProfile.Loaded -or -not $UserProfile.Hive) { return }
    $hive = $null
    try { $hive = Get-Item -LiteralPath $UserProfile.Hive -ErrorAction Stop } catch { return }
    $acad = $null
    try { $acad = $hive.OpenSubKey('Software\Autodesk\AutoCAD') } catch { $acad = $null }
    if ($null -eq $acad) { return }

    # Several products often name one folder; read it once.
    $folders = @{}
    try
    {
        foreach ($releaseName in @($acad.GetSubKeyNames() | Sort-Object))
        {
            $release = $null
            try { $release = $acad.OpenSubKey($releaseName) } catch { $release = $null }
            if ($null -eq $release) { continue }
            try
            {
                foreach ($productName in @($release.GetSubKeyNames() | Sort-Object))
                {
                    $general = $null
                    try { $general = $release.OpenSubKey($productName + '\FixedProfile\General') } catch { $general = $null }
                    if ($null -eq $general) { continue }
                    try
                    {
                        $configured = @($general.GetValueNames()) -contains 'AcetMoveBak'
                        $raw = $null
                        $kind = $null
                        $folder = $null
                        if ($configured)
                        {
                            # Unexpanded, so the variables expand against this profile below.
                            $raw = [string]$general.GetValue('AcetMoveBak', $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
                            $kind = [string]$general.GetValueKind('AcetMoveBak')
                        }
                        if ($raw -and $raw.Trim())
                        {
                            $target = (Expand-ProbeProfileVariable -Value $raw.Trim() -ProfilePath $UserProfile.Path).Trim('"').TrimEnd('\')
                            if ($target -match '^[A-Za-z]:$') { $target += '\' }
                            $cacheKey = $target.ToUpperInvariant()
                            if (-not $folders.ContainsKey($cacheKey)) { $folders[$cacheKey] = Get-ProbeBakFolder -Path $target -Map $Map }
                            $folder = $folders[$cacheKey]
                        }

                        [pscustomobject][ordered]@{
                            Key        = 'HKCU\Software\Autodesk\AutoCAD\{0}\{1}\FixedProfile\General' -f $releaseName, $productName
                            Release    = $releaseName
                            ProductKey = $productName
                            Configured = $configured
                            ValueKind  = $kind
                            Value      = ConvertTo-ProbeToken -Path $raw -Map $Map
                            Folder     = $folder
                        }
                    }
                    finally { $general.Close() }
                }
            }
            finally { $release.Close() }
        }
    }
    finally { $acad.Close() }
}

function Test-ProbeUnderRoot
{
    param ([Parameter(Mandatory)] [string]$Path, [string[]]$Roots)

    foreach ($root in $Roots)
    {
        if (-not $root) { continue }
        $trimmed = $root.TrimEnd('\')
        if ($Path.Equals($trimmed, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
        if ($Path.StartsWith($trimmed + '\', [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Measure-ProbeRevitUserFolder
{
    <#
        .SYNOPSIS
            Revit's "Default path for user files": *.rvt files and *_backup folders directly
            in it and one level down, by count, size and age, plus how many .rvt names end in
            a date (old local copies). Never a name, never deeper. A protected user-data
            location, a network path or a reparse point is reported and not entered.
    #>
    param ([Parameter(Mandatory)] [string]$Path, [string[]]$ProtectedRoots, [object[]]$Map)

    $record = [ordered]@{
        Path             = ConvertTo-ProbeToken -Path $Path -Map $Map
        Exists           = $false
        Protected        = $false
        Remote           = $false
        IsReparsePoint   = $false
        Entered          = $false
        Truncated        = $false
        Errors           = 0
        SkippedFolders   = 0
        Rvt              = $null
        TimestampedRvt   = 0
        BackupFolders    = 0
        BackupContents   = $null
    }

    $offline = Get-ProbeOfflineState -Path $Path
    if ($offline -eq 'Remote') { $record.Remote = $true }
    elseif ($offline) { $record.Errors = 1 }
    if ($offline) { return [pscustomobject]$record }

    $root = New-Object System.IO.DirectoryInfo $Path
    $record.Exists = $root.Exists
    if (Test-ProbeUnderRoot -Path $root.FullName.TrimEnd('\') -Roots $ProtectedRoots)
    {
        $record.Protected = $true
        return [pscustomobject]$record
    }
    if (-not $root.Exists) { return [pscustomobject]$record }
    if (($root.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
    {
        $record.IsReparsePoint = $true
        return [pscustomobject]$record
    }

    $record.Entered = $true
    $rvt = New-ProbeCount
    $backup = New-ProbeCount
    # A date before .rvt: Model_2024-01-31.rvt, Model_20240131_1015.rvt.
    $stamped = '(?i)[_\-. ](19|20)\d{2}[-_.]?(0[1-9]|1[0-2])[-_.]?(0[1-9]|[12]\d|3[01])([-_T ]?\d{4,6})?\.rvt$'
    $deadline = Get-ProbeSideDeadline
    $folders = New-Object 'System.Collections.Generic.List[object]'
    $folders.Add(@($root, 0))
    for ($index = 0; $index -lt $folders.Count; $index++)
    {
        if ([datetime]::UtcNow -gt $deadline)
        {
            $record.Truncated = $true
            break
        }
        $directory = [System.IO.DirectoryInfo]$folders[$index][0]
        $depth = [int]$folders[$index][1]
        $children = $null
        try { $children = $directory.GetFileSystemInfos() } catch { $record.Errors++; continue }

        foreach ($child in $children)
        {
            if (($child.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { $record.SkippedFolders++; continue }
            if ($child -is [System.IO.DirectoryInfo])
            {
                if (Test-ProbeUnderRoot -Path $child.FullName -Roots $ProtectedRoots) { $record.SkippedFolders++; continue }
                if ($child.Name -like '*_backup')
                {
                    # Revit's worksharing backup folders are flat: their direct files are the content.
                    $record.BackupFolders++
                    try { foreach ($file in $child.GetFiles()) { if (($file.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) { Add-ProbeCount -Count $backup -File $file } } }
                    catch { $record.Errors++ }
                    continue
                }
                if ($depth -eq 0) { $folders.Add(@($child, 1)) }
                continue
            }
            if ($child.Extension -ne '.rvt') { continue }
            Add-ProbeCount -Count $rvt -File $child
            if ($child.Name -match $stamped) { $record.TimestampedRvt++ }
        }
    }

    $record.Rvt = ConvertTo-ProbeCountRecord -Count $rvt
    $record.BackupContents = ConvertTo-ProbeCountRecord -Count $backup
    return [pscustomobject]$record
}

function Get-ProbeRevitUserFiles
{
    <#
        .SYNOPSIS
            Per Revit year: the path settings under [Directories] in the user's Revit.ini
            (ProjectPath is "Default path for user files"), tokenized, and a summary of the
            ProjectPath folder (Measure-ProbeRevitUserFolder).
    #>
    param ([Parameter(Mandatory)] [pscustomobject]$UserProfile, [string[]]$IniPaths, [string[]]$ProtectedRoots, [object[]]$Map)

    $summaries = @{}
    foreach ($iniPath in $IniPaths)
    {
        if (-not (Test-Path -LiteralPath $iniPath -PathType Leaf)) { continue }
        $lines = @()
        try { $lines = @(Get-Content -LiteralPath $iniPath) } catch { continue }

        $section = ''
        $settings = New-Object 'System.Collections.Generic.List[string]'
        $projectPath = $null
        foreach ($line in $lines)
        {
            if ($line -match '^\s*\[(.+)\]\s*$') { $section = $Matches[1].Trim(); continue }
            if ($section -ne 'Directories') { continue }
            if ($line -notmatch '^\s*([^=;]+?)\s*=(.*)$') { continue }
            $name = $Matches[1]
            $value = $Matches[2].Trim()
            if ($value -notmatch '[\\/%]') { continue }
            $expanded = Expand-ProbeProfileVariable -Value $value -ProfilePath $UserProfile.Path
            $settings.Add(('{0}={1}' -f $name, (ConvertTo-ProbeToken -Path $expanded -Map $Map)))
            if ($name -eq 'ProjectPath') { $projectPath = $expanded.Trim('"').TrimEnd('\') }
        }

        $folder = $null
        if ($projectPath)
        {
            if ($projectPath -match '^[A-Za-z]:$') { $projectPath += '\' }
            $key = $projectPath.ToUpperInvariant()
            if (-not $summaries.ContainsKey($key)) { $summaries[$key] = Measure-ProbeRevitUserFolder -Path $projectPath -ProtectedRoots $ProtectedRoots -Map $Map }
            $folder = $summaries[$key]
        }

        [pscustomobject][ordered]@{
            Path        = ConvertTo-ProbeToken -Path $iniPath -Map $Map
            Directories = $settings.ToArray()
            ProjectPath = $folder
        }
    }
}

function Get-ProbeRawRegistryString
{
    # One value as stored (variables unexpanded), for paths the probe must compare, not print.
    param ([Parameter(Mandatory)] [string]$Path, [Parameter(Mandatory)] [string]$Name)

    try
    {
        $key = Get-Item -LiteralPath $Path -ErrorAction Stop
        return [string]$key.GetValue($Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    }
    catch
    {
        return $null
    }
}

function Get-ProbeProfileFootprint
{
    param ([pscustomobject]$UserProfile)

    $map = Get-ProbeProfileMap -ProfilePath $UserProfile.Path
    $local = Join-Path $UserProfile.Path 'AppData\Local'
    $roaming = Join-Path $UserProfile.Path 'AppData\Roaming'
    $temp = Join-Path $local 'Temp'

    $revitIni = @()
    $revitRoaming = Join-Path $roaming 'Autodesk\Revit'
    if (Test-Path -LiteralPath $revitRoaming)
    {
        $revitIni = @(Get-ChildItem -LiteralPath $revitRoaming -Directory -Force -ErrorAction SilentlyContinue |
                ForEach-Object { Join-Path $_.FullName 'Revit.ini' })
    }

    # User data and sync workspaces: existence only, never traversed.
    $userData = @(
        foreach ($name in 'DC', 'ACCDocs', 'BIM 360', 'Documents', 'Desktop', 'OneDrive')
        {
            Get-ProbeDirectoryState -Path (Join-Path $UserProfile.Path $name) -Map $map
        }
    )

    # Per-user settings that move or cap Autodesk data; readable only for loaded hives.
    $userSettings = @()
    $workspaces = @()
    if ($UserProfile.Loaded -and $UserProfile.Hive)
    {
        $hive = $UserProfile.Hive + '\SOFTWARE\Autodesk'
        $userSettings = @(
            Get-ProbeRegistryValue -Path ($hive + '\Desktop Connector Advanced Settings') -Names 'WorkspaceLocation' -Map $map
            Get-ProbeRegistryValue -Path ($hive + '\SendMiniDmp\Settings') -Names 'MaxRetainedCount' -Map $map
        )
        foreach ($setting in $userSettings) { $setting.Key = 'HKCU' + $setting.Key.Substring($UserProfile.Hive.Length) }
        $workspaces += Get-ProbeRawRegistryString -Path ($hive + '\Desktop Connector Advanced Settings') -Name 'WorkspaceLocation'
    }
    $workspaces += Get-ProbeRawRegistryString -Path 'HKLM:\SOFTWARE\Autodesk\Desktop Connector Advanced Settings' -Name 'WorkspaceLocation'

    # User data a summary must never enter: the standard folders, every OneDrive folder, the
    # Desktop Connector workspaces and, for the signed-in user, redirected known folders.
    $protectedRoots = @(
        foreach ($name in 'Documents', 'Desktop', 'DC', 'ACCDocs', 'BIM 360') { Join-Path $UserProfile.Path $name }
        foreach ($workspace in $workspaces) { if ($workspace) { Expand-ProbeProfileVariable -Value $workspace -ProfilePath $UserProfile.Path } }
    )
    try { $protectedRoots += @((New-Object System.IO.DirectoryInfo $UserProfile.Path).GetDirectories('OneDrive*') | ForEach-Object { $_.FullName }) } catch { $protectedRoots += @() }
    if ($UserProfile.Path -eq [Environment]::GetFolderPath('UserProfile'))
    {
        $protectedRoots += @([Environment]::GetFolderPath('MyDocuments'), [Environment]::GetFolderPath('Desktop'))
    }

    # Same order as before: each tree takes its share of the time left in turn.
    $localTree = Measure-ProbeTree -Path (Join-Path $local 'Autodesk') -RowDepth $MaxDepth -Map $map -Patterns $script:TempPatterns
    $roamingTree = Measure-ProbeTree -Path (Join-Path $roaming 'Autodesk') -RowDepth $MaxDepth -Map $map -Patterns $script:TempPatterns
    $tempTree = Measure-ProbeTree -Path $temp -RowDepth 1 -Map $map -Patterns $script:TempPatterns
    $crashTree = Measure-ProbeTree -Path (Join-Path $local 'CrashDumps') -RowDepth 0 -Map $map -Patterns $script:TempPatterns

    # Civil 3D keeps its user data in C3D <year> folders beside the AutoCAD ones; taken from
    # the two trees (no second walk) so its share shows at a glance.
    $civil3D = @(
        foreach ($tree in @($localTree, $roamingTree))
        {
            if ($null -eq $tree) { continue }
            foreach ($row in @($tree.Rows))
            {
                if ($row.Depth -ne 1 -or $row.Path -notmatch '\\C3D [^\\]+$') { continue }
                [pscustomobject][ordered]@{
                    Path           = $row.Path
                    Files          = $row.Files
                    Bytes          = $row.Bytes
                    MB             = $row.MB
                    NewestWriteUtc = $row.NewestWriteUtc
                    Truncated      = $row.Truncated
                }
            }
        }
    )

    return [pscustomobject][ordered]@{
        Alias           = $UserProfile.Alias
        Exists          = $UserProfile.Exists
        Loaded          = $UserProfile.Loaded
        LocalAutodesk   = $localTree
        RoamingAutodesk = $roamingTree
        Temp            = $tempTree
        CrashDumps      = $crashTree
        Civil3D         = $civil3D
        RevitJournals   = @(Get-ProbeRevitJournal -LocalAppData $local -Map $map)
        RevitIni        = @(Get-ProbeRevitIni -Paths $revitIni -Map $map)
        RevitUserFiles  = @(Get-ProbeRevitUserFiles -UserProfile $UserProfile -IniPaths $revitIni -ProtectedRoots $protectedRoots -Map $map)
        AutoCadMoveBak  = @(Get-ProbeMoveBak -UserProfile $UserProfile -Map $map)
        UserSettings    = $userSettings
        UserDataFolders = $userData
    }
}

function Get-ProbeLegacy
{
    # Remnants of the tool DeadLoad replaces; the package retires them.
    $msiKeys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\{DCD33BCE-C996-4E9B-9044-B77CCCB33EAD}',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\{DCD33BCE-C996-4E9B-9044-B77CCCB33EAD}'
    )

    $tasks = @()
    try
    {
        $tasks = @(Get-ScheduledTask -ErrorAction Stop |
                Where-Object { $_.TaskName -like '*FreeSpace*' -or $_.TaskPath -like '*FreeSpace*' } |
                ForEach-Object { $task = '{0}{1}' -f $_.TaskPath, $_.TaskName; if ($script:ShareSafe) { ConvertTo-ProbeSafePath -Path $task } else { $task } })
    }
    catch
    {
        $tasks = @()
    }

    return [pscustomobject][ordered]@{
        Msi135Installed      = [bool](@($msiKeys | Where-Object { Test-Path -LiteralPath $_ }).Count)
        ProgramFilesFolder   = Test-Path -LiteralPath (Join-Path $env:ProgramFiles 'Get-FreeSpace')
        ProgramFilesX86Folder = [bool](${env:ProgramFiles(x86)} -and (Test-Path -LiteralPath (Join-Path ${env:ProgramFiles(x86)} 'Get-FreeSpace')))
        ScheduledTasks       = $tasks
    }
}

function Get-ProbeDiagnosticReadme
{
    param ([int]$HiddenNames)

    $lines = @(
        'DeadLoad diagnostic'
        '==================='
        ''
        ('Created {0} UTC by Measure-AutodeskFootprint.ps1 {1}.' -f $script:Now.ToString('yyyy-MM-dd HH:mm'), $script:ProbeVersion)
        ''
        'This zip shows how much disk space Autodesk Revit, AutoCAD and Civil 3D use on this'
        'computer, so DeadLoad can clean the right folders safely.'
        ''
        'WHAT IS INSIDE'
        ''
        '- footprint.json: for your user profile and the shared Autodesk folders on this'
        '  computer: folder sizes, file counts, file ages and file-type counts; installed'
        '  Autodesk product names and versions; which Autodesk programs were running; the'
        '  Revit.ini journal, cache and folder settings; and the AutoCAD MOVEBAK backup folder'
        '  setting with the number, size and age of the .bak files in that folder.'
        '  You can open it in Notepad to see exactly what it contains.'
        '- README.txt: this file.'
        ''
        'WHAT WAS REMOVED'
        ''
        '- The computer name, domain name, user name and account ID (SID). Nothing about the'
        '  network, such as IP addresses, is collected.'
        '- File names. Journals, drawings, models and .bak files are counted, never listed.'
        '- Real folder locations. Paths start with a placeholder such as {UserProfile} or'
        '  {LocalAppData} instead of the real folder.'
        '- Project, hub, model and other personal folder names. Any folder name that is not a'
        '  standard Autodesk or Windows folder name is replaced by a code like {h:1a2b3c4d}.'
        '  The same name gets the same code inside this file, so sizes still add up, but the'
        '  code was made with a random key that was then thrown away, so it cannot be turned'
        ('  back into the name. Names replaced this way: {0}.' -f $HiddenNames)
        ''
        'Nothing on this computer was changed, moved or deleted, and nothing was sent'
        'anywhere. The script only read folders and settings and did not use the network.'
        ''
        'HOW TO SEND IT'
        ''
        'Attach this zip to the "AutoCAD / Civil 3D feedback" form at'
        'https://github.com/DailenG/DeadLoad/issues/new?template=autocad-feedback.yml'
        'or, if you prefer not to post it, email it to whoever set up DeadLoad for you.'
    )
    return (($lines -join "`r`n") + "`r`n")
}

function Write-ProbeDiagnosticZip
{
    # Entries are written from memory: no temporary file holds the output.
    param ([Parameter(Mandatory)] [string]$Path, [Parameter(Mandatory)] [System.Collections.IDictionary]$Entries)

    Add-Type -AssemblyName System.IO.Compression
    $encoding = New-Object System.Text.UTF8Encoding $false
    $stream = New-Object System.IO.FileStream -ArgumentList $Path, ([System.IO.FileMode]::CreateNew), ([System.IO.FileAccess]::Write)
    try
    {
        $zip = New-Object System.IO.Compression.ZipArchive -ArgumentList $stream, ([System.IO.Compression.ZipArchiveMode]::Create)
        try
        {
            foreach ($name in @($Entries.Keys))
            {
                $bytes = $encoding.GetBytes([string]$Entries[$name])
                $target = $zip.CreateEntry($name, [System.IO.Compression.CompressionLevel]::Optimal).Open()
                try { $target.Write($bytes, 0, $bytes.Length) } finally { $target.Dispose() }
            }
        }
        finally { $zip.Dispose() }
    }
    finally { $stream.Dispose() }
}

#endregion

$machineMap = Get-ProbeMachineMap
if ($CurrentUserOnly) { $profiles = @(Get-ProbeCurrentProfile) }
else { $profiles = @(Get-ProbeProfile) }
if ($Diagnostic)
{
    Write-Information -MessageData ('Measuring Autodesk disk use for up to {0} seconds. Nothing is changed.' -f $TotalTimeBudgetSeconds) -InformationAction Continue
}

# Four trees per existing profile plus three machine-wide trees share the time budget.
$script:RootsRemaining = (4 * @($profiles | Where-Object { $_.Exists }).Count) + 3

Write-Verbose ('Measuring {0} profile(s).' -f $profiles.Count)
$profileResults = @(
    foreach ($userProfile in $profiles)
    {
        if (-not $userProfile.Exists) { continue }
        Write-Verbose ('Profile {0}' -f $userProfile.Alias)
        Get-ProbeProfileFootprint -UserProfile $userProfile
    }
)

Write-Verbose 'Measuring machine-wide roots.'
$autodeskRoot = Join-Path $env:SystemDrive 'Autodesk'

# Seed Revit.ini files hold the defaults a profile inherits when its own ini omits a key.
$seedIni = @(
    Get-ChildItem -Path (Join-Path $env:ProgramData 'Autodesk') -Filter 'RVT *' -Directory -Force -ErrorAction SilentlyContinue |
        ForEach-Object { Join-Path $_.FullName 'UserDataCache\Revit.ini' }
)

$result = [pscustomobject][ordered]@{
    SchemaVersion     = 2
    ProbeVersion      = $script:ProbeVersion
    CollectedAtUtc    = Format-ProbeTime $script:Now
    DurationSeconds   = $null
    Machine           = Get-ProbeMachine
    Profiles          = @($profiles | ForEach-Object { [pscustomobject]@{ Alias = $_.Alias; Sid = $(if ($script:ShareSafe) { $null } else { $_.Sid }); Exists = $_.Exists; Loaded = $_.Loaded } })
    InstalledProducts = @(Get-ProbeInstalledProduct | Sort-Object -Property DisplayName)
    AutoCadReleases   = @(Get-ProbeAutoCadRelease)
    Processes         = @(Get-ProbeProcess -Profiles $profiles)
    RevitIniSeed      = @(Get-ProbeRevitIni -Paths $seedIni -Map $machineMap)
    MachineSettings   = @(
        Get-ProbeRegistryValue -Path 'HKLM:\SOFTWARE\Autodesk\Desktop Connector Advanced Settings' -Names 'WorkspaceLocation' -Map $machineMap
    )
    ProgramDataAutodesk = Measure-ProbeTree -Path (Join-Path $env:ProgramData 'Autodesk') -RowDepth $MaxDepth -Map $machineMap -Patterns $script:TempPatterns
    SystemDriveAutodesk = Measure-ProbeTree -Path $autodeskRoot -RowDepth 2 -Map $machineMap -Patterns $script:TempPatterns
    WindowsTemp       = Measure-ProbeTree -Path (Join-Path $env:SystemRoot 'Temp') -RowDepth 1 -Map $machineMap -Patterns $script:TempPatterns
    ProfileFootprints = $profileResults
    Legacy            = Get-ProbeLegacy
    Privacy           = $null
}
$result.DurationSeconds = [math]::Round(([datetime]::UtcNow - $script:Now).TotalSeconds, 1)

# Compressed: indentation was three quarters of the bytes under Windows PowerShell 5.1.
$json = $result | ConvertTo-Json -Depth 12 -Compress

# Folder names the probe walks (identity caches, add-in settings, crash reports) can carry a
# user name that path tokenizing cannot see. Replace every profile's folder name, and its
# part before a domain suffix (name.DOMAIN), wherever it stands alone.
$names = @(
    foreach ($userProfile in $profiles)
    {
        $leaf = Split-Path -Path $userProfile.Path -Leaf
        foreach ($candidate in @($leaf, ($leaf -split '\.')[0]))
        {
            if ($candidate.Length -ge 3) { [pscustomobject]@{ Name = $candidate; Alias = $userProfile.Alias } }
        }
    }
)
$replacements = 0
foreach ($entry in @($names | Sort-Object -Property { $_.Name.Length } -Descending))
{
    $pattern = '(?i)(?<![A-Za-z0-9])' + [regex]::Escape($entry.Name) + '(?![A-Za-z0-9])'
    $replacements += [regex]::Matches($json, $pattern).Count
    $json = [regex]::Replace($json, $pattern, ('<{0}>' -f $entry.Alias))
}

# Share-safe: the running account's names and any account SID, wherever they ended up. Never
# inside a property name, so the JSON stays valid.
$identityReplacements = 0
if ($script:ShareSafe)
{
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $identities = @(
        foreach ($pair in @(@($env:USERNAME, '{User}'), @($env:COMPUTERNAME, '{Computer}'), @($env:USERDOMAIN, '{Domain}'), @($env:USERDNSDOMAIN, '{Domain}')))
        {
            if ($pair[0] -and $pair[0].Length -ge 2 -and $seen.Add($pair[0])) { [pscustomobject]@{ Name = [string]$pair[0]; Token = [string]$pair[1] } }
        }
    )
    foreach ($entry in @($identities | Sort-Object -Property { $_.Name.Length } -Descending))
    {
        $pattern = '(?i)(?<![A-Za-z0-9])' + [regex]::Escape($entry.Name) + '(?![A-Za-z0-9])(?!"\s*:)'
        $identityReplacements += [regex]::Matches($json, $pattern).Count
        $json = [regex]::Replace($json, $pattern, $entry.Token)
    }
    $sidPattern = 'S-1-(5-21|12-1)(-\d+){3,}'
    $identityReplacements += [regex]::Matches($json, $sidPattern).Count
    $json = [regex]::Replace($json, $sidPattern, '{SID}')
}

$privacy = '"Privacy": {{ "ProfileNamesChecked": {0}, "Replacements": {1} }}' -f $names.Count, $replacements
if ($script:ShareSafe -or $CurrentUserOnly)
{
    $privacy = '"Privacy": {{ "ProfileNamesChecked": {0}, "Replacements": {1}, "ShareSafe": {2}, "CurrentUserOnly": {3}, "HiddenNames": {4}, "IdentityReplacements": {5} }}' -f $names.Count, $replacements, ([string]$script:ShareSafe).ToLowerInvariant(), ([string][bool]$CurrentUserOnly).ToLowerInvariant(), $script:HiddenNames.Count, $identityReplacements
}
$json = [regex]::Replace($json, '"Privacy":\s*null', $privacy)

if ($OutFile)
{
    $directory = Split-Path -Path $OutFile -Parent
    if ($directory -and -not (Test-Path -LiteralPath $directory))
    {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    # ASCII keeps the file readable by any tool; tokenized paths and names are ASCII in
    # practice, and anything else is escaped by ConvertTo-Json.
    Set-Content -LiteralPath $OutFile -Value $json -Encoding ASCII
    Write-Verbose ('Wrote {0}' -f $OutFile)
}

if ($Diagnostic)
{
    $zipPath = Join-Path $Destination ('DeadLoad-diagnostic-{0}.zip' -f (Get-Date).ToString('yyyyMMdd-HHmmss'))
    $entries = [ordered]@{
        'footprint.json' = $json
        'README.txt'     = Get-ProbeDiagnosticReadme -HiddenNames $script:HiddenNames.Count
    }
    Write-ProbeDiagnosticZip -Path $zipPath -Entries $entries
    Write-Information -MessageData 'Saved the diagnostic. It holds no names; README.txt inside says what it contains and how to send it.' -InformationAction Continue
    return $zipPath
}

$json
