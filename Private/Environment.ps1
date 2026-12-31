function Get-RustupPath {
    foreach ($candidate in @(
        $(if ($env:CARGO_HOME) { Join-Path $env:CARGO_HOME 'bin\rustup.exe' }),
        'T:\RustCache\cargo-home\bin\rustup.exe',
        (Join-Path $env:USERPROFILE '.cargo\bin\rustup.exe')
    )) {
        if (-not [string]::IsNullOrWhiteSpace($candidate) -and (Test-Path -LiteralPath $candidate)) {
            return $candidate
        }
    }

    return "$env:USERPROFILE\.cargo\bin\rustup.exe"
}

function Resolve-CargoToolsFastCacheRoot {
    [CmdletBinding()]
    param()

    foreach ($candidate in @(
        $env:CARGOTOOLS_CACHE_ROOT,
        $env:PCAI_CACHE_ROOT,
        'T:\RustCache',
        (Join-Path $env:LOCALAPPDATA 'RustCache')
    )) {
        if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
        if (Test-Path -LiteralPath $candidate) {
            return $candidate
        }
    }

    return (Join-Path $env:LOCALAPPDATA 'RustCache')
}

function Resolve-CargoToolsFastCargoHome {
    [CmdletBinding()]
    param()

    foreach ($candidate in @(
        $env:CARGO_HOME,
        (Join-Path (Resolve-CargoToolsFastCacheRoot) 'cargo-home'),
        (Join-Path $HOME '.cargo')
    )) {
        if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
        if (Test-Path -LiteralPath $candidate) {
            return $candidate
        }
    }

    return (Join-Path $HOME '.cargo')
}

function Resolve-CargoToolsFastRustupHome {
    [CmdletBinding()]
    param()

    foreach ($candidate in @(
        $env:RUSTUP_HOME,
        (Join-Path (Resolve-CargoToolsFastCacheRoot) 'rustup'),
        (Join-Path $HOME '.rustup')
    )) {
        if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
        if (Test-Path -LiteralPath $candidate) {
            return $candidate
        }
    }

    return (Join-Path $HOME '.rustup')
}

function Resolve-CargoToolsUnavailableCacheValue {
    <#
    .SYNOPSIS
    Decides whether a cache path variable must move off a drive that is not mounted.
    .DESCRIPTION
    Returns the replacement path, or $null when the value must be left alone. A value is replaced
    only when ALL of these hold, so an explicit caller choice always survives:
      - it has a drive-letter root (UNC and relative paths are never touched);
      - that root is not present (-TestRoot returns $false);
      - it lies in the RustCache layout CargoTools creates (<drive>:\RustCache or below).
    The replacement is the persisted user value when that is usable (no drive root, or a present
    root), otherwise -Fallback.
    #>
    [CmdletBinding()]
    param(
        [string]$Value,
        [string]$PersistedValue,
        [Parameter(Mandatory)][string]$Fallback,
        [scriptblock]$TestRoot = { param($root) Test-Path -LiteralPath $root }
    )

    if ([string]::IsNullOrWhiteSpace($Value)) { return $null }
    if ($Value -notmatch '^([A-Za-z]:\\)') { return $null }
    if (& $TestRoot $Matches[1]) { return $null }
    if ($Value -notmatch '^[A-Za-z]:\\RustCache(\\|$)') { return $null }

    if (-not [string]::IsNullOrWhiteSpace($PersistedValue) -and $PersistedValue -ne $Value) {
        if ($PersistedValue -notmatch '^([A-Za-z]:\\)' -or (& $TestRoot $Matches[1])) {
            return $PersistedValue
        }
    }
    return $Fallback
}

