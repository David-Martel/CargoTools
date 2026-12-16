function Test-IsBuildCommand {
    param([string]$PrimaryCommand)
    $buildCommands = @('build', 'b', 'run', 'r', 'test', 't', 'bench', 'install')
    return $buildCommands -contains $PrimaryCommand
}

function Get-BuildProfile {
    param([string[]]$ArgsList)

    # cargo writes the built-in `dev` profile to the `debug` folder; any other profile name is its own folder.
    $folder = { param([string]$name) if ($name -eq 'dev') { 'debug' } else { $name } }
    $ArgsList = Normalize-ArgsList $ArgsList
    for ($i = 0; $i -lt $ArgsList.Count; $i++) {
        $arg = $ArgsList[$i]
        if ($arg -eq '--release' -or $arg -eq '-r') { return 'release' }
        if ($arg -eq '--profile') {
            if ($i + 1 -lt $ArgsList.Count) { return (& $folder $ArgsList[$i + 1]) }
        }
        if ($arg -like '--profile=*') {
            return (& $folder $arg.Substring(10))
        }
    }

    if ($env:CARGO_PROFILE) { return (& $folder $env:CARGO_PROFILE) }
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
    Runs through rustup like every other CargoTools cargo call, on the toolchain the build used, with CargoTools'
    own CARGO_* switches hidden from cargo (Invoke-RustupCargo). `--no-deps` lists the workspace's own packages
    only, so nothing is downloaded and nothing is built. A missing rustup, a manifest with no targets and a cargo
    error all return $null, and the caller falls back to reading the manifest.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ManifestPath,
        [string]$Toolchain
    )

    try {
        $rustup = Get-RustupPath
        if (-not $rustup -or -not (Test-Path -LiteralPath $rustup)) { return $null }
        $resolved = Resolve-CargoToolchain -RustupPath $rustup -RequestedToolchain $Toolchain
        $json = Invoke-RustupCargo -RustupPath $rustup -Toolchain $resolved `
            -CargoArgs @('metadata', '--no-deps', '--format-version', '1', '--manifest-path', $ManifestPath) 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $json) { return $null }
        return (@($json) -join "`n")
    } catch {
        Write-Debug "[BuildOutput] cargo metadata failed for $ManifestPath : $_"
        return $null
    }
}

function ConvertFrom-CargoMetadataJson {
    <#
    .SYNOPSIS
    Parses cargo metadata into dictionaries and lists, keeping keys that differ only in case.
    .DESCRIPTION
    package.metadata is free-form TOML, so a manifest can hold keys such as "a" and "A", which ConvertFrom-Json
    rejects without -AsHashtable. PowerShell 5.1 has no -AsHashtable; its JavaScriptSerializer returns
    case-sensitive dictionaries.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Json)

    if ($PSVersionTable.PSVersion.Major -ge 6) { return ($Json | ConvertFrom-Json -AsHashtable) }
    Add-Type -AssemblyName System.Web.Extensions
    $serializer = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $serializer.MaxJsonLength = [int]::MaxValue
    $serializer.RecursionLimit = 512
    return $serializer.DeserializeObject($Json)
}

