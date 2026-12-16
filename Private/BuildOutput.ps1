function Test-IsBuildCommand {
    param([string]$PrimaryCommand)
    $buildCommands = @('build', 'b', 'run', 'r', 'test', 't', 'bench', 'install')
    return $buildCommands -contains $PrimaryCommand
}

function Get-BuildProfile {
    param([string[]]$ArgsList)

    $ArgsList = Normalize-ArgsList $ArgsList
    for ($i = 0; $i -lt $ArgsList.Count; $i++) {
        $arg = $ArgsList[$i]
        if ($arg -eq '--release' -or $arg -eq '-r') { return 'release' }
        if ($arg -eq '--profile') {
            if ($i + 1 -lt $ArgsList.Count) { return $ArgsList[$i + 1] }
        }
        if ($arg -like '--profile=*') {
            return $arg.Substring(10)
        }
    }

    if ($env:CARGO_PROFILE) { return $env:CARGO_PROFILE }
    return 'debug'
}

function Resolve-CargoProjectRoot {
    [CmdletBinding()]
    param(
        [string]$Path = (Get-Location).Path
    )

    $resolvedPath = try {
        if (Test-Path -LiteralPath $Path) {
            (Resolve-Path -LiteralPath $Path -ErrorAction Stop).Path
        } else {
            [System.IO.Path]::GetFullPath($Path)
        }
    } catch {
        [System.IO.Path]::GetFullPath($Path)
    }

    $current = if (Test-Path -LiteralPath $resolvedPath -PathType Container) {
        $resolvedPath
    } else {
        Split-Path -Parent $resolvedPath
    }

    while ($current) {
        if (Test-Path -LiteralPath (Join-Path $current 'Cargo.toml')) {
            return $current
        }

        $parent = Split-Path -Parent $current
        if (-not $parent -or $parent -eq $current) {
            break
        }
        $current = $parent
    }

    return $resolvedPath
}

function Get-LocalCargoTargetRoot {
    [CmdletBinding()]
    param(
        [string]$ProjectRoot = (Get-Location).Path
    )

    $resolvedRoot = Resolve-CargoProjectRoot -Path $ProjectRoot
    return Join-Path $resolvedRoot 'target'
}

function Get-ExplicitTargetDir {
    # The directory the caller asked for with --target-dir, or $null. cargo puts its output there and
    # nowhere else, so neither AutoCopy nor the post-build nextest run may touch another target dir.
    param([string[]]$ArgsList)

    if (-not $ArgsList) { return $null }
    for ($i = 0; $i -lt $ArgsList.Count; $i++) {
        # After a bare `--` the arguments belong to the program that `cargo run` or the test harness runs.
        if ($ArgsList[$i] -eq '--') { break }
        if ($ArgsList[$i] -eq '--target-dir' -and $i + 1 -lt $ArgsList.Count) { return $ArgsList[$i + 1] }
        if ($ArgsList[$i] -like '--target-dir=*') { return $ArgsList[$i].Substring('--target-dir='.Length) }
    }
    return $null
}

function Resolve-CargoOutputDirectory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Profile,
        [string[]]$ArgsList,
        [string]$ProjectRoot = (Get-Location).Path,
        [string]$TargetRoot
    )

    $resolvedTargetRoot = if ($TargetRoot) {
        $TargetRoot
    } else {
        Get-LocalCargoTargetRoot -ProjectRoot $ProjectRoot
    }

    $targetTriple = Get-TargetFromArgs $ArgsList
    if ($targetTriple) {
        return Join-Path (Join-Path $resolvedTargetRoot $targetTriple) $Profile
    }

    return Join-Path $resolvedTargetRoot $Profile
}