function Repair-CargoToolsCacheEnvironment {
    <#
    .SYNOPSIS
    Moves CARGO_HOME, RUSTUP_HOME and SCCACHE_DIR off an unmounted cache drive for this process.
    .DESCRIPTION
    A persisted T:\RustCache\... value is inherited by every new process, so with the Dev Drive
    not mounted each build would fail. This rewrites the PROCESS value only (never the user or
    machine scope) using Resolve-CargoToolsUnavailableCacheValue. Returns one object per change.
    #>
    [CmdletBinding()]
    param(
        [scriptblock]$GetPersistedValue = { param($name) [Environment]::GetEnvironmentVariable($name, 'User') }
    )

    $targets = @(
        @{ Name = 'CARGO_HOME'; Fallback = (Join-Path $HOME '.cargo') }
        @{ Name = 'RUSTUP_HOME'; Fallback = (Join-Path $HOME '.rustup') }
        @{ Name = 'SCCACHE_DIR'; Fallback = (Join-Path $env:LOCALAPPDATA 'RustCache\sccache') }
    )
    foreach ($target in $targets) {
        $current = [Environment]::GetEnvironmentVariable($target.Name, 'Process')
        $replacement = Resolve-CargoToolsUnavailableCacheValue -Value $current `
            -PersistedValue (& $GetPersistedValue $target.Name) -Fallback $target.Fallback
        if ($replacement) {
            [Environment]::SetEnvironmentVariable($target.Name, $replacement, 'Process')
            Write-Verbose "$($target.Name): cache drive for '$current' is not available, using '$replacement'"
            [pscustomobject]@{ Name = $target.Name; Previous = $current; Value = $replacement }
        }
    }
}

# Runs at import so the first Resolve-*/Initialize-CargoEnv call already sees a usable path.
try { $null = Repair-CargoToolsCacheEnvironment } catch { Write-Verbose "Cache environment repair skipped: $_" }

function Import-CargoToolsAccelerationStack {
    if (Get-Variable -Name CargoToolsAccelerationBootstrapStatus -Scope Script -ErrorAction SilentlyContinue) {
        return $script:CargoToolsAccelerationBootstrapStatus
    }

    $script:CargoToolsAccelerationBootstrapStatus = $null

    try {
        Import-Module 'PC-AI.Common' -ErrorAction Stop | Out-Null
    } catch {
        foreach ($candidate in @(
            (Join-Path (Join-Path $HOME 'Documents\PowerShell\Modules') 'PC-AI.Common\PC-AI.Common.psm1'),
            (Join-Path (Join-Path $HOME 'OneDrive\Documents\PowerShell\Modules') 'PC-AI.Common\PC-AI.Common.psm1'),
            'C:\codedev\PC-AI\Modules\PC-AI.Common\PC-AI.Common.psm1'
        )) {
            if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) { continue }
            try {
                Import-Module $candidate -ErrorAction Stop | Out-Null
                break
            } catch {}
        }
    }

    if (Get-Command Import-PcaiAccelerationStack -ErrorAction SilentlyContinue) {
        try {
            $script:CargoToolsAccelerationBootstrapStatus = Import-PcaiAccelerationStack -Modules @('ProfileAccelerator')
        } catch {
            $script:CargoToolsAccelerationBootstrapStatus = $null
        }
    }

    return $script:CargoToolsAccelerationBootstrapStatus
}

if (-not (Get-Variable -Name CargoToolsCommandPathCache -Scope Script -ErrorAction SilentlyContinue)) {
    $script:CargoToolsCommandPathCache = @{}
}
if (-not (Get-Variable -Name CargoToolsCommandCacheContext -Scope Script -ErrorAction SilentlyContinue)) {
    $script:CargoToolsCommandCacheContext = $null
}
if (-not (Get-Variable -Name CargoToolsUseProfileAccelerator -Scope Script -ErrorAction SilentlyContinue)) {
    $script:CargoToolsUseProfileAccelerator = $false
}
if (-not (Get-Variable -Name CargoToolsAccelerationInitialized -Scope Script -ErrorAction SilentlyContinue)) {
    $script:CargoToolsAccelerationInitialized = $false
}
if (-not (Get-Variable -Name CargoToolsGlobalRustfmtInitialized -Scope Script -ErrorAction SilentlyContinue)) {
    $script:CargoToolsGlobalRustfmtInitialized = $false
}

function Initialize-CargoToolsCommandAcceleration {
    if ($script:CargoToolsAccelerationInitialized) {
        return $script:CargoToolsUseProfileAccelerator
    }

    $script:CargoToolsAccelerationInitialized = $true
    # Only command lookup needs to be ready here. Probing every PC-AI capability
    # can autoload the entire suite, including inference, during a cache status check.
    try {
        $accelerator = Import-Module ProfileAccelerator -PassThru -ErrorAction Stop
        $exports = $accelerator.ExportedCommands
        if ($exports.ContainsKey('Find-CommandCached') -and
            $exports['Find-CommandCached'].Parameters.ContainsKey('BypassCache') -and
            $exports.ContainsKey('Find-CommandNative')) {
            $script:CargoToolsUseProfileAccelerator = $true
            return $true
        }
    } catch {
        Write-Verbose 'ProfileAccelerator unavailable by name. Trying the PC-AI bootstrap.'
    }
    $bootstrapStatus = Import-CargoToolsAccelerationStack
    if ($bootstrapStatus) {
        $script:CargoToolsUseProfileAccelerator = [bool]$bootstrapStatus.CommandLookupAvailable
        return $script:CargoToolsUseProfileAccelerator
    }

    try {
        if (Get-Command Test-AcceleratorAvailable -ErrorAction SilentlyContinue) {
            $script:CargoToolsUseProfileAccelerator = [bool](Test-AcceleratorAvailable)
        }
    } catch {
        $script:CargoToolsUseProfileAccelerator = $false
    }

    return $script:CargoToolsUseProfileAccelerator
}

function Select-CargoCommandPathCandidate {
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Candidate
    )

    foreach ($item in @($Candidate)) {
        if ($null -eq $item) { continue }

        if ($item -is [string]) {
            $text = $item.Trim()
            if ($text) { return $text }
            continue
        }

        foreach ($propertyName in @('Source', 'Path')) {
            $property = $item.PSObject.Properties[$propertyName]
            if (-not $property) { continue }

            foreach ($value in @($property.Value)) {
                if ($null -eq $value) { continue }
                $text = ([string]$value).Trim()
                if ($text) { return $text }
            }
        }
    }

    return $null
}

function Test-CargoApplicationCandidate {
    [CmdletBinding()]
    param([AllowNull()][string]$Candidate, [Parameter(Mandatory)][string]$Name)

    if ([string]::IsNullOrWhiteSpace($Candidate) -or -not [IO.File]::Exists($Candidate)) { return $false }
    try {
        if ([IO.Path]::GetExtension($Candidate) -ieq '.ps1') { return $false }
        $leaf = [IO.Path]::GetFileName($Candidate)
        $comparison = if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
            [StringComparison]::OrdinalIgnoreCase
        } else { [StringComparison]::Ordinal }
        if ($leaf.Equals($Name, $comparison)) { return $true }
        foreach ($extension in @([string]$env:PATHEXT -split [IO.Path]::PathSeparator | Where-Object { $_ })) {
            if ($leaf.Equals(($Name + $extension), $comparison)) { return $true }
        }
    } catch { return $false }
    return $false
}

function Find-CargoCommandPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [switch]$BypassCache,
        [switch]$AllowNonExternal
    )

    # Explicit paths are cheap to resolve and must not retain removed files or
    # relative paths from a different filesystem location.
    if ($Name -match '^[A-Za-z]:[\\/]' -or $Name -match '[\\/]') {
        if (Test-Path -LiteralPath $Name -PathType Leaf) {
            return (Resolve-Path -LiteralPath $Name).ProviderPath
        }
        return $null
    }

    $cacheKey = if ($AllowNonExternal) { "any::$Name" } else { "exe::$Name" }
    $now = [DateTime]::UtcNow
    if (-not $BypassCache -and -not $AllowNonExternal) {
        # Match ProfileAccelerator's PATH/PATHEXT freshness contract, adding
        # filesystem cwd because PATH may contain relative directories. A
        # Registry provider location must not replace that filesystem context.
        $pathNow = [string]$env:PATH
        $pathExtNow = [string]$env:PATHEXT
        $cwdNow = $ExecutionContext.SessionState.Path.CurrentFileSystemLocation.ProviderPath
        $context = $script:CargoToolsCommandCacheContext
        if ($null -eq $context -or $context.Path -cne $pathNow -or
            $context.PathExt -cne $pathExtNow -or $context.FileSystemCwd -cne $cwdNow) {
            $script:CargoToolsCommandPathCache.Clear()
            $script:CargoToolsCommandCacheContext = [pscustomobject]@{
                Path = $pathNow; PathExt = $pathExtNow; FileSystemCwd = $cwdNow
            }
        }
        if ($script:CargoToolsCommandPathCache.ContainsKey($cacheKey)) {
            $cached = $script:CargoToolsCommandPathCache[$cacheKey]
            if ($cached.ExpiresUtc -gt $now -and
                (-not $cached.Path -or $AllowNonExternal -or [IO.File]::Exists($cached.Path))) {
                return $cached.Path
            }
            $script:CargoToolsCommandPathCache.Remove($cacheKey)
        }
    }

    $resolved = $null
    $pathDirectories = @()
    $hasRelativePath = $false
    if (-not $AllowNonExternal -and [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
        foreach ($entry in @([string]$env:PATH -split [IO.Path]::PathSeparator | Where-Object { $_ })) {
            $directory = $entry.Trim('"')
            try { $rooted = [IO.Path]::IsPathRooted($directory) }
            catch { Write-Verbose 'Ignoring an invalid PATH entry during command discovery.'; continue }
            $pathDirectories += $directory
            if (-not $rooted) { $hasRelativePath = $true }
        }
    }
    if ($hasRelativePath -and -not $AllowNonExternal -and
        [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
        # PowerShell's name-based application cache and the accelerator's inner
        # cache can retain a prior cwd for relative PATH entries. Probe only the
        # named file at each explicit directory, never enumerate a directory or
        # mutate the process PATH to work around that cache.
        $fileSystemCwd = $ExecutionContext.SessionState.Path.CurrentFileSystemLocation.ProviderPath
        $extensions = @([string]$env:PATHEXT -split [IO.Path]::PathSeparator | Where-Object { $_ })
        foreach ($directory in $pathDirectories) {
            $directory = $directory.Trim('"')
            try {
                if (-not [IO.Path]::IsPathRooted($directory)) { $directory = [IO.Path]::Combine($fileSystemCwd, $directory) }
                $candidate = [IO.Path]::Combine($directory, $Name)
                # Get-Command treats brackets in a qualified name as wildcards.
                # Literal named-file probes preserve PATH/PATHEXT order without
                # selecting a similarly named sibling or invoking any command.
                $suffixedCandidates = @($extensions | ForEach-Object { $candidate + $_ })
                # PowerShell prefers PATHEXT matches over an extensionless file
                # for a bare command, but an explicit extension selects itself.
                $candidates = if ([IO.Path]::HasExtension($Name)) {
                    @($candidate) + $suffixedCandidates
                } else {
                    $suffixedCandidates + @($candidate)
                }
                foreach ($literalCandidate in $candidates) {
                    if ([IO.Path]::GetExtension($literalCandidate) -ieq '.ps1') { continue }
                    if ([IO.File]::Exists($literalCandidate)) {
                        $resolved = [IO.Path]::GetFullPath($literalCandidate)
                        break
                    }
                }
                if ($resolved) { break }
            } catch { $resolved = $null }
        }
    } else {
        # Functions, aliases and cmdlets use PowerShell's precedence directly;
        # an executable-only accelerator cannot establish that command identity.
        if (-not $AllowNonExternal) { Initialize-CargoToolsCommandAcceleration | Out-Null }
        if (-not $AllowNonExternal -and $script:CargoToolsUseProfileAccelerator) {
            $cachedLookup = Get-Command Find-CommandCached -ErrorAction SilentlyContinue
            if ($cachedLookup -and $cachedLookup.Parameters.ContainsKey('BypassCache')) {
                # An outer miss must be fresh. Reusing an inner positive would
                # re-admit removed paths or extend the outer expiry contract.
                try { $resolved = Select-CargoCommandPathCandidate (& $cachedLookup -Name $Name -BypassCache) } catch { $resolved = $null }
                if (-not (Test-CargoApplicationCandidate -Candidate $resolved -Name $Name)) { $resolved = $null }
            }
        }

        if (-not $resolved -and -not $AllowNonExternal -and $script:CargoToolsUseProfileAccelerator -and (Get-Command Find-CommandNative -ErrorAction SilentlyContinue)) {
            try { $resolved = Select-CargoCommandPathCandidate (Find-CommandNative -Name $Name) } catch { $resolved = $null }
            if (-not (Test-CargoApplicationCandidate -Candidate $resolved -Name $Name)) { $resolved = $null }
        }

        if (-not $resolved) {
            $cmd = $null
            try {
                if ($AllowNonExternal) {
                    $cmd = @(Get-Command $Name -ErrorAction SilentlyContinue) | Select-Object -First 1
                } else {
                    $cmd = @(Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue) | Select-Object -First 1
                }
            } catch { $cmd = $null }
            if ($cmd) {
                $resolved = Select-CargoCommandPathCandidate $cmd
                # Global functions and aliases have no module Source or file
                # Path. Any-mode still has their PowerShell command identity.
                if ($AllowNonExternal -and -not $resolved) { $resolved = [string]$cmd.Name }
            }
        }
    }

    $resolved = Select-CargoCommandPathCandidate $resolved
    if (-not $AllowNonExternal -and -not (Test-CargoApplicationCandidate -Candidate $resolved -Name $Name)) { $resolved = $null }

    if (-not $BypassCache -and -not $AllowNonExternal) {
        # Reuse ProfileAccelerator's bounded positive/miss lifetimes; the outer
        # cache must not make an inner miss permanent in a long-lived shell.
        $ttlSeconds = if ($resolved) { 300 } else { 8 }
        $script:CargoToolsCommandPathCache[$cacheKey] = [pscustomobject]@{
            Path = $resolved; ExpiresUtc = [DateTime]::UtcNow.AddSeconds($ttlSeconds)
        }
    }
    return $resolved
}

function Test-CargoCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [switch]$BypassCache,
        [switch]$AllowNonExternal
    )

    return [bool](Find-CargoCommandPath -Name $Name -BypassCache:$BypassCache -AllowNonExternal:$AllowNonExternal)
}

function Resolve-RustAnalyzerPath {
    <#
    .SYNOPSIS
    Resolves the canonical rust-analyzer executable path.
    .DESCRIPTION
    Finds rust-analyzer in priority order:
    1. RUST_ANALYZER_PATH environment variable
    2. Active rustup toolchain
    3. Known installation locations
    Avoids Get-Command which may find broken shims or wrong versions.
    #>
    [CmdletBinding()]
    param()

    # Priority 1: Explicit environment variable (validate it's a real executable, not empty shim)
    if ($env:RUST_ANALYZER_PATH -and (Test-Path $env:RUST_ANALYZER_PATH)) {
        $fileInfo = Get-Item $env:RUST_ANALYZER_PATH -ErrorAction SilentlyContinue
        if ($fileInfo -and $fileInfo.Length -gt 1000) {
            return $env:RUST_ANALYZER_PATH
        }
        Write-Verbose "RUST_ANALYZER_PATH points to invalid file (size: $($fileInfo.Length) bytes), skipping"
    }

    $rustupHome = Resolve-CargoToolsFastRustupHome
    $cargoHome = Resolve-CargoToolsFastCargoHome
    $cacheRoot = Resolve-CargoToolsFastCacheRoot

    # Priority 2: Query rustup for active toolchain
    $rustupPath = Get-RustupPath
    if (Test-Path $rustupPath) {
        try {
            $toolchainOutput = & $rustupPath show active-toolchain 2>$null
            if ($toolchainOutput -match '^([^\s]+)') {
                $toolchain = $Matches[1]
                $raPath = Join-Path $rustupHome "toolchains\$toolchain\bin\rust-analyzer.exe"
                if (Test-Path $raPath) {
                    return $raPath
                }
            }
        } catch {
            Write-Verbose "Rustup query failed: $_"
        }
    }

    # Priority 3: Known locations (lightweight, no machine probing)
    $knownPaths = @(
        (Join-Path $cacheRoot 'rustup\toolchains\stable-x86_64-pc-windows-msvc\bin\rust-analyzer.exe'),
        (Join-Path $cacheRoot 'rustup\toolchains\nightly-x86_64-pc-windows-msvc\bin\rust-analyzer.exe'),
        (Join-Path $rustupHome 'toolchains\stable-x86_64-pc-windows-msvc\bin\rust-analyzer.exe'),
        (Join-Path $rustupHome 'toolchains\nightly-x86_64-pc-windows-msvc\bin\rust-analyzer.exe'),
        (Join-Path $cargoHome 'bin\rust-analyzer.exe'),
        (Join-Path $HOME '.cargo\bin\rust-analyzer.exe')
    )

    foreach ($path in $knownPaths) {
        if (Test-Path $path) {
            $fileInfo = Get-Item $path
            # Verify it's not a 0-byte empty file
            if ($fileInfo.Length -gt 1000) {
                return $path
            }
        }
    }

    return $null
}

function Resolve-LspmuxPath {
    <#
    .SYNOPSIS
    Resolves the canonical lspmux executable path.
    .DESCRIPTION
    Checks explicit environment overrides, accelerated PATH lookup, and known
    cargo-home locations. Returns $null if lspmux is not installed.
    #>
    [CmdletBinding()]
    param()

    if ($env:LSPMUX_PATH -and (Test-Path $env:LSPMUX_PATH)) {
        $fileInfo = Get-Item $env:LSPMUX_PATH -ErrorAction SilentlyContinue
        if ($fileInfo -and $fileInfo.Length -gt 1000) {
            return $env:LSPMUX_PATH
        }
    }

    $cargoHome = if ($env:CARGO_HOME) { $env:CARGO_HOME } else { Join-Path $HOME '.cargo' }
    $knownPaths = @(
        $(if (Test-Path -LiteralPath 'T:\') { Join-Path 'T:\RustCache' 'cargo-home\bin\lspmux.exe' }),
        (Join-Path $cargoHome 'bin\lspmux.exe'),
        (Join-Path $HOME '.cargo\bin\lspmux.exe')
    ) | Where-Object { $_ }

    foreach ($path in $knownPaths) {
        if (Test-Path -LiteralPath $path) {
            $fileInfo = Get-Item $path -ErrorAction SilentlyContinue
            if ($fileInfo -and $fileInfo.Length -gt 1000) {
                return $path
            }
        }
    }

    return $null
}

function Test-RustAnalyzerStandaloneInvocation {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [string[]]$ArgumentList
    )

    $argsList = @($ArgumentList | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($argsList.Count -eq 0) {
        return $false
    }

    if ($argsList -ccontains '--help' -or $argsList -ccontains '-h' -or $argsList -ccontains '--version' -or $argsList -ccontains '-V') {
        return $true
    }

    $directCommands = @(
        'analysis-stats',
        'diagnostics',
        'highlight',
        'lsif',
        'parse',
        'proc-macro',
        'run-tests',
        'scip',
        'search',
        'ssr',
        'syntax-tree',
        'unresolved-references'
    )

    foreach ($arg in $argsList) {
        if (-not $arg.StartsWith('-')) {
            return ($directCommands -contains $arg)
        }
    }

    return $false
}

function Resolve-RustAnalyzerTransportMode {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [string[]]$ArgumentList,
        [ValidateSet('auto', 'direct', 'lspmux')]
        [string]$Preference
    )

    $effectivePreference = if ($Preference) {
        $Preference.ToLowerInvariant()
    } elseif ($env:CARGOTOOLS_RA_TRANSPORT) {
        $env:CARGOTOOLS_RA_TRANSPORT.ToLowerInvariant()
    } elseif ($env:RUST_ANALYZER_TRANSPORT) {
        $env:RUST_ANALYZER_TRANSPORT.ToLowerInvariant()
    } else {
        'auto'
    }

    $lspmuxPath = Resolve-LspmuxPath
    $directInvocation = Test-RustAnalyzerStandaloneInvocation -ArgumentList $ArgumentList
    $effective = 'direct'
    $reason = 'direct fallback'

    switch ($effectivePreference) {
        'direct' {
            $effective = 'direct'
            $reason = 'forced direct transport'
        }
        'lspmux' {
            if ($lspmuxPath) {
                $effective = 'lspmux'
                $reason = 'forced lspmux transport'
            } else {
                $effective = 'direct'
                $reason = 'lspmux requested but not installed'
            }
        }
        default {
            if ($lspmuxPath -and -not $directInvocation) {
                $effective = 'lspmux'
                $reason = 'interactive/stdin LSP session'
            } else {
                $effective = 'direct'
                $reason = if ($directInvocation) { 'standalone rust-analyzer command' } else { 'lspmux unavailable' }
            }
        }
    }

    [pscustomobject]@{
        Preference = $effectivePreference
        Effective = $effective
        LspmuxPath = $lspmuxPath
        DirectInvocation = $directInvocation
        Reason = $reason
    }
}

function Get-RustAnalyzerMemoryMB {
    <#
    .SYNOPSIS
    Gets total memory usage of all rust-analyzer processes in MB.
    #>
    $procs = @(Get-Process -Name 'rust-analyzer' -ErrorAction SilentlyContinue)
    if ($procs.Count -gt 0) {
        $total = ($procs | Measure-Object -Property WorkingSet64 -Sum).Sum
        return [math]::Round($total / 1MB, 0)
    }
    return 0
}

function Test-RustAnalyzerSingleton {
    <#
    .SYNOPSIS
    Tests if rust-analyzer singleton is properly enforced.
    .OUTPUTS
    PSCustomObject with Status, ProcessCount, MemoryMB, LockFileExists, Issues
    #>
    [CmdletBinding()]
    param(
        [int]$WarnThresholdMB = 1500
    )

    $result = [PSCustomObject]@{
        Status = 'Unknown'
        ProcessCount = 0
        MemoryMB = 0
        LockFileExists = $false
        LockFilePID = $null
        Issues = @()
    }

    # Check processes
    $procs = @(Get-Process -Name 'rust-analyzer' -ErrorAction SilentlyContinue |
               Where-Object { $_.ProcessName -eq 'rust-analyzer' })
    $result.ProcessCount = $procs.Count
    $result.MemoryMB = Get-RustAnalyzerMemoryMB

    # Check lock file (dynamically resolved)
    $cacheRoot = Resolve-CargoToolsFastCacheRoot
    $lockFile = Join-Path $cacheRoot 'rust-analyzer\ra.lock'
    $result.LockFileExists = Test-Path $lockFile
    if ($result.LockFileExists) {
        $content = Get-Content $lockFile -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($content -match '^\d+$') {
            $result.LockFilePID = [int]$content
        }
    }

    # Analyze issues
    if ($result.ProcessCount -eq 0) {
        $result.Status = 'NotRunning'
    } elseif ($result.ProcessCount -eq 1) {
        if ($result.MemoryMB -gt $WarnThresholdMB) {
            $result.Status = 'HighMemory'
            $result.Issues += "Memory usage ($($result.MemoryMB)MB) exceeds threshold (${WarnThresholdMB}MB)"
        } else {
            $result.Status = 'Healthy'
        }
    } else {
        $result.Status = 'MultipleInstances'
        $result.Issues += "Multiple rust-analyzer processes detected ($($result.ProcessCount))"
    }

    # Check lock file consistency
    if ($result.ProcessCount -gt 0 -and -not $result.LockFileExists) {
        $result.Issues += 'No lock file - wrapper may not be in use'
    }
    if ($result.LockFileExists -and $result.LockFilePID) {
        $lockProc = Get-Process -Id $result.LockFilePID -ErrorAction SilentlyContinue
        if (-not $lockProc) {
            $result.Issues += "Stale lock file (PID $($result.LockFilePID) not running)"
        }
    }

    return $result
}

function Test-IsWindows {
    return [System.Runtime.InteropServices.RuntimeInformation]::IsOSPlatform(
        [System.Runtime.InteropServices.OSPlatform]::Windows
    )
}

function Resolve-UserScript {
    param([string]$Name)
    $candidates = @(
        (Join-Path $env:USERPROFILE "bin\\$Name"),
        (Join-Path $env:USERPROFILE ".local\\bin\\$Name")
    )
    foreach ($path in $candidates) {
        if (Test-Path $path) { return $path }
    }
    return $null
}

function Get-VsInstallStamp {
    # What the Visual Studio script depends on: which installations there are and when each changed, and which Windows SDKs.
    # $null when nobody can say; then nothing is kept.
    $instances = Join-Path $env:ProgramData 'Microsoft\VisualStudio\Packages\_Instances'
    $states = @(Get-ChildItem -Path "$instances\*\state.json" -File -ErrorAction SilentlyContinue | Sort-Object FullName)
    if ($states.Count -eq 0) { return $null }
    $kits = @(Get-ChildItem -Path "${env:ProgramFiles(x86)}\Windows Kits\10\Include" -Directory -ErrorAction SilentlyContinue | Sort-Object Name)
    return (@($states | ForEach-Object { "$($_.Directory.Name)@$($_.LastWriteTimeUtc.Ticks)" }) + @($kits | ForEach-Object Name)) -join '|'
}

function Get-MsvcEnvCachePath {
    param([Parameter(Mandatory)][string]$Script, [Parameter(Mandatory)][hashtable]$Arguments)
    $text = [IO.File]::ReadAllText($Script) + "`n" + (@($Arguments.Keys | Sort-Object | ForEach-Object { "$_=$($Arguments[$_])" }) -join ';')
    $sha = [Security.Cryptography.SHA256]::Create() # HashData and ToHexString are not there in Windows PowerShell 5.1
    try { $hash = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($text))).Replace('-', '').Substring(0, 16) } finally { $sha.Dispose() }
    return Join-Path $env:LOCALAPPDATA "CargoTools\msvc-env-$hash.json"
}