function Get-CargoBuildSelection {
    <#
    .SYNOPSIS
    Reads which manifest, packages and targets a cargo command line selects.
    .DESCRIPTION
    Understands --manifest-path, -p/--package, --workspace/--all, --exclude, --lib, --bin, --bins, --example,
    --examples and --all-targets in the spellings `--opt value`, `--opt=value` and `-pvalue`, and stops at a bare
    `--` (what follows belongs to the program that `cargo run` starts).
    #>
    [CmdletBinding()]
    param([AllowNull()][string[]]$ArgsList)

    $selection = [pscustomobject]@{
        ManifestPath = $null
        Packages     = New-Object System.Collections.Generic.List[string]
        Exclude      = New-Object System.Collections.Generic.List[string]
        Bins         = New-Object System.Collections.Generic.List[string]
        Examples     = New-Object System.Collections.Generic.List[string]
        Workspace    = $false
        Lib          = $false
        AllBins      = $false
        AllExamples  = $false
        AllTargets   = $false
    }
    $arguments = Normalize-ArgsList $ArgsList
    # name -> list that collects its values ('--manifest-path' is a single value kept on the object).
    $listOptions = @{ '--package' = 'Packages'; '--exclude' = 'Exclude'; '--bin' = 'Bins'; '--example' = 'Examples' }
    for ($i = 0; $i -lt $arguments.Count; $i++) {
        $arg = [string]$arguments[$i]
        if ($arg -eq '--') { break }
        $name = $arg
        $value = $null
        $hasValue = $false
        if ($arg.StartsWith('--') -and $arg.Contains('=')) {
            $name = $arg.Substring(0, $arg.IndexOf('='))
            $value = $arg.Substring($arg.IndexOf('=') + 1)
            $hasValue = $true
        } elseif ($arg.StartsWith('-p') -and -not $arg.StartsWith('--')) {
            $name = '--package'
            $value = $arg.Substring(2).TrimStart('=')
            $hasValue = $value.Length -gt 0
        }
        if (($name -eq '--manifest-path') -or $listOptions.ContainsKey($name)) {
            if (-not $hasValue) {
                if ($i + 1 -ge $arguments.Count) { break }
                $i++
                $value = [string]$arguments[$i]
            }
            if ($name -eq '--manifest-path') { $selection.ManifestPath = $value }
            else { $selection.($listOptions[$name]).Add($value) }
            continue
        }
        switch ($arg) {
            { $_ -in '--workspace', '--all' } { $selection.Workspace = $true }
            '--lib' { $selection.Lib = $true }
            '--bins' { $selection.AllBins = $true }
            '--examples' { $selection.AllExamples = $true }
            '--all-targets' { $selection.AllTargets = $true }
        }
    }
    return $selection
}

function Resolve-CargoManifestPath {
    # The manifest cargo reads: the --manifest-path of the command line (relative to the checkout), else the
    # checkout's own Cargo.toml. Returns $null when that file does not exist.
    param([Parameter(Mandatory)][string]$ProjectRoot, $Selection)

    $manifest = if ($Selection -and $Selection.ManifestPath) {
        if ([System.IO.Path]::IsPathRooted($Selection.ManifestPath)) { $Selection.ManifestPath } else { Join-Path $ProjectRoot $Selection.ManifestPath }
    } else {
        Join-Path $ProjectRoot 'Cargo.toml'
    }
    if (Test-Path -LiteralPath $manifest -PathType Leaf) { return [System.IO.Path]::GetFullPath($manifest) }
    return $null
}

function Select-ProjectTargets {
    <#
    .SYNOPSIS
    Chooses the targets of cargo metadata that a build with the given selection produces.
    .DESCRIPTION
    Package choice follows cargo: -p/--package names (wildcards and name@version accepted); else --workspace or
    --all (every member, less --exclude); else the package whose manifest was given; else the workspace's default
    members, which for a virtual workspace without any declaration is every member. Target choice: library targets
    always (a bin is built against its lib); bins are all bins unless --lib/--bin/--example/--examples narrow it,
    then only the named ones; examples are the named ones, else all (they matter only when examples are staged).
    Test, bench and build-script targets never produce a top-level file.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Metadata, [string]$ManifestPath, [Parameter(Mandatory)]$Selection)

    $packages = @($Metadata['packages'])
    $members = @(if ($Metadata.ContainsKey('workspace_members')) { $Metadata['workspace_members'] })
    $defaults = @(if ($Metadata.ContainsKey('workspace_default_members')) { $Metadata['workspace_default_members'] })
    $memberPackages = $packages
    if ($members.Count) { $memberPackages = @($packages | Where-Object { $members -contains $_['id'] }) }

    $matchesSpec = {
        param($package, [string[]]$specs)
        foreach ($spec in $specs) {
            $bare = ($spec -split '[@:]')[0]
            if ($package['name'] -ieq $bare) { return $true }
            try { if ([System.Management.Automation.WildcardPattern]::new($bare, 'IgnoreCase').IsMatch([string]$package['name'])) { return $true } } catch { }
        }
        return $false
    }

    if ($Selection.Packages.Count) {
        $chosen = @($memberPackages | Where-Object { & $matchesSpec $_ $Selection.Packages.ToArray() })
    } elseif ($Selection.Workspace) {
        $chosen = @($memberPackages)
    } else {
        $own = $null
        if ($ManifestPath) {
            $own = @($memberPackages | Where-Object {
                $_.ContainsKey('manifest_path') -and
                [string]::Equals([System.IO.Path]::GetFullPath([string]$_['manifest_path']), $ManifestPath, [System.StringComparison]::OrdinalIgnoreCase)
            })
        }
        if ($own -and $own.Count) { $chosen = $own }
        elseif ($defaults.Count) { $chosen = @($memberPackages | Where-Object { $defaults -contains $_['id'] }) }
        else { $chosen = @($memberPackages) }
    }
    if ($Selection.Exclude.Count) {
        $chosen = @($chosen | Where-Object { -not (& $matchesSpec $_ $Selection.Exclude.ToArray()) })
    }

    $narrowed = $Selection.Lib -or $Selection.Bins.Count -or $Selection.AllBins -or $Selection.Examples.Count -or $Selection.AllExamples -or $Selection.AllTargets
    $allBins = $Selection.AllBins -or $Selection.AllTargets -or -not $narrowed
    $allExamples = $Selection.AllExamples -or $Selection.AllTargets -or $Selection.Examples.Count -eq 0

    $targets = New-Object System.Collections.Generic.List[object]
    foreach ($package in $chosen) {
        foreach ($target in @($package['targets'])) {
            $kinds = @($target['kind'])
            $types = @($target['crate_types'])
            $name = [string]$target['name']
            if ($kinds -contains 'bin') {
                if ($allBins -or ($Selection.Bins -contains $name)) { $targets.Add([pscustomobject]@{ Name = $name; Kind = 'bin'; CrateTypes = @('bin') }) }
            } elseif ($kinds -contains 'example') {
                if ($allExamples -or ($Selection.Examples -contains $name)) { $targets.Add([pscustomobject]@{ Name = $name; Kind = 'example'; CrateTypes = $types }) }
            } elseif ($kinds -contains 'test' -or $kinds -contains 'bench' -or $kinds -contains 'custom-build') {
                continue
            } else {
                $targets.Add([pscustomobject]@{ Name = $name; Kind = 'lib'; CrateTypes = $(if ($types.Count) { $types } else { @('rlib') }) })
            }
        }
    }
    return $targets.ToArray()
}