function Get-PackageNames {
    param([string]$ManifestPath)

    $names = @()
    if (-not (Test-Path $ManifestPath)) { return $names }

    try {
        $content = Get-Content -Path $ManifestPath -Raw

        # Match [package] name = "..."
        if ($content -match '\[package\]\s*[\r\n]+(?:[^\[]*?)name\s*=\s*"([^"]+)"') {
            $names += $Matches[1]
        }

        # Match [[bin]] name = "..."
        $binMatches = [regex]::Matches($content, '\[\[bin\]\]\s*[\r\n]+(?:[^\[]*?)name\s*=\s*"([^"]+)"')
        foreach ($match in $binMatches) {
            $names += $match.Groups[1].Value
        }

        # Also get workspace members if this is a workspace
        if ($content -match 'members\s*=\s*\[([^\]]+)\]') {
            $membersStr = $Matches[1]
            $memberDirs = [regex]::Matches($membersStr, '"([^"]+)"')
            foreach ($memberMatch in $memberDirs) {
                $memberPath = Join-Path (Split-Path $ManifestPath -Parent) $memberMatch.Groups[1].Value
                $memberManifest = Join-Path $memberPath 'Cargo.toml'
                if (Test-Path $memberManifest) {
                    $names += Get-PackageNames $memberManifest
                }
            }
        }
    } catch {
        Write-Debug "[BuildOutput] Failed to parse $ManifestPath : $_"
    }

    return $names | Select-Object -Unique
}

function Get-CargoMetadataJson {
    <#
    .SYNOPSIS
    Returns the JSON of `cargo metadata --no-deps` for a manifest, or $null when cargo cannot produce it.
    .DESCRIPTION
    Runs through rustup like every other CargoTools cargo call. `--no-deps` lists the workspace's own packages
    only, so nothing is downloaded and nothing is built. A missing rustup, a manifest with no targets and a cargo
    error all return $null, and the caller falls back to reading the manifest.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ManifestPath)

    try {
        $rustup = Get-RustupPath
        if (-not $rustup -or -not (Test-Path -LiteralPath $rustup)) { return $null }
        $toolchain = Resolve-CargoToolchain -RustupPath $rustup
        $json = & $rustup run $toolchain cargo metadata --no-deps --format-version 1 --manifest-path $ManifestPath 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $json) { return $null }
        return (@($json) -join "`n")
    } catch {
        Write-Debug "[BuildOutput] cargo metadata failed for $ManifestPath : $_"
        return $null
    }
}

function New-ProjectOutputNames {
    <#
    .SYNOPSIS
    Builds the set of target names whose build outputs belong to the current project.
    .DESCRIPTION
    Bin is the names of binary targets (renamed [[bin]] included), Lib the names of library targets (rlib, cdylib,
    staticlib, proc-macro) and Example the names of example targets. Names are cargo target names, so a dash stays a
    dash here; the file-name matcher also accepts the dash-to-underscore spelling rustc uses for .pdb and .rlib.
    Source records where the names came from: 'metadata' or 'manifest'.
    #>
    [CmdletBinding()]
    param(
        [string[]]$Bin = @(),
        [string[]]$Lib = @(),
        [string[]]$Example = @(),
        [string]$Source = 'metadata'
    )

    $clean = { param($names) @($names | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique) }
    return [pscustomobject]@{
        Source  = $Source
        Bin     = @(& $clean $Bin)
        Lib     = @(& $clean $Lib)
        Example = @(& $clean $Example)
    }
}

function Get-ProjectOutputNames {
    <#
    .SYNOPSIS
    Names the build targets of the project at ProjectRoot, so AutoCopy can tell its outputs from other projects'.
    .DESCRIPTION
    The shared CARGO_TARGET_DIR holds the top-level outputs of every project built on the host, so a file's
    extension says nothing about whose it is. `cargo metadata --no-deps` is the reliable source: it lists every
    package of the workspace with its targets, including renamed [[bin]] entries, bins found under src/bin and
    members matched by a glob. When metadata is unavailable (no rustup, a manifest cargo rejects) the names come
    from Get-PackageNames, which reads [package] name, [[bin]] names and explicit workspace members from the
    manifest; that misses auto-discovered bins and glob members, so fewer files are copied, never more.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ProjectRoot)

    $manifestPath = Join-Path $ProjectRoot 'Cargo.toml'
    $json = Get-CargoMetadataJson -ManifestPath $manifestPath
    if ($json) {
        try {
            $metadata = $json | ConvertFrom-Json
            $bins = New-Object System.Collections.Generic.List[string]
            $libs = New-Object System.Collections.Generic.List[string]
            $examples = New-Object System.Collections.Generic.List[string]
            foreach ($package in @($metadata.packages)) {
                foreach ($target in @($package.targets)) {
                    $kinds = @($target.kind)
                    if ($kinds -contains 'bin') { $bins.Add([string]$target.name) }
                    elseif ($kinds -contains 'example') { $examples.Add([string]$target.name) }
                    elseif ($kinds -contains 'test' -or $kinds -contains 'bench' -or $kinds -contains 'custom-build') { continue }
                    else { $libs.Add([string]$target.name) }
                }
            }
            return New-ProjectOutputNames -Bin $bins -Lib $libs -Example $examples -Source 'metadata'
        } catch {
            Write-Debug "[BuildOutput] Could not read cargo metadata for $manifestPath : $_"
        }
    }

    $names = @(Get-PackageNames -ManifestPath $manifestPath)
    return New-ProjectOutputNames -Bin $names -Lib $names -Source 'manifest'
}

