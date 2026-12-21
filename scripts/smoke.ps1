<#
.SYNOPSIS
Compiles a small F# library with the compiler of a built package, on this machine.

.DESCRIPTION
The package's tools/fsharp/ files are the ReadyToRun images of one platform (read from fsc.dll's
PE header). On any other platform the runtime refuses that native code, so the compiler is run
with DOTNET_ReadyToRun=0 there, as Xake.Dotnet does; the output does not depend on it.

The compile is deterministic and machine-independent (explicit netstandard and FSharp.Core
references from nuget.org, --pathmap), so every platform must produce the same bytes. Writes
smoke.dll, smoke.sha256 and smoke.txt (what ran) into -Out.
#>
#requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $PackageDir,
    [Parameter(Mandatory)] [string] $Out,
    [string] $FSharpCoreVersion = '8.0.100',
    [string] $NetStandardVersion = '2.0.3'
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$nupkg = @(Get-ChildItem -Path $PackageDir -Filter '*.nupkg' -File)
if ($nupkg.Count -ne 1) { throw "$($PackageDir): expected one .nupkg, found $($nupkg.Count)" }
$Out = [System.IO.Path]::GetFullPath($Out)
$work = Join-Path ([System.IO.Path]::GetTempPath()) ('smoke-' + [guid]::NewGuid().ToString('N'))
[void] (New-Item -ItemType Directory -Force -Path $Out, $work)
# the real path, so that --pathmap matches what fsc sees (macOS: /var is a link to /private/var)
if (-not $IsWindows) { $work = (& realpath $work).Trim() }

function Expand-Entries([string] $Zip, [string] $Prefix, [string] $Dest) {
    $z = [System.IO.Compression.ZipFile]::OpenRead($Zip)
    try {
        foreach ($e in $z.Entries) {
            if (-not $e.FullName.StartsWith($Prefix, [StringComparison]::Ordinal) -or $e.FullName.EndsWith('/')) { continue }
            $target = Join-Path $Dest $e.FullName.Substring($Prefix.Length)
            [void] [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($target))
            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($e, $target, $true)
        }
    }
    finally { $z.Dispose() }
}

function Get-Package([string] $Id, [string] $Version) {
    $lower = $Id.ToLowerInvariant()
    $file = Join-Path $work "$lower.$Version.nupkg"
    Invoke-WebRequest -Uri "https://api.nuget.org/v3-flatcontainer/$lower/$Version/$lower.$Version.nupkg" -OutFile $file
    $file
}

# the compiler: this platform's variant (tools/fsharp-<rid>/) when the package has one, else the
# main one (tools/fsharp/)
$hostRid = [System.Runtime.InteropServices.RuntimeInformation]::RuntimeIdentifier
$compiler = Join-Path $work 'fsharp'
$folder = "tools/fsharp-$hostRid/"
$zip = [System.IO.Compression.ZipFile]::OpenRead($nupkg[0].FullName)
try { $hasVariant = @($zip.Entries | Where-Object { $_.FullName.StartsWith($folder, [StringComparison]::Ordinal) }).Count -gt 0 }
finally { $zip.Dispose() }
if (-not $hasVariant) { $folder = 'tools/fsharp/' }
Expand-Entries $nupkg[0].FullName $folder $compiler
# the platform fsc.dll's ReadyToRun code is for, from its PE header (Machine = architecture XOR an
# OS mask); $null when it is IL only
function Get-ReadyToRunTarget([string] $Path) {
    $fs = [System.IO.File]::OpenRead($Path)
    try {
        $pe = [System.Reflection.PortableExecutable.PEReader]::new($fs)
        $h = $pe.PEHeaders
        if ($h.CorHeader.ManagedNativeHeaderDirectory.Size -eq 0) { return $null }
        $machine = [int] $h.CoffHeader.Machine
    }
    finally { $fs.Dispose() }
    $arches = @{ 0x8664 = 'x64'; 0xAA64 = 'arm64'; 0x14C = 'x86'; 0x1C4 = 'arm' }
    $oses = [ordered] @{ 'win' = 0; 'osx' = 0x4644; 'linux' = 0x7B79; 'freebsd' = 0xADC4; 'netbsd' = 0x1993 }
    foreach ($os in $oses.Keys) {
        $arch = $arches[$machine -bxor $oses[$os]]
        if ($arch) { return "$os-$arch" }
    }
    throw "$($Path): unknown ReadyToRun machine 0x$($machine.ToString('X4'))"
}
$packageRid = Get-ReadyToRunTarget (Join-Path $compiler 'fsc.dll')

# the references
$refs = Join-Path $work 'refs'
Expand-Entries (Get-Package 'FSharp.Core' $FSharpCoreVersion) 'lib/netstandard2.0/' $refs
Expand-Entries (Get-Package 'NETStandard.Library' $NetStandardVersion) 'build/netstandard2.0/ref/' $refs

$src = Join-Path $work 'smoke.fs'
Set-Content -Path $src -NoNewline -Value ("module Smoke`n`n" +
    "type Shape =`n    | Circle of radius: float`n    | Rect of width: float * height: float`n`n" +
    "let area = function`n    | Circle r -> System.Math.PI * r * r`n    | Rect (w, h) -> w * h`n`n" +
    "let squares n = [ for i in 1 .. n -> i * i ] |> List.sum`n`n" +
    "let describe (s: Shape) = sprintf `"%A has area %.2f`" s (area s)`n")

$dll = Join-Path $Out 'smoke.dll'
$fscArgs = @(
    (Join-Path $compiler 'fsc.dll'), '--nologo', '--noframework', '--deterministic+', '--debug-', '--optimize+',
    '--target:library', '--targetprofile:netstandard', "--pathmap:$work=/smoke",
    ('-r:' + (Join-Path $refs 'netstandard.dll')), ('-r:' + (Join-Path $refs 'FSharp.Core.dll')),
    "-o:$dll", $src
)

$foreign = $packageRid -and ($packageRid -cne $hostRid)
if ($foreign) { $env:DOTNET_ReadyToRun = '0' }
$runtime = (& dotnet --list-runtimes | Select-String 'Microsoft.NETCore.App' | ForEach-Object { $_.Line }) -join '; '
# fsc records its working directory in the F# signature data: run it in the mapped folder
Push-Location $work
try { & dotnet @fscArgs } finally { Pop-Location }
if ($LASTEXITCODE -ne 0) { throw "fsc exited with $LASTEXITCODE (package ReadyToRun for $packageRid, host $hostRid)" }

$hash = (Get-FileHash -Algorithm SHA256 $dll).Hash.ToLowerInvariant()
# LF on every OS: the files are compared as text across platforms
[System.IO.File]::WriteAllText((Join-Path $Out 'smoke.sha256'), "$hash`n")
Set-Content -Path (Join-Path $Out 'smoke.txt') -Value @(
    "package: $($nupkg[0].Name), $folder (ReadyToRun for $packageRid)"
    "host: $hostRid; DOTNET_ReadyToRun=$(if ($foreign) { '0' } else { 'default' })"
    "runtimes: $runtime"
    "smoke.dll sha256: $hash"
)
Get-Content (Join-Path $Out 'smoke.txt')
Remove-Item -Recurse -Force $work