function Get-TargetOutputFileNames {
    <#
    .SYNOPSIS
    The file names rustc and cargo write at the top of a profile folder for one target.
    .DESCRIPTION
    An executable keeps its exact target name (my-app.exe); only debug symbols and library files use the crate
    name, in which dashes become underscores. Each crate type yields only its own files:
      bin             name.exe, crate_name.pdb, name.wasm
      lib, rlib       libcrate_name.rlib
      cdylib, dylib, proc-macro
                      crate_name.dll, crate_name.dll.lib, crate_name.pdb, libcrate_name.so, libcrate_name.dylib,
                      crate_name.wasm
      staticlib       crate_name.lib, libcrate_name.a
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Target)

    $name = [string]$Target.Name
    $crate = $name.Replace('-', '_')
    $files = New-Object System.Collections.Generic.List[string]
    foreach ($type in @($Target.CrateTypes)) {
        switch ($type) {
            'bin' { $files.Add("$name.exe"); $files.Add("$crate.pdb"); $files.Add("$name.wasm") }
            { $_ -in 'lib', 'rlib' } { $files.Add("lib$crate.rlib") }
            { $_ -in 'cdylib', 'dylib', 'proc-macro' } {
                foreach ($f in "$crate.dll", "$crate.dll.lib", "$crate.pdb", "lib$crate.so", "lib$crate.dylib", "$crate.wasm") { $files.Add($f) }
            }
            'staticlib' { $files.Add("$crate.lib"); $files.Add("lib$crate.a") }
        }
    }
    return $files.ToArray()
}