function Restore-MsvcEnv {
    # Sets what the Visual Studio script set last time. $false when that is unknown, out of date or no longer there.
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Stamp)
    try {
        if (-not (Test-Path -LiteralPath $Path)) { return $false }
        $kept = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable
        if ($kept.schema -cne 'cargotools-msvc-env/v1' -or $kept.stamp -cne $Stamp) { return $false }
        if (-not $kept.compiler -or -not (Test-Path -LiteralPath $kept.compiler -PathType Leaf)) { return $false }
        $old = $env:PATH
        foreach ($name in $kept.variables.Keys) { Set-Item -Path "Env:$name" -Value $kept.variables[$name] }
        $env:__VSCMD_PREINIT_PATH = $old
        $env:PATH = (@($kept.pathBefore) + $old + @($kept.pathAfter)) -join ';'
        return $true
    } catch {
        Write-Verbose "[msvc] $Path is of no use: $_"
        return $false
    }
}

function Save-MsvcEnv {
    # Keeps what the script changed, and only that: PATH as the entries that it put before and after the old one.
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Stamp, [Parameter(Mandatory)][hashtable]$Before)
    $at = $env:PATH.IndexOf($Before['PATH'], [StringComparison]::Ordinal)
    if ($at -lt 1) { return }
    $variables = [ordered]@{}
    foreach ($item in Get-ChildItem Env: | Sort-Object Name) {
        if ($item.Name -in 'PATH', '__VSCMD_PREINIT_PATH' -or $Before[$item.Name] -ceq $item.Value) { continue }
        $variables[$item.Name] = $item.Value
    }
    $new = "$Path.$PID.new"
    try {
        $inFront = @($env:PATH.Substring(0, $at).Split(';', [StringSplitOptions]::RemoveEmptyEntries))
        $compiler = $inFront | ForEach-Object { Join-Path $_ 'cl.exe' } | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
        if (-not $compiler) { return }
        $kept = [ordered]@{
            schema     = 'cargotools-msvc-env/v1'
            stamp      = $Stamp
            compiler   = $compiler
            variables  = $variables
            pathBefore = $inFront
            pathAfter  = @($env:PATH.Substring($at + $Before['PATH'].Length).Split(';', [StringSplitOptions]::RemoveEmptyEntries))
        }
        $null = New-Item -ItemType Directory -Path (Split-Path $Path) -Force
        [IO.File]::WriteAllText($new, ($kept | ConvertTo-Json -Depth 4))
        [IO.File]::Move($new, $Path, $true)
    } catch {
        Write-Verbose "[msvc] could not keep the environment in ${Path}: $_"
        Remove-Item -LiteralPath $new -Force -ErrorAction SilentlyContinue
    }
}

