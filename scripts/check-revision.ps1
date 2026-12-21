<#
.SYNOPSIS
Fails unless a packaging revision carries the same compiler as the revision before it.

.DESCRIPTION
A revision (10.0.405.1) may change the packaging only: its provenance.json must name the same
SDK and list exactly the same tools/fsharp/ and tools/fsharp-<rid>/ files with the same sha256
as the previous one's.
#>
#requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $Provenance,
    [Parameter(Mandatory)] [string] $Previous
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$new = Get-Content -Raw $Provenance | ConvertFrom-Json -AsHashtable
$old = Get-Content -Raw $Previous | ConvertFrom-Json -AsHashtable

$problems = [System.Collections.Generic.List[string]]::new()
if ($new.sdkVersion -cne $old.sdkVersion) {
    $problems.Add("sdkVersion: $($old.sdkVersion) -> $($new.sdkVersion)")
}
foreach ($k in $old.files.Keys) {
    if (-not $new.files.ContainsKey($k)) { $problems.Add("- tools/fsharp/$k") }
    elseif ($new.files[$k] -cne $old.files[$k]) { $problems.Add("~ tools/fsharp/$k") }
}
foreach ($k in $new.files.Keys) {
    if (-not $old.files.ContainsKey($k)) { $problems.Add("+ tools/fsharp/$k") }
}
# the other platforms' compilers, tools/fsharp-<rid>/
$oldVariants = if ($old.ContainsKey('variants')) { $old.variants } else { @{} }
$newVariants = if ($new.ContainsKey('variants')) { $new.variants } else { @{} }
foreach ($rid in @($oldVariants.Keys) + @($newVariants.Keys) | Sort-Object -Unique) {
    if (-not $newVariants.ContainsKey($rid)) { $problems.Add("- tools/fsharp-$rid/"); continue }
    if (-not $oldVariants.ContainsKey($rid)) { $problems.Add("+ tools/fsharp-$rid/"); continue }
    $o = $oldVariants[$rid].files; $n = $newVariants[$rid].files
    foreach ($k in @($o.Keys) + @($n.Keys) | Sort-Object -Unique) {
        if (-not $n.ContainsKey($k)) { $problems.Add("- tools/fsharp-$rid/$k") }
        elseif (-not $o.ContainsKey($k)) { $problems.Add("+ tools/fsharp-$rid/$k") }
        elseif ($n[$k] -cne $o[$k]) { $problems.Add("~ tools/fsharp-$rid/$k") }
    }
}
if ($problems.Count -gt 0) {
    Write-Error ("$($new.package.version) changes the compiler of $($old.package.version):`n" + ($problems -join "`n"))
    exit 1
}
"$($new.package.version): tools/fsharp/ identical to $($old.package.version) ($($new.files.Count) files)"