function New-ProjectOutputNames {
    <#
    .SYNOPSIS
    Builds the set of output files that belong to the current project.
    .DESCRIPTION
    -Target takes target records (Name, Kind bin|lib|example, CrateTypes). -Bin, -Rlib, -Lib and -Example are
    shorthands for the common cases: -Lib accepts every library spelling (rlib, dynamic, static) for callers that
    do not know the crate types. Files lists the top-level names to stage, ExampleFiles the names under examples\.
    Source records where the names came from: 'metadata' or 'manifest'.
    #>
    [CmdletBinding()]
    param(
        $Target = @(),
        [string[]]$Bin = @(),
        [string[]]$Rlib = @(),
        [string[]]$Lib = @(),
        [string[]]$Example = @(),
        [string]$Source = 'metadata'
    )

    $targets = New-Object System.Collections.Generic.List[object]
    foreach ($t in @($Target)) { if ($t) { $targets.Add($t) } }
    foreach ($n in @($Bin | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })) { $targets.Add([pscustomobject]@{ Name = $n; Kind = 'bin'; CrateTypes = @('bin') }) }
    foreach ($n in @($Rlib | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })) { $targets.Add([pscustomobject]@{ Name = $n; Kind = 'lib'; CrateTypes = @('rlib') }) }
    foreach ($n in @($Lib | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })) { $targets.Add([pscustomobject]@{ Name = $n; Kind = 'lib'; CrateTypes = @('rlib', 'cdylib', 'staticlib') }) }
    foreach ($n in @($Example | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })) { $targets.Add([pscustomobject]@{ Name = $n; Kind = 'example'; CrateTypes = @('bin') }) }

    $files = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)
    $exampleFiles = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($t in $targets) {
        $set = $files
        if ($t.Kind -eq 'example') { $set = $exampleFiles }
        foreach ($f in (Get-TargetOutputFileNames -Target $t)) { [void]$set.Add($f) }
    }
    return [pscustomobject]@{
        Source       = $Source
        Targets      = $targets.ToArray()
        Bin          = @($targets | Where-Object Kind -eq 'bin' | ForEach-Object Name)
        Lib          = @($targets | Where-Object Kind -eq 'lib' | ForEach-Object Name)
        Example      = @($targets | Where-Object Kind -eq 'example' | ForEach-Object Name)
        Files        = $files
        ExampleFiles = $exampleFiles
    }
}

function Get-ProjectOutputNames {
    <#
    .SYNOPSIS
    Names the build outputs of the build that just ran, so AutoCopy can tell them from other projects' files.
    .DESCRIPTION
    The shared CARGO_TARGET_DIR holds the top-level outputs of every project built on the host, so a file's
    extension says nothing about whose it is, and even inside one workspace a stale sibling binary from an
    earlier build is not an output of this one. `cargo metadata --no-deps` lists every package with its targets
    and crate types, including renamed [[bin]] entries, bins found under src/bin and members matched by a glob;
    Select-ProjectTargets narrows that to what the command line built (--manifest-path, -p, --workspace,
    --exclude, --bin, ...). When metadata is unavailable (no rustup, a manifest cargo rejects) the names come
    from Get-PackageNames, which reads [package] name, [[bin]] names and explicit workspace members from the
    manifest and assumes a bin and an rlib of each; that misses auto-discovered bins and glob members and
    ignores the narrowing flags, so it copies fewer files, never other projects'.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ProjectRoot,
        [AllowNull()][string[]]$ArgsList,
        [string]$Toolchain
    )

    $selection = Get-CargoBuildSelection -ArgsList $ArgsList
    $manifestPath = Resolve-CargoManifestPath -ProjectRoot $ProjectRoot -Selection $selection
    if (-not $manifestPath) { return New-ProjectOutputNames -Source 'manifest' }

    $json = Get-CargoMetadataJson -ManifestPath $manifestPath -Toolchain $Toolchain
    if ($json) {
        try {
            $metadata = ConvertFrom-CargoMetadataJson -Json $json
            $targets = @(Select-ProjectTargets -Metadata $metadata -ManifestPath $manifestPath -Selection $selection)
            return New-ProjectOutputNames -Target $targets -Source 'metadata'
        } catch {
            Write-Debug "[BuildOutput] Could not read cargo metadata for $manifestPath : $_"
        }
    }

    $names = @(Get-PackageNames -ManifestPath $manifestPath)
    return New-ProjectOutputNames -Bin $names -Rlib $names -Source 'manifest'
}