function Ensure-MsvcEnv {
    if (-not (Test-IsWindows)) { return }

    $forceMsvcBootstrap = $env:CARGOTOOLS_FORCE_MSVC_ENV -and $env:CARGOTOOLS_FORCE_MSVC_ENV -ne '0'
    $alreadyBootstrapped = $env:CARGOTOOLS_MSVC_ENV_INITIALIZED -eq '1'
    $hasCompilerEnv = $env:VCINSTALLDIR -and $env:LIB -and $env:INCLUDE
    if ($hasCompilerEnv -and $alreadyBootstrapped -and -not $forceMsvcBootstrap) { return }

    $msvcEnv = Resolve-UserScript 'msvc-env.ps1'
    if (-not $msvcEnv) { return }

    # Prefer stable VS by default; preview toolchains can break native CMake deps.
    $vsVersionArg = $env:CARGOTOOLS_VS_VERSION
    if (-not $vsVersionArg) {
        $stableVsCandidates = @(
            'C:\Program Files\Microsoft Visual Studio\2022\Enterprise',
            'C:\Program Files\Microsoft Visual Studio\2022\Professional',
            'C:\Program Files\Microsoft Visual Studio\2022\Community',
            'C:\Program Files\Microsoft Visual Studio\2022\BuildTools',
            'C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools'
        )
        foreach ($candidate in $stableVsCandidates) {
            if (Test-Path (Join-Path $candidate 'VC\Tools\MSVC')) {
                $vsVersionArg = '2022'
                break
            }
        }

        if (-not $vsVersionArg) {
            $msvcInfo = Get-MsvcInfo
            if ($msvcInfo -and $msvcInfo.VsPath) {
                if ($msvcInfo.VsPath -match '\\(2026|18)\\') {
                    $vsVersionArg = '2026'
                } elseif ($msvcInfo.VsVersion -and ([version]$msvcInfo.VsVersion).Major -ge 18) {
                    $vsVersionArg = '2026'
                } elseif ($msvcInfo.VsPath -match '\\2022\\') {
                    $vsVersionArg = '2022'
                }
            }
        }
    }

    try {
        $msvcArgs = @{
            Arch = 'x64'
            HostArch = 'x64'
            NoChocoRefresh = $true
        }
        if ($vsVersionArg) {
            $msvcCommand = $null
            try {
                $msvcCommand = Get-Command -Name $msvcEnv -CommandType ExternalScript -ErrorAction SilentlyContinue
            } catch {
                $msvcCommand = $null
            }
            if ($msvcCommand -and $msvcCommand.Parameters.ContainsKey('VSVersion')) {
                $msvcArgs['VSVersion'] = $vsVersionArg
            }
        }

        # The script takes about 5 s, and each session starts anew. Values that the caller has set for the compiler would
        # end up in the file, so such a session goes the long way.
        $cache = $stamp = $null
        try {
            if (-not ($env:INCLUDE -or $env:LIB -or $env:LIBPATH -or $env:VSCMD_VER)) { $stamp = Get-VsInstallStamp }
            if ($stamp) { $cache = Get-MsvcEnvCachePath -Script $msvcEnv -Arguments $msvcArgs }
        } catch { Write-Verbose "[msvc] nothing is kept: $_"; $cache = $null }
        if (-not $cache -or $forceMsvcBootstrap -or -not (Restore-MsvcEnv -Path $cache -Stamp $stamp)) {
            $before = @{}; foreach ($item in Get-ChildItem Env:) { $before[$item.Name] = $item.Value }
            & $msvcEnv @msvcArgs | Out-Null
            if ($cache -and $env:INCLUDE -and $env:LIB) { Save-MsvcEnv -Path $cache -Stamp $stamp -Before $before }
        }
        $env:CARGOTOOLS_MSVC_ENV_INITIALIZED = '1'
    } catch {
        Write-Warning "Unable to load MSVC environment via ${msvcEnv}: $_"
    }
}

function Ensure-Directory {
    param([string]$Path)
    if (-not $Path) { return }
    if (-not (Test-Path $Path)) {
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
    }
}

function Resolve-CacheRoot {
    param([string]$CacheRoot)

    if (-not $CacheRoot) {
        if ($env:CARGOTOOLS_CACHE_ROOT) {
            $CacheRoot = $env:CARGOTOOLS_CACHE_ROOT
        } elseif ($env:PCAI_CACHE_ROOT) {
            $CacheRoot = $env:PCAI_CACHE_ROOT
        }
    }

    # Delegate to machine-aware resolver (Private/MachineConfig.ps1)
    return Resolve-MachineAwareCacheRoot -CacheRoot $CacheRoot
}

function Get-CargoTargetMode {
    [CmdletBinding()]
    param()

    if ($env:CARGOTOOLS_TARGET_MODE) {
        return $env:CARGOTOOLS_TARGET_MODE.ToLowerInvariant()
    }

    $mc = Get-MachineConfig
    if ($mc['TargetMode']) {
        return ([string]$mc['TargetMode']).ToLowerInvariant()
    }

    return 'local'
}

function Convert-WindowsPathToWslPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    $fullPath = [System.IO.Path]::GetFullPath($Path)
    $driveMatch = [regex]::Match($fullPath, '^(?<drive>[A-Za-z]):\\(?<rest>.*)$')
    if ($driveMatch.Success) {
        $drive = $driveMatch.Groups['drive'].Value.ToLowerInvariant()
        $rest = $driveMatch.Groups['rest'].Value -replace '\\', '/'
        if ([string]::IsNullOrWhiteSpace($rest)) {
            return "/mnt/$drive"
        }

        return "/mnt/$drive/$rest"
    }

    return ($fullPath -replace '\\', '/')
}

function Resolve-WslSharedCacheRoot {
    [CmdletBinding()]
    param(
        [string]$CacheRoot
    )

    $resolvedRoot = Resolve-CacheRoot -CacheRoot $CacheRoot
    if (-not $resolvedRoot) {
        return $null
    }

    return Convert-WindowsPathToWslPath -Path $resolvedRoot
}

function Resolve-Sccache {
    return (Find-CargoCommandPath -Name 'sccache')
}

function Get-SanitizedPath {
    <#
    .SYNOPSIS
    Returns PATH with known conflicting compiler directories removed.
    .DESCRIPTION
    Strips Strawberry Perl gcc.exe directory and Git mingw64/bin to prevent
    them from shadowing MSVC cl.exe/link.exe during Windows-native builds.
    #>
    [CmdletBinding()]
    param([string]$CurrentPath = $env:PATH)

    $conflictPatterns = @(
        '*\Strawberry\c\bin*',
        '*\Strawberry\perl\bin*',
        '*\Git\mingw64\bin*',
        '*\Git\usr\bin*'
    )

    $parts = $CurrentPath -split ';' | Where-Object { $_ -and $_.Trim() }
    $cleaned = @()
    $removed = @()

    foreach ($part in $parts) {
        $isConflict = $false
        foreach ($pattern in $conflictPatterns) {
            if ($part -like $pattern) {
                $isConflict = $true
                $removed += $part
                break
            }
        }
        if (-not $isConflict) { $cleaned += $part }
    }

    if ($removed.Count -gt 0) {
        Write-Verbose "[CargoTools] Sanitized PATH: removed $($removed -join ', ')"
    }

    return $cleaned -join ';'
}

function Get-MsvcClExePath {
    <#
    .SYNOPSIS
    Resolves the absolute path to MSVC cl.exe (not Strawberry/MinGW).
    #>
    [CmdletBinding()]
    param()

    # Prefer explicit VCToolsInstallDir when present
    if ($env:VCToolsInstallDir) {
        $msvcCl = Join-Path $env:VCToolsInstallDir 'bin\\Hostx64\\x64\\cl.exe'
        if (Test-Path $msvcCl) { return $msvcCl }
    }

    # VCINSTALLDIR may point either to the VC root or directly to a tools version
    if ($env:VCINSTALLDIR) {
        $directCl = Join-Path $env:VCINSTALLDIR 'bin\\Hostx64\\x64\\cl.exe'
        if (Test-Path $directCl) { return $directCl }

        $toolsRoot = Join-Path $env:VCINSTALLDIR 'Tools\\MSVC'
        if (Test-Path $toolsRoot) {
            $latestToolsDir = Get-ChildItem -LiteralPath $toolsRoot -Directory -ErrorAction SilentlyContinue |
                Where-Object {
                    $_.Name -notmatch '\.(broken|disabled|bak|old)$' -and
                    (Test-Path (Join-Path $_.FullName 'bin\\Hostx64\\x64\\cl.exe'))
                } |
                Sort-Object @{ Expression = { [version]$_.Name }; Descending = $true } |
                Select-Object -First 1

            if ($latestToolsDir) {
                $nestedCl = Join-Path $latestToolsDir.FullName 'bin\\Hostx64\\x64\\cl.exe'
                if (Test-Path $nestedCl) { return $nestedCl }
            }
        }
    }

    $msvcInfo = Get-MsvcInfo
    if ($msvcInfo -and $msvcInfo.MsvcBinDir) {
        $discoveredCl = Join-Path $msvcInfo.MsvcBinDir 'cl.exe'
        if (Test-Path $discoveredCl) { return $discoveredCl }
    }

    # Search PATH but skip known conflict directories
    $cleanPath = Get-SanitizedPath
    foreach ($dir in ($cleanPath -split ';')) {
        if (-not $dir) { continue }
        $candidate = Join-Path $dir 'cl.exe'
        if ((Test-Path $candidate) -and $dir -notlike '*Strawberry*' -and $dir -notlike '*mingw*') {
            return $candidate
        }
    }

    return $null
}

