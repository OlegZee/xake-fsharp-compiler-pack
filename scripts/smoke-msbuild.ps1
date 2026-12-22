<#
.SYNOPSIS
Builds a small F# project with `dotnet build` and a built package referenced, on this machine.

.DESCRIPTION
Checks the package's build/ targets: the compiler MSBuild runs must be the package's, from
tools/fsharp-<rid>/ where the package has this platform's variant (Windows on arm64), else from
tools/fsharp/. On Linux and macOS the build runs with DOTNET_ReadyToRun=0, as the README tells
MSBuild users to. Needs a .NET SDK on the machine.
#>
#requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $PackageDir
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$nupkg = @(Get-ChildItem -Path $PackageDir -Filter '*.nupkg' -File)
if ($nupkg.Count -ne 1) { throw "$($PackageDir): expected one .nupkg, found $($nupkg.Count)" }
if ($nupkg[0].Name -notmatch '^(.+?)\.(\d+\.\d+\.\d+(?:\.\d+)?(?:-[0-9A-Za-z.-]+)?)\.nupkg$') { throw "$($nupkg[0].Name): not <id>.<version>.nupkg" }
$id, $version = $Matches[1], $Matches[2]

$hostRid = [System.Runtime.InteropServices.RuntimeInformation]::RuntimeIdentifier
$zip = [System.IO.Compression.ZipFile]::OpenRead($nupkg[0].FullName)
try { $hasVariant = @($zip.Entries | Where-Object { $_.FullName.StartsWith("tools/fsharp-$hostRid/", [StringComparison]::Ordinal) }).Count -gt 0 }
finally { $zip.Dispose() }
$expected = if ($hasVariant) { "tools/fsharp-$hostRid/fsc.dll" } else { 'tools/fsharp/fsc.dll' }

$work = Join-Path ([System.IO.Path]::GetTempPath()) ('msbuild-smoke-' + [guid]::NewGuid().ToString('N'))
[void] (New-Item -ItemType Directory -Force -Path $work)
$feed = [System.IO.Path]::GetFullPath($PackageDir)
Set-Content -Path (Join-Path $work 'NuGet.config') -Value @"
<configuration>
  <packageSources>
    <clear />
    <add key="built" value="$feed" />
    <add key="nuget.org" value="https://api.nuget.org/v3/index.json" />
  </packageSources>
</configuration>
"@
Set-Content -Path (Join-Path $work 'smoke.fsproj') -Value @"
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup><TargetFramework>netstandard2.0</TargetFramework></PropertyGroup>
  <ItemGroup>
    <PackageReference Include="$id" Version="$version" PrivateAssets="all" />
    <Compile Include="smoke.fs" />
  </ItemGroup>
</Project>
"@
Set-Content -Path (Join-Path $work 'smoke.fs') -Value "module Smoke`nlet answer = 42`n"

if (-not $IsWindows) { $env:DOTNET_ReadyToRun = '0' }
$log = & dotnet build (Join-Path $work 'smoke.fsproj') -v:n --packages (Join-Path $work 'packages') 2>&1 | Out-String
if ($LASTEXITCODE -ne 0) { $log; throw "dotnet build failed ($hostRid)" }
$ran = [regex]::Match($log, '[^\s"]*fsc\.dll')
if (-not $ran.Success) { $log; throw 'no fsc.dll command line in the build log' }
$path = $ran.Value.Replace('\', '/')
"host: $hostRid; MSBuild ran $path"
if (-not $path.EndsWith($expected, [StringComparison]::OrdinalIgnoreCase) -or $path -notmatch [regex]::Escape($id.ToLowerInvariant())) {
    throw "expected the package's $expected"
}
Remove-Item -Recurse -Force $work
