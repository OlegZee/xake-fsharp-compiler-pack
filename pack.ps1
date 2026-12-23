<#
.SYNOPSIS
Packs the F# compiler of an official .NET SDK into a NuGet package.

.DESCRIPTION
The package carries the SDK's `FSharp/` folder (fsc, fsi, FSharp.Core and their dependencies)
byte for byte, under `tools/fsharp/`, so a build can take the compiler from the package cache
instead of from whatever SDK the machine has. Nothing is rebuilt: every file keeps the hash it
has in the SDK, and `provenance.json` lists those hashes and where the SDK came from, so anyone
can check the package against the official SDK archive.

Sources (exactly one):
  -SdkDir DIR        an installed SDK, e.g. /usr/local/share/dotnet/sdk/10.0.404
  -Sdk VERSION[,..]  installed SDKs by version (looked up with `dotnet --list-sdks`)
  -AllInstalled      every installed SDK
  -Archive FILE      an official SDK archive (.tar.gz or .zip) already on disk;
                     -ArchiveUrl and -ArchiveSha512 are recorded in provenance.json and
                     the sha512 is checked against the file

The package version is the SDK version (10.0.404 holds the compiler of SDK 10.0.404).
The nupkg is deterministic: the same SDK files give the same bytes (entries sorted by
ordinal name, timestamps 2000-01-01 00:00:00, text entries UTF-8 without BOM, LF line ends).

Requires PowerShell 7.4+ (System.Formats.Tar); no modules.

.PARAMETER SdkDir
The folder of an installed SDK (the one that holds FSharp/).

.PARAMETER Sdk
One or more installed SDK versions.

.PARAMETER AllInstalled
Pack every SDK that `dotnet --list-sdks` lists.

.PARAMETER Archive
An official SDK archive (.tar.gz or .zip).

.PARAMETER ArchiveUrl
The URL the archive came from; recorded in provenance.json.

.PARAMETER ArchiveSha512
The archive's expected sha512 (from releases.json); checked, and recorded in provenance.json.

.PARAMETER VariantArchive
More archives of the same SDK for other platforms (win-x64, win-arm64): each one's compiler goes to
tools/fsharp-<rid>/ and its hashes to provenance.json's `variants`. -VariantUrl and
-VariantSha512 are parallel to it.

.PARAMETER Out
The output folder for <id>.<version>.nupkg and <id>.<version>.provenance.json. Default: feed/ beside this script.

.PARAMETER Id
The package id. Default: Xake.FSharp.Compiler.

.PARAMETER Version
The package version when it is not the SDK version: a packaging revision, <sdk version>.<n>
(10.0.405.1). One SDK only. A revision keeps tools/fsharp/ unchanged.

.EXAMPLE
pwsh ./pack.ps1 -AllInstalled

Packs every installed SDK.

.EXAMPLE
pwsh ./pack.ps1 -Sdk 10.0.404

Packs one installed SDK.

.EXAMPLE
pwsh ./pack.ps1 -Archive dotnet-sdk-10.0.403-osx-arm64.tar.gz -ArchiveUrl <official url> -ArchiveSha512 <from releases.json>

Packs the compiler of an official SDK archive.
#>
#requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory, ParameterSetName = 'SdkDir')]
    [string] $SdkDir,

    [Parameter(Mandatory, ParameterSetName = 'Sdk')]
    [string[]] $Sdk,

    [Parameter(Mandatory, ParameterSetName = 'AllInstalled')]
    [switch] $AllInstalled,

    [Parameter(Mandatory, ParameterSetName = 'Archive')]
    [string] $Archive,

    [Parameter(ParameterSetName = 'Archive')]
    [string] $ArchiveUrl = '',

    [Parameter(ParameterSetName = 'Archive')]
    [string] $ArchiveSha512 = '',

    # More platforms of the same SDK: their compiler goes to tools/fsharp-<rid>/, for a platform
    # that cannot load the main archive's ReadyToRun images (Windows). Parallel arrays.
    [Parameter(ParameterSetName = 'Archive')]
    [string[]] $VariantArchive = @(),

    [Parameter(ParameterSetName = 'Archive')]
    [string[]] $VariantUrl = @(),

    [Parameter(ParameterSetName = 'Archive')]
    [string[]] $VariantSha512 = @(),

    [string] $Out = (Join-Path $PSScriptRoot 'feed'),

    # The package version, when it is not the SDK version: a revision of the packaging,
    # <sdk version>.<n> (10.0.405.1); one SDK only. tools/fsharp/ of a revision is the same as
    # the base's: only the packaging around it changes.
    [string] $Version = '',

    [string] $Id = 'Xake.FSharp.Compiler'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.Formats.Tar
Add-Type -AssemblyName System.Text.Json