function Set-CMakeMsvcCompilerDefaults {
    <#
    .SYNOPSIS
    Pins CMake native builds to the validated MSVC compiler.
    #>
    [CmdletBinding()]
    param(
        [string]$CompilerPath
    )

    if (-not $CompilerPath -or -not (Test-Path -LiteralPath $CompilerPath)) { return }
    if ($env:CARGOTOOLS_PRESERVE_CMAKE_COMPILER -and (Test-Truthy $env:CARGOTOOLS_PRESERVE_CMAKE_COMPILER)) {
        return
    }

    foreach ($name in @('CMAKE_C_COMPILER', 'CMAKE_CXX_COMPILER', 'CMAKE_ASM_COMPILER')) {
        $current = [Environment]::GetEnvironmentVariable($name, 'Process')
        $shouldPin = [string]::IsNullOrWhiteSpace($current)
        if (-not $shouldPin) {
            $pointsToMissingFile = ($current -match '^[A-Za-z]:[\\/]') -and -not (Test-Path -LiteralPath $current)
            $pointsToPreviewVs = $current -match '\\Microsoft Visual Studio\\(18|2026)\\'
            $isBareCl = $current -ieq 'cl.exe'
            $shouldPin = $pointsToMissingFile -or $pointsToPreviewVs -or $isBareCl
        }

        if ($shouldPin) {
            [Environment]::SetEnvironmentVariable($name, $CompilerPath, 'Process')
        }
    }
}

function Resolve-NasmPath {
    [CmdletBinding()]
    param()

    $cmd = Get-Command nasm -CommandType Application -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source -and (Test-Path -LiteralPath $cmd.Source)) {
        return $cmd.Source
    }

    foreach ($candidate in @(
            'C:\Program Files\NASM\nasm.exe',
            'C:\Program Files (x86)\NASM\nasm.exe',
            'C:\Strawberry\c\bin\nasm.exe'
        )) {
        if (Test-Path -LiteralPath $candidate) {
            return $candidate
        }
    }

    return $null
}

function Test-RustToolchainHealth {
    <#
    .SYNOPSIS
    Validates that rustup can compile metadata with a toolchain.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Toolchain,

        [string]$RustupPath = (Get-RustupPath)
    )

    if (-not (Get-Variable -Scope Script -Name CargoToolsToolchainHealthCache -ErrorAction SilentlyContinue)) {
        $script:CargoToolsToolchainHealthCache = @{}
    }

    $cacheKey = "$RustupPath|$Toolchain"
    if ($script:CargoToolsToolchainHealthCache.ContainsKey($cacheKey)) {
        return $script:CargoToolsToolchainHealthCache[$cacheKey]
    }

    $result = [ordered]@{
        Toolchain = $Toolchain
        Healthy   = $false
        Rustc     = $null
        Error     = $null
    }

    if (-not $RustupPath -or -not (Test-Path $RustupPath)) {
        $result.Error = 'rustup.exe not found'
        $obj = [PSCustomObject]$result
        $script:CargoToolsToolchainHealthCache[$cacheKey] = $obj
        return $obj
    }

    $probeDir = Join-Path ([System.IO.Path]::GetTempPath()) ("cargotools-rust-probe-" + [guid]::NewGuid().ToString('N'))
    try {
        New-Item -ItemType Directory -Path $probeDir -Force | Out-Null
        $sourcePath = Join-Path $probeDir 'main.rs'
        $outputPath = Join-Path $probeDir 'probe.rmeta'
        Set-Content -LiteralPath $sourcePath -Value 'fn main() {}' -Encoding UTF8

        $rustcVersion = & $RustupPath run $Toolchain rustc --version 2>$null
        if ($LASTEXITCODE -eq 0) { $result.Rustc = [string]$rustcVersion }

        $probeOutput = & $RustupPath run $Toolchain rustc --crate-name cargotools_probe --edition=2021 $sourcePath --emit=metadata -o $outputPath 2>&1
        if ($LASTEXITCODE -eq 0) {
            $result.Healthy = $true
        } else {
            $result.Error = ($probeOutput | Out-String).Trim()
        }
    } catch {
        $result.Error = "toolchain health probe failed: $_"
    } finally {
        Remove-Item -LiteralPath $probeDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    $obj = [PSCustomObject]$result
    $script:CargoToolsToolchainHealthCache[$cacheKey] = $obj
    return $obj
}

function Get-InstalledRustToolchains {
    [CmdletBinding()]
    param([string]$RustupPath = (Get-RustupPath))

    if (-not $RustupPath -or -not (Test-Path $RustupPath)) { return @() }
    try {
        $lines = & $RustupPath toolchain list 2>$null
        $toolchains = @()
        foreach ($line in $lines) {
            if ($line -match '^([^\s]+)') {
                $toolchains += $Matches[1]
            }
        }
        return $toolchains | Select-Object -Unique
    } catch {
        return @()
    }
}

function Resolve-CargoToolchain {
    <#
    .SYNOPSIS
    Selects a healthy rustup toolchain for CargoTools cargo invocations.
    .DESCRIPTION
    Honors explicit/env overrides first. Otherwise validates the active
    toolchain and falls back to the newest installed versioned MSVC toolchain
    before using prerelease/nightly entries. This avoids a broken rustup
    alias/sysroot from taking down every wrapper command.
    #>
    [CmdletBinding()]
    param(
        [string]$RustupPath = (Get-RustupPath),
        [string]$RequestedToolchain
    )

    if ($RequestedToolchain) { return $RequestedToolchain.TrimStart('+') }
    foreach ($envName in @('CARGOTOOLS_RUST_TOOLCHAIN', 'CARGO_TOOLCHAIN', 'RUSTUP_TOOLCHAIN')) {
        $value = [Environment]::GetEnvironmentVariable($envName)
        if ($value) { return $value.TrimStart('+') }
    }

    if (-not $RustupPath -or -not (Test-Path $RustupPath)) { return 'stable' }

    $active = $null
    try {
        $activeOutput = & $RustupPath show active-toolchain 2>$null
        if ($activeOutput -match '^([^\s]+)') { $active = $Matches[1] }
    } catch {}

    $installed = @(Get-InstalledRustToolchains -RustupPath $RustupPath)
    $candidates = New-Object System.Collections.Generic.List[string]
    if ($active) { $candidates.Add($active) }

    $versioned = @($installed | Where-Object { $_ -match '^\d+\.\d+\.\d+.*windows-msvc$' } |
        Sort-Object @{ Expression = { [version]($_ -replace '-.*$', '') }; Descending = $true })
    foreach ($toolchain in $versioned) {
        if (-not $candidates.Contains($toolchain)) { $candidates.Add($toolchain) }
    }
    foreach ($toolchain in $installed) {
        if (-not $candidates.Contains($toolchain)) { $candidates.Add($toolchain) }
    }

    foreach ($toolchain in $candidates) {
        $health = Test-RustToolchainHealth -Toolchain $toolchain -RustupPath $RustupPath
        if ($health.Healthy) { return $toolchain }
    }

    if ($active) { return $active }
    return 'stable'
}