function Test-ProjectOutputFile {
    <#
    .SYNOPSIS
    Returns $true when a file name in a profile folder is a build output of one of the project's own targets.
    .DESCRIPTION
    Matches whole names, never prefixes: package "foo" does not take foo-extra.exe or foo2.exe. The spellings are
    the ones rustc writes on Windows and on the cross targets AutoCopy already lists:
      bin      name.exe, name.pdb (dashes become underscores), name.wasm
      lib      name.dll, name.dll.lib, name.lib, name.pdb, name.wasm (dashes become underscores),
               libname.rlib, libname.so, libname.dylib, libname.a
    Example targets use the same spellings and are matched only when -Example is given (the examples/ folder).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$FileName,
        [Parameter(Mandatory)]$OutputNames,
        [switch]$Example
    )

    $variants = {
        param($names)
        $set = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($n in @($names)) { [void]$set.Add($n); [void]$set.Add(([string]$n).Replace('-', '_')) }
        , $set
    }
    $bins = & $variants $OutputNames.Bin
    $libs = & $variants $OutputNames.Lib
    $examples = if ($Example) { & $variants $OutputNames.Example } else { & $variants @() }

    $extension = [System.IO.Path]::GetExtension($FileName).ToLowerInvariant()
    $stem = [System.IO.Path]::GetFileNameWithoutExtension($FileName)
    # name.dll.lib is the import library of a cdylib: strip the inner .dll to reach the target name.
    if ($extension -eq '.lib' -and $stem.EndsWith('.dll', [System.StringComparison]::OrdinalIgnoreCase)) {
        $stem = $stem.Substring(0, $stem.Length - 4)
    }

    switch ($extension) {
        '.exe' { return $bins.Contains($stem) -or $examples.Contains($stem) }
        '.pdb' { return $bins.Contains($stem) -or $libs.Contains($stem) -or $examples.Contains($stem) }
        '.wasm' { return $bins.Contains($stem) -or $libs.Contains($stem) -or $examples.Contains($stem) }
        { $_ -in @('.dll', '.lib') } { return $libs.Contains($stem) -or $examples.Contains($stem) }
        { $_ -in @('.rlib', '.so', '.dylib', '.a') } {
            if (-not $stem.StartsWith('lib', [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
            $crate = $stem.Substring(3)
            return $libs.Contains($crate) -or $examples.Contains($crate)
        }
        default { return $false }
    }
}

function Copy-SingleFile {
    <#
    .SYNOPSIS
    Copies a single file using C# FileCopy accelerator with retry, or falls back to Copy-Item.
    #>
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Dest
    )

    if (([System.Management.Automation.PSTypeName]'CargoTools.FileCopy').Type) {
        $result = [CargoTools.FileCopy]::CopyWithRetry($Source, $Dest, 3, 100)
        if ($result.Success) { return $true }
        Write-Warning "[BuildOutput] Copy failed after $($result.Attempts) attempts: $($result.LastError)"
        return $false
    }
    try {
        Copy-Item -Path $Source -Destination $Dest -Force
        return $true
    } catch {
        Write-Warning "[BuildOutput] Copy failed: $_"
        return $false
    }
}

function Copy-ProfileDirectory {
    <#
    .SYNOPSIS
    Copies the current project's build outputs from the shared profile directory to the local target.
    .DESCRIPTION
    Performs a filtered copy from the shared cargo-target profile dir to ./target/{profile}/, copying only files
    newer than their local counterparts. The shared folder holds the outputs of every project built on the host, so
    a file is copied only when OutputNames (see Get-ProjectOutputNames) says it belongs to this project, or when its
    name matches one of ExtraPatterns. Excludes intermediate build artifacts (.d dep-info, .fingerprint, incremental/).
    .PARAMETER OutputNames
    The project's target names, from Get-ProjectOutputNames or New-ProjectOutputNames. Required: with no names
    nothing is copied.
    .PARAMETER ExtraPatterns
    Wildcard file names (for example onnxruntime*.dll) of runtime files the project needs next to its binaries but
    that no cargo target produces, such as a DLL a build script drops into the profile folder. Top-level files only.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SourceDir,
        [Parameter(Mandatory)][string]$DestDir,
        [Parameter(Mandatory)]$OutputNames,
        [string[]]$ExtraPatterns = @(),
        [string[]]$IncludeExtensions = @('.exe', '.dll', '.pdb', '.lib', '.rlib', '.so', '.dylib', '.wasm'),
        [switch]$IncludeExamples,
        [switch]$Quiet
    )

    if (-not (Test-Path $SourceDir)) { return 0 }
    if (-not (Test-Path $DestDir)) {
        New-Item -ItemType Directory -Path $DestDir -Force | Out-Null
    }

    $copiedCount = 0
    $extra = @($ExtraPatterns | Where-Object { $_ -and $_ -notmatch '[\\/]' })

    # Copy this project's top-level build outputs (exe, dll, pdb, lib, etc.) and the named extra runtime files.
    $topFiles = Get-ChildItem -Path $SourceDir -File -ErrorAction SilentlyContinue | Where-Object {
        $name = $_.Name
        (($IncludeExtensions -contains $_.Extension) -and (Test-ProjectOutputFile -FileName $name -OutputNames $OutputNames)) -or
        ($extra | Where-Object { $name -like $_ })
    }

    foreach ($file in $topFiles) {
        $destPath = Join-Path $DestDir $file.Name
        $shouldCopy = (-not (Test-Path $destPath)) -or ($file.LastWriteTime -gt (Get-Item $destPath).LastWriteTime)
        if ($shouldCopy) {
            $copied = Copy-SingleFile -Source $file.FullName -Dest $destPath
            if ($copied) { $copiedCount++ }
        }
    }

    # Copy the project's examples/ outputs if requested
    if ($IncludeExamples) {
        $examplesDir = Join-Path $SourceDir 'examples'
        if (Test-Path $examplesDir) {
            $exampleFiles = Get-ChildItem -Path $examplesDir -File -ErrorAction SilentlyContinue | Where-Object {
                ($IncludeExtensions -contains $_.Extension) -and
                (Test-ProjectOutputFile -FileName $_.Name -OutputNames $OutputNames -Example)
            }
            if ($exampleFiles) {
                $localExamples = Join-Path $DestDir 'examples'
                if (-not (Test-Path $localExamples)) {
                    New-Item -ItemType Directory -Path $localExamples -Force | Out-Null
                }
                foreach ($file in $exampleFiles) {
                    $destPath = Join-Path $localExamples $file.Name
                    $shouldCopy = (-not (Test-Path $destPath)) -or ($file.LastWriteTime -gt (Get-Item $destPath).LastWriteTime)
                    if ($shouldCopy) {
                        $copied = Copy-SingleFile -Source $file.FullName -Dest $destPath
                        if ($copied) { $copiedCount++ }
                    }
                }
            }
        }
    }

    return $copiedCount
}
function Copy-BuildOutputToLocal {
    <#
    .SYNOPSIS
    Copies build outputs from shared target directory to local ./target/{profile}/.

    .DESCRIPTION
    After a successful cargo build, copies the current project's executables and
    libraries from the shared cargo target directory to the local project's
    ./target/{profile}/ directory. The shared directory also holds the outputs of
    every other project built on the host, so a file is copied only when it belongs
    to one of this project's cargo targets (package and workspace member libraries,
    bins including renamed and auto-discovered ones, and examples), as listed by
    `cargo metadata --no-deps`. When metadata is unavailable the targets come from
    the manifest, and when no target name is known nothing is copied.

    Runtime files that no cargo target produces (for example a DLL a build script
    places in the profile folder) are copied only when CARGO_AUTO_COPY_EXTRA lists
    them as wildcard file names separated by ';' or ',' (for example
    `onnxruntime*.dll`).

    .PARAMETER Profile
    The build profile (debug, release, or custom profile name).

    .PARAMETER ProjectRoot
    The project root directory containing Cargo.toml. Defaults to current directory.

    .PARAMETER SharedTarget
    The shared CARGO_TARGET_DIR. Defaults to `<cache-root>\cargo-target`.

    .PARAMETER IncludeExamples
    Also copy files from the examples/ subdirectory.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Profile,

        [string]$ProjectRoot = (Get-Location).Path,

        [string]$SharedTarget = $env:CARGO_TARGET_DIR,
        [string[]]$ArgsList,

        [switch]$IncludeExamples,

        [switch]$Quiet
    )

    # An explicit --target-dir means the build did not go to the shared target, so there is nothing to
    # copy, and copying anyway hardlinks the shared copy over .\target\<profile> (and back).
    if (Get-ExplicitTargetDir $ArgsList) { return $false }

    if (-not $SharedTarget) { $SharedTarget = Join-Path (Resolve-CacheRoot) 'cargo-target' }

    $manifestPath = Join-Path $ProjectRoot 'Cargo.toml'
    if (-not (Test-Path $manifestPath)) {
        Write-Debug "[BuildOutput] No Cargo.toml found in $ProjectRoot"
        return $false
    }

    $sharedProfileDir = Resolve-CargoOutputDirectory -Profile $Profile -ArgsList $ArgsList -ProjectRoot $ProjectRoot -TargetRoot $SharedTarget
    if (-not (Test-Path $sharedProfileDir)) {
        Write-Debug "[BuildOutput] Shared profile dir not found: $sharedProfileDir"
        return $false
    }

    $localTargetDir = Resolve-CargoOutputDirectory -Profile $Profile -ArgsList $ArgsList -ProjectRoot $ProjectRoot

    # Check CARGO_AUTO_COPY_EXAMPLES env var
    if (-not $IncludeExamples -and $env:CARGO_AUTO_COPY_EXAMPLES -eq '1') {
        $IncludeExamples = [switch]::new($true)
    }

    $outputNames = Get-ProjectOutputNames -ProjectRoot $ProjectRoot
    $extraPatterns = @(([string]$env:CARGO_AUTO_COPY_EXTRA) -split '[;,]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if (-not $outputNames.Bin.Count -and -not $outputNames.Lib.Count -and -not $outputNames.Example.Count -and -not $extraPatterns.Count) {
        if (-not $Quiet) {
            Write-Warning "[CargoTools] AutoCopy: no cargo target names found for $ProjectRoot, so nothing was copied from the shared target."
        }
        return $false
    }

    $copiedCount = Copy-ProfileDirectory -SourceDir $sharedProfileDir -DestDir $localTargetDir -OutputNames $outputNames -ExtraPatterns $extraPatterns -IncludeExamples:$IncludeExamples -Quiet:$Quiet

    # Create deps junction if it doesn't exist (for runtime deps)
    $sharedDeps = Join-Path $sharedProfileDir 'deps'
    $localDeps = Join-Path $localTargetDir 'deps'
    if ((Test-Path $sharedDeps) -and -not (Test-Path $localDeps)) {
        try {
            New-Item -ItemType Junction -Path $localDeps -Target $sharedDeps -Force -ErrorAction SilentlyContinue | Out-Null
        } catch { }
    }

    if ($copiedCount -gt 0 -and -not $Quiet) {
        Write-Host "  [CargoTools] Copied $copiedCount file(s) to .\target\$Profile\" -ForegroundColor Green
    }

    return $copiedCount -gt 0
}

function Test-AutoCopyEnabled {
    param(
        [string]$ProjectRoot = (Get-Location).Path,
        [string]$PrimaryCommand
    )

    # Check if auto-copy is disabled via env var
    if ($env:CARGO_AUTO_COPY -eq '0' -or $env:CARGO_AUTO_COPY -eq 'false') {
        return $false
    }
    if ($env:CARGO_AUTO_COPY -eq '1' -or $env:CARGO_AUTO_COPY -eq 'true') {
        return $true
    }

    # Tests and benchmarks run their binaries in the shared target. Staging its
    # whole profile would duplicate unrelated outputs for a scoped QA run.
    if ($PrimaryCommand -in @('test', 't', 'bench')) { return $false }

    if (-not $env:CARGO_TARGET_DIR) {
        return $false
    }

    $sharedTargetRoot = [System.IO.Path]::GetFullPath($env:CARGO_TARGET_DIR)
    $localTargetRoot = [System.IO.Path]::GetFullPath((Get-LocalCargoTargetRoot -ProjectRoot $ProjectRoot))
    return $sharedTargetRoot -ne $localTargetRoot
}
