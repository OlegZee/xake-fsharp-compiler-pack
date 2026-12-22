<#
.SYNOPSIS
Turns a package version (a release tag) into the SDK archive to pack.

.DESCRIPTION
The package version is the SDK version (10.0.405), or the SDK version with a packaging revision
(10.0.405.1); a leading "v" is dropped. A prerelease SDK (11.0.100-preview.3.26100.1) has no
revision. The archive is the SDK's -Rid archive (win-x64 .zip by default; .tar.gz for linux-* and
osx-*) from the official release metadata
(releases-index.json -> the channel's releases.json -> releases[].sdks[]), with its sha512.

Writes one JSON object to stdout:
  packageVersion, sdkVersion, revision (0 for none), previousVersion (the revision before, or
  null), url, sha512, runtimeVersion, runtimeChannel (10.0.x). With -GitHubOutput, also appends key=value lines to
  $env:GITHUB_OUTPUT.
#>
#requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $PackageVersion,
    [string] $Rid = 'win-x64',
    [switch] $GitHubOutput,
    # prepended to every key written to GITHUB_OUTPUT (to resolve several platforms in one step)
    [string] $OutputPrefix = ''
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$MetadataRoot = 'https://builds.dotnet.microsoft.com/dotnet/release-metadata'

$v = $PackageVersion.Trim()
if ($v.StartsWith('v')) { $v = $v.Substring(1) }

if ($v -match '^(\d+)\.(\d+)\.(\d+)(?:\.(\d+))?$') {
    $sdk = '{0}.{1}.{2}' -f $Matches[1], $Matches[2], $Matches[3]
    $revision = if ($Matches[4]) { [int] $Matches[4] } else { 0 }
}
elseif ($v -match '^(\d+)\.(\d+)\.(\d+)-[0-9A-Za-z.-]+$') {
    $sdk = $v
    $revision = 0
}
else {
    throw "'$PackageVersion' is not a package version: <sdk version> or <sdk version>.<revision>"
}
# NuGet's normal form: a zero revision is dropped (10.0.405.0 is 10.0.405)
$packageVersion = if ($revision -gt 0) { "$sdk.$revision" } else { $sdk }
$previous = if ($revision -gt 1) { "$sdk.$($revision - 1)" } elseif ($revision -eq 1) { $sdk } else { $null }

$channel = ($sdk -split '[.-]')[0..1] -join '.'
$index = Invoke-RestMethod "$MetadataRoot/releases-index.json"
$entry = $index.'releases-index' | Where-Object { $_.'channel-version' -eq $channel } | Select-Object -First 1
if (-not $entry) { throw "no .NET channel $channel in the release metadata" }
$releases = Invoke-RestMethod $entry.'releases.json'

$found = $null
foreach ($r in $releases.releases) {
    $sdks = @()
    if ($r.PSObject.Properties['sdks'] -and $r.sdks) { $sdks += $r.sdks }
    elseif ($r.PSObject.Properties['sdk'] -and $r.sdk) { $sdks += $r.sdk }
    foreach ($s in $sdks) {
        if ($s.version -ceq $sdk) { $found = $s; break }
    }
    if ($found) { break }
}
if (-not $found) { throw "SDK $sdk is not in the $channel release metadata ($($entry.'releases.json'))" }

$ext = if ($Rid.StartsWith('win-')) { '.zip' } else { '.tar.gz' }
$file = $found.files | Where-Object { $_.rid -eq $Rid -and $_.name.EndsWith($ext) } | Select-Object -First 1
if (-not $file) { throw "SDK $($sdk): no $Rid $ext in the release metadata" }

$result = [ordered] @{
    packageVersion  = $packageVersion
    sdkVersion      = $sdk
    revision        = $revision
    previousVersion = $previous
    rid             = $Rid
    archiveName     = $file.name
    url             = $file.url
    sha512          = $file.hash.ToLowerInvariant()
    runtimeVersion  = $found.'runtime-version'
    # the runtime the compiler needs, as a setup-dotnet version: <major>.<minor>.x
    runtimeChannel  = ((($found.'runtime-version') -split '[.-]')[0..1] -join '.') + '.x'
}
$result | ConvertTo-Json -Compress

if ($GitHubOutput) {
    $lines = foreach ($k in $result.Keys) { '{0}{1}={2}' -f $OutputPrefix, $k, $result[$k] }
    Add-Content -Path $env:GITHUB_OUTPUT -Value $lines
}