function Initialize-CargoEnv {
    param(
        [string]$CacheRoot
    )

    # Resolve machine-aware cache root if not explicitly provided
    if (-not $CacheRoot) {
        $mc = Get-MachineConfig
        $CacheRoot = $mc['CacheRoot']
    }

    Ensure-MsvcEnv

    if (-not $script:CargoToolsGlobalRustfmtInitialized) {
        $disableGlobalRustfmtSync = $env:CARGOTOOLS_DISABLE_GLOBAL_RUSTFMT_SYNC -and (Test-Truthy $env:CARGOTOOLS_DISABLE_GLOBAL_RUSTFMT_SYNC)
        if (-not $disableGlobalRustfmtSync -and (Get-Command Initialize-RustDefaults -ErrorAction SilentlyContinue)) {
            try {
                Initialize-RustDefaults -Scope Rustfmt | Out-Null
            } catch {
                Write-Verbose "CargoTools: global rustfmt initialization failed: $($_.Exception.Message)"
            }
        }
        $script:CargoToolsGlobalRustfmtInitialized = $true
    }

    if (Test-IsWindows) {
        if (-not $env:PROCESSOR_ARCHITECTURE) { $env:PROCESSOR_ARCHITECTURE = 'AMD64' }
        $msvcCl = Get-MsvcClExePath
        $resolvedNasmPath = $null
        if ($msvcCl) {
            if (-not $env:CC -or ($env:CC -eq 'cl.exe')) { $env:CC = $msvcCl }
            if (-not $env:CXX -or ($env:CXX -eq 'cl.exe')) { $env:CXX = $msvcCl }
            Set-CMakeMsvcCompilerDefaults -CompilerPath $msvcCl
        }
        if (-not $env:CMAKE_ASM_NASM_COMPILER) {
            $resolvedNasmPath = Resolve-NasmPath
            if ($resolvedNasmPath) {
                $env:CMAKE_ASM_NASM_COMPILER = $resolvedNasmPath
                if (-not $env:ASM_NASM) { $env:ASM_NASM = $resolvedNasmPath }
            }
        } else {
            $resolvedNasmPath = $env:CMAKE_ASM_NASM_COMPILER
        }
        # Sanitize PATH to prevent Strawberry Perl/Git mingw from shadowing MSVC
        $env:PATH = Get-SanitizedPath
        if ($resolvedNasmPath -and (Test-Path -LiteralPath $resolvedNasmPath)) {
            $nasmDir = Split-Path -Parent $resolvedNasmPath
            $pathParts = @($env:PATH -split ';' | Where-Object { $_ })
            if ($pathParts -notcontains $nasmDir) {
                $env:PATH = ($pathParts + $nasmDir) -join ';'
            }
        }
    }

    if ($env:CL) {
        $clValue = $env:CL
        $isPathLike = ($clValue -match '[A-Za-z]:') -or ($clValue -match '\\') -or ($clValue -match '/')
        $isOption = $clValue.TrimStart().StartsWith('/') -or $clValue.TrimStart().StartsWith('-')
        if ($isPathLike -and -not $isOption) {
            Remove-Item Env:CL -ErrorAction SilentlyContinue
        }
    }

    $CacheRoot = Resolve-CacheRoot -CacheRoot $CacheRoot
    $sccacheDisabled = Test-Truthy $env:SCCACHE_DISABLE
    $sccacheExe = Resolve-Sccache
    if ($sccacheDisabled) {
        # Opting out of sccache must not discard another compiler wrapper.
        if (Test-SccacheRustcWrapper -Wrapper $env:RUSTC_WRAPPER) {
            Remove-Item Env:RUSTC_WRAPPER -ErrorAction SilentlyContinue
        }
    } elseif ($sccacheExe) {
        $env:RUSTC_WRAPPER = 'sccache'
        # cargo reads CARGO_BUILD_RUSTC_WRAPPER as well, and sccache hashes the wrapper's spelling:
        # the same sccache.exe given as a full path in one place and as `sccache` in another made a
        # second, disjoint cache (0 of 57 hits on an identical repeat). Use the one bare spelling.
        if (Test-SccacheRustcWrapper -Wrapper $env:CARGO_BUILD_RUSTC_WRAPPER) { $env:CARGO_BUILD_RUSTC_WRAPPER = 'sccache' }
    } else {
        if (Test-Path Env:RUSTC_WRAPPER) { Remove-Item Env:RUSTC_WRAPPER }
        $env:SCCACHE_DISABLE = '1'
        Write-Warning 'sccache not found; disabling RUSTC_WRAPPER for this session.'
    }
    if (-not $env:CARGO_INCREMENTAL) { $env:CARGO_INCREMENTAL = '0' }
    # cargo-binstall's --disable-telemetry uses clap's bool value_parser (accepts only
    # "true"/"false" via its env binding); '1' fails with "invalid value '1' for
    # '--disable-telemetry' [possible values: true, false].
    if (-not $env:BINSTALL_DISABLE_TELEMETRY) { $env:BINSTALL_DISABLE_TELEMETRY = 'true' }

    # CARGO_INCREMENTAL=1 with sccache silently destroys cache hit rates (sccache#236)
    if ($env:CARGO_INCREMENTAL -eq '1' -and $env:RUSTC_WRAPPER -eq 'sccache') {
        Write-Warning '[CargoTools] CARGO_INCREMENTAL=1 with sccache severely reduces cache hit rates. Setting CARGO_INCREMENTAL=0.'
        $env:CARGO_INCREMENTAL = '0'
    }

    if (-not $env:SCCACHE_DIR) { $env:SCCACHE_DIR = Join-Path $CacheRoot 'sccache' }
    if (-not $env:SCCACHE_CACHE_COMPRESSION) { $env:SCCACHE_CACHE_COMPRESSION = 'zstd' }
    $mc = Get-MachineConfig

    if (-not $env:SCCACHE_CACHE_SIZE) { $env:SCCACHE_CACHE_SIZE = if ($mc['SccacheCacheSize']) { $mc['SccacheCacheSize'] } else { '30G' } }
    if (-not $env:SCCACHE_IDLE_TIMEOUT) { $env:SCCACHE_IDLE_TIMEOUT = if ($mc['SccacheIdleTimeout']) { $mc['SccacheIdleTimeout'] } else { '3600' } }
    # Fallbacks for non-cargo invocations; .cargo/config.toml is the source of truth
    if (-not $env:SCCACHE_STARTUP_TIMEOUT) { $env:SCCACHE_STARTUP_TIMEOUT = '30' }
    if (-not $env:SCCACHE_REQUEST_TIMEOUT) { $env:SCCACHE_REQUEST_TIMEOUT = '180' }
    if (-not $env:SCCACHE_DIRECT) { $env:SCCACHE_DIRECT = 'true' }
    # The default port is validated and converged on the shared server (a stale/inherited default may sit in
    # a Windows excluded range and break `sccache --start-server` with os error 10013). An explicit
    # SCCACHE_SERVER_PORT is the caller's choice and is kept, unless $CARGO_HOME's cargo config forces a port, which
    # cargo hands to rustc regardless; see Set-SccacheServerPortEnv. CARGO_HOME is settled first for that check.
    if (-not $env:CARGO_HOME) { $env:CARGO_HOME = if ($mc['CargoHome']) { $mc['CargoHome'] } else { Join-Path $CacheRoot 'cargo-home' } }
    Set-SccacheServerPortEnv -DefaultPort '4293' -CacheRoot $CacheRoot -CargoHome $env:CARGO_HOME -SkipValidation:$sccacheDisabled
    # sccache 0.22 disables client-side compilation if SCCACHE_LOG is present.
    if (-not $env:SCCACHE_LOG -and -not (Test-Truthy $env:SCCACHE_CLIENT_SIDE)) { $env:SCCACHE_LOG = 'warn' }
    if (-not $env:SCCACHE_ERROR_LOG) { $env:SCCACHE_ERROR_LOG = (Join-Path $CacheRoot 'sccache\error.log') }
    if (-not $env:SCCACHE_NO_DAEMON) { $env:SCCACHE_NO_DAEMON = '0' }
    if (-not $env:SCCACHE_MAX_CONNECTIONS) { $env:SCCACHE_MAX_CONNECTIONS = '8' }  # Matches .cargo/config.toml

    # Link with lld when there is one (significantly faster than link.exe)
    if (-not $env:CARGO_USE_LLD) {
        $env:CARGO_USE_LLD = if (Resolve-LldLinker) { '1' } else { '0' }
    }
    if (-not $env:CARGO_USE_FASTLINK) { $env:CARGO_USE_FASTLINK = '0' }
    # When lld is the active linker, ensure LIB has MSVC + SDK paths
    if ($env:CARGO_USE_LLD -eq '1') {
        $mc = Get-MachineConfig
        $libPaths = @(@($mc['MsvcLibDir'], $mc['WindowsSdkUmLib'], $mc['WindowsSdkUcrtLib']) |
            Where-Object { $_ -and (Test-Path $_) })
        if ($libPaths.Count -gt 0) {
            $existingLib = $env:LIB
            foreach ($lp in $libPaths) {
                if (-not $existingLib -or $existingLib -notlike "*$lp*") {
                    $existingLib = if ($existingLib) { "$lp;$existingLib" } else { $lp }
                }
            }
            $env:LIB = $existingLib
        }
    }

    # rust-analyzer memory optimization
    if (-not $env:RA_LRU_CAPACITY) { $env:RA_LRU_CAPACITY = '64' }  # Limit LRU cache entries
    if (-not $env:CHALK_SOLVER_MAX_SIZE) { $env:CHALK_SOLVER_MAX_SIZE = '10' }  # Limit trait solver
    if (-not $env:RA_PROC_MACRO_WORKERS) { $env:RA_PROC_MACRO_WORKERS = '1' }  # Single proc-macro worker
    if (-not $env:RUST_ANALYZER_CACHE_DIR) { $env:RUST_ANALYZER_CACHE_DIR = Join-Path $CacheRoot 'ra-cache' }

    # Sample available memory once. A runner can lower the native budget
    # through Cargo without raising the host's limit for Make or CMake.
    $nativeJobs = Get-OptimalBuildJobs
    if (-not $env:CARGO_BUILD_JOBS) {
        $env:CARGO_BUILD_JOBS = $nativeJobs
    } else {
        $jobs = 0
        if ([int]::TryParse($env:CARGO_BUILD_JOBS, [ref]$jobs) -and $jobs -ne 0) {
            # Cargo interprets negative jobs relative to available CPUs.
            if ($jobs -lt 0) { $jobs = [Math]::Max(1, [Environment]::ProcessorCount + $jobs) }
            $nativeJobs = [Math]::Min($nativeJobs, $jobs)
        }
    }
    if (-not $env:MAKEFLAGS) { $env:MAKEFLAGS = "-j$nativeJobs" }
    if (-not $env:CMAKE_BUILD_PARALLEL_LEVEL) { $env:CMAKE_BUILD_PARALLEL_LEVEL = "$nativeJobs" }

    # Auto-enable nextest for test commands when installed
    if (-not $env:CARGO_USE_NEXTEST) {
        if (Test-CargoCommand -Name 'cargo-nextest') {
            $env:CARGO_USE_NEXTEST = '1'
        }
    }

    # CMake: prefer Ninja generator for native C/C++ dependencies in build.rs
    if (-not $env:CMAKE_GENERATOR) {
        if (Test-CargoCommand -Name 'ninja') { $env:CMAKE_GENERATOR = 'Ninja' }
    }

    # Use machine-config-aware defaults for shared caches, but keep project target dirs local by default.
    $targetMode = Get-CargoTargetMode
    if (-not $env:CARGO_TARGET_DIR -and $targetMode -eq 'shared') { $env:CARGO_TARGET_DIR = if ($mc['CargoTargetDir']) { $mc['CargoTargetDir'] } else { Join-Path $CacheRoot 'cargo-target' } }
    if (-not $env:RUSTUP_HOME) { $env:RUSTUP_HOME = if ($mc['RustupHome']) { $mc['RustupHome'] } else { Join-Path $CacheRoot 'rustup' } }

    Ensure-Directory -Path $env:SCCACHE_DIR
    # A nearly full target drive fails builds mid-link (os error 112); check it before the directory is created.
    # Process scope only, never fails the build. See Private/DiskSpaceGuard.ps1 and docs/disk-space-guard.md.
    if ($env:CARGO_TARGET_DIR) { $null = Invoke-CargoToolsDiskGuard -CacheRoot $CacheRoot -ManagedTargetDir $mc['CargoTargetDir'] }
    if ($env:CARGO_TARGET_DIR) { Ensure-Directory -Path $env:CARGO_TARGET_DIR }
    Ensure-Directory -Path $env:CARGO_HOME
    Ensure-Directory -Path $env:RUSTUP_HOME
    if ($env:RUST_ANALYZER_CACHE_DIR) { Ensure-Directory -Path $env:RUST_ANALYZER_CACHE_DIR }

    if (-not $sccacheDisabled -and $sccacheExe) {
        # When the shared server is restarted or cannot be reached, compile locally instead of failing the
        # build (sccache >= 0.21 also covers connect/start failures). See docs/remote-sccache.md.
        if (-not $env:SCCACHE_IGNORE_SERVER_IO_ERROR) { $env:SCCACHE_IGNORE_SERVER_IO_ERROR = '1' }
        try {
            $null = Set-SccacheRemoteEnv
        } catch {
            # Never let the optional store break a build: the server keeps whatever config it has, and no
            # restart is attempted for this build.
            Write-Warning "[sccache-remote] remote cache state not updated: $($_.Exception.Message)"
            $script:SccacheRemoteState = $null
        }
    }
}

function Get-SccacheMemoryMB {
    $procs = @(Get-Process -Name 'sccache' -ErrorAction SilentlyContinue)
    if ($procs.Count -gt 0) {
        $total = ($procs | Measure-Object -Property WorkingSet64 -Sum).Sum
        return [math]::Round($total / 1MB, 0)
    }
    return 0
}