function Test-ProjectOutputFile {
    <#
    .SYNOPSIS
    Returns $true when a file name in a profile folder is a build output of one of the project's own targets.
    .DESCRIPTION
    Whole-name membership in the set built by New-ProjectOutputNames, never a prefix or a folded spelling:
    package "foo" does not take foo-extra.exe, foo2.exe or libfoo.exe, and bin my-app does not take my_app.exe.
    With -Example the name is checked against the example targets only, because an example sits under examples\
    and a regular bin or lib does not authorize a file there.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$FileName,
        [Parameter(Mandatory)]$OutputNames,
        [switch]$Example
    )

    if ($Example) { return $OutputNames.ExampleFiles.Contains($FileName) }
    return $OutputNames.Files.Contains($FileName)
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
        [string[]]$IncludeExtensions = @('.exe', '.dll', '.pdb', '.lib', '.rlib', '.a', '.so', '.dylib', '.wasm'),
        [switch]$IncludeExamples,
        [switch]$Quiet
    )

    if (-not (Test-Path $SourceDir)) { return 0 }
    if (-not (Test-Path $DestDir)) {
        New-Item -ItemType Directory -Path $DestDir -Force | Out-Null
    }

    $copiedCount = 0
    # A malformed wildcard (an unclosed [) is skipped with a warning: staging must never fail the build.
    $extra = New-Object System.Collections.Generic.List[System.Management.Automation.WildcardPattern]
    foreach ($pattern in @($ExtraPatterns | Where-Object { $_ -and $_ -notmatch '[\\/]' })) {
        try {
            $wildcard = [System.Management.Automation.WildcardPattern]::new($pattern, [System.Management.Automation.WildcardOptions]::IgnoreCase)
            [void]$wildcard.IsMatch('probe')
            $extra.Add($wildcard)
        } catch {
            Write-Warning "[BuildOutput] Ignoring invalid CARGO_AUTO_COPY_EXTRA pattern '$pattern': $($_.Exception.Message)"
        }
    }

    # Copy this build's top-level outputs (exe, dll, pdb, lib, etc.) and the named extra runtime files.
    $topFiles = Get-ChildItem -Path $SourceDir -File -ErrorAction SilentlyContinue | Where-Object {
        $name = $_.Name
        (($IncludeExtensions -contains $_.Extension) -and (Test-ProjectOutputFile -FileName $name -OutputNames $OutputNames)) -or
        ($extra | Where-Object { $_.IsMatch($name) })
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
    `cargo metadata --no-deps` and narrowed to what the command line built. When metadata is unavailable the
    targets come from the manifest, and when no target name is known nothing is copied. A failure while
    staging is reported as a warning and returns $false; it never fails the build.

    Runtime files that no cargo target produces (for example a DLL a build script
    places in the profile folder) are copied only when CARGO_AUTO_COPY_EXTRA lists
    them as wildcard file names separated by ';' or ',' (for example
    `onnxruntime*.dll`).

    .PARAMETER Profile
    The build profile (debug, release, or custom profile name).

    .PARAMETER ProjectRoot
    The directory the build ran in. It holds Cargo.toml unless ArgsList names another with --manifest-path.
    Defaults to the current directory.

    .PARAMETER ArgsList
    The cargo arguments of the build. They choose the manifest (--manifest-path) and which packages and targets
    count as this build's outputs (-p, --workspace, --exclude, --bin, --example, ...).

    .PARAMETER Toolchain
    The toolchain the build used (a +toolchain argument), so cargo metadata is read with the same one.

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

        [string]$Toolchain,

        [switch]$IncludeExamples,

        [switch]$Quiet
    )

    # Staging is a convenience after a build that already succeeded: whatever goes wrong here becomes a warning,
    # never a failed build.
    try {
        # An explicit --target-dir means the build did not go to the shared target, so there is nothing to
        # copy, and copying anyway hardlinks the shared copy over .\target\<profile> (and back).
        if (Get-ExplicitTargetDir $ArgsList) { return $false }

        if (-not $SharedTarget) { $SharedTarget = Join-Path (Resolve-CacheRoot) 'cargo-target' }

        $selection = Get-CargoBuildSelection -ArgsList $ArgsList
        $manifestPath = Resolve-CargoManifestPath -ProjectRoot $ProjectRoot -Selection $selection
        if (-not $manifestPath) {
            Write-Debug "[BuildOutput] No Cargo.toml found for $ProjectRoot"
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

        $outputNames = Get-ProjectOutputNames -ProjectRoot $ProjectRoot -ArgsList $ArgsList -Toolchain $Toolchain
        $extraPatterns = @(([string]$env:CARGO_AUTO_COPY_EXTRA) -split '[;,]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if (-not $outputNames.Bin.Count -and -not $outputNames.Lib.Count -and -not $outputNames.Example.Count -and -not $extraPatterns.Count) {
            if (-not $Quiet) {
                Write-Warning "[CargoTools] AutoCopy: no cargo target names found for $manifestPath, so nothing was copied from the shared target."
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
    } catch {
        Write-Warning "[CargoTools] AutoCopy skipped: $($_.Exception.Message)"
        return $false
    }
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
