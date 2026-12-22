# xake-fsharp-compiler-pack

The F# compiler of official .NET SDKs, repackaged unchanged as NuGet packages,
**`Xake.FSharp.Compiler`**, so that a build can take `fsc.dll` from its package folder (restored and
verified by hash) instead of from whatever .NET SDK the machine has. Made for
[Xake.Dotnet](https://github.com/OlegZee/Xake.Dotnet)'s `fsc { toolset }` / `FSC_TOOLSET`; usable from
MSBuild too. Not an official Microsoft package: Microsoft publishes no current F# compiler package
(C# has `Microsoft.Net.Compilers.Toolset`; this is the F# counterpart for hermetic builds).

## The package

```
tools/fsharp/**              the linux-x64 SDK's FSharp/ folder, byte for byte (library-packs/ left out)
tools/fsharp-win-x64/**      the same from the win-x64 SDK, for Windows on x64
tools/fsharp-win-arm64/**    the same from the win-arm64 SDK, for Windows on arm64
build/Xake.FSharp.Compiler.targets   sets DotnetFscCompilerPath / DotnetFsiCompilerPath (MSBuild)
provenance.json              the SDK version, compiler and runtime versions, the source archives
                             (URL, sha512, platform), the sha256 of every compiler file
                             (`files`: tools/fsharp/; `variants`: tools/fsharp-<rid>/)
LICENSE.txt, THIRD-PARTY-NOTICES.txt   the SDK's own, from the archive root
README.md
```

No `lib/`: referencing the package adds no assembly reference.

- **Runtime.** `fsc.dll` runs on the .NET runtime the SDK shipped with (`provenance.json`,
  `runtime`), the latest installed patch of that major.minor.

### Platforms

The SDK's compiler assemblies are ReadyToRun images: IL, the same for every platform, plus native
code compiled in advance for one OS and architecture. Which images a platform can load decides
what the package carries:

| Machine | Runs | How |
|---|---|---|
| Linux x64 | `tools/fsharp/` (linux-x64) | natively |
| Linux arm64, macOS | `tools/fsharp/` | with `DOTNET_ReadyToRun=0`: the native code is ignored, the IL goes through the JIT; a slower start |
| Windows x64 | `tools/fsharp-win-x64/` | natively |
| Windows arm64 | `tools/fsharp-win-arm64/` | natively |

- **Windows** loads an image that carries native code through its own loader, which checks the OS
  and architecture in the PE header even with ReadyToRun off (`BadImageFormatException`): each
  Windows architecture needs its own cut.
- **Linux and macOS** load images with .NET's own code, so with ReadyToRun off a foreign one can
  do. The layout still matters: Windows images align sections to 4 KB, and on Apple Silicon
  (16 KB memory pages) those with a section off a 16 KB boundary did not load on macOS 27
  ("The data is invalid"), so fsc failed. The Linux images load there.
- **The output is the same** everywhere: every build compiles the same source on all of these and
  requires identical bytes.
- **Lock files** name `tools/fsharp/fsc.dll` and its hash on every OS, so they are equal across
  OSes. On Windows, Xake.Dotnet runs the variant after checking its files against
  `provenance.json`. It also sets `DOTNET_ReadyToRun=0` where needed.

### Versions and revisions

- The package version is the **SDK version**: `10.0.405` holds the compiler of SDK 10.0.405.
- A packaging fix (a file around the compiler, never the compiler) is a **revision**, a fourth
  part: `10.0.405.1`, `10.0.405.2`. `tools/fsharp/` of every revision is byte-identical to the
  base's; the release workflow refuses a revision whose compiler files differ from the previous one.
- A prerelease SDK (`11.0.100-preview.3.26100.1`) gives a prerelease package of the same version,
  without revisions.

### Using it

Xake.Dotnet (a bare SDK version takes its latest revision; four parts are exact):

```fsharp
var "FSC_TOOLSET" "10.0.405"            // or per block: fsc { ...; toolset "10.0.405" }
```

MSBuild:

```xml
<PackageReference Include="Xake.FSharp.Compiler" Version="10.0.405" PrivateAssets="all" />
```

The package's `build/` targets take the Windows variants by themselves. On Linux arm64 and macOS,
MSBuild users set `DOTNET_ReadyToRun=0` in the environment of the build
themselves: the F# targets hand the `Fsc` task no environment of their own.

### Checking a package

The release page of every version lists the SDK archive, its sha512 (as the official release
metadata gives it), the `fsc.dll` hash, the nupkg sha512 and the toolchain that packed it; the
nupkg carries a GitHub build provenance attestation:

```bash
gh attestation verify Xake.FSharp.Compiler.10.0.405.nupkg --repo OlegZee/xake-fsharp-compiler-pack
```

To check the files against Microsoft's archive: download the archive named in `provenance.json`,
verify its sha512, and compare the sha256 of `sdk/<version>/FSharp/*` with `provenance.json`'s
`files`.

## Publishing

Publishing is a GitHub release whose **tag is the package version**, in NuGet's normal form
(`10.0.405`, `10.0.405.1`; not `v10.0.405`, not `10.0.405.0`). Two steps, so that nothing reaches
nuget.org before you have seen it (a package on nuget.org can be unlisted, never deleted):

1. **Build: create the release as a pre-release.**

   ```bash
   gh release create 10.0.405 --repo OlegZee/xake-fsharp-compiler-pack --prerelease \
     --title "Xake.FSharp.Compiler 10.0.405" --notes "Building."
   ```

   The `release` workflow (`.github/workflows/release.yml`) looks the SDK up in the official
   release metadata (`releases-index.json` -> the channel's `releases.json`), downloads its
   linux-x64, win-x64 and win-arm64 archives, verifies their sha512, packs twice and checks both nupkgs are
   identical, checks a revision against the previous one, compiles the same source with the
   packaged compiler on linux-x64, linux-arm64, osx-arm64, win-x64 and win-arm64
   (`scripts/smoke.ps1`), builds a project through the package's MSBuild targets on each
   (`scripts/smoke-msbuild.ps1`: the right compiler folder must run) and requires identical
   output, then attests the nupkg, attaches the nupkg, its `.sha512` and `provenance.json` to the
   release and writes the summary into the release notes.

2. **Publish: turn the pre-release into a full release** once its assets look right.

   ```bash
   gh release edit 10.0.405 --repo OlegZee/xake-fsharp-compiler-pack --prerelease=false --latest=false
   ```

   The workflow verifies the attached nupkg against its `.sha512` and pushes that same file to
   nuget.org (`--skip-duplicate`), then notes the publication in the release.

A release created directly as a full release builds and publishes in one run. A failed build
leaves the release without assets: delete it with its tag
(`gh release delete 10.0.405 --cleanup-tag --yes`) and create it again.

**A build without a release** (nothing attached, nothing published; the nupkg is a workflow
artifact): Actions -> release -> Run workflow, or

```bash
gh workflow run release --repo OlegZee/xake-fsharp-compiler-pack -f version=10.0.405
```

### One-time setup

Publishing uses nuget.org's [Trusted Publishing](https://learn.microsoft.com/en-us/nuget/nuget-org/trusted-publishing):
no API key is stored; the `publish` job exchanges its GitHub OIDC token for a one-hour key.

- **GitHub**, Settings -> Environments: an environment named `nuget`. Optional: yourself as a
  required reviewer (a push then waits for your approval; leave "Prevent self-review" off). If
  you restrict deployment branches and tags, allow the version tags (`*.*.*`): the job runs on
  the release's tag.
- **nuget.org**, user menu -> Trusted Publishing, a policy owned by `olegz`:

  | Field | Value |
  |---|---|
  | Repository Owner | `OlegZee` |
  | Repository | `xake-fsharp-compiler-pack` |
  | Workflow File | `release.yml` |
  | Environment | `nuget` |
  | Scopes | push new packages and new versions (the first publish creates the package) |
  | Glob | `Xake.FSharp.Compiler` |

  Renaming the repository, the workflow file or the environment needs the policy changed too. If
  the policy does not match, the `NuGet login` step fails and nothing is pushed: fix the policy
  and re-run the failed job.
- Optional: ask nuget.org to reserve the `Xake.` id prefix for the owner's account.

### The packer's toolchain

The nupkg's file contents do not depend on what runs the packer, but its compressed bytes do (the
deflate implementation of the .NET runtime). The workflow therefore pins its toolchain
(`PACK_DOTNET_SDK`, `PACK_POWERSHELL` in the workflow), installs that SDK privately and fails if
PowerShell runs on anything else; the release notes record it. Changing the pins changes the
bytes of packages built from then on, never of published ones.

## Packing locally

`pack.ps1` (PowerShell 7.4+) is what the workflow runs. Locally, for trials only: a package cut
from an installed SDK is that platform's ReadyToRun build, not the published one.

```powershell
./pack.ps1 -Archive dotnet-sdk-10.0.405-linux-x64.tar.gz -ArchiveUrl <url> -ArchiveSha512 <sha512> `
          -VariantArchive dotnet-sdk-10.0.405-win-x64.zip, dotnet-sdk-10.0.405-win-arm64.zip `
          -VariantUrl <url>, <url> -VariantSha512 <sha512>, <sha512>
./pack.ps1 -Sdk 10.0.405 -Out feed                      # an installed SDK
./pack.ps1 -Sdk 10.0.405 -Version 10.0.405.1 -Out feed  # a revision
./scripts/resolve.ps1 -PackageVersion 10.0.405 -Rid win-x64   # the archive URL and sha512 for a version
./scripts/smoke.ps1 -PackageDir feed-one-package -Out smoke   # compile with a built package here
Get-Help ./pack.ps1 -Full
```

## License

The scripts: MIT ([LICENSE](LICENSE)). The packaged compiler: the .NET SDK's license and
third-party notices, carried in every package.