function Get-SccacheServerPort {
    # Match sccache's native TCP default, not the wrapper's port allocation policy.
    if (-not (Test-IsWindows) -and $env:SCCACHE_SERVER_UDS) {
        throw 'CargoTools TCP health checks do not support SCCACHE_SERVER_UDS.'
    }
    $port = 4226
    if ($env:SCCACHE_SERVER_PORT) {
        if (-not [int]::TryParse($env:SCCACHE_SERVER_PORT, [ref]$port) -or $port -lt 1 -or $port -gt 65535) {
            throw 'SCCACHE_SERVER_PORT must be a TCP port between 1 and 65535.'
        }
    }
    return $port
}

function Test-SccacheEndpointListening {
    param([ValidateRange(1, 65535)][int]$Port)
    # Passive inspection first: it sends nothing to the endpoint.
    foreach ($endpoint in [System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()) {
        if ($endpoint.Port -eq $Port -and
            ($endpoint.Address.Equals([System.Net.IPAddress]::Loopback) -or
             $endpoint.Address.Equals([System.Net.IPAddress]::Any))) {
            return $true
        }
    }
    # Fallback: on some Windows builds (observed on dtm-p1gen9, build 26300) the OS listener table
    # omits live loopback listeners, even one this process just bound. Trusting the table alone made
    # every healthy server look absent, so each wrapped build "started" a second server on a new
    # port and then reported "listener disappeared". A connect that is closed at once sends no
    # protocol bytes (sccache logs nothing for it) and proves the endpoint accepts connections.
    # A loopback accept completes in well under a millisecond, while a refused connect can sit out
    # the whole wait (1016 ms measured at 1000 ms), so keep it short: every negative probe pays it.
    $client = New-Object System.Net.Sockets.TcpClient ([System.Net.Sockets.AddressFamily]::InterNetwork)
    try {
        return ($client.ConnectAsync([System.Net.IPAddress]::Loopback, $Port).Wait(250) -and $client.Connected)
    } catch {
        return $false
    } finally {
        $client.Dispose()
    }
}

function Invoke-SccacheControl {
    param(
        [ValidateSet('--show-stats', '--start-server', '--stop-server')]
        [string]$Command,
        [ValidateRange(1, 65535)][int]$Port,
        # Matches the wrapper's default startup allowance; applies to CLI clients only.
        [ValidateRange(1, 2147483647)][int]$TimeoutMilliseconds = 30000
    )
    $executable = Resolve-Sccache
    if (-not $executable) { throw 'sccache binary not found in PATH' }
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $executable
    $startInfo.Arguments = $Command # Fixed single token; compatible with PowerShell 5.1.
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.EnvironmentVariables['SCCACHE_SERVER_PORT'] = [string]$Port
    # Unix-domain sockets take precedence over the TCP port in native sccache.
    # An explicitly selected TCP endpoint must not control a different server.
    $startInfo.EnvironmentVariables.Remove('SCCACHE_SERVER_UDS')
    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $startInfo
    $deadline = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        # The server is a child of this client, and every compiler a child of the server.
        $self = [System.Diagnostics.Process]::GetCurrentProcess()
        $hadPriority = if ($Command -eq '--start-server') { Set-BuildPriority $self }
        try { $launched = $process.Start() } finally { if ($hadPriority) { $self.PriorityClass = $hadPriority } }
        if (-not $launched) { throw 'Unable to launch sccache control client.' }
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        $remaining = [int][math]::Max(0, $TimeoutMilliseconds - $deadline.ElapsedMilliseconds)
        if (-not $process.WaitForExit($remaining)) {
            # Kill only this owned CLI client, never its server descendants.
            $process.Kill()
            throw "sccache $Command timed out after ${TimeoutMilliseconds}ms on port $Port."
        }
        # A spawned daemon must not keep this wrapper waiting on inherited pipes.
        $remaining = [int][math]::Max(0, $TimeoutMilliseconds - $deadline.ElapsedMilliseconds)
        if (-not [System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]@($stdout, $stderr), $remaining)) {
            throw "sccache $Command output did not close on port $Port."
        }
        return [pscustomobject]@{ ExitCode = $process.ExitCode; Output = $stdout.Result; Error = $stderr.Result }
    } finally {
        $process.Dispose()
    }
}

function Set-SccacheServerPriority {
    # A server that was started without the wrapper runs at normal priority, and so do its compilers. netstat needs
    # 0.07 s where Get-NetTCPConnection needs 3.7 s, and its column of the remote address does not depend on the language.
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][int]$Port)
    if (-not (Test-IsWindows)) { return }
    $line = @(& "$env:SystemRoot\System32\netstat.exe" -ano -p TCP 2>$null) -match "^\s*TCP\s+(127\.0\.0\.1|0\.0\.0\.0):$Port\s+0\.0\.0\.0:0\s"
    if ("$($line | Select-Object -First 1)" -notmatch '(\d+)\s*$') { return }
    $server = Get-Process -Id ([int]$Matches[1]) -ErrorAction SilentlyContinue
    if (-not $server -or $server.ProcessName -ne 'sccache') { return }
    if ($PSCmdlet.ShouldProcess("sccache server on port $Port", 'Lower the priority') -and (Set-BuildPriority $server)) {
        Write-Verbose "[priority] the sccache server on port $Port now runs at $(Get-BuildPriorityClass)"
    }
}

function Get-SccacheStartupLock {
    if (([System.Management.Automation.PSTypeName]'CargoTools.ProcessMutex').Type) {
        return [CargoTools.ProcessMutex]::TryAcquire('CargoTools_SccacheStartup', 10000)
    }
    return $null
}

function Wait-SccachePortClosed {
    # --stop-server returns before the old server has closed its socket; starting at once found the port still
    # listening, skipped the start and reported a dying server (review finding, PR #34). True once it is closed.
    param([Parameter(Mandatory)][int]$Port, [int]$TimeoutMs = 3000)
    $closing = [System.Diagnostics.Stopwatch]::StartNew()
    while ((Test-SccacheEndpointListening -Port $Port) -and $closing.ElapsedMilliseconds -lt $TimeoutMs) { Start-Sleep -Milliseconds 100 }
    return -not (Test-SccacheEndpointListening -Port $Port)
}

function Start-SccacheServerWithFallback {
    # Starts the server on $Port. When it will not start with the store (the store accepted TCP but sccache did
    # not: rejected credentials, a store still loading its snapshot), the generated config is rewritten disk-only
    # and the server started again, so the build keeps a local cache. No stamp is written then, so the next
    # build sees the level mismatch and retries the store. Used for a cold start and for a restart.
    param([Parameter(Mandatory)][int]$Port, $RemoteState, [string]$Action = 'startup')
    $started = Invoke-SccacheControl -Command '--start-server' -Port $Port
    $health = Test-SccacheHealth -Port $Port
    if ($health.Healthy) {
        Save-SccacheRemoteStamp -State $RemoteState -Port $Port
        return $true
    }
    if ($RemoteState -and $RemoteState.Configured -and $RemoteState.DesiredLevels -gt 1 -and $RemoteState.ConfPath) {
        Write-Warning "[sccache-remote] sccache would not start with the store (exit $($started.ExitCode)); starting with the local disk cache only."
        $null = Write-SccacheRemoteDiskOnlyConf -Path $RemoteState.ConfPath
        $started = Invoke-SccacheControl -Command '--start-server' -Port $Port
        $health = Test-SccacheHealth -Port $Port
    }
    if (-not $health.Healthy) { Write-Warning "sccache endpoint $Port failed $Action (exit $($started.ExitCode)): $($health.Error)" }
    return $health.Healthy
}

function Start-SccacheServer {
    <#
    .SYNOPSIS
    Starts the selected endpoint without disturbing other builds.
    .PARAMETER MaxMemoryMB
    Advisory threshold for aggregate sccache process memory; never triggers a restart.
    .PARAMETER Force
    Explicitly requests a graceful restart of only the selected endpoint under the startup lock.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param(
        [int]$MaxMemoryMB = 2048,
        [switch]$Force
    )

    if (Test-Truthy $env:SCCACHE_DISABLE) { return $false }

    # Routine starts are idempotent. Process counts include compiler clients and
    # unrelated endpoints, so they must never drive lifecycle operations.
    $mutexHandle = $null
    $useMutex = ([System.Management.Automation.PSTypeName]'CargoTools.ProcessMutex').Type
    if ($useMutex) {
        $mutexHandle = Get-SccacheStartupLock
        if (-not $mutexHandle) {
            Write-Verbose '[sccache] Startup lock unavailable; checking only the selected endpoint.'
            if ($Force) { return $false }
            return (Test-SccacheHealth).Healthy
        }
    }

    try {
        $port = Get-SccacheServerPort
        $memMB = Get-SccacheMemoryMB
        if ($memMB -gt $MaxMemoryMB) {
            Write-Verbose "[Memory] Aggregate sccache memory ${memMB}MB exceeds advisory ${MaxMemoryMB}MB; shared processes retained."
        }
        if ($Force) {
            if (-not $mutexHandle) {
                Write-Warning 'Explicit sccache restart requires the startup lock.'
                return $false
            }
            if (-not $PSCmdlet.ShouldProcess("sccache TCP port $port", 'Gracefully restart')) { return $false }
            Stop-SccacheServer -Port $port
            if (-not (Wait-SccachePortClosed -Port $port)) { return $false }
        }
        $health = Test-SccacheHealth -Port $port
        if ($health.Healthy) {
            Set-SccacheServerPriority -Port $port
            # A healthy server can still be the wrong one for the remote store's current state (a store that
            # went away makes every local miss wait for its IO timeout; one started while the store was down
            # never uses it). Other builds may be compiling through it, and sccache cannot say so, so by default
            # this only reports the mismatch (issue #49); see Get-SccacheRemoteRestartMode.
            $remoteState = $script:SccacheRemoteState
            if (-not (Test-SccacheRemoteRestartNeeded -State $remoteState -RunningLevels $health.CacheLevels -Port $port)) {
                if ($null -ne $health.CacheLevels) { Save-SccacheRemoteStamp -State $remoteState -Port $port -IfAbsent }
                return $true
            }
            $mismatch = "the sccache server on port $port does not match the remote cache config ($($health.CacheLevels) cache level(s) running, $($remoteState.DesiredLevels) expected)"
            $restartMode = Get-SccacheRemoteRestartMode
            if ($restartMode -eq 'off' -or -not $mutexHandle) {
                Write-Verbose "[sccache-remote] $mismatch; restart skipped."
                return $true
            }
            if ($restartMode -eq 'explicit') {
                Write-Warning "[sccache-remote] $mismatch. Builds keep using it. When nothing is compiling, restart it with: `$env:SCCACHE_SERVER_PORT = '$port'; Start-SccacheServer -Force (or set CARGOTOOLS_SCCACHE_REMOTE_RESTART=idle to restart automatically on an idle host)."
                return $true
            }
            $busy = Get-SccacheHostBusyReason -Port $port
            if ($busy) {
                Write-Warning "[sccache-remote] $mismatch; restart deferred because the host is busy: $busy."
                return $true
            }
            if (-not $PSCmdlet.ShouldProcess("sccache TCP port $port", 'Restart to apply the remote cache state')) { return $true }
            Write-Verbose "[sccache-remote] restarting idle server: $mismatch."
            try {
                Stop-SccacheServer -Port $port
            } catch {
                # The running server is healthy; a refused stop must not turn caching off for this build.
                Write-Warning "[sccache-remote] could not restart sccache on port $port; keeping the running server: $($_.Exception.Message)"
                return $true
            }
            if (-not (Wait-SccachePortClosed -Port $port)) { return (Test-SccacheHealth -Port $port).Healthy }
            return (Start-SccacheServerWithFallback -Port $port -RemoteState $remoteState -Action 'restart')
        }
        if (-not $health.EndpointChecked) {
            Write-Warning "Unable to inspect sccache endpoint ${port}: $($health.Error)"
            return $false
        }
        if ($health.Running) {
            Write-Warning "sccache endpoint $port is unresponsive; leaving it intact: $($health.Error)"
            return $false
        }
        if (-not $Force -and -not $PSCmdlet.ShouldProcess("sccache TCP port $port", 'Start')) { return $false }
        return (Start-SccacheServerWithFallback -Port $port -RemoteState $script:SccacheRemoteState -Action 'startup')
    } catch {
        Write-Warning "Unable to start sccache server: $_"
    } finally {
        if ($mutexHandle) {
            $mutexHandle.Dispose()
        }
    }
    return $false
}