$Authors = 'Xake contributors'
$RepoUrl = 'https://github.com/OlegZee/xake-fsharp-compiler-pack'
# an embedded FSharp.Core nupkg: restored from nuget.org anyway
$ExcludedDirs = [string[]] @('library-packs')
$ZipDate = [DateTimeOffset]::new(2000, 1, 1, 0, 0, 0, [TimeSpan]::Zero)
$Utf8 = [System.Text.UTF8Encoding]::new($false)
$Ellipsis = [string][char]0x2026

function Fail([string] $Message) {
    [Console]::Error.WriteLine($Message)
    exit 1
}

function Resolve-UserPath([string] $Path) {
    # .NET file APIs resolve against the process cwd, not the PowerShell location
    $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
}

function New-FileMap {
    [System.Collections.Generic.Dictionary[string, byte[]]]::new([StringComparer]::Ordinal)
}

function New-Ordered {
    [System.Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
}

function Get-SortedKeys($Map) {
    $keys = [string[]] @($Map.Keys)
    [Array]::Sort($keys, [StringComparer]::Ordinal)
    , $keys
}

function Get-Hex([byte[]] $Hash) {
    [Convert]::ToHexString($Hash).ToLowerInvariant()
}

function Get-Sha256([byte[]] $Data) {
    Get-Hex ([System.Security.Cryptography.SHA256]::HashData($Data))
}

function Get-Sha512([byte[]] $Data) {
    Get-Hex ([System.Security.Cryptography.SHA512]::HashData($Data))
}

function Read-AllBytes([System.IO.Stream] $Stream) {
    $ms = [System.IO.MemoryStream]::new()
    if ($null -ne $Stream) { $Stream.CopyTo($ms) }
    , $ms.ToArray()
}

# Python's str(): None prints as "None"
function ConvertTo-PyStr($Value) {
    if ($null -eq $Value) { 'None' } else { [string] $Value }
}

# xml.sax.saxutils.escape: &, <, > only
function ConvertTo-XmlText([string] $Text) {
    $Text.Replace('&', '&amp;').Replace('<', '&lt;').Replace('>', '&gt;')
}

# str.format with {name} fields, in one pass (a substituted value is not scanned again)
function Format-Template([string] $Template, [hashtable] $Values) {
    $text = $Template.Replace("`r`n", "`n")
    [regex]::Replace($text, '\{(\w+)\}', [System.Text.RegularExpressions.MatchEvaluator] {
            param($m)
            $name = $m.Groups[1].Value
            if (-not $Values.ContainsKey($name)) { throw "template field {$name} has no value" }
            [string] $Values[$name]
        })
}

# --- JSON as Python's json.dumps(obj, indent=2) writes it (ensure_ascii, ": " and "," separators)

function ConvertTo-PyJsonString([string] $Text) {
    $sb = [System.Text.StringBuilder]::new($Text.Length + 2)
    [void] $sb.Append('"')
    foreach ($c in $Text.ToCharArray()) {
        $n = [int] $c
        if ($n -eq 0x5C) { [void] $sb.Append('\\') }
        elseif ($n -eq 0x22) { [void] $sb.Append('\"') }
        elseif ($n -eq 0x0A) { [void] $sb.Append('\n') }
        elseif ($n -eq 0x0D) { [void] $sb.Append('\r') }
        elseif ($n -eq 0x09) { [void] $sb.Append('\t') }
        elseif ($n -eq 0x08) { [void] $sb.Append('\b') }
        elseif ($n -eq 0x0C) { [void] $sb.Append('\f') }
        elseif ($n -lt 0x20 -or $n -gt 0x7E) { [void] $sb.Append(('\u{0:x4}' -f $n)) }
        else { [void] $sb.Append($c) }
    }
    [void] $sb.Append('"')
    $sb.ToString()
}

function Write-PyJson([System.Text.StringBuilder] $Sb, $Value, [int] $Level) {
    if ($null -eq $Value) {
        [void] $Sb.Append('null')
    }
    elseif ($Value -is [string]) {
        [void] $Sb.Append((ConvertTo-PyJsonString $Value))
    }
    elseif ($Value -is [System.Collections.IDictionary]) {
        if ($Value.Count -eq 0) { [void] $Sb.Append('{}'); return }
        $pad = ' ' * (2 * ($Level + 1))
        [void] $Sb.Append('{')
        $first = $true
        foreach ($k in $Value.Keys) {
            if (-not $first) { [void] $Sb.Append(',') }
            $first = $false
            [void] $Sb.Append("`n").Append($pad).Append((ConvertTo-PyJsonString ([string] $k))).Append(': ')
            Write-PyJson $Sb $Value[$k] ($Level + 1)
        }
        [void] $Sb.Append("`n").Append(' ' * (2 * $Level)).Append('}')
    }
    elseif ($Value -is [System.Collections.IList]) {
        if ($Value.Count -eq 0) { [void] $Sb.Append('[]'); return }
        $pad = ' ' * (2 * ($Level + 1))
        [void] $Sb.Append('[')
        $first = $true
        foreach ($item in $Value) {
            if (-not $first) { [void] $Sb.Append(',') }
            $first = $false
            [void] $Sb.Append("`n").Append($pad)
            Write-PyJson $Sb $item ($Level + 1)
        }
        [void] $Sb.Append("`n").Append(' ' * (2 * $Level)).Append(']')
    }
    else {
        throw "provenance.json: unexpected value type $($Value.GetType().FullName)"
    }
}

function ConvertTo-PyJson($Value) {
    $sb = [System.Text.StringBuilder]::new()
    Write-PyJson $sb $Value 0
    $sb.ToString()
}

# --- sources

function Get-InstalledSdks {
    $lines = & dotnet --list-sdks
    if ($LASTEXITCODE -ne 0) { Fail "dotnet --list-sdks failed (exit code $LASTEXITCODE)" }
    $sdks = New-Ordered
    foreach ($line in @($lines)) {
        $m = [regex]::Match(([string] $line).Trim(), '^(\S+) \[(.+)\]')
        if ($m.Success) {
            $sdks[$m.Groups[1].Value] = [System.IO.Path]::Combine($m.Groups[2].Value, $m.Groups[1].Value)
        }
    }
    , $sdks
}

# The FSharp folder as {relative posix path: bytes}, the excluded folders left out.
# Like os.walk: symlinked folders are not descended into.
function Read-SdkFolder([string] $FSharpDir) {
    $root = [System.IO.DirectoryInfo]::new($FSharpDir)
    if (-not $root.Exists) { Fail "$($FSharpDir): no such folder" }
    $files = New-FileMap
    $stack = [System.Collections.Generic.Stack[object]]::new()
    $stack.Push(@($root, ''))
    while ($stack.Count -gt 0) {
        $dir, $rel = $stack.Pop()
        foreach ($item in $dir.EnumerateFileSystemInfos()) {
            if ($item -is [System.IO.DirectoryInfo]) {
                if ($null -ne $item.LinkTarget) { continue }
                if ($rel -eq '' -and $ExcludedDirs -ccontains $item.Name) { continue }
                $stack.Push(@($item, ($rel + $item.Name + '/')))
            }
            else {
                $files[$rel + $item.Name] = [System.IO.File]::ReadAllBytes($item.FullName)
            }
        }
    }
    , $files
}

# The `sdk/<version>/FSharp/` files of an SDK archive, and the SDK version.
# The archive path of `$Link` as seen from the entry `$From` ('' for the archive root), without
# './' and '..' parts.
function Join-ArchivePath([string] $From, [string] $Link) {
    $parts = [System.Collections.Generic.List[string]]::new()
    $dir = if ($From.Contains('/')) { $From.Substring(0, $From.LastIndexOf('/')) } else { '' }
    foreach ($p in "$dir/$Link".Split('/')) {
        if ($p -eq '' -or $p -eq '.') { continue }
        if ($p -ne '..') { $parts.Add($p) }
        elseif ($parts.Count -gt 0) { $parts.RemoveAt($parts.Count - 1) }
        else { Fail "$($From): links outside the archive ($Link)" }
    }
    $parts -join '/'
}

# Every entry of a tar, gzipped or not, given to `$Visit`.
function Read-Tar([System.IO.Stream] $Stream, [scriptblock] $Visit) {
    [void] $Stream.Seek(0, [System.IO.SeekOrigin]::Begin)
    $b1 = $Stream.ReadByte(); $b2 = $Stream.ReadByte()
    [void] $Stream.Seek(0, [System.IO.SeekOrigin]::Begin)
    $gzip = $b1 -eq 0x1F -and $b2 -eq 0x8B
    $tarStream = if ($gzip) {
        [System.IO.Compression.GZipStream]::new($Stream, [System.IO.Compression.CompressionMode]::Decompress, $true)
    }
    else { $Stream }
    $tar = [System.Formats.Tar.TarReader]::new($tarStream, $true)
    try { while ($null -ne ($e = $tar.GetNextEntry($false))) { & $Visit $e } }
    finally {
        $tar.Dispose()
        if ($gzip) { $tarStream.Dispose() }
    }
}

function Read-SdkArchive([string] $ArchivePath, [string] $DisplayName) {
    $state = @{ Version = $null; Files = (New-FileMap); Notices = (New-FileMap) }
    $rx = [regex] '^(?:\./)?sdk/([^/]+)/FSharp/(.+)$'
    $noticeRx = [regex] '^(?:\./)?(LICENSE\.txt|ThirdPartyNotices\.txt)$'

    # the path under FSharp/ to take, or $null
    $select = {
        param([string] $name)
        $n = $noticeRx.Match($name)
        if ($n.Success) { return ('notice:' + $n.Groups[1].Value) }
        $m = $rx.Match($name)
        if (-not $m.Success) { return $null }
        $rel = $m.Groups[2].Value
        if ($ExcludedDirs -ccontains $rel.Split('/')[0]) { return $null }
        $v = $m.Groups[1].Value
        if ($null -ne $state.Version -and $state.Version -cne $v) {
            Fail "$($DisplayName): more than one SDK inside ($($state.Version), $v)"
        }
        $state.Version = $v
        $rel
    }

    $fs = [System.IO.File]::OpenRead($ArchivePath)
    try {
        if ($DisplayName.EndsWith('.zip', [StringComparison]::Ordinal)) {
            $zip = [System.IO.Compression.ZipArchive]::new($fs, [System.IO.Compression.ZipArchiveMode]::Read)
            try {
                foreach ($e in $zip.Entries) {
                    if ($e.FullName.EndsWith('/')) { continue }
                    $rel = & $select $e.FullName
                    if ($null -eq $rel) { continue }
                    $s = $e.Open()
                    try { $data = Read-AllBytes $s } finally { $s.Dispose() }
                    if ($rel.StartsWith('notice:', [StringComparison]::Ordinal)) { $state.Notices[$rel.Substring(7)] = $data }
                    else { $state.Files[$rel] = $data }
                }
            }
            finally { $zip.Dispose() }
        }
        else {
            $state.Links = New-Ordered   # taken name -> the archive path it links to
            Read-Tar $fs {
                param($e)
                $rel = & $select $e.Name
                if ($null -eq $rel) { return }
                switch ($e.EntryType) {
                    { $_ -in 'RegularFile', 'V7RegularFile', 'ContiguousFile' } {
                        $data = Read-AllBytes $e.DataStream   # DataStream is null for an empty file
                        if ($rel.StartsWith('notice:', [StringComparison]::Ordinal)) { $state.Notices[$rel.Substring(7)] = $data }
                        else { $state.Files[$rel] = $data }
                    }
                    'SymbolicLink' { $state.Links[$rel] = Join-ArchivePath $e.Name $e.LinkName }
                    'HardLink' { $state.Links[$rel] = Join-ArchivePath '' $e.LinkName }
                    'Directory' { }
                    default { Fail "$($DisplayName): $($e.Name) is a $_, neither a file nor a link" }
                }
            }
            # the .NET 11 SDK links files of FSharp/ to the same ones in the SDK folder: a package
            # carries their content. A second pass, since a target may come before its link.
            if ($state.Links.Count -gt 0) {
                $wanted = [System.Collections.Generic.HashSet[string]]::new([string[]] @($state.Links.Values), [StringComparer]::Ordinal)
                $targets = New-FileMap
                Read-Tar $fs {
                    param($e)
                    $name = Join-ArchivePath '' $e.Name
                    if ($wanted.Contains($name) -and $e.EntryType -in 'RegularFile', 'V7RegularFile', 'ContiguousFile') {
                        $targets[$name] = Read-AllBytes $e.DataStream
                    }
                }
                foreach ($rel in $state.Links.Keys) {
                    $target = $state.Links[$rel]
                    if (-not $targets.ContainsKey($target)) { Fail "$($DisplayName): FSharp/$rel links to $target, which is not a file of the archive" }
                    $state.Files[$rel] = $targets[$target]
                }
            }
        }
    }
    finally { $fs.Dispose() }

    if ($state.Files.Count -eq 0) { Fail "$($DisplayName): no sdk/<version>/FSharp/ folder inside" }
    [pscustomobject] @{ Version = $state.Version; Files = $state.Files; Notices = $state.Notices }
}

# --- the package

function Test-PyTruthy([System.Text.Json.JsonElement] $El) {
    switch ($El.ValueKind) {
        'Null' { return $false }
        'False' { return $false }
        'Object' { return @($El.EnumerateObject()).Count -gt 0 }
        'Array' { return $El.GetArrayLength() -gt 0 }
        'String' { return $El.GetString().Length -gt 0 }
        'Number' { return $El.GetDouble() -ne 0 }
        default { return $true }
    }
}

function Get-JsonString([System.Text.Json.JsonElement] $El) {
    if ($El.ValueKind -eq 'Null') { $null } else { $El.GetString() }
}

function Read-Json([byte[]] $Data) {
    # the Stream overload skips a UTF-8 BOM, as json.loads(bytes) does
    [System.Text.Json.JsonDocument]::Parse([System.IO.MemoryStream]::new($Data), [System.Text.Json.JsonDocumentOptions]::new())
}

# Compiler, FSharp.Core and runtime versions, from fsc's deps.json and runtimeconfig.json.
function Get-CompilerInfo($Files) {
    $deps = Read-Json $Files['fsc.deps.json']
    $rcDoc = Read-Json $Files['fsc.runtimeconfig.json']
    try {
        $targetName = $deps.RootElement.GetProperty('runtimeTarget').GetProperty('name').GetString()
        $target = $deps.RootElement.GetProperty('targets').GetProperty($targetName)
        $libs = [System.Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
        foreach ($p in $target.EnumerateObject()) {
            $parts = $p.Name.Split('/')
            if ($parts.Length -lt 2) { throw "fsc.deps.json: target entry '$($p.Name)' has no version" }
            $libs[$parts[0]] = $parts[1]
            # an assembly fsc's own manifest names must be there: without it fsc fails at run time
            $runtime = $p.Value.EnumerateObject() | Where-Object { $_.Name -ceq 'runtime' } | Select-Object -First 1
            if ($runtime) {
                foreach ($asm in $runtime.Value.EnumerateObject()) {
                    $file = $asm.Name.Substring($asm.Name.LastIndexOf('/') + 1)
                    if (-not $Files.ContainsKey($file)) { throw "fsc.deps.json names $file ($($p.Name)), which the compiler folder does not have" }
                }
            }
        }
        $rc = $rcDoc.RootElement.GetProperty('runtimeOptions')
        # TryGetProperty's out parameter does not bind from PowerShell (overloads on string and
        # spans): look the property up by enumeration instead
        $fw = $rc.EnumerateObject() | Where-Object { $_.Name -ceq 'framework' } | Select-Object -First 1 | ForEach-Object { $_.Value }
        if (-not ($null -ne $fw -and (Test-PyTruthy $fw))) {
            $fw = $rc.GetProperty('frameworks').EnumerateArray() | Select-Object -First 1
        }
        $lib = {
            param([string] $name)
            $v = $null
            if ($libs.TryGetValue($name, [ref] $v)) { $v } else { $null }
        }
        $runtime = New-Ordered
        $runtime['tfm'] = Get-JsonString $rc.GetProperty('tfm')
        $runtime['framework'] = Get-JsonString $fw.GetProperty('name')
        $runtime['version'] = Get-JsonString $fw.GetProperty('version')
        $info = New-Ordered
        $info['compilerVersion'] = & $lib 'Microsoft.FSharp.Compiler'
        $info['runtime'] = $runtime
        $info['fsharpCore'] = & $lib 'FSharp.Core'
        , $info
    }
    finally {
        $deps.Dispose()
        $rcDoc.Dispose()
    }
}

$NuspecTemplate = @'
<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://schemas.microsoft.com/packaging/2013/05/nuspec.xsd">
  <metadata minClientVersion="5.0">
    <id>{id}</id>
    <version>{version}</version>
    <authors>{authors}</authors>
    <license type="expression">MIT</license>
    <licenseUrl>https://licenses.nuget.org/MIT</licenseUrl>
    <readme>README.md</readme>
    <projectUrl>{repo}</projectUrl>
    <description>{description}</description>
    <tags>fsharp compiler fsc hermetic</tags>
    <developmentDependency>true</developmentDependency>
    <repository type="git" url="{repo}" />
  </metadata>
</package>

'@

$TargetsTemplate = @'
<Project>
  <!-- Points the F# targets at the packaged compiler (the SDK's props set these only when empty).
       Reference the package with PrivateAssets="all"; it has no lib/ so nothing is referenced. -->
  <PropertyGroup Condition="'$(XakeFSharpCompilerDisable)' != 'true'">
    <_XakeFSharpCompilerDir>$(MSBuildThisFileDirectory)../tools/fsharp/</_XakeFSharpCompilerDir>
    <!-- Windows cannot load the main (linux-x64) images: the variant of the process's architecture -->
    <_XakeFSharpCompilerRid Condition="$([MSBuild]::IsOSPlatform('Windows'))">win-$([System.Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture.ToString().ToLowerInvariant())</_XakeFSharpCompilerRid>
    <_XakeFSharpCompilerDir Condition="'$(_XakeFSharpCompilerRid)' != '' and Exists('$(MSBuildThisFileDirectory)../tools/fsharp-$(_XakeFSharpCompilerRid)/fsc.dll')">$(MSBuildThisFileDirectory)../tools/fsharp-$(_XakeFSharpCompilerRid)/</_XakeFSharpCompilerDir>
    <DotnetFscCompilerPath>"$(_XakeFSharpCompilerDir)fsc.dll"</DotnetFscCompilerPath>
    <DotnetFsiCompilerPath>"$(_XakeFSharpCompilerDir)fsi.dll"</DotnetFsiCompilerPath>
  </PropertyGroup>
</Project>

'@

$ContentTypesTemplate = @'
<?xml version="1.0" encoding="utf-8"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
  <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml" />
  <Default Extension="psmdcp" ContentType="application/vnd.openxmlformats-package.core-properties+xml" />
  <Default Extension="nuspec" ContentType="application/octet" />
  <Default Extension="dll" ContentType="application/octet" />
  <Default Extension="json" ContentType="application/octet" />
  <Default Extension="xml" ContentType="application/octet" />
  <Default Extension="targets" ContentType="application/octet" />
  <Default Extension="props" ContentType="application/octet" />
  <Default Extension="win32manifest" ContentType="application/octet" />
  <Default Extension="md" ContentType="application/octet" />
  <Default Extension="txt" ContentType="application/octet" />
</Types>

'@

$CorePropertiesTemplate = @'
<?xml version="1.0" encoding="utf-8"?>
<coreProperties xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns="http://schemas.openxmlformats.org/package/2006/metadata/core-properties">
  <dc:creator>{authors}</dc:creator>
  <dc:description>{description}</dc:description>
  <dc:identifier>{id}</dc:identifier>
  <version>{version}</version>
</coreProperties>

'@

$RelsTemplate = @'
<?xml version="1.0" encoding="utf-8"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Type="http://schemas.microsoft.com/packaging/2010/07/manifest" Target="/{id}.nuspec" Id="R0" />
  <Relationship Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" Target="/package/services/metadata/core-properties/nuget.psmdcp" Id="R1" />
</Relationships>

'@

# The here-strings above end with an empty line, so each text ends with exactly one "\n";
# Format-Template turns CRLF (a Windows checkout) into LF.

# The license and third-party notices of the SDK (its LICENSE.txt and ThirdPartyNotices.txt), as
# they go into the package; both are required.
$NoticeNames = [ordered] @{ 'LICENSE.txt' = 'LICENSE.txt'; 'ThirdPartyNotices.txt' = 'THIRD-PARTY-NOTICES.txt' }

function New-Package([string] $SdkVersion, [string] $Version, $Files, $Notices, $Source, [string] $OutDir, [string] $PackageId, $Variants = $null) {
    if (-not $Version) { $Version = $SdkVersion }
    foreach ($n in $NoticeNames.Keys) {
        if (-not $Notices.ContainsKey($n)) { Fail "SDK $($SdkVersion): no $n at the root of the SDK" }
    }
    $info = Get-CompilerInfo $Files

    $hashes = New-Ordered
    foreach ($k in (Get-SortedKeys $Files)) { $hashes[$k] = Get-Sha256 $Files[$k] }

    $packageInfo = New-Ordered
    $packageInfo['id'] = $PackageId
    $packageInfo['version'] = $Version
    $excluded = [string[]] @($ExcludedDirs)
    [Array]::Sort($excluded, [StringComparer]::Ordinal)
    $provenance = New-Ordered
    $provenance['package'] = $packageInfo
    $provenance['sdkVersion'] = $SdkVersion
    foreach ($k in $info.Keys) { $provenance[$k] = $info[$k] }
    $provenance['source'] = $Source
    $provenance['excluded'] = $excluded
    $noticeHashes = New-Ordered
    foreach ($n in $NoticeNames.Keys) { $noticeHashes[$NoticeNames[$n]] = Get-Sha256 $Notices[$n] }
    $provenance['notices'] = $noticeHashes
    # tools/fsharp/ only: what a revision must keep unchanged
    $provenance['files'] = $hashes
    # the other platforms' compilers (tools/fsharp-<rid>/): their source and their files' sha256
    if ($Variants -and $Variants.Count -gt 0) {
        $variantInfo = New-Ordered
        foreach ($rid in $Variants.Keys) {
            $v = $Variants[$rid]
            $vInfo = Get-CompilerInfo $v.Files
            if ($vInfo['compilerVersion'] -cne $info['compilerVersion']) {
                Fail "variant $($rid): compiler $($vInfo['compilerVersion']), the main one is $($info['compilerVersion'])"
            }
            $vHashes = New-Ordered
            foreach ($k in (Get-SortedKeys $v.Files)) { $vHashes[$k] = Get-Sha256 $v.Files[$k] }
            $entry = New-Ordered
            $entry['folder'] = "tools/fsharp-$rid"
            $entry['source'] = $v.Source
            $entry['files'] = $vHashes
            $variantInfo[$rid] = $entry
        }
        $provenance['variants'] = $variantInfo
    }

    $compiler = ConvertTo-PyStr $info['compilerVersion']
    $framework = ConvertTo-PyStr $info['runtime']['framework']
    $runtimeVersion = ConvertTo-PyStr $info['runtime']['version']
    $description = (
        'The F# compiler (fsc, fsi) of .NET SDK {0}, compiler {1}, ' +
        'repackaged unchanged from the official SDK; runs on {2} ' +
        '{3}+. Not an official Microsoft package: the file hashes and the ' +
        'SDK it came from are in provenance.json.') -f $SdkVersion, $compiler, $framework, $runtimeVersion
    $readme = '# ' + $PackageId + ' ' + $Version + "`n`n" + $description + "`n`n" +
        'MSBuild: `<PackageReference Include="' + $PackageId + '" Version="' + $Version +
        '" PrivateAssets="all" />` sets `DotnetFscCompilerPath` to `tools/fsharp/fsc.dll`.' + "`n"

    $nuspec = Format-Template $NuspecTemplate @{
        id = $PackageId; version = $Version; authors = (ConvertTo-XmlText $Authors)
        repo = $RepoUrl; description = (ConvertTo-XmlText $description)
    }
    $provenanceBytes = $Utf8.GetBytes((ConvertTo-PyJson $provenance) + "`n")

    $entries = New-FileMap
    $entries["$PackageId.nuspec"] = $Utf8.GetBytes($nuspec)
    $entries['[Content_Types].xml'] = $Utf8.GetBytes((Format-Template $ContentTypesTemplate @{}))
    $entries['_rels/.rels'] = $Utf8.GetBytes((Format-Template $RelsTemplate @{ id = $PackageId }))
    $entries['package/services/metadata/core-properties/nuget.psmdcp'] = $Utf8.GetBytes((Format-Template $CorePropertiesTemplate @{
        id = $PackageId; version = $Version; authors = (ConvertTo-XmlText $Authors); description = (ConvertTo-XmlText $description)
    }))
    $entries["build/$PackageId.targets"] = $Utf8.GetBytes((Format-Template $TargetsTemplate @{}))
    $entries['provenance.json'] = $provenanceBytes
    $entries['README.md'] = $Utf8.GetBytes($readme)
    foreach ($n in $NoticeNames.Keys) { $entries[$NoticeNames[$n]] = $Notices[$n] }
    foreach ($k in $Files.Keys) { $entries["tools/fsharp/$k"] = $Files[$k] }
    if ($Variants) {
        foreach ($rid in $Variants.Keys) {
            $vf = $Variants[$rid].Files
            foreach ($k in $vf.Keys) { $entries["tools/fsharp-$rid/$k"] = $vf[$k] }
        }
    }

    $outPath = Resolve-UserPath $OutDir
    [void] [System.IO.Directory]::CreateDirectory($outPath)
    $fileName = "$PackageId.$Version.nupkg"
    $nupkgShown = [System.IO.Path]::Combine($OutDir, $fileName)
    $nupkg = [System.IO.Path]::Combine($outPath, $fileName)

    $buf = [System.IO.MemoryStream]::new()
    $zip = [System.IO.Compression.ZipArchive]::new($buf, [System.IO.Compression.ZipArchiveMode]::Create, $true)
    try {
        foreach ($name in (Get-SortedKeys $entries)) {
            $entry = $zip.CreateEntry($name, [System.IO.Compression.CompressionLevel]::SmallestSize)
            $entry.LastWriteTime = $ZipDate
            $entry.ExternalAttributes = 0x1A4 -shl 16   # 0o644 << 16, as the Python packer wrote
            $s = $entry.Open()
            try { $data = $entries[$name]; $s.Write($data, 0, $data.Length) } finally { $s.Dispose() }
        }
    }
    finally { $zip.Dispose() }
    $bytes = $buf.ToArray()
    [System.IO.File]::WriteAllBytes($nupkg, $bytes)
    # beside it, for a reader that has no unzip at hand
    [System.IO.File]::WriteAllBytes($nupkg.Substring(0, $nupkg.Length - '.nupkg'.Length) + '.provenance.json', $provenanceBytes)

    '{0}: {1} files, {2} KiB, compiler {3}, runtime {4} {5}, fsc.dll {6}{7}, nupkg sha512 {8}{7}' -f `
        $nupkgShown, $Files.Count, [Math]::Floor($bytes.Length / 1024), $compiler, $framework, $runtimeVersion,
        $hashes['fsc.dll'].Substring(0, 12), $Ellipsis, (Get-Sha512 $bytes).Substring(0, 16)
}

# --- main

# One SDK archive: verified, read, and described (provenance.json's `source`).
function Read-Archive([string] $ArchiveFile, [string] $Url, [string] $Sha512) {
    $archivePath = Resolve-UserPath $ArchiveFile
    $fs = [System.IO.File]::OpenRead($archivePath)
    try { $digest = Get-Hex ([System.Security.Cryptography.SHA512]::HashData($fs)) } finally { $fs.Dispose() }
    if ($Sha512 -and $Sha512.ToLowerInvariant() -cne $digest) {
        Fail "$($ArchiveFile): sha512 $digest does not match the expected $Sha512"
    }
    $read = Read-SdkArchive $archivePath $ArchiveFile
    $source = New-Ordered
    $source['kind'] = 'sdk-archive'
    $source['url'] = $Url
    $source['file'] = [System.IO.Path]::GetFileName($ArchiveFile)
    # the platform the SDK's ReadyToRun images are compiled for: dotnet-sdk-<version>-<rid>.tar.gz
    $named = if ($Url) { [System.IO.Path]::GetFileName(([uri] $Url).AbsolutePath) } else { $source['file'] }
    $ridMatch = [regex]::Match($named, '^dotnet-sdk-.+?-((?:linux|linux-musl|osx|win)-[a-z0-9]+)\.(?:tar\.gz|zip)$')
    $source['rid'] = if ($ridMatch.Success) { $ridMatch.Groups[1].Value } else { $null }
    $source['sha512'] = $digest
    [pscustomobject] @{ Version = $read.Version; Files = $read.Files; Notices = $read.Notices; Source = $source }
}

if ($PSCmdlet.ParameterSetName -eq 'Archive') {
    $main = Read-Archive $Archive $ArchiveUrl $ArchiveSha512
    if ($VariantUrl.Count -notin 0, $VariantArchive.Count -or $VariantSha512.Count -notin 0, $VariantArchive.Count) {
        Fail '-VariantUrl and -VariantSha512 are parallel to -VariantArchive'
    }
    $variants = [ordered] @{}
    for ($i = 0; $i -lt $VariantArchive.Count; $i++) {
        $url = if ($VariantUrl.Count) { $VariantUrl[$i] } else { '' }
        $sha = if ($VariantSha512.Count) { $VariantSha512[$i] } else { '' }
        $v = Read-Archive $VariantArchive[$i] $url $sha
        if ($v.Version -cne $main.Version) { Fail "$($VariantArchive[$i]): SDK $($v.Version), the main archive is $($main.Version)" }
        $rid = $v.Source['rid']
        if (-not $rid) { Fail "$($VariantArchive[$i]): no platform in its name (dotnet-sdk-<version>-<rid>)" }
        if ($rid -ceq $main.Source['rid'] -or $variants.Contains($rid)) { Fail "variant $($rid): given twice" }
        $variants[$rid] = $v
    }
    New-Package $main.Version $Version $main.Files $main.Notices $main.Source $Out $Id $variants
    exit 0
}

$dirs = [System.Collections.Generic.List[string]]::new()
if ($PSCmdlet.ParameterSetName -eq 'SdkDir') {
    # os.path.abspath: absolute, normalized, no trailing separator
    $dirs.Add([System.IO.Path]::TrimEndingDirectorySeparator([System.IO.Path]::GetFullPath((Resolve-UserPath $SdkDir))))
}
else {
    $sdks = Get-InstalledSdks
    if ($AllInstalled) {
        foreach ($d in $sdks.Values) { $dirs.Add($d) }
    }
    else {
        $missing = @($Sdk | Where-Object { -not $sdks.Contains($_) })
        if ($missing.Count -gt 0) {
            Fail "not installed: $($missing -join ', ') (installed: $(@($sdks.Keys) -join ', '))"
        }
        foreach ($v in $Sdk) { $dirs.Add($sdks[$v]) }
    }
}
if ($Version -and $dirs.Count -ne 1) { Fail '-Version names the package version of one SDK; give one' }
foreach ($d in $dirs) {
    # not $version: PowerShell names are case-insensitive, and $Version is the parameter
    $sdkVersion = [System.IO.Path]::GetFileName($d.TrimEnd([char] '/'))
    $files = Read-SdkFolder ([System.IO.Path]::Combine($d, 'FSharp'))
    # <dotnet root>/sdk/<version>: the notices are at the root
    $root = [System.IO.Path]::GetDirectoryName([System.IO.Path]::GetDirectoryName($d))
    $notices = New-FileMap
    foreach ($n in $NoticeNames.Keys) {
        $f = [System.IO.Path]::Combine($root, $n)
        if ([System.IO.File]::Exists($f)) { $notices[$n] = [System.IO.File]::ReadAllBytes($f) }
    }
    $source = New-Ordered
    $source['kind'] = 'installed-sdk'
    $source['path'] = $d
    $source['rid'] = [System.Runtime.InteropServices.RuntimeInformation]::RuntimeIdentifier
    New-Package $sdkVersion $Version $files $notices $source $Out $Id
}
