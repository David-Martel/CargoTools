function Invoke-CargoWrapper {
<#
.SYNOPSIS
Centralized cargo wrapper with sccache and diagnostics support.
.DESCRIPTION
Sets sccache defaults, optional linkers, and runs preflight diagnostics before cargo builds.
Standalone --version or -V queries accept --verbose or -v in either order.
They use the selected toolchain without initializing the build environment.
.PARAMETER ArgumentList
Raw cargo arguments to pass through.
.PARAMETER WorkingDirectory
Existing filesystem directory used for both normal and raw invocations. The path
is literal, and the caller's location is restored on every return or exception.
.LINK
../docs/Invoke-CargoWrapper.md#-workingdirectory
.EXAMPLE
Invoke-CargoWrapper --wrapper-help
.EXAMPLE
Invoke-CargoWrapper -ArgumentList @('--raw', 'test', 'filter', '--', '--nocapture')
Use an explicit array when passing a Cargo argument separator. PowerShell consumes
an unquoted -- token during advanced-function parameter binding.
.EXAMPLE
pwsh -NoProfile -c "Import-Module CargoTools; Invoke-CargoWrapper check && Invoke-CargoWrapper clippy --all-targets -- -D warnings"
Build gate. A non-zero cargo result makes the call write a non-terminating error, so `$?` is
false, `&&` stops the chain and the process exits 1.
.EXAMPLE
pwsh -NoProfile -c "Import-Module CargoTools; Invoke-CargoWrapper test; exit `$LASTEXITCODE"
Exits with cargo's own code (for example 101 for a failed test run).
.OUTPUTS
System.Int32. The exit code of the last command the wrapper ran (0 on success).
.NOTES
Status contract: the exit code is returned as the last output item and published in
$LASTEXITCODE. A non-zero code also writes a non-terminating error (ErrorId
CargoToolsNonZeroExit, TargetObject = the exit code) so `$?` is $false. That is what
`pwsh -Command`, `&&` and `if ($?)` read; LASTEXITCODE alone does not fail a -Command process.
The process exit code is then 1; use "; exit `$LASTEXITCODE" for the exact cargo code.
The error does not become an exception for callers that set $ErrorActionPreference = 'Stop';
pass -ErrorAction Stop explicitly to get one, or -ErrorAction SilentlyContinue to hide the
message while keeping `$?` false.
Separate statements joined with ';' are independent: -Command reflects only the last one, so a
failure in an earlier statement is masked. Chain gates with '&&' (PowerShell 7+) or test `$?`.
PowerShell resolves '-p' as an ambiguous prefix of common parameters (-PipelineVariable,
-ProgressAction); write '--package' or pass -ArgumentList @('-p', 'name').
#>
    [CmdletBinding(DefaultParameterSetName = 'Args')]
    param(
        [Parameter(ParameterSetName = 'Args', ValueFromRemainingArguments = $true, Position = 0)]
        [string[]]$ArgumentList,

        [Parameter(ParameterSetName = 'Named', Mandatory = $true)]
        [string]$Command,

        [Parameter(ParameterSetName = 'Named')]
        [string[]]$AdditionalArgs,

        [Parameter(ParameterSetName = 'Named')]
        [string]$WorkingDirectory
    )

    # Publish the wrapper outcome after diagnostics and queue cleanup, which may
    # run native tools and overwrite LASTEXITCODE. Exceptions default to failure.
    $wrapperExitCode = 1
    $wrapperThrew = $false
    # What the caller's session holds, put back at the end: the wrapper's choice is for this one build.
    $linkerVariable = 'CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_LINKER'
    $linkerBefore = [Environment]::GetEnvironmentVariable($linkerVariable)
    $popLocation = $false
    try {
    $rawArgs = if ($PSCmdlet.ParameterSetName -eq 'Named') {
        $argsList = New-Object System.Collections.Generic.List[string]
        $argsList.Add($Command)
        if ($AdditionalArgs) { $argsList.AddRange($AdditionalArgs) }
        $argsList.ToArray()
    } elseif ($ArgumentList) {
        @($ArgumentList)
    } else {
        @()
    }
    if ($rawArgs -isnot [System.Array]) { $rawArgs = @($rawArgs) }
    $passThrough = New-Object System.Collections.Generic.List[string]
    $helpRequested = $false
    $wrapperOnly = $false
    $rawMode = $false
    $useNextest = $null
    $useLld = $null
    $useNative = $null
    $useFastlink = $null
    $llmDebug = $false
    $llmOutput = $false
    $autoCopy = $null
    $fix = $false
    $useTimings = $null
    $releaseOptimized = $false
    $quickCheck = $null
    $gatesRequested = $false
    $enforceQuality = $true
    $runPostBuildNextest = $true
    $runPostBuildDoctest = $true

    function Show-WrapperHelp {
        $sharedCacheRoot = Resolve-CacheRoot
        Write-Host 'cargo-wrapper.ps1 - Centralized Rust build wrapper' -ForegroundColor Cyan
        Write-Host ''
        Write-Host 'Usage:' -ForegroundColor Yellow
        Write-Host '  cargo [cargo-args]' -ForegroundColor Gray
        Write-Host '  cargo --help | -h              Show wrapper + cargo help' -ForegroundColor Gray
        Write-Host '  cargo --wrapper-help           Show wrapper help only' -ForegroundColor Gray
        Write-Host '  Invoke-CargoWrapper -Command build -AdditionalArgs --release -WorkingDirectory <path>' -ForegroundColor Gray
        Write-Host ''
        Write-Host 'Defaults enforced:' -ForegroundColor Yellow
        Write-Host '  - sccache enabled (RUSTC_WRAPPER=sccache)' -ForegroundColor Gray
        Write-Host "  - sccache cache dir: $sharedCacheRoot\sccache" -ForegroundColor Gray
        Write-Host "  - shared cargo/rustup homes: $sharedCacheRoot\cargo-home and $sharedCacheRoot\rustup" -ForegroundColor Gray
        Write-Host '  - project-local target/ output by default' -ForegroundColor Gray
        Write-Host '  - queued top-level cargo execution to prevent contention storms' -ForegroundColor Gray
        Write-Host '  - sccache port: dynamically selected outside Windows excluded ranges' -ForegroundColor Gray
        Write-Host '  - build runs the gates (check + clippy + fmt --check, then nextest + doctests) unless a workflow does on every pull request' -ForegroundColor Gray
        Write-Host '  - bench and check run the gates (check + clippy + fmt --check) first; fixes are opt-in' -ForegroundColor Gray
        Write-Host ''
        Write-Host 'Passthrough mode:' -ForegroundColor Yellow
        Write-Host '  --raw | --passthrough       Bypass all wrapper behavior (no preflight, no env, no auto-copy)' -ForegroundColor Gray
        Write-Host '  CARGO_RAW=1                 Enable raw mode via environment' -ForegroundColor Gray
        Write-Host ''
        Write-Host 'Wrapper flags:' -ForegroundColor Yellow
        Write-Host '  --use-lld | --no-lld            Toggle lld-link (LLVM linker)' -ForegroundColor Gray
        Write-Host '  --use-native | --no-native      Toggle -C target-cpu=native' -ForegroundColor Gray
        Write-Host '  --fastlink | --no-fastlink      Toggle MSVC /DEBUG:FASTLINK' -ForegroundColor Gray
        Write-Host '  --llm-debug                     Enable LLM-friendly debug defaults' -ForegroundColor Gray
        Write-Host '  --preflight                     Run pre-build diagnostics (cargo check)' -ForegroundColor Gray
        Write-Host '  --preflight-mode <check|clippy|fmt|deny|all>' -ForegroundColor Gray
        Write-Host '  --preflight-ra                  Run rust-analyzer diagnostics before build' -ForegroundColor Gray
        Write-Host '  --no-preflight                  Disable all preflight and RA diagnostics; wins over env and other preflight flags (explicit --fix still applies)' -ForegroundColor Gray
        Write-Host '  --gates                         Run check, clippy, fmt --check and the tests with a build' -ForegroundColor Gray
        Write-Host '  --fix                           Apply clippy --fix + fmt (mutates source; opt-in only)' -ForegroundColor Gray
        Write-Host '  --preflight-strict              Treat warnings as errors for clippy' -ForegroundColor Gray
        Write-Host '  --preflight-blocking            Fail build on preflight errors' -ForegroundColor Gray
        Write-Host '  --preflight-nonblocking         Continue build on preflight errors' -ForegroundColor Gray
        Write-Host '  --preflight-force               Force preflight even in IDE contexts' -ForegroundColor Gray
        Write-Host '  --quick-check | --no-quick-check Rewrite build -> check for fast validation' -ForegroundColor Gray
        Write-Host '  --nextest                       Use cargo-nextest for test commands' -ForegroundColor Gray
        Write-Host '  --no-nextest                    Force standard cargo test' -ForegroundColor Gray
        Write-Host '  --timings                       Generate HTML build timing report' -ForegroundColor Gray
        Write-Host '  --release-optimized             Enable thin LTO + codegen-units=1 for release builds' -ForegroundColor Gray
        Write-Host '  --llm-output                    Emit single-line JSON status (for LLM agents)' -ForegroundColor Gray
        Write-Host ''
        Write-Host 'Env toggles (for blank cargo invocations):' -ForegroundColor Yellow
        Write-Host '  CARGO_USE_LLD=1|0, CARGO_USE_NATIVE=1|0, CARGO_USE_FASTLINK=1|0' -ForegroundColor Gray
        Write-Host '  CARGO_LLD_PATH=C:\Program Files\LLVM\bin\lld-link.exe' -ForegroundColor Gray
        Write-Host '  CARGO_PREFLIGHT=1, CARGO_PREFLIGHT_MODE=check|clippy|fmt|all' -ForegroundColor Gray
        Write-Host '  CARGO_PREFLIGHT_STRICT=1, CARGO_RA_PREFLIGHT=1' -ForegroundColor Gray
        Write-Host '  CARGO_PREFLIGHT_BLOCKING=1      Fail build on preflight errors' -ForegroundColor Gray
        Write-Host '  CARGO_PREFLIGHT_IDE_GUARD=1     Disable preflight in IDE contexts' -ForegroundColor Gray
        Write-Host '  CARGO_PREFLIGHT_FORCE=1         Force preflight even in IDE contexts' -ForegroundColor Gray
        Write-Host '  CARGO_RAW=1                     Bypass all wrapper behavior' -ForegroundColor Gray
        Write-Host '  CARGO_QUICK_CHECK=1             Rewrite build -> check for validation' -ForegroundColor Gray
        Write-Host '  CARGO_USE_NEXTEST=1             Use cargo-nextest for test commands' -ForegroundColor Gray
        Write-Host '  CARGO_TIMINGS=1                 Generate build timing report' -ForegroundColor Gray
        Write-Host '  CARGO_RELEASE_LTO=1             Enable thin LTO for release builds' -ForegroundColor Gray
        Write-Host '  CARGO_VERBOSITY=llm             Enable JSON output for LLM agents' -ForegroundColor Gray
        Write-Host '  CARGOTOOLS_RUST_TOOLCHAIN=<toolchain>  Pin wrapper rustup toolchain' -ForegroundColor Gray
        Write-Host '  CARGOTOOLS_ENFORCE_QUALITY=1|0  The gates for every command, or for none (default: not for a plain build that a workflow checks; never mutates source)' -ForegroundColor Gray
        Write-Host '  CARGOTOOLS_AUTO_FIX=1|0         Opt in to automatic clippy --fix + fmt (mutates source; default: 0)' -ForegroundColor Gray
        Write-Host '  CARGOTOOLS_RUN_TESTS_AFTER_BUILD=1|0  nextest after a build (default: with the gates)' -ForegroundColor Gray
        Write-Host '  CARGOTOOLS_RUN_DOCTESTS_AFTER_BUILD=1|0 doctests after a build (default: with the gates)' -ForegroundColor Gray
        Write-Host '  RA_DIAGNOSTICS_FLAGS="--disable-build-scripts --disable-proc-macros"' -ForegroundColor Gray
        Write-Host ''
        Write-Host 'Common helpers:' -ForegroundColor Yellow
        Write-Host '  sccache --show-stats' -ForegroundColor Gray
        Write-Host '  sccache --zero-stats' -ForegroundColor Gray
        Write-Host '  sccache --stop-server' -ForegroundColor Gray
        Write-Host '  sccache --start-server' -ForegroundColor Gray
        Write-Host ''
        Write-Host 'Build output auto-copy:' -ForegroundColor Yellow
        Write-Host '  Only used when building against a nonlocal/shared CARGO_TARGET_DIR' -ForegroundColor Gray
        Write-Host '  Tests and benchmarks require opt-in and otherwise keep outputs in the shared target' -ForegroundColor Gray
        Write-Host '  Enable with: $env:CARGO_AUTO_COPY=1 or --auto-copy' -ForegroundColor Gray
        Write-Host '  --no-auto-copy          Disable local output copy for this run' -ForegroundColor Gray
        Write-Host '  --auto-copy             Force local output copy for this run' -ForegroundColor Gray
        Write-Host ''
        Write-Host 'Verbosity control:' -ForegroundColor Yellow
        Write-Host '  -q, --quiet             Suppress non-error output' -ForegroundColor Gray
        Write-Host '  -v, --verbose           Show detailed progress and sccache stats' -ForegroundColor Gray
        Write-Host '  -vv, --debug            Show debug-level diagnostics' -ForegroundColor Gray
        Write-Host '  CARGO_VERBOSITY=0|1|2|3 Set via environment (0=quiet, 1=normal, 2=verbose, 3=debug)' -ForegroundColor Gray
        Write-Host ''
        Write-Host 'Docker/WSL helpers (if installed):' -ForegroundColor Yellow
        Write-Host '  cargo-docker [args...]    Run cargo inside Docker' -ForegroundColor Gray
        Write-Host '  cargo-wsl [args...]       Run cargo inside WSL' -ForegroundColor Gray
        Write-Host ''
        Write-Host 'Wrappers:' -ForegroundColor Yellow
        Write-Host '  PowerShell: cargo.ps1 (preferred) -> cargo-route.ps1' -ForegroundColor Gray
        Write-Host '  Direct wrapper: cargo-wrapper.ps1' -ForegroundColor Gray
        Write-Host '  cmd.exe: cargo.cmd / cargo.bat -> cargo.ps1 (pwsh)' -ForegroundColor Gray
        Write-Host ''
    }

    function Ensure-CargoNextest {
        param(
            [string]$RustupPath,
            [string]$Toolchain
        )

        if (-not $Toolchain) { $Toolchain = Resolve-CargoToolchain -RustupPath $RustupPath }
        & $RustupPath run $Toolchain cargo nextest --version 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) { return $true }

        Write-CargoStatus -Phase 'PostBuild' -Message 'cargo-nextest not found, installing...' -Type 'Warning'
        & $RustupPath run $Toolchain cargo install cargo-nextest --locked
        if ($LASTEXITCODE -eq 0) { return $true }

        Write-CargoStatus -Phase 'PostBuild' -Message 'Unable to install cargo-nextest.' -Type 'Error'
        return $false
    }

    function Test-DoctestEligibleScope {
        param(
            [Parameter(Mandatory)]
            [string]$RustupPath,
            [string]$Toolchain,
            [string[]]$ScopeArgs
        )

        if (-not $Toolchain) { $Toolchain = Resolve-CargoToolchain -RustupPath $RustupPath }

        $metadataArgs = New-Object System.Collections.Generic.List[string]
        foreach ($metadataArg in @('metadata', '--no-deps', '--format-version', '1')) {
            $metadataArgs.Add([string]$metadataArg)
        }

        $selectedPackages = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)
        $scope = Normalize-ArgsList $ScopeArgs
        for ($idx = 0; $idx -lt $scope.Count; $idx++) {
            $arg = $scope[$idx]
            switch ($arg) {
                '--package' {
                    if ($idx + 1 -lt $scope.Count) {
                        $idx++
                        [void]$selectedPackages.Add($scope[$idx])
                    }
                    continue
                }
                '-p' {
                    if ($idx + 1 -lt $scope.Count) {
                        $idx++
                        [void]$selectedPackages.Add($scope[$idx])
                    }
                    continue
                }
                '--manifest-path' {
                    if ($idx + 1 -lt $scope.Count) {
                        $metadataArgs.Add('--manifest-path')
                        $idx++
                        $metadataArgs.Add($scope[$idx])
                    }
                    continue
                }
                '--all-features' {
                    $metadataArgs.Add('--all-features')
                    continue
                }
                '--no-default-features' {
                    $metadataArgs.Add('--no-default-features')
                    continue
                }
                '--features' {
                    if ($idx + 1 -lt $scope.Count) {
                        $metadataArgs.Add('--features')
                        $idx++
                        $metadataArgs.Add($scope[$idx])
                    }
                    continue
                }
                default {
                    if ($arg.StartsWith('--package=')) {
                        [void]$selectedPackages.Add(($arg -split '=', 2)[1])
                        continue
                    }
                    if ($arg.StartsWith('--manifest-path=')) {
                        $metadataArgs.Add($arg)
                        continue
                    }
                    if ($arg.StartsWith('--features=')) {
                        $metadataArgs.Add($arg)
                        continue
                    }
                    continue
                }
            }
        }

        $metadataJson = & $RustupPath run $Toolchain cargo $metadataArgs.ToArray() 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $metadataJson) {
            return $true
        }

        try {
            $metadata = $metadataJson | ConvertFrom-Json -Depth 32
        } catch {
            return $true
        }

        $packages = @($metadata.packages)
        if ($selectedPackages.Count -gt 0) {
            $packages = @($packages | Where-Object { $selectedPackages.Contains($_.name) })
        } elseif ($metadata.workspace_members) {
            $workspaceMemberIds = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($memberId in @($metadata.workspace_members)) {
                [void]$workspaceMemberIds.Add([string]$memberId)
            }
            $packages = @($packages | Where-Object { $workspaceMemberIds.Contains([string]$_.id) })
        }

        foreach ($package in $packages) {
            foreach ($target in @($package.targets)) {
                $kinds = @($target.kind)
                $supportsDoctest = $true
                if ($null -ne $target.doctest) {
                    $supportsDoctest = [bool]$target.doctest
                }

                if ($supportsDoctest -and ($kinds -contains 'lib' -or $kinds -contains 'rlib' -or $kinds -contains 'proc-macro')) {
                    return $true
                }
            }
        }

        return $false
    }

    function Remove-CargoToolchainOverrideArg {
        param(
            [System.Collections.Generic.List[string]]$ArgsList
        )

        if ($null -eq $ArgsList) { return $null }
        if ($ArgsList.Count -gt 0 -and $ArgsList[0] -like '+*') {
            $toolchain = $ArgsList[0].TrimStart('+')
            $ArgsList.RemoveAt(0)
            return $toolchain
        }

        return $null
    }

    for ($i = 0; $i -lt $rawArgs.Count; $i++) {
        $arg = $rawArgs[$i]
        if ($arg -eq '--') {
            # Everything after Cargo's separator belongs to the child command,
            # including tokens that happen to match wrapper switches.
            for (; $i -lt $rawArgs.Count; $i++) { $passThrough.Add($rawArgs[$i]) }
            break
        }
        switch ($arg) {
            '--wrapper-help' { $wrapperOnly = $true; continue }
            '--raw' { $rawMode = $true; continue }
            '--passthrough' { $rawMode = $true; continue }
            '--nextest' { $useNextest = $true; continue }
            '--no-nextest' { $useNextest = $false; continue }
            '--llm-output' { $llmOutput = $true; continue }
            '--use-lld' { $useLld = $true; continue }
            '--lld' { $useLld = $true; continue }
            '--no-lld' { $useLld = $false; continue }
            '--use-native' { $useNative = $true; continue }
            '--no-native' { $useNative = $false; continue }
            '--fastlink' { $useFastlink = $true; continue }
            '--use-fastlink' { $useFastlink = $true; continue }
            '--no-fastlink' { $useFastlink = $false; continue }
            '--llm-debug' { $llmDebug = $true; continue }
            '--auto-copy' { $autoCopy = $true; continue }
            '--no-auto-copy' { $autoCopy = $false; continue }
            '--timings' { $useTimings = $true; continue }
            '--no-timings' { $useTimings = $false; continue }
            '--release-optimized' { $releaseOptimized = $true; continue }
            '--quick-check' { $quickCheck = $true; continue }
            '--gates' { $gatesRequested = $true; continue }
            '--fix' { $fix = $true; continue }
            '--no-quick-check' { $quickCheck = $false; continue }
            '--help' { $helpRequested = $true; $passThrough.Add($arg); continue }
            '-h' { $helpRequested = $true; $passThrough.Add($arg); continue }
            'help' { $helpRequested = $true; $passThrough.Add($arg); continue }
            default { $passThrough.Add($arg); continue }
        }
    }

    # Check CARGO_RAW env var
    if (-not $rawMode -and $env:CARGO_RAW -and (Test-Truthy $env:CARGO_RAW)) {
        $rawMode = $true
    }

    $requestedToolchain = Remove-CargoToolchainOverrideArg -ArgsList $passThrough

    # Location custody must also cover raw mode and its early returns.
    if ($WorkingDirectory) {
        $workingDirectoryItem = Get-Item -LiteralPath $WorkingDirectory -Force -ErrorAction SilentlyContinue
        if ($null -eq $workingDirectoryItem -or -not $workingDirectoryItem.PSIsContainer -or
            $workingDirectoryItem.PSProvider.Name -ne 'FileSystem') {
            Write-Error "Working directory must be an existing filesystem directory: $WorkingDirectory"
            $wrapperExitCode = 1
            return $wrapperExitCode
        }
        Push-Location -LiteralPath $workingDirectoryItem.FullName -ErrorAction Stop
        $popLocation = $true
    }

    # Match the complete query before verbosity parsing consumes Cargo's -v.
    # Reject extra wrapper flags and child arguments. -V and -v are distinct.
    $versionOnly = $false
    if ($rawArgs.Count -eq $passThrough.Count + [int][bool]$requestedToolchain) {
        $versionFlags = @('--version', '-V')
        $verboseFlags = @('--verbose', '-v')
        $versionOnly = ($passThrough.Count -eq 1 -and $passThrough[0] -cin $versionFlags) -or
            ($passThrough.Count -eq 2 -and (
                ($passThrough[0] -cin $versionFlags -and $passThrough[1] -cin $verboseFlags) -or
                ($passThrough[1] -cin $versionFlags -and $passThrough[0] -cin $verboseFlags)))
    }

    # Share toolchain resolution and native exit handling with passthrough.
    if ($rawMode -or $versionOnly) {
        if (-not $versionOnly) { Ensure-MsvcEnv }
        $rustupPath = Get-RustupPath
        if (-not (Test-Path $rustupPath)) {
            Write-Error "Error: rustup.exe not found at $rustupPath"
            $wrapperExitCode = 1
            return $wrapperExitCode
        }
        $toolchain = Resolve-CargoToolchain -RustupPath $rustupPath -RequestedToolchain $requestedToolchain
        $rawPassThrough = $passThrough.ToArray()
        & $rustupPath run $toolchain cargo @rawPassThrough
        $wrapperExitCode = $LASTEXITCODE
        return $wrapperExitCode
    }

    # Initialize verbosity from arguments
    if ($llmOutput) {
        Initialize-CargoLlmOutput
    }
    # Verbosity flags belong to CargoTools only before Cargo's separator.
    $verbositySplit = Split-CargoArgsAtDoubleDash -ArgsList $passThrough.ToArray()
    $verbosity = Initialize-CargoVerbosity $verbositySplit.CargoArgs
    $passThroughFiltered = @(Get-VerbosityArgs $verbositySplit.CargoArgs)
    if ($verbositySplit.HasSeparator) {
        $passThroughFiltered += @('--')
        $passThroughFiltered += @($verbositySplit.ToolArgs)
    }
    $passThrough = New-Object System.Collections.Generic.List[string]
    foreach ($arg in $passThroughFiltered) {
        if ($null -ne $arg) { $passThrough.Add([string]$arg) }
    }

    # `cargo b` is `cargo build`: one name from here on, so that both get the same gates.
    $primaryCmd = Get-PrimaryCommand $passThrough.ToArray()
    if ($primaryCmd -ceq 'b') {
        $primaryCmd = 'build'
        $passThrough[$passThrough.IndexOf('b')] = 'build'
    }
    $isBuild = $primaryCmd -eq 'build'
    $gate = Resolve-QualityGate -ArgsList $passThrough.ToArray() -Requested $gatesRequested
    $enforceQuality = $gate.Run
    $runPostBuildNextest = if ($env:CARGOTOOLS_RUN_TESTS_AFTER_BUILD) {
        Test-Truthy $env:CARGOTOOLS_RUN_TESTS_AFTER_BUILD
    } else {
        $enforceQuality
    }
    $runPostBuildDoctest = if ($env:CARGOTOOLS_RUN_DOCTESTS_AFTER_BUILD) {
        Test-Truthy $env:CARGOTOOLS_RUN_DOCTESTS_AFTER_BUILD
    } else {
        $enforceQuality
    }
    # NOTE: $fix (clippy --fix + fmt, which mutates source) is NOT derived from
    # $enforceQuality. It stays opt-in — see the CARGOTOOLS_AUTO_FIX / --fix decision
    # below, once $preflight.Enabled is known.

    if ($primaryCmd -eq 'test') {
        $env:CARGO_RA_PREFLIGHT = '0'
    }

    $preflightSplit = Split-PreflightArgs $passThrough.ToArray()
    if (-not $preflightSplit) { $wrapperExitCode = 1; return $wrapperExitCode }
    if ($llmOutput) { $preflightSplit.State.JsonOutput = $true }

    $passThrough = New-Object System.Collections.Generic.List[string]
    foreach ($arg in @($preflightSplit.Remaining)) {
        if ($null -ne $arg) { $passThrough.Add([string]$arg) }
    }
    $preflight = Apply-PreflightEnvDefaults $preflightSplit.State -EnforceQuality $enforceQuality
    $preflight = Apply-PreflightIdeGuard $preflight

    # Auto-fix (clippy --fix + fmt) mutates the source tree, so it is opt-in only — never
    # implied by the mandatory quality gate ($enforceQuality / $preflight.Enabled) alone.
    # A plain `cargo build` with no flags and no CARGOTOOLS_AUTO_FIX must never rewrite
    # source. $preflight itself still runs its own read-only check/clippy/fmt --check
    # reporting by default; that is a report, not a mutation.
    # Two ways to opt in:
    #   1. Explicit --fix on the command line (captured in $fix by the arg-parse loop above)
    #      always applies, even with --no-preflight.
    #   2. CARGOTOOLS_AUTO_FIX=1 (machine-level convenience default) applies unless the
    #      caller explicitly opted out of preflight (--no-preflight, IDE-guard, etc.).
    $autoFixRequested = if ($env:CARGOTOOLS_AUTO_FIX) { Test-Truthy $env:CARGOTOOLS_AUTO_FIX } else { $false }
    if ($autoFixRequested -and $preflight.Enabled) {
        $fix = $true
    }

    if ($wrapperOnly -or $helpRequested) {
        Show-WrapperHelp
        if ($wrapperOnly -and -not $helpRequested) {
            $wrapperExitCode = 0
            return $wrapperExitCode
        }
    }

    $queueTicket = $null
    try {
        if ($llmDebug -or ($env:CARGO_LLM_DEBUG -and $env:CARGO_LLM_DEBUG -ne '0')) {
            $env:RUST_BACKTRACE = 'full'
            if (-not $env:CARGO_TERM_COLOR) { $env:CARGO_TERM_COLOR = 'always' }
            Add-RustFlags '-C debuginfo=1'
            Set-CargoVerbosity 3
        }

        # Environment setup phase
        Write-CargoBuildPhase -Phase 'Environment' -Starting
        Initialize-CargoEnv
        if ($null -ne (Get-Item -Path 'Function:Test-CargoMachineDependencies' -ErrorAction SilentlyContinue)) {
            $depCheck = Test-CargoMachineDependencies -Quiet
            if (-not $depCheck.Passed) {
                Write-CargoStatus -Phase 'Environment' -Message ("Machine dependency check failed: " + ($depCheck.MissingMandatory -join ', ')) -Type 'Error'
                $wrapperExitCode = 1
                return $wrapperExitCode
            }
        }
        Write-CargoDebug "CARGO_TARGET_DIR: $env:CARGO_TARGET_DIR"
        Write-CargoDebug "SCCACHE_DIR: $env:SCCACHE_DIR"

        # A project that names its linker gets that one: the environment variable that Apply-LinkerSettings sets would
        # win over the project's file. --use-lld and --no-lld are the caller's own word and still decide.
        $projectLinker = if ($null -eq $useLld) { Get-ProjectCargoLinker }
        if ($projectLinker) {
            Write-CargoDebug "Linker of the project's .cargo config: $projectLinker"
            $useLld = $projectLinker -match 'lld'
        } else {
            if ($null -eq $useLld) {
                if ($env:CARGO_USE_LLD) { $useLld = Test-Truthy $env:CARGO_USE_LLD }
                else { $useLld = $false }
            }
            $useLld = Apply-LinkerSettings -UseLld $useLld -LldPath (Resolve-LldLinker)
        }

        if ($null -eq $useNative) {
            if ($env:CARGO_USE_NATIVE) { $useNative = Test-Truthy $env:CARGO_USE_NATIVE }
            else { $useNative = $false }
        }
        Apply-NativeCpuFlag -UseNative $useNative

        if ($null -eq $useFastlink) {
            if ($env:CARGO_USE_FASTLINK) { $useFastlink = Test-Truthy $env:CARGO_USE_FASTLINK }
            else { $useFastlink = $false }
        }
        if ($useFastlink -and -not $useLld) { Add-RustFlags '-C link-arg=/DEBUG:FASTLINK' }

        $noSccacheConfig = @()
        $sccacheOk = Start-SccacheServer
        if (-not $sccacheOk) {
            # sccache failed to start - clear RUSTC_WRAPPER to prevent cargo from trying
            # to invoke a non-functional sccache, which would produce confusing errors
            if (Test-SccacheRustcWrapper -Wrapper $env:RUSTC_WRAPPER) {
                Remove-Item Env:RUSTC_WRAPPER -ErrorAction SilentlyContinue
                # Removing the variable lets a Cargo config `build.rustc-wrapper = "sccache"` (CARGO_HOME
                # config.toml) apply again, so Cargo would still run rustc through the dead sccache. An empty
                # RUSTC_WRAPPER would override it, but PowerShell deletes a variable assigned '', so the empty
                # override goes on the command line. One token, so Get-PrimaryCommand still skips it.
                $noSccacheConfig = @('--config=build.rustc-wrapper=""')
                $passThrough.Insert(0, $noSccacheConfig[0])
                Write-CargoStatus -Phase 'Environment' -Message 'sccache unavailable, building without cache acceleration' -Type 'Warning' -MinVerbosity 1
            }
        } else {
            Write-CargoStatus -Phase 'Environment' -Message 'sccache server started' -Type 'Success' -MinVerbosity 2
        }

        $shouldQueue = -not $rawMode -and (Test-CargoCommandNeedsQueue $primaryCmd -or $preflight.Enabled -or $fix)
        if ($shouldQueue) {
            Write-CargoBuildPhase -Phase 'Queue' -Starting
            $queueTicket = Enter-CargoBuildQueue -ArgsList $passThrough.ToArray() -WorkingDirectory (Get-Location).Path
            if ($queueTicket) {
                Write-CargoBuildPhase -Phase 'Queue' -Complete
            }
        }

        $rustupPath = Get-RustupPath
        if (Test-Path $rustupPath) {
            $toolchain = Resolve-CargoToolchain -RustupPath $rustupPath -RequestedToolchain $requestedToolchain
            Write-CargoStatus -Phase 'Environment' -Message "Using Rust toolchain: $toolchain" -Type 'Info' -MinVerbosity 2
            $buildStartTime = Get-Date
            try {
                # Auto-fix phase
                if ($fix -and @('build','check','test','bench','run') -contains $primaryCmd) {
                    [string[]]$fixArgs = @(Get-ClippyFixArgs $passThrough.ToArray())
                    Write-CargoDebug ("Clippy auto-fix arguments: " + (Convert-ArgsToShell $fixArgs))
                    Write-CargoStatus -Phase "Preflight" -Message "Requested auto-fix (clippy --fix + fmt)..." -Type "Info"
                    Invoke-RustupCargo -RustupPath $rustupPath -Toolchain $toolchain -CargoArgs (@('clippy', '--fix', '--allow-dirty', '--allow-staged', '--allow-no-vcs') + $fixArgs)
                    $autoFixExitCode = $LASTEXITCODE
                    if ($autoFixExitCode -ne 0) {
                        Write-CargoStatus -Phase "Preflight" -Message "Auto-fix failed." -Type "Error"
                        $wrapperExitCode = $autoFixExitCode
                        return $wrapperExitCode
                    }
                    $named = Get-CargoManifestArg $passThrough.ToArray()
                    $manifest = @(if ($named) { '--manifest-path', $named })
                    & $rustupPath run $toolchain cargo fmt --all @manifest
                    $formatExitCode = $LASTEXITCODE
                    if ($formatExitCode -ne 0) {
                        Write-CargoStatus -Phase "Preflight" -Message "cargo fmt failed." -Type "Error"
                        $wrapperExitCode = $formatExitCode
                        return $wrapperExitCode
                    }
                }
                # Preflight phase
                $checked = $false
                if ($preflight.Enabled) {
                    Write-CargoBuildPhase -Phase 'Preflight' -Starting
                    $preflightOutput = New-Object 'System.Collections.Generic.List[object]'
                    [int]$preflightExit = Invoke-PreflightLocal -RustupPath $rustupPath -Toolchain $toolchain -PassThroughArgs $passThrough.ToArray() -State $preflight -OutputBuffer $preflightOutput
                    foreach ($record in $preflightOutput) { Write-Output $record }
                    if ($preflightExit -ne 0) {
                        Write-CargoBuildPhase -Phase 'Preflight' -Failed
                        if ($preflight.Blocking) {
                            Write-CargoStatus -Phase 'Preflight' -Message "Failed with exit code $preflightExit (blocking)" -Type 'Error'
                            $wrapperExitCode = $preflightExit
                            return $wrapperExitCode
                        }
                        Write-CargoStatus -Phase 'Preflight' -Message 'Failed (non-blocking, continuing)' -Type 'Warning'
                    } else {
                        # Only the whole set that can stop a build counts as checked.
                        $checked = $preflight['Blocking'] -and $preflight['Mode'] -eq 'all'
                        Write-CargoBuildPhase -Phase 'Preflight' -Complete
                    }
                }

                # Rust-analyzer diagnostics
                if ($preflight.RA) {
                    $raOutput = New-Object 'System.Collections.Generic.List[object]'
                    [int]$raExit = Invoke-RaDiagnosticsLocal -State $preflight -PassThroughArgs $passThrough.ToArray() -OutputBuffer $raOutput
                    foreach ($record in $raOutput) { Write-Output $record }
                    if ($raExit -ne 0 -and $preflight.Blocking) {
                        Write-CargoStatus -Phase 'Preflight' -Message 'rust-analyzer diagnostics failed (blocking)' -Type 'Error'
                        $wrapperExitCode = $raExit
                        return $wrapperExitCode
                    }
                }

                # Quick-check: rewrite 'build' -> 'check' for fast validation
                # The variable needs the gates turned off by name as well: a plain build must leave a binary.
                if ($null -eq $quickCheck -and $env:CARGO_QUICK_CHECK -and $env:CARGOTOOLS_ENFORCE_QUALITY) {
                    $quickCheck = Test-Truthy $env:CARGO_QUICK_CHECK
                }
                if ($quickCheck -and $primaryCmd -eq 'build' -and -not $enforceQuality) {
                    $rewritten = New-Object System.Collections.Generic.List[string]
                    $replaced = $false
                    foreach ($a in $passThrough.ToArray()) {
                        if (-not $replaced -and $a -eq 'build') {
                            $rewritten.Add('check')
                            $replaced = $true
                        } else {
                            $rewritten.Add($a)
                        }
                    }
                    $passThrough = $rewritten
                    $primaryCmd = 'check'
                    Write-CargoStatus -Phase 'Build' -Message 'Quick-check: rewrote build -> check' -Type 'Info' -MinVerbosity 1
                }

                # Nextest: rewrite 'test' -> 'nextest run' when enabled
                if ($null -eq $useNextest -and $env:CARGO_USE_NEXTEST) {
                    $useNextest = Test-Truthy $env:CARGO_USE_NEXTEST
                }
                if ($useNextest -and $primaryCmd -eq 'test') {
                    $nextestCmd = & $rustupPath run $toolchain cargo nextest --version 2>$null
                    if ($LASTEXITCODE -eq 0) {
                        $rewritten = New-Object System.Collections.Generic.List[string]
                        $replaced = $false
                        foreach ($a in $passThrough.ToArray()) {
                            if (-not $replaced -and $a -eq 'test') {
                                $rewritten.Add('nextest')
                                $rewritten.Add('run')
                                $replaced = $true
                            } else {
                                $rewritten.Add($a)
                            }
                        }
                        $passThrough = $rewritten
                        Write-CargoStatus -Phase 'Build' -Message 'Rewrote test -> nextest run' -Type 'Info' -MinVerbosity 2
                    } else {
                        Write-CargoStatus -Phase 'Build' -Message 'cargo-nextest not installed, using standard test' -Type 'Warning' -MinVerbosity 1
                    }
                }

                # --timings: append --timings to build commands for HTML timing report
                if ($null -eq $useTimings -and $env:CARGO_TIMINGS) {
                    $useTimings = Test-Truthy $env:CARGO_TIMINGS
                }
                if ($useTimings -and (Test-IsBuildCommand $primaryCmd)) {
                    $passThrough.Add('--timings')
                    Write-CargoStatus -Phase 'Build' -Message 'Build timings enabled (--timings)' -Type 'Info' -MinVerbosity 2
                }

                # --release-optimized: thin LTO + codegen-units=1 for release builds
                if ($releaseOptimized -or ($env:CARGO_RELEASE_LTO -and (Test-Truthy $env:CARGO_RELEASE_LTO))) {
                    if ($passThrough.Contains('--release') -or $primaryCmd -eq 'install') {
                        Add-RustFlags '-C lto=thin' '-C codegen-units=1'
                        Write-CargoStatus -Phase 'Build' -Message 'Release-optimized: thin LTO + codegen-units=1' -Type 'Info' -MinVerbosity 1
                    }
                }

                $driverSeparated = @(Ensure-CargoDriverArgSeparator $passThrough.ToArray())
                if ($driverSeparated.Count -ne $passThrough.Count) {
                    $passThrough = New-Object System.Collections.Generic.List[string]
                    foreach ($a in $driverSeparated) { $passThrough.Add($a) }
                    Write-CargoDebug 'Inserted cargo -- separator before driver/harness args'
                }

                # LLM JSON message format injection
                if ($script:LlmOutputMode -and $primaryCmd) {
                    $injected = @(Get-MessageFormatArgs -PrimaryCommand $primaryCmd -ArgsList $passThrough.ToArray())
                    if ($injected.Count -ne $passThrough.Count) {
                        $passThrough = New-Object System.Collections.Generic.List[string]
                        foreach ($a in $injected) { $passThrough.Add($a) }
                        Write-CargoDebug 'LLM mode: injected --message-format=json'
                    }
                }

                # Build phase
                Write-CargoBuildPhase -Phase 'Build' -Starting
                $passThroughBuild = Ensure-RunArgSeparator $passThrough.ToArray()

                $buildArgs = @($passThroughBuild)
                if ((Get-CargoVerbosity) -ge 3) {
                    Write-CargoDebug "Argument Count: $($buildArgs.Count)"
                    for ($i = 0; $i -lt $buildArgs.Count; $i++) {
                        if ($null -eq $buildArgs[$i]) {
                            Write-CargoDebug "Arg[$i]: NULL"
                        } else {
                            Write-CargoDebug "Arg[$i]: '$($buildArgs[$i])'"
                        }
                    }
                }

                Write-CargoStatus -Phase 'Build' -Message "Running: cargo $($buildArgs -join ' ')" -Type 'Info' -MinVerbosity 2

                Invoke-RustupCargo -RustupPath $rustupPath -Toolchain $toolchain -CargoArgs $buildArgs
                $cargoExitCode = $LASTEXITCODE
                $buildElapsed = (Get-Date) - $buildStartTime

                if ($cargoExitCode -ne 0) {
                    Write-CargoBuildPhase -Phase 'Build' -Failed

                    # Cache state and shared logs cannot attribute this command's
                    # failure. Preserve its result; replaying tests or cargo run
                    # can duplicate side effects or conceal a real failure.
                    if (Test-SccacheRustcWrapper -Wrapper $env:RUSTC_WRAPPER) {
                        $sccHealth = Test-SccacheHealth
                        if (-not $sccHealth.Healthy) {
                            Write-CargoStatus -Phase 'Build' -Message "sccache health after command failure: $($sccHealth.Error). Preserving the original command result." -Type 'Warning'
                        }

                        if (Test-SccacheInfrastructureFailureFromLog -SinceUtc $buildStartTime.ToUniversalTime()) {
                            Write-CargoStatus -Phase 'Build' -Message 'Shared sccache log contains infrastructure errors; they may belong to another build. No automatic retry was performed.' -Type 'Warning'
                        }
                    }

                    if ($cargoExitCode -ne 0) {
                        # Enhanced error diagnostics
                        $diagnostics = Format-CargoDiagnostics -ExitCode $cargoExitCode -Command 'cargo' -Arguments $passThrough.ToArray() -StartTime $buildStartTime
                        Write-Host $diagnostics -ForegroundColor Red

                        # Show sccache stats on failure for debugging
                        Show-SccacheStatus -Compact

                        $wrapperExitCode = $cargoExitCode
                        return $wrapperExitCode
                    }
                }

                Write-CargoBuildPhase -Phase 'Build' -Complete
                Write-CargoStatus -Phase 'Build' -Message "Completed in $([Math]::Round($buildElapsed.TotalSeconds, 2))s" -Type 'Success' -MinVerbosity 2

                if ($cargoExitCode -eq 0 -and $primaryCmd -eq 'build' -and $runPostBuildNextest) {
                    Write-CargoBuildPhase -Phase 'PostBuild' -Starting

                    if (-not (Ensure-CargoNextest -RustupPath $rustupPath -Toolchain $toolchain)) {
                        Write-CargoBuildPhase -Phase 'PostBuild' -Failed
                        $wrapperExitCode = 1
                        return $wrapperExitCode
                    }

                    $scopeArgs = New-Object System.Collections.Generic.List[string]
                    # Where the build wrote its output. Not a scope: it must not replace the --workspace default.
                    $outputDirArgs = New-Object System.Collections.Generic.List[string]
                    $buildArgsRaw = Normalize-ArgsList (Strip-ArgsAfterDoubleDash $passThrough.ToArray())
                    $removedCmd = $false
                    for ($idx = 0; $idx -lt $buildArgsRaw.Count; $idx++) {
                        $arg = $buildArgsRaw[$idx]
                        if (-not $removedCmd -and -not $arg.StartsWith('-') -and -not $arg.StartsWith('+')) {
                            $removedCmd = $true
                            continue
                        }
                        switch ($arg) {
                            '--workspace' { $scopeArgs.Add($arg); continue }
                            '--all-features' { $scopeArgs.Add($arg); continue }
                            '--no-default-features' { $scopeArgs.Add($arg); continue }
                            '--package' {
                                if ($idx + 1 -lt $buildArgsRaw.Count) {
                                    $scopeArgs.Add('--package')
                                    $idx++
                                    $scopeArgs.Add($buildArgsRaw[$idx])
                                }
                                continue
                            }
                            '-p' {
                                if ($idx + 1 -lt $buildArgsRaw.Count) {
                                    $scopeArgs.Add('-p')
                                    $idx++
                                    $scopeArgs.Add($buildArgsRaw[$idx])
                                }
                                continue
                            }
                            '--features' {
                                if ($idx + 1 -lt $buildArgsRaw.Count) {
                                    $scopeArgs.Add('--features')
                                    $idx++
                                    $scopeArgs.Add($buildArgsRaw[$idx])
                                }
                                continue
                            }
                            '--manifest-path' {
                                if ($idx + 1 -lt $buildArgsRaw.Count) {
                                    $scopeArgs.Add('--manifest-path')
                                    $idx++
                                    $scopeArgs.Add($buildArgsRaw[$idx])
                                }
                                continue
                            }
                            '--target-dir' {
                                if ($idx + 1 -lt $buildArgsRaw.Count) {
                                    $outputDirArgs.Add('--target-dir')
                                    $idx++
                                    $outputDirArgs.Add($buildArgsRaw[$idx])
                                }
                                continue
                            }
                            default {
                                if ($arg.StartsWith('--target-dir=')) {
                                    $outputDirArgs.Add($arg)
                                } elseif ($arg.StartsWith('--package=') -or
                                    $arg.StartsWith('--features=') -or
                                    $arg.StartsWith('--manifest-path=')) {
                                    $scopeArgs.Add($arg)
                                }
                                continue
                            }
                        }
                    }

                    $profile = Get-BuildProfile $passThrough.ToArray()
                    # The post-build runs need the same override: nextest's own `cargo test --no-run` would
                    # otherwise compile through the dead sccache from the config file.
                    $nextestArgs = @('nextest', 'run') + $noSccacheConfig
                    if ($scopeArgs.Count -gt 0) {
                        $nextestArgs += $scopeArgs.ToArray()
                    } else {
                        $nextestArgs += '--workspace'
                    }
                    $nextestArgs += $outputDirArgs.ToArray()
                    $nextestArgs += '--no-fail-fast'
                    $nextestArgs += @('--no-tests', 'pass')
                    if ($profile -eq 'release') {
                        $nextestArgs += '--release'
                    } elseif ($profile -ne 'debug') {
                        $nextestArgs += @('--profile', $profile)
                    }
                    Write-CargoStatus -Phase 'PostBuild' -Message "Running: cargo $($nextestArgs -join ' ')" -Type 'Info'
                    Invoke-RustupCargo -RustupPath $rustupPath -Toolchain $toolchain -CargoArgs $nextestArgs
                    $nextestExitCode = $LASTEXITCODE
                    if ($nextestExitCode -ne 0) {
                        Write-CargoBuildPhase -Phase 'PostBuild' -Failed
                        $wrapperExitCode = $nextestExitCode
                        return $wrapperExitCode
                    }

                    if ($runPostBuildDoctest -and (Test-DoctestEligibleScope -RustupPath $rustupPath -Toolchain $toolchain -ScopeArgs $scopeArgs.ToArray())) {
                        $docArgs = $noSccacheConfig + @('test')
                        if ($scopeArgs.Count -gt 0) {
                            $docArgs += $scopeArgs.ToArray()
                        } else {
                            $docArgs += '--workspace'
                        }
                        $docArgs += $outputDirArgs.ToArray()
                        $docArgs += '--doc'
                        if ($profile -eq 'release') {
                            $docArgs += '--release'
                        } elseif ($profile -ne 'debug') {
                            $docArgs += @('--profile', $profile)
                        }
                        Write-CargoStatus -Phase 'PostBuild' -Message "Running: cargo $($docArgs -join ' ')" -Type 'Info'
                        Invoke-RustupCargo -RustupPath $rustupPath -Toolchain $toolchain -CargoArgs $docArgs
                        $doctestExitCode = $LASTEXITCODE
                        if ($doctestExitCode -ne 0) {
                            Write-CargoBuildPhase -Phase 'PostBuild' -Failed
                            $wrapperExitCode = $doctestExitCode
                            return $wrapperExitCode
                        }
                    } elseif ($runPostBuildDoctest) {
                        Write-CargoStatus -Phase 'PostBuild' -Message 'Skipping doctests because the selected scope has no doctestable library targets.' -Type 'Info'
                    }

                    Write-CargoBuildPhase -Phase 'PostBuild' -Complete
                }

                # A build says whether the gates ran and why, also with --quiet: then on stderr, where cargo writes its own lines.
                $judged = @{}
                if ($isBuild) {
                    $judged = @{ Checked = [bool]$checked; Tested = [bool]($primaryCmd -eq 'build' -and $runPostBuildNextest) }
                    $missing = @(if (-not $judged.Checked) { 'clippy and fmt' }; if (-not $judged.Tested) { 'the tests' })
                    $why = if ($gate.Run -and $missing.Count) { 'switched off by an option or a variable' } else { $gate.Why }
                    $judged.GateReason = $why; $judged.GateFiles = $gate.Files
                    $notice = if ($missing.Count) { "Only built: $($missing -join ' and ') did not run ($why). To run them here: cargo build --gates" }
                    else { "Built, and clippy, fmt and the tests ran ($why)." }
                    if ((Get-CargoVerbosity) -ge 1) { Write-CargoStatus -Phase 'Build' -Message $notice -Type $(if ($missing.Count) { 'Warning' } else { 'Info' }) }
                    else { [Console]::Error.WriteLine($notice) }
                }

                # LLM build summary
                if ($script:LlmOutputMode) {
                    Format-LlmBuildSummary -ExitCode $cargoExitCode -Command $primaryCmd -Duration $buildElapsed @judged
                }

                # Show sccache stats in verbose mode
                Show-SccacheStatus -Compact

                # Auto-copy phase
                $shouldAutoCopy = if ($null -ne $autoCopy) {
                    $autoCopy
                } else {
                    Test-AutoCopyEnabled -ProjectRoot (Get-Location).Path -PrimaryCommand $primaryCmd
                }

                # `cargo install` puts its binary in cargo's bin directory, not in .\target, so there is nothing to stage.
                # AutoCopy reads the arguments cargo actually received (after the run-argument `--` was inserted).
                if ($shouldAutoCopy -and $primaryCmd -ne 'install' -and (Test-IsBuildCommand $primaryCmd)) {
                    Write-CargoBuildPhase -Phase 'AutoCopy' -Starting
                    $profile = Get-BuildProfile $passThroughBuild
                    $copied = Copy-BuildOutputToLocal -Profile $profile -ProjectRoot (Get-Location).Path -ArgsList $passThroughBuild -Toolchain $requestedToolchain
                    if ($copied) {
                        Write-CargoBuildPhase -Phase 'AutoCopy' -Complete
                    }
                }

                $wrapperExitCode = $cargoExitCode
                return $wrapperExitCode
            } catch {
                Write-CargoBuildPhase -Phase 'Build' -Failed
                Write-Error "cargo wrapper failed: $($_.Exception.Message)"
                if ($_.ScriptStackTrace) {
                    Write-Host "  [STACK] $($_.ScriptStackTrace)" -ForegroundColor DarkGray
                }

                # Enhanced error output
                $diagnostics = Format-CargoDiagnostics -ExitCode 1 -Command 'cargo' -Arguments $passThrough.ToArray() -StartTime $buildStartTime
                Write-Host $diagnostics -ForegroundColor Red

                Write-Host 'Try: rustup update stable' -ForegroundColor Yellow
                Write-Host 'Or run: cargo --version' -ForegroundColor Yellow
                $wrapperExitCode = 1
                return $wrapperExitCode
            }
        }

        Write-Error "Error: rustup.exe not found at $rustupPath"
        Write-Host 'Install Rust using rustup or add rustup.exe to PATH.' -ForegroundColor Yellow
        $wrapperExitCode = 1
        return $wrapperExitCode
    } finally {
        if ($queueTicket) {
            Exit-CargoBuildQueue -TicketPath $queueTicket.TicketPath
        }
    }
    } catch {
        $wrapperExitCode = 1
        $wrapperThrew = $true
        throw
    } finally {
        if ($popLocation) { Pop-Location }
        # Left behind, it would win over the linker that the next build's project names in its own config.
        if ($null -eq $linkerBefore) { if (Test-Path "Env:$linkerVariable") { Remove-Item "Env:$linkerVariable" } }
        else { Set-Item "Env:$linkerVariable" $linkerBefore }
        $global:LASTEXITCODE = $wrapperExitCode
        # `pwsh -Command` (and `&&`, `if ($?)`) read `$?`, not LASTEXITCODE, so a bare return
        # value let a failed build or test run exit 0. Raise a non-terminating error so `$?` is
        # false. A thrown exception already fails `$?`, so it is not reported twice.
        if (-not $wrapperThrew -and $wrapperExitCode -ne 0) {
            # The wrapper scripts and callers run with $ErrorActionPreference = 'Stop' and read the
            # returned code. Do not turn that status into an exception unless the caller asked for
            # one with an explicit -ErrorAction.
            if (-not $PSBoundParameters.ContainsKey('ErrorAction')) { $ErrorActionPreference = 'Continue' }
            $PSCmdlet.WriteError([System.Management.Automation.ErrorRecord]::new(
                [System.InvalidOperationException]::new("cargo wrapper exited with code $wrapperExitCode."),
                'CargoToolsNonZeroExit',
                [System.Management.Automation.ErrorCategory]::InvalidResult,
                $wrapperExitCode))
        }
    }
}