function Test-SccacheHealth {
    <#
    .SYNOPSIS
    Verifies the selected TCP endpoint is listening and responds to stats.
    .OUTPUTS
    ProcessCount and MemoryMB are aggregate diagnostics, not endpoint ownership.
    #>
    [CmdletBinding()]
    param([ValidateRange(0, 65535)][int]$Port = 0)

    $result = [PSCustomObject]@{
        Healthy      = $false
        Running      = $false
        EndpointChecked = $false
        ProcessCount = 0
        MemoryMB     = 0
        Port         = $Port
        CacheLevels  = $null
        Error        = $null
    }

    $procs = @(Get-Process -Name 'sccache' -ErrorAction SilentlyContinue)
    $result.ProcessCount = $procs.Count
    $result.MemoryMB = Get-SccacheMemoryMB

    try {
        if ($Port -eq 0) { $Port = Get-SccacheServerPort }
        $result.Port = $Port
        $result.Running = Test-SccacheEndpointListening -Port $Port
        $result.EndpointChecked = $true
        if (-not $result.Running) {
            $result.Error = "No sccache listener on port $Port"
            return $result
        }
        $stats = Invoke-SccacheControl -Command '--show-stats' -Port $Port
        # --show-stats can succeed with synthetic zero stats when no server exists.
        $result.Running = Test-SccacheEndpointListening -Port $Port
        $result.Healthy = $result.Running -and $stats.ExitCode -eq 0
        if ($result.Healthy -and $stats.PSObject.Properties['Output']) {
            $result.CacheLevels = Get-SccacheCacheLevelCount -StatsText $stats.Output
        }
        if (-not $result.Running) {
            $result.Error = "sccache listener disappeared from port $Port"
        } elseif (-not $result.Healthy) {
            $result.Error = "sccache --show-stats returned exit code $($stats.ExitCode): $($stats.Error)"
        }
    } catch {
        $result.Error = "sccache health check exception: $_"
    }

    return $result
}

function Stop-SccacheServer {
    <# .SYNOPSIS
    Requests graceful shutdown of only the selected endpoint; never kills processes.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([ValidateRange(0, 65535)][int]$Port = 0)
    if ($Port -eq 0) { $Port = Get-SccacheServerPort }
    if (-not (Test-SccacheEndpointListening -Port $Port)) { return }
    if (-not $PSCmdlet.ShouldProcess("sccache TCP port $Port", 'Gracefully stop')) { return }
    $stopped = Invoke-SccacheControl -Command '--stop-server' -Port $Port
    if ($stopped.ExitCode -ne 0) {
        throw "sccache shutdown failed on port $Port (exit $($stopped.ExitCode)): $($stopped.Error)"
    }
}

function Get-OptimalBuildJobs {
    param([switch]$LowMemory)
    $lowMemoryJobs = 2

    if ($LowMemory) { return $lowMemoryJobs }

    # Check machine config first
    $mc = Get-MachineConfig
    $configuredJobs = $mc['BuildJobs']

    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
        if ($os) {
            $freeGB = [math]::Round($os.FreePhysicalMemory / 1MB, 1)
            if ($freeGB -lt 4) { return $lowMemoryJobs }
        }
    } catch {}

    if ($configuredJobs) { return [int]$configuredJobs }
    return 4
}

function Resolve-BundledRustLld {
    <#
    .SYNOPSIS
    Finds the bundled rust-lld.exe in the active Rust toolchain.
    .DESCRIPTION
    Rust ships a bundled lld linker at <toolchain>/lib/rustlib/x86_64-pc-windows-msvc/bin/rust-lld.exe.
    This is significantly faster than link.exe and requires no external LLVM install.
    #>
    $rustupPath = Get-RustupPath
    if (-not (Test-Path $rustupPath)) { return $null }

    $rustupHome = if ($env:RUSTUP_HOME) { $env:RUSTUP_HOME }
                  else {
                      $mc = Get-MachineConfig
                      if ($mc['RustupHome'] -and (Test-Path $mc['RustupHome'])) { $mc['RustupHome'] }
                      else { Join-Path $env:USERPROFILE '.rustup' }
                  }

    try {
        $toolchain = Resolve-CargoToolchain -RustupPath $rustupPath
        if ($toolchain) {
            # RUSTUP_TOOLCHAIN may hold the short name (1.101.0, stable); the folder always has the host in its name.
            foreach ($name in $toolchain, "$toolchain-x86_64-pc-windows-msvc") {
                $bundledPath = Join-Path $rustupHome "toolchains\$name\lib\rustlib\x86_64-pc-windows-msvc\bin\rust-lld.exe"
                if (Test-Path $bundledPath) { return $bundledPath }
            }
        }
    } catch {
        Write-Verbose "Failed to resolve bundled rust-lld: $_"
    }
    return $null
}

function Resolve-LldLinker {
    # Priority 1: Explicit path
    if ($env:CARGO_LLD_PATH -and (Test-Path $env:CARGO_LLD_PATH)) {
        return $env:CARGO_LLD_PATH
    }
    # Priority 2: rust-lld of the active toolchain. Every host with the toolchain has it under the same name, so the
    # hosts' rustc flags match and one host can use what another compiled.
    $bundled = Resolve-BundledRustLld
    if ($bundled) { return $bundled }
    # Priority 3: an LLVM installation
    $lldPath = Find-CargoCommandPath -Name 'lld-link'
    if ($lldPath) { return $lldPath }
    $lldDefault = 'C:\Program Files\LLVM\bin\lld-link.exe'
    if (Test-Path $lldDefault) { return $lldDefault }
    return $null
}

function Get-ProjectCargoLinker {
    <#
    .SYNOPSIS
    The linker that a project's own .cargo config names for x86_64-pc-windows-msvc, or nothing.
    .DESCRIPTION
    cargo reads .cargo/config and .cargo/config.toml in the working directory and in every folder above it; the nearest
    one wins. The file in $CARGO_HOME belongs to the host, not to a project, and is left out.
    #>
    param([string]$Directory = (Get-Location -PSProvider FileSystem).ProviderPath)
    $cargoHome = if ($env:CARGO_HOME) { $env:CARGO_HOME } else { Join-Path $HOME '.cargo' }
    $cargoHome = [IO.Path]::GetFullPath($cargoHome).TrimEnd('\', '/')
    for ($folder = $Directory; $folder; $folder = [IO.Path]::GetDirectoryName($folder)) {
        $settings = [IO.Path]::Combine($folder, '.cargo')
        if ([IO.Path]::GetFullPath($settings).TrimEnd('\', '/') -eq $cargoHome) { continue }
        foreach ($name in 'config', 'config.toml') {
            $file = [IO.Path]::Combine($settings, $name)
            if (-not [IO.File]::Exists($file)) { continue }
            $section = (Read-TomlSections -Path $file)['target.x86_64-pc-windows-msvc']
            if ($section -and $section['linker']) { return [string]$section['linker'] }
        }
    }
    return $null
}

function Apply-LinkerSettings {
    param(
        [bool]$UseLld,
        [string]$LldPath
    )

    if ($UseLld) {
        if ($LldPath) {
            # rustc finds its own rust-lld by name and needs no linker-flavor for it. The full path and the flag would
            # both be part of the compiler cache's key and differ from host to host.
            $env:CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_LINKER = if ($LldPath -eq (Resolve-BundledRustLld)) { 'rust-lld' } else { $LldPath }
            return $true
        }
        Write-Warning 'CARGO_USE_LLD requested, but no lld-link.exe or bundled rust-lld found. Falling back to link.exe.'
    }

    # Cargo prepends target directories to PATH. A coreutils link.exe there
    # can shadow MSVC, so prefer the active x64 tools and then VS discovery.
    # Get-MsvcClExePath also searches PATH, which is unsafe for this choice.
    $linker = 'link.exe'
    $absolute = '^(?:[A-Za-z]:[\\/]|\\\\[^\\]+\\[^\\]+\\)'
    foreach ($root in $env:VCToolsInstallDir, $env:VCINSTALLDIR) {
        if ($root -notmatch $absolute) { continue }
        $bin = [IO.Path]::Combine($root, 'bin\Hostx64\x64')
        $candidate = [IO.Path]::Combine($bin, 'link.exe')
        if ([IO.File]::Exists([IO.Path]::Combine($bin, 'cl.exe')) -and [IO.File]::Exists($candidate)) {
            $linker = $candidate
            break
        }
    }
    if ($linker -eq 'link.exe') {
        $msvc = Get-MsvcInfo
        if ($msvc -and $msvc.LinkExePath -match $absolute -and [IO.File]::Exists($msvc.LinkExePath)) {
            $linker = $msvc.LinkExePath
        }
    }
    $env:CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_LINKER = $linker
    return $false
}

function Apply-NativeCpuFlag {
    param([bool]$UseNative)
    if ($UseNative) { Add-RustFlags '-C target-cpu=native' }
}
