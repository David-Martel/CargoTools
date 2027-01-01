#Requires -Modules Pester

BeforeAll {
    . (Join-Path $PSScriptRoot 'Support/TestEnvironment.ps1')
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'CargoTools.psd1') -Force
    $script:savedEnvironment = @{}
    $script:controlledEnvironment = @(
        'CARGO_RAW', 'CARGOTOOLS_ENFORCE_QUALITY', 'CARGOTOOLS_AUTO_FIX', 'CARGOTOOLS_RUN_TESTS_AFTER_BUILD',
        'CARGOTOOLS_RUN_DOCTESTS_AFTER_BUILD', 'CARGO_USE_NEXTEST', 'CARGO_RA_PREFLIGHT',
        'CARGO_PREFLIGHT', 'CARGO_VERBOSITY', 'CARGO_LLM_DEBUG', 'CARGO_TIMINGS',
        'CARGOTOOLS_RA_PREFLIGHT', 'CARGOTOOLS_PREFLIGHT_MODE', 'CARGO_PREFLIGHT_FORCE',
        'CARGO_PREFLIGHT_MODE', 'CARGO_PREFLIGHT_STRICT', 'CARGO_PREFLIGHT_BLOCKING',
        'CARGO_PREFLIGHT_IDE_GUARD',
        'CARGO_QUICK_CHECK', 'CARGO_RELEASE_LTO', 'RUSTC_WRAPPER',
        'CARGOTOOLS_CONTRACT_LOG', 'CARGOTOOLS_CONTRACT_FIXTURE',
        'CARGOTOOLS_CONTRACT_SHIM', 'CARGOTOOLS_CONTRACT_PWSH',
        'CARGOTOOLS_CONTRACT_FAIL_COMMAND', 'CARGOTOOLS_CONTRACT_EXIT', 'CARGOTOOLS_CONTRACT_ENVLOG',
        'CARGO_TARGET_DIR', 'CARGO_USE_LLD', 'CARGO_AUTO_COPY', 'CARGO_PROFILE'
    )
    foreach ($name in $script:controlledEnvironment) {
        $script:savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
    }
    $env:CARGOTOOLS_CONTRACT_PWSH = (Get-Command pwsh -CommandType Application | Select-Object -First 1).Source
    $env:CARGOTOOLS_CONTRACT_LOG = Join-Path $TestDrive 'native-argv.jsonl'
    $env:CARGOTOOLS_CONTRACT_FIXTURE = Join-Path $TestDrive 'native-fixture.ps1'
    $env:CARGOTOOLS_CONTRACT_SHIM = Join-Path $TestDrive 'rustup-fixture.ps1'
    # Only the external Rust toolchain is substituted. The real wrapper, argument
    # selectors, and native PowerShell argv boundary run in every applicable test.
    @'
[IO.File]::AppendAllText($env:CARGOTOOLS_CONTRACT_LOG, (ConvertTo-Json -InputObject @($args) -Compress) + [Environment]::NewLine)
if ($env:CARGOTOOLS_CONTRACT_ENVLOG) {
    [IO.File]::AppendAllText($env:CARGOTOOLS_CONTRACT_ENVLOG, (ConvertTo-Json -InputObject ([ordered]@{ target = $env:CARGO_TARGET_DIR; lld = $env:CARGO_USE_LLD }) -Compress) + [Environment]::NewLine)
}
if ($args -contains $env:CARGOTOOLS_CONTRACT_FAIL_COMMAND -and $args -notcontains '--version') {
    exit [int]$env:CARGOTOOLS_CONTRACT_EXIT
}
exit 0
'@ | Set-Content -LiteralPath $env:CARGOTOOLS_CONTRACT_FIXTURE
    @'
& $env:CARGOTOOLS_CONTRACT_PWSH -NoProfile -File $env:CARGOTOOLS_CONTRACT_FIXTURE @args
'@ | Set-Content -LiteralPath $env:CARGOTOOLS_CONTRACT_SHIM

    function Read-NativeCall {
        if (Test-Path -LiteralPath $env:CARGOTOOLS_CONTRACT_LOG) {
            foreach ($line in Get-Content -LiteralPath $env:CARGOTOOLS_CONTRACT_LOG) {
                ,@($line | ConvertFrom-Json)
            }
        }
    }
}

AfterAll {
    foreach ($name in $script:controlledEnvironment) {
        Set-TestEnvVariable -Name $name -Value ($script:savedEnvironment[$name])
    }
}

Describe 'Invoke-CargoWrapper native argv and status contract' {
    BeforeEach {
        Remove-Item Env:CARGOTOOLS_CONTRACT_ENVLOG -ErrorAction SilentlyContinue
        foreach ($name in $script:controlledEnvironment | Where-Object { $_ -notlike 'CARGOTOOLS_CONTRACT_*' }) {
            Set-TestEnvVariable -Name $name -Value $null
        }
        $env:CARGOTOOLS_ENFORCE_QUALITY = '1'
        $env:CARGOTOOLS_RUN_TESTS_AFTER_BUILD = '0'
        $env:CARGOTOOLS_RUN_DOCTESTS_AFTER_BUILD = '0'
        $env:CARGO_USE_NEXTEST = '0'
        $env:CARGOTOOLS_CONTRACT_FAIL_COMMAND = 'clippy'
        $env:CARGOTOOLS_CONTRACT_EXIT = '37'
        Remove-Item -LiteralPath $env:CARGOTOOLS_CONTRACT_LOG -ErrorAction SilentlyContinue
        $global:LASTEXITCODE = 0
        # Failure statuses now also write a CargoToolsNonZeroExit error. Keep the console quiet;
        # -ErrorVariable still records it and an explicit -ErrorAction Stop still overrides this.
        $PSDefaultParameterValues['Invoke-CargoWrapper:ErrorAction'] = 'SilentlyContinue'
        Mock Resolve-CacheRoot -ModuleName CargoTools { $TestDrive }
        Mock Ensure-MsvcEnv -ModuleName CargoTools {}
        Mock Initialize-CargoEnv -ModuleName CargoTools {}
        Mock Test-CargoMachineDependencies -ModuleName CargoTools { [pscustomobject]@{ Passed = $true } }
        Mock Resolve-LldLinker -ModuleName CargoTools { $null }
        Mock Apply-LinkerSettings -ModuleName CargoTools { $false }
        Mock Apply-NativeCpuFlag -ModuleName CargoTools {}
        Mock Start-SccacheServer -ModuleName CargoTools { $true }
        Mock Enter-CargoBuildQueue -ModuleName CargoTools { [pscustomobject]@{ TicketPath = 'fixture-ticket' } }
        Mock Exit-CargoBuildQueue -ModuleName CargoTools {
            & $env:CARGOTOOLS_CONTRACT_PWSH -NoProfile -Command 'exit 0'
        }
        Mock Get-RustupPath -ModuleName CargoTools { $env:CARGOTOOLS_CONTRACT_SHIM }
        Mock Resolve-CargoToolchain -ModuleName CargoTools { 'stable' }
        # Default fixture: preflight itself reports disabled. Tests that exercise the
        # mandatory-quality-gate autofix (which now correctly requires $preflight.Enabled,
        # see the "preserves native autofix argv" tests below) override this locally to
        # Enabled=$true, matching what the real Apply-PreflightEnvDefaults returns when
        # CARGOTOOLS_ENFORCE_QUALITY=1 and no explicit --no-preflight is present.
        Mock Apply-PreflightEnvDefaults -ModuleName CargoTools { @{ Enabled = $false; RA = $false; Blocking = $true } }
        Mock Apply-PreflightIdeGuard -ModuleName CargoTools { param($State) $State }
        Mock Write-CargoStatus -ModuleName CargoTools {}
        Mock Write-CargoBuildPhase -ModuleName CargoTools {}
        Mock Write-CargoDebug -ModuleName CargoTools {}
        Mock Format-CargoDiagnostics -ModuleName CargoTools { 'fixture diagnostics' }
        Mock Show-SccacheStatus -ModuleName CargoTools {
            & $env:CARGOTOOLS_CONTRACT_PWSH -NoProfile -Command 'exit 0'
        }
        & (Get-Module CargoTools) { $script:LlmOutputMode = $false }
    }

    # Protects: test, nextest and benchmark use the shared target by default; callers can request staging, and a
    # staged build copies the project's own outputs only.
    # Detects: a scoped QA command importing unrelated executables, libraries or a deps junction into the checkout,
    # and a staged build that also copies another project's outputs from the shared target.
    # Needs: the native Cargo shim, an isolated project, and a populated shared target under Pester's TestDrive.
    # Breadcrumb: Public/Invoke-CargoWrapper.ps1 (AutoCopy), Private/BuildOutput.ps1 (Test-AutoCopyEnabled).
    It 'respects artifact staging policy for <Label>' -ForEach @(
        @{ Label = 'test'; CargoArgs = @('test', 'filter'); Stage = $false }
        @{ Label = 'test with nextest'; CargoArgs = @('test', '--nextest', 'filter'); Stage = $false }
        @{ Label = 'direct nextest'; CargoArgs = @('nextest', 'run', 'filter'); Stage = $false }
        @{ Label = 'benchmark'; CargoArgs = @('bench', 'filter'); Stage = $false }
        @{ Label = 'check'; CargoArgs = @('check'); Stage = $false }
        @{ Label = 'clippy'; CargoArgs = @('clippy'); Stage = $false }
        @{ Label = 'flag opt-in'; CargoArgs = @('test', '--auto-copy', 'filter'); Stage = $true }
        @{ Label = 'env opt-in'; CargoArgs = @('test', 'filter'); Stage = $true }
        @{ Label = 'build'; CargoArgs = @('build'); Stage = $true }
        @{ Label = 'build opt-out'; CargoArgs = @('build', '--no-auto-copy'); Stage = $false }
        # cargo install puts its binary in cargo's bin directory, so nothing is staged in the checkout.
        @{ Label = 'install'; CargoArgs = @('install', '--path', '.'); Stage = $false }
    ) {
        $env:CARGOTOOLS_CONTRACT_FAIL_COMMAND = 'never'
        if ($Label -eq 'env opt-in') { $env:CARGO_AUTO_COPY = '1' }
        $project = Join-Path $TestDrive ('project-' + $Label.Replace(' ', '-'))
        $env:CARGO_TARGET_DIR = Join-Path $TestDrive ('shared-' + $Label.Replace(' ', '-'))
        $sharedDebug = Join-Path $env:CARGO_TARGET_DIR 'debug'
        New-Item -ItemType Directory -Path $project, "$sharedDebug/deps" | Out-Null
        # The manifest has no source files, so cargo metadata fails and the target names come from the manifest.
        "[package]`nname = `"fixture-app`"`nversion = `"0.1.0`"`n" | Set-Content -LiteralPath "$project/Cargo.toml"
        $ownArtifacts = @('fixture-app.exe', 'fixture_app.pdb')
        $artifactNames = @('unrelated.exe', 'unrelated.dll')
        foreach ($artifact in ($ownArtifacts + $artifactNames)) {
            'shared artifact fixture' | Set-Content -LiteralPath "$sharedDebug/$artifact"
        }

        Push-Location -LiteralPath $project
        try {
            $result = @(Invoke-CargoWrapper -ArgumentList $CargoArgs)
        } finally {
            Pop-Location
        }
        $result[-1] | Should -Be 0
        $localDebug = Join-Path $project 'target/debug'
        (Test-Path -LiteralPath $localDebug) | Should -Be $Stage
        # The project's own outputs follow the staging policy; another project's never reach the checkout.
        foreach ($artifact in $ownArtifacts) {
            (Test-Path -LiteralPath "$localDebug/$artifact") | Should -Be $Stage
            (Test-Path -LiteralPath "$sharedDebug/$artifact") | Should -BeTrue
        }
        foreach ($artifact in $artifactNames) {
            (Test-Path -LiteralPath "$localDebug/$artifact") | Should -BeFalse
            (Test-Path -LiteralPath "$sharedDebug/$artifact") | Should -BeTrue
        }
    }

    It 'preserves native autofix argv with <Label> retained options' -ForEach @(
        @{ Label = 'zero'; CargoArgs = @('test', 'filter'); Expected = @() }
        @{ Label = 'one'; CargoArgs = @('test', '--all-targets'); Expected = @('--all-targets') }
        @{ Label = 'several'; CargoArgs = @('test', '--workspace', '-p', 'worker', 'filter', '--', '--exact'); Expected = @('--workspace', '-p', 'worker') }
    ) {
        # CARGOTOOLS_AUTO_FIX is the explicit opt-in that makes autofix run without --fix
        # on the command line (see "does not mutate by default" below for the converse).
        $env:CARGOTOOLS_AUTO_FIX = '1'
        Mock Apply-PreflightEnvDefaults -ModuleName CargoTools { @{ Enabled = $true; RA = $false; Blocking = $true } }
        $result = @(Invoke-CargoWrapper -ArgumentList $CargoArgs)
        $exitCode = $global:LASTEXITCODE
        $calls = @(Read-NativeCall)
        $calls.Count | Should -Be 1
        $calls[0] | Should -Be (@('run', 'stable', 'cargo', 'clippy', '--fix', '--allow-dirty', '--allow-staged', '--allow-no-vcs') + $Expected)
        $result[-1] | Should -Be 37
        $exitCode | Should -Be 37
    }

    It 'does not mutate source by default: CARGOTOOLS_ENFORCE_QUALITY=1 alone never triggers clippy --fix' {
        # Regression test: a build wrapper must never rewrite source (clippy --fix + fmt)
        # unless explicitly asked. The mandatory quality gate (CARGOTOOLS_ENFORCE_QUALITY,
        # default on) may still run its own read-only check/clippy/fmt --check reporting,
        # but that alone must never imply the mutating --fix pass. Defaults stay convenient
        # (the quality gate still runs) without mutating anything.
        $env:CARGOTOOLS_CONTRACT_FAIL_COMMAND = 'never'
        Remove-Item Env:CARGOTOOLS_AUTO_FIX -ErrorAction SilentlyContinue
        Mock Apply-PreflightEnvDefaults -ModuleName CargoTools { @{ Enabled = $true; RA = $false; Blocking = $true } }
        $result = @(Invoke-CargoWrapper -ArgumentList @('test'))
        $exitCode = $global:LASTEXITCODE
        $calls = @(Read-NativeCall)
        $calls.Count | Should -Be 1
        $calls[0] | Should -Be @('run', 'stable', 'cargo', 'test')
        $result[-1] | Should -Be 0
        $exitCode | Should -Be 0
    }

    It 'does not run autofix when --no-preflight is passed, even with CARGOTOOLS_AUTO_FIX=1' {
        # Regression test: --no-preflight is the caller's explicit opt-out and must suppress
        # the env-driven autofix opt-in, not just skip the preflight report.
        $env:CARGOTOOLS_CONTRACT_FAIL_COMMAND = 'never'
        $env:CARGOTOOLS_AUTO_FIX = '1'
        Mock Apply-PreflightEnvDefaults -ModuleName CargoTools { @{ Enabled = $false; RA = $false; Blocking = $true } }
        $result = @(Invoke-CargoWrapper -ArgumentList @('test', '--no-preflight'))
        $exitCode = $global:LASTEXITCODE
        $calls = @(Read-NativeCall)
        $calls.Count | Should -Be 1
        $calls[0] | Should -Be @('run', 'stable', 'cargo', 'test')
        $result[-1] | Should -Be 0
        $exitCode | Should -Be 0
    }

    It 'still honors an explicit --fix even with --no-preflight' {
        # Explicit --fix is the caller's opt-in and must still apply.
        Remove-Item Env:CARGOTOOLS_AUTO_FIX -ErrorAction SilentlyContinue
        Mock Apply-PreflightEnvDefaults -ModuleName CargoTools { @{ Enabled = $false; RA = $false; Blocking = $true } }
        $result = @(Invoke-CargoWrapper -ArgumentList @('test', '--no-preflight', '--fix'))
        $exitCode = $global:LASTEXITCODE
        $calls = @(Read-NativeCall)
        $calls.Count | Should -Be 1
        $calls[0] | Should -Be @('run', 'stable', 'cargo', 'clippy', '--fix', '--allow-dirty', '--allow-staged', '--allow-no-vcs')
        $result[-1] | Should -Be 37
        $exitCode | Should -Be 37
    }

    It 'forwards cargo-owned flag <Label> to cargo unchanged' -ForEach @(
        # Why: the wrapper's own -v/-vv verbosity flags are lower case. Cargo's -V (version) and
        # -vV (verbose version) differ only by case and used to be swallowed (-V) or turned into
        # debug mode (-vV) by the case-insensitive match. See LEARNED_RULES 128.
        @{ Label = '-V'; CargoArgs = @('-V'); Expected = @('-V') }
        @{ Label = '-vV'; CargoArgs = @('-vV'); Expected = @('-vV') }
        @{ Label = 'build -V'; CargoArgs = @('build', '-V'); Expected = @('build', '-V') }
        @{ Label = '-p x'; CargoArgs = @('check', '-p', 'x'); Expected = @('check', '-p', 'x') }
        @{ Label = '-- --flag'; CargoArgs = @('test', '--', '--flag'); Expected = @('test', '--', '--flag') }
        @{ Label = '-- -v (child)'; CargoArgs = @('test', '--', '-v'); Expected = @('test', '--', '-v') }
    ) {
        $env:CARGOTOOLS_CONTRACT_FAIL_COMMAND = 'never'
        $null = @(Invoke-CargoWrapper -ArgumentList $CargoArgs)
        $calls = @(Read-NativeCall)
        $calls.Count | Should -Be 1
        $calls[0] | Should -Be (@('run', 'stable', 'cargo') + $Expected)
    }

    It 'still consumes the wrapper-owned <Flag> flag and does not forward it' -ForEach @(
        @{ Flag = '-v' }, @{ Flag = '-vv' }, @{ Flag = '--verbose' }, @{ Flag = '-q' }
    ) {
        $env:CARGOTOOLS_CONTRACT_FAIL_COMMAND = 'never'
        $null = @(Invoke-CargoWrapper -ArgumentList @('check', $Flag))
        $calls = @(Read-NativeCall)
        $calls.Count | Should -Be 1
        $calls[0] | Should -Be @('run', 'stable', 'cargo', 'check')
    }

    It 'retains an explicit raw separator and wrapper-looking child switches' {
        $env:CARGOTOOLS_CONTRACT_FAIL_COMMAND = 'never'
        $result = @(Invoke-CargoWrapper -ArgumentList @('--raw', 'test', 'filter', '--', '--nocapture', '--nextest', '--fix'))
        $exitCode = $global:LASTEXITCODE
        $calls = @(Read-NativeCall)
        $calls.Count | Should -Be 1
        $calls[0] | Should -Be @('run', 'stable', 'cargo', 'test', 'filter', '--', '--nocapture', '--nextest', '--fix')
        $result[-1] | Should -Be 0
        $exitCode | Should -Be 0
    }

    It 'publishes raw native failure' {
        $env:CARGOTOOLS_CONTRACT_FAIL_COMMAND = 'test'
        $result = @(Invoke-CargoWrapper -ArgumentList @('--raw', 'test'))
        $result[-1] | Should -Be 37
        $global:LASTEXITCODE | Should -Be 37
    }

    It 'preserves <Phase> failures through diagnostics and queue cleanup' -ForEach @(
        @{ Phase = 'clippy' }, @{ Phase = 'fmt' }, @{ Phase = 'test' }
    ) {
        $env:CARGOTOOLS_AUTO_FIX = '1'
        Mock Apply-PreflightEnvDefaults -ModuleName CargoTools { @{ Enabled = $true; RA = $false; Blocking = $true } }
        $env:CARGOTOOLS_CONTRACT_FAIL_COMMAND = $Phase
        Mock Write-CargoStatus -ModuleName CargoTools {
            & $env:CARGOTOOLS_CONTRACT_PWSH -NoProfile -Command 'exit 0'
        } -ParameterFilter { $Type -eq 'Error' }
        $result = @(Invoke-CargoWrapper -ArgumentList @('test'))
        $exitCode = $global:LASTEXITCODE
        $result[-1] | Should -Be 37
        $exitCode | Should -Be 37
        Should -Invoke Exit-CargoBuildQueue -ModuleName CargoTools -Times 1 -Exactly
    }

    It 'publishes successful completion after successful cleanup' {
        $env:CARGOTOOLS_AUTO_FIX = '1'
        Mock Apply-PreflightEnvDefaults -ModuleName CargoTools { @{ Enabled = $true; RA = $false; Blocking = $true } }
        $global:LASTEXITCODE = 37
        $env:CARGOTOOLS_CONTRACT_FAIL_COMMAND = 'never'
        $result = @(Invoke-CargoWrapper -ArgumentList @('test'))
        $exitCode = $global:LASTEXITCODE
        @(Read-NativeCall).Count | Should -Be 3
        $result[-1] | Should -Be 0
        $exitCode | Should -Be 0
    }

    It 'does not retry a failed command because of <Observation>' -ForEach @(
        @{ Observation = 'an absent selected cache'; Healthy = $false; Running = $false }
        @{ Observation = 'an unhealthy selected cache'; Healthy = $false; Running = $true }
        @{ Observation = 'unrelated shared cache log errors'; Healthy = $true; Running = $true }
    ) {
        $env:CARGOTOOLS_ENFORCE_QUALITY = '0'
        $env:CARGOTOOLS_CONTRACT_FAIL_COMMAND = 'test'
        $env:CARGOTOOLS_CONTRACT_EXIT = '101'
        $env:RUSTC_WRAPPER = 'sccache'
        Mock Test-SccacheHealth -ModuleName CargoTools {
            [pscustomobject]@{ Healthy = $Healthy; Running = $Running; Error = 'fixture cache observation' }
        }.GetNewClosure()
        Mock Test-SccacheInfrastructureFailureFromLog -ModuleName CargoTools { $true }

        $result = @(Invoke-CargoWrapper -ArgumentList @('test'))
        $exitCode = $global:LASTEXITCODE
        $calls = @(Read-NativeCall)

        $calls.Count | Should -Be 1
        $calls[0] | Should -Be @('run', 'stable', 'cargo', 'test')
        $result[-1] | Should -Be 101
        $exitCode | Should -Be 101
        Should -Invoke Start-SccacheServer -ModuleName CargoTools -Times 0 -Exactly -ParameterFilter { $Force }
        Should -Invoke Exit-CargoBuildQueue -ModuleName CargoTools -Times 1 -Exactly
    }

    It 'disables a config-file sccache wrapper when the sccache server cannot start' {
        # Protects: a build that falls back from a dead sccache really runs without it.
        # Detects: removing only Env:RUSTC_WRAPPER, which lets CARGO_HOME/config.toml's
        # `build.rustc-wrapper = "sccache"` apply again (vigil-eko release build, 2026-10-30:
        # "sccache unavailable, building without cache acceleration", then rustc failed under sccache).
        # The healthy-sccache tests above assert their exact argv, so they show a working server adds nothing.
        $env:CARGOTOOLS_CONTRACT_FAIL_COMMAND = 'never'
        $env:RUSTC_WRAPPER = 'sccache'
        Mock Start-SccacheServer -ModuleName CargoTools { $false }
        $result = @(Invoke-CargoWrapper -ArgumentList @('build'))
        $calls = @(Read-NativeCall)
        $calls.Count | Should -Be 1
        $calls[0] | Should -Be @('run', 'stable', 'cargo', '--config=build.rustc-wrapper=""', 'build')
        $env:RUSTC_WRAPPER | Should -BeNullOrEmpty
        $result[-1] | Should -Be 0
    }

    It 'disables a config-file sccache wrapper in the post-build nextest and doctest runs too' {
        # Protects: the post-build test runs that follow a sccache fallback build also run without sccache.
        # Detects: overriding the wrapper only for the build itself. nextest's own `cargo test --no-run` then
        # compiled through the dead sccache (vigil-eko release build, 2026-10-30: "sccache: error: failed to
        # execute compile" from `cargo test --no-run --message-format json-render-diagnostics`).
        $env:CARGOTOOLS_CONTRACT_FAIL_COMMAND = 'never'
        $env:CARGOTOOLS_RUN_TESTS_AFTER_BUILD = '1'
        $env:CARGOTOOLS_RUN_DOCTESTS_AFTER_BUILD = '1'
        $env:RUSTC_WRAPPER = 'sccache'
        Mock Start-SccacheServer -ModuleName CargoTools { $false }
        $result = @(Invoke-CargoWrapper -ArgumentList @('build'))
        $calls = @(Read-NativeCall)
        $nextest = @($calls | Where-Object { $_ -contains 'nextest' -and $_ -contains '--no-fail-fast' })
        $doctest = @($calls | Where-Object { $_ -contains '--doc' })
        $nextest.Count | Should -Be 1
        $doctest.Count | Should -Be 1
        $nextest[0] | Should -Contain '--config=build.rustc-wrapper=""'
        $doctest[0] | Should -Contain '--config=build.rustc-wrapper=""'
        $result[-1] | Should -Be 0
    }

    It 'leaves the linker to a project that names one, unless the caller names another' {
        # Protects: a project that asks for link.exe in its own .cargo/config.toml.
        # Detects: the wrapper's linker variable, which outranks that file, set although the project has its own word.
        #   Controls: a project without one, and --use-lld and --no-lld beside a project's own.
        $env:CARGOTOOLS_CONTRACT_FAIL_COMMAND = 'never'
        Mock Get-ProjectCargoLinker -ModuleName CargoTools { 'link.exe' }
        $null = @(Invoke-CargoWrapper -ArgumentList @('check'))
        Should -Invoke Apply-LinkerSettings -ModuleName CargoTools -Times 0 -Exactly
        foreach ($flag in '--use-lld', '--no-lld') { $null = @(Invoke-CargoWrapper -ArgumentList @('check', $flag)) }
        Should -Invoke Apply-LinkerSettings -ModuleName CargoTools -Times 2 -Exactly
        Mock Get-ProjectCargoLinker -ModuleName CargoTools { $null }
        $null = @(Invoke-CargoWrapper -ArgumentList @('check'))
        Should -Invoke Apply-LinkerSettings -ModuleName CargoTools -Times 3 -Exactly
    }

    It 'gives the linker variable back after each build, so that the next project''s own linker is used' {
        # Protects: two builds in one session, the first with the wrapper's linker, the second for a project that names its own.
        # Detects: the first build's variable left behind; it outranks the second project's .cargo/config.toml.
        #   Controls: the first build itself has the variable, and a value the caller had set is there again afterwards.
        $env:CARGOTOOLS_CONTRACT_FAIL_COMMAND = 'never'
        $name = 'CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_LINKER'
        $before = [Environment]::GetEnvironmentVariable($name)
        $script:linkerSeen = @()
        Mock Apply-LinkerSettings -ModuleName CargoTools { $env:CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_LINKER = 'rust-lld'; $true }
        Mock Start-SccacheServer -ModuleName CargoTools { $script:linkerSeen += "$env:CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_LINKER"; $true }
        try {
            foreach ($own in $null, 'link.exe') {
                Remove-Item "Env:$name" -ErrorAction SilentlyContinue
                if ($own) { Set-Item "Env:$name" $own }
                Mock Get-ProjectCargoLinker -ModuleName CargoTools { $null }
                $null = @(Invoke-CargoWrapper -ArgumentList @('check'))
                [Environment]::GetEnvironmentVariable($name) | Should -Be $own
                Mock Get-ProjectCargoLinker -ModuleName CargoTools { 'link.exe' }
                $null = @(Invoke-CargoWrapper -ArgumentList @('check'))
                [Environment]::GetEnvironmentVariable($name) | Should -Be $own
            }
        } finally {
            if ($null -eq $before) { Remove-Item "Env:$name" -ErrorAction SilentlyContinue } else { Set-Item "Env:$name" $before }
        }
        Should -Invoke Apply-LinkerSettings -ModuleName CargoTools -Times 2 -Exactly
    }

    It 'passes the target directory as --target-dir and keeps CARGO_TARGET_DIR out of cargo''s environment' {
        # Protects: a build in a second checkout shares sccache entries with the first.
        # Detects: exporting CARGO_TARGET_DIR (and CargoTools' CARGO_USE_LLD) to rustc, where sccache hashes
        # both: 0 of 57 units hit on a second checkout, 51 of 57 once they were hidden.
        $env:CARGOTOOLS_CONTRACT_FAIL_COMMAND = 'never'
        $env:CARGOTOOLS_CONTRACT_ENVLOG = Join-Path $TestDrive 'native-env.jsonl'
        $shared = Join-Path $TestDrive 'shared-target'
        $env:CARGO_TARGET_DIR = $shared
        $env:CARGO_USE_LLD = '1'
        $result = @(Invoke-CargoWrapper -ArgumentList @('build', '-p', 'x'))
        $calls = @(Read-NativeCall)
        $calls.Count | Should -Be 1
        $calls[0] | Should -Be @('run', 'stable', 'cargo', 'build', '-p', 'x', '--target-dir', $shared)
        $seen = Get-Content -LiteralPath $env:CARGOTOOLS_CONTRACT_ENVLOG | ForEach-Object { $_ | ConvertFrom-Json } | Select-Object -Last 1
        $seen.target | Should -BeNullOrEmpty
        $seen.lld | Should -BeNullOrEmpty
        $env:CARGO_TARGET_DIR | Should -Be $shared
        $env:CARGO_USE_LLD | Should -Be '1'
        $result[-1] | Should -Be 0
    }

    It 'runs the post-build nextest in the same target directory as the build' -ForEach @(
        @{ Label = 'from CARGO_TARGET_DIR'; ExplicitFlag = $false }
        @{ Label = 'from an explicit --target-dir'; ExplicitFlag = $true }
    ) {
        # Protects: the post-build test run compiles the tests of the code just built, in that build's target.
        # Detects: nextest silently building into the default target (an instrumented sort.exe overwrote
        # the shared copy), because the flag was dropped when the wrapper rebuilt the nextest arguments.
        $env:CARGOTOOLS_CONTRACT_FAIL_COMMAND = 'never'
        $env:CARGOTOOLS_RUN_TESTS_AFTER_BUILD = '1'
        $dir = Join-Path $TestDrive 'target-for-nextest'
        $buildArgs = @('build', '-p', 'x')
        if ($ExplicitFlag) { $buildArgs += @('--target-dir', $dir) } else { $env:CARGO_TARGET_DIR = $dir }
        $result = @(Invoke-CargoWrapper -ArgumentList $buildArgs)
        $calls = @(Read-NativeCall)
        $nextest = @($calls | Where-Object { $_ -contains 'nextest' -and $_ -contains '--no-fail-fast' })
        $nextest.Count | Should -Be 1
        $at = [array]::IndexOf(@($nextest[0]), '--target-dir')
        $at | Should -BeGreaterThan -1
        @($nextest[0])[$at + 1] | Should -Be $dir
        @($nextest[0] | Where-Object { $_ -eq '--target-dir' }).Count | Should -Be 1
        $result[-1] | Should -Be 0
    }

    It 'keeps the --workspace default for the post-build nextest when only --target-dir was given' {
        # Detects: an explicit --target-dir counting as a package scope, so the post-build tests silently
        # covered only the default members of a workspace instead of all of it.
        $env:CARGOTOOLS_CONTRACT_FAIL_COMMAND = 'never'
        $env:CARGOTOOLS_RUN_TESTS_AFTER_BUILD = '1'
        $dir = Join-Path $TestDrive 'target-only'
        $result = @(Invoke-CargoWrapper -ArgumentList @('build', '--target-dir', $dir))
        $calls = @(Read-NativeCall)
        $nextest = @($calls | Where-Object { $_ -contains 'nextest' -and $_ -contains '--no-fail-fast' })
        $nextest.Count | Should -Be 1
        @($nextest[0]) | Should -Contain '--workspace'
        @($nextest[0]) | Should -Contain $dir
        $result[-1] | Should -Be 0
    }
    It 'publishes wrapper-only success without launching native Cargo' {
        $global:LASTEXITCODE = 37
        $result = @(Invoke-CargoWrapper --wrapper-help 6>$null)
        $result[-1] | Should -Be 0
        $global:LASTEXITCODE | Should -Be 0
        @(Read-NativeCall).Count | Should -Be 0
    }

    It 'publishes dependency failure without launching native Cargo' {
        Mock Test-CargoMachineDependencies -ModuleName CargoTools { [pscustomobject]@{ Passed = $false; MissingMandatory = @('fixture') } }
        $result = @(Invoke-CargoWrapper -ArgumentList @('test'))
        $result[-1] | Should -Be 1
        $global:LASTEXITCODE | Should -Be 1
        @(Read-NativeCall).Count | Should -Be 0
    }

    # `pwsh -Command`, `&&` and `if ($?)` read `$?`, not LASTEXITCODE. Process-level coverage,
    # including callers that run under $ErrorActionPreference = 'Stop', is in
    # Invoke-CargoWrapper.ExitStatus.Tests.ps1.
    It 'fails $? with a non-terminating CargoToolsNonZeroExit error for <Case>' -ForEach @(
        @{ Case = 'a raw native failure'; Arguments = @('--raw', 'test'); Expected = 37 }
        @{ Case = 'a failed quality gate'; Arguments = @('test'); Expected = 37; FailCommand = 'clippy'; Gate = $true }
    ) {
        if ($Gate) {
            $env:CARGOTOOLS_AUTO_FIX = '1'
            Mock Apply-PreflightEnvDefaults -ModuleName CargoTools { @{ Enabled = $true; RA = $false; Blocking = $true } }
        }
        $env:CARGOTOOLS_CONTRACT_FAIL_COMMAND = if ($FailCommand) { $FailCommand } else { 'test' }
        $result = @(Invoke-CargoWrapper -ArgumentList $Arguments -ErrorVariable wrapperErrors 2>$null)
        $succeeded = $?
        $result[-1] | Should -Be $Expected
        $global:LASTEXITCODE | Should -Be $Expected
        $succeeded | Should -BeFalse
        @($wrapperErrors).Count | Should -Be 1
        $wrapperErrors[0].FullyQualifiedErrorId | Should -Match '^CargoToolsNonZeroExit'
        $wrapperErrors[0].TargetObject | Should -Be $Expected
    }

    It 'keeps $? true and writes no error on success' {
        $env:CARGOTOOLS_CONTRACT_FAIL_COMMAND = 'never'
        $result = @(Invoke-CargoWrapper -ArgumentList @('--raw', 'test') -ErrorVariable wrapperErrors)
        $succeeded = $?
        $result[-1] | Should -Be 0
        $succeeded | Should -BeTrue
        @($wrapperErrors).Count | Should -Be 0
    }

    It 'raises the failure as an exception only when the caller passes -ErrorAction Stop' {
        $env:CARGOTOOLS_CONTRACT_FAIL_COMMAND = 'test'
        { Invoke-CargoWrapper -ArgumentList @('--raw', 'test') -ErrorAction Stop } | Should -Throw '*cargo wrapper exited with code 37*'
        $global:LASTEXITCODE | Should -Be 37
    }

    It 'does not report an exception failure twice' {
        Mock Initialize-CargoEnv -ModuleName CargoTools { throw 'fixture setup failure' }
        $caught = $null
        try { Invoke-CargoWrapper -ArgumentList @('test') -ErrorVariable wrapperErrors } catch { $caught = $_ }
        $caught.Exception.Message | Should -BeLike '*fixture setup failure*'
        @($wrapperErrors | Where-Object { $_.FullyQualifiedErrorId -like 'CargoToolsNonZeroExit*' }).Count | Should -Be 0
    }

    It 'publishes missing raw toolchain failure without stale success' {
        Mock Get-RustupPath -ModuleName CargoTools { Join-Path $env:CARGOTOOLS_CONTRACT_LOG 'missing' }
        $result = @(Invoke-CargoWrapper -ArgumentList @('--raw', 'test') -ErrorAction SilentlyContinue)
        $result[-1] | Should -Be 1
        $global:LASTEXITCODE | Should -Be 1
    }

    It 'preserves <Phase> preflight status with no main Cargo invocation' -ForEach @(
        @{ Phase = 'standard'; RA = $false; ExpectedExit = 29 }
        @{ Phase = 'rust-analyzer'; RA = $true; ExpectedExit = 31 }
    ) {
        $env:CARGOTOOLS_ENFORCE_QUALITY = '0'
        Mock Apply-PreflightEnvDefaults -ModuleName CargoTools { @{ Enabled = -not $RA; RA = $RA; Blocking = $true } }.GetNewClosure()
        Mock Invoke-PreflightLocal -ModuleName CargoTools { 29 }
        Mock Invoke-RaDiagnosticsLocal -ModuleName CargoTools { 31 }
        $result = @(Invoke-CargoWrapper -ArgumentList @('test'))
        $result[-1] | Should -Be $ExpectedExit
        $global:LASTEXITCODE | Should -Be $ExpectedExit
        @(Read-NativeCall).Count | Should -Be 0
    }

    It 'preserves <Phase> post-build native failures' -ForEach @(
        @{ Phase = 'nextest'; FailCommand = 'nextest'; Doctests = '0' }
        @{ Phase = 'doctest'; FailCommand = '--doc'; Doctests = '1' }
    ) {
        $env:CARGOTOOLS_RUN_TESTS_AFTER_BUILD = '1'
        $env:CARGOTOOLS_RUN_DOCTESTS_AFTER_BUILD = $Doctests
        $env:CARGOTOOLS_CONTRACT_FAIL_COMMAND = $FailCommand
        Mock Write-CargoBuildPhase -ModuleName CargoTools {
            & $env:CARGOTOOLS_CONTRACT_PWSH -NoProfile -Command 'exit 0'
        } -ParameterFilter { $Failed }
        $result = @(Invoke-CargoWrapper -ArgumentList @('build'))
        $result[-1] | Should -Be 37
        $global:LASTEXITCODE | Should -Be 37
    }

    It 'publishes exception failure even when setup previously returned native success' {
        Mock Initialize-CargoEnv -ModuleName CargoTools {
            & $env:CARGOTOOLS_CONTRACT_PWSH -NoProfile -Command 'exit 0'
            throw 'fixture setup failure'
        }
        { Invoke-CargoWrapper -ArgumentList @('test') } | Should -Throw '*fixture setup failure*'
        $global:LASTEXITCODE | Should -Be 1
    }

    It 'publishes failure when cleanup throws after successful Cargo' {
        $env:CARGOTOOLS_CONTRACT_FAIL_COMMAND = 'never'
        Mock Exit-CargoBuildQueue -ModuleName CargoTools { throw 'fixture cleanup failure' }
        { Invoke-CargoWrapper -ArgumentList @('test') } | Should -Throw '*fixture cleanup failure*'
        $global:LASTEXITCODE | Should -Be 1
    }
}

Describe 'Invoke-CargoWrapper real preflight opt-out contract' {
    BeforeEach {
        Remove-Item Env:CARGOTOOLS_CONTRACT_ENVLOG -ErrorAction SilentlyContinue
        foreach ($name in $script:controlledEnvironment | Where-Object { $_ -notlike 'CARGOTOOLS_CONTRACT_*' }) {
            Set-TestEnvVariable -Name $name -Value $null
        }
        $env:CARGOTOOLS_ENFORCE_QUALITY = '1'
        $env:CARGOTOOLS_AUTO_FIX = '1'
        $env:CARGOTOOLS_RA_PREFLIGHT = '1'
        $env:CARGO_PREFLIGHT = '1'
        $env:CARGO_RA_PREFLIGHT = '1'
        $env:CARGO_PREFLIGHT_FORCE = '1'
        $env:CARGOTOOLS_RUN_TESTS_AFTER_BUILD = '0'
        $env:CARGOTOOLS_RUN_DOCTESTS_AFTER_BUILD = '0'
        $env:CARGO_USE_NEXTEST = '0'
        $env:CARGOTOOLS_CONTRACT_FAIL_COMMAND = 'never'
        $env:CARGOTOOLS_CONTRACT_EXIT = '37'
        Remove-Item -LiteralPath $env:CARGOTOOLS_CONTRACT_LOG -ErrorAction SilentlyContinue
        Mock Resolve-CacheRoot -ModuleName CargoTools { $TestDrive }
        Mock Ensure-MsvcEnv -ModuleName CargoTools {}
        Mock Initialize-CargoEnv -ModuleName CargoTools {}
        Mock Test-CargoMachineDependencies -ModuleName CargoTools { [pscustomobject]@{ Passed = $true } }
        Mock Resolve-LldLinker -ModuleName CargoTools { $null }
        Mock Apply-LinkerSettings -ModuleName CargoTools { $false }
        Mock Apply-NativeCpuFlag -ModuleName CargoTools {}
        Mock Start-SccacheServer -ModuleName CargoTools { $true }
        Mock Enter-CargoBuildQueue -ModuleName CargoTools { [pscustomobject]@{ TicketPath = 'fixture-ticket' } }
        Mock Exit-CargoBuildQueue -ModuleName CargoTools {}
        Mock Get-RustupPath -ModuleName CargoTools { $env:CARGOTOOLS_CONTRACT_SHIM }
        Mock Resolve-CargoToolchain -ModuleName CargoTools { 'stable' }
        Mock Write-CargoStatus -ModuleName CargoTools {}
        Mock Write-CargoBuildPhase -ModuleName CargoTools {}
        Mock Write-CargoDebug -ModuleName CargoTools {}
        Mock Show-SccacheStatus -ModuleName CargoTools {}
        Mock Test-AutoCopyEnabled -ModuleName CargoTools { $false }
        Mock Invoke-PreflightLocal -ModuleName CargoTools { throw 'unexpected regular preflight' }
        Mock Invoke-RaDiagnosticsLocal -ModuleName CargoTools { throw 'unexpected RA preflight' }
        & (Get-Module CargoTools) { $script:LlmOutputMode = $false }
    }

    It 'suppresses all preflight and env-driven fixes with <Label>' -ForEach @(
        @{ Label = 'standalone opt-out'; CargoArgs = @('build', '--no-preflight') }
        @{ Label = 'opt-out before enable'; CargoArgs = @('build', '--no-preflight', '--preflight', '--preflight-ra') }
        @{ Label = 'opt-out after enable'; CargoArgs = @('build', '--preflight', '--preflight-ra', '--no-preflight') }
        @{ Label = 'opt-out before forced mode'; CargoArgs = @('build', '--no-preflight', '--preflight-force', '--preflight-mode', 'all') }
    ) {
        # Real argument parsing, defaults, and IDE guards run; only external work is mocked.
        $result = @(Invoke-CargoWrapper -ArgumentList $CargoArgs)
        $exitCode = $global:LASTEXITCODE
        $calls = @(Read-NativeCall)
        $calls.Count | Should -Be 1
        $calls[0] | Should -Be @('run', 'stable', 'cargo', 'build')
        $result[-1] | Should -Be 0
        $exitCode | Should -Be 0
        Should -Invoke Invoke-PreflightLocal -ModuleName CargoTools -Times 0 -Exactly
        Should -Invoke Invoke-RaDiagnosticsLocal -ModuleName CargoTools -Times 0 -Exactly
    }

    It 'honors explicit --fix while retaining the real hard preflight opt-out' {
        $env:CARGOTOOLS_CONTRACT_FAIL_COMMAND = 'clippy'
        $result = @(Invoke-CargoWrapper -ArgumentList @('test', '--no-preflight', '--fix'))
        $exitCode = $global:LASTEXITCODE
        $calls = @(Read-NativeCall)
        $calls.Count | Should -Be 1
        $calls[0] | Should -Be @('run', 'stable', 'cargo', 'clippy', '--fix', '--allow-dirty', '--allow-staged', '--allow-no-vcs')
        $result[-1] | Should -Be 37
        $exitCode | Should -Be 37
        Should -Invoke Invoke-PreflightLocal -ModuleName CargoTools -Times 0 -Exactly
        Should -Invoke Invoke-RaDiagnosticsLocal -ModuleName CargoTools -Times 0 -Exactly
    }
}

Describe 'A build only builds' {
    BeforeAll {
        # Each project is a repository of its own, so that no Cargo.toml above the test's folder has a say.
        # All have a workflow that checks every pull request, but those with -Unchecked.
        function New-GateProject([string]$Name, [string]$Manifest, [string]$Member, [switch]$Unchecked) {
            $root = Join-Path $TestDrive $Name
            $null = New-Item -ItemType Directory -Force -Path (Join-Path $root '.git'), (Join-Path $root 'member')
            Set-Content -LiteralPath (Join-Path $root 'Cargo.toml') -Value $Manifest
            if ($Member) { Set-Content -LiteralPath (Join-Path $root 'member/Cargo.toml') -Value $Member }
            if (-not $Unchecked) {
                $null = New-Item -ItemType Directory -Force -Path (Join-Path $root '.github/workflows')
                Set-Content -LiteralPath (Join-Path $root '.github/workflows/ci.yml') -Value @(
                    'on: pull_request', 'jobs:', '  rust:', '    runs-on: ubuntu-latest', '    steps:', '      - run: |',
                    '          cargo clippy --workspace -- -D warnings', '          cargo test --workspace')
            }
            $root
        }
        function Invoke-InProject([string]$Name, [string[]]$Arguments) {
            Push-Location (Join-Path $TestDrive $Name)
            try { Invoke-CargoWrapper -ArgumentList $Arguments } finally { Pop-Location }
        }
        $plain = "[package]`nname = `"p`"`n"
        $null = New-GateProject 'plain' $plain
        $null = New-GateProject 'workspace' "[workspace]`nmembers = [`"member`"]`n[workspace.metadata.cargotools] # ours`n# all of it`ngates = true # always`n[profile.dev]`n" $plain
        $null = New-GateProject 'package' "$plain[package.metadata.cargotools]`r`ngates = true`r`n"
        $null = New-GateProject 'off' "$plain[package.metadata.cargotools]`ngates = false`n" -Unchecked
        $null = New-GateProject 'unchecked' $plain -Unchecked
        $null = New-Item -ItemType Directory -Force -Path (Join-Path $TestDrive 'loose')
        Set-Content -LiteralPath (Join-Path $TestDrive 'loose/Cargo.toml') -Value $plain
        $null = New-GateProject 'other' "$plain[package.metadata.other]`ngates = true`n[package.metadata.cargotools]`nnote = 1`n[features]`ngates = true`n"
        $null = New-GateProject 'workspace/nested' $plain
    }

    BeforeEach {
        foreach ($name in $script:controlledEnvironment | Where-Object { $_ -notlike 'CARGOTOOLS_CONTRACT_*' }) {
            Set-TestEnvVariable -Name $name -Value $null
        }
        $env:CARGO_USE_NEXTEST = '0'
        $env:CARGOTOOLS_CONTRACT_FAIL_COMMAND = 'never'
        $env:CARGOTOOLS_CONTRACT_EXIT = '37'
        # Both outlive a command: an earlier --quiet would still count here.
        & (Get-Module CargoTools) { $script:LlmOutputMode = $false; $script:VerbosityLevel = 1 }
        Remove-Item Env:CARGOTOOLS_CONTRACT_ENVLOG -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $env:CARGOTOOLS_CONTRACT_LOG -ErrorAction SilentlyContinue
        # The preflight and the post-build tests are the real ones; only the host's set-up is replaced.
        Mock Resolve-CacheRoot -ModuleName CargoTools { $TestDrive }
        foreach ($name in 'Ensure-MsvcEnv', 'Initialize-CargoEnv', 'Apply-NativeCpuFlag', 'Exit-CargoBuildQueue', 'Show-SccacheStatus', 'Write-CargoBuildPhase', 'Write-CargoDebug') {
            Mock $name -ModuleName CargoTools {}
        }
        Mock Test-CargoMachineDependencies -ModuleName CargoTools { [pscustomobject]@{ Passed = $true } }
        Mock Resolve-LldLinker -ModuleName CargoTools { $null }
        Mock Apply-LinkerSettings -ModuleName CargoTools { $false }
        Mock Start-SccacheServer -ModuleName CargoTools { $true }
        Mock Enter-CargoBuildQueue -ModuleName CargoTools { [pscustomobject]@{ TicketPath = 'fixture-ticket' } }
        Mock Get-RustupPath -ModuleName CargoTools { $env:CARGOTOOLS_CONTRACT_SHIM }
        Mock Resolve-CargoToolchain -ModuleName CargoTools { 'stable' }
        Mock Write-CargoStatus -ModuleName CargoTools {}
        Mock Test-AutoCopyEnabled -ModuleName CargoTools { $false }
        Mock Get-ActiveWorkflow -ModuleName CargoTools { @{ Active = @('.github/workflows/ci.yml') } }
    }

    AfterEach { & (Get-Module CargoTools) { $script:LlmOutputMode = $false } }

    # Protects: which command runs the gates. A build does not where a workflow checks every pull request; without one, in a
    #   release, with --gates, or when the repository or the variable asks, it does. check, bench and clippy are as they were.
    # Detects: the old default (a build that also ran check, clippy, fmt and all tests), and a gate that is lost where it
    #   has to stay.
    # Needs: the native Cargo shim and small projects under Pester's TestDrive.
    # Breadcrumb: Private/Preflight.ps1 (Resolve-QualityGate).
    It '<Line> in <Project>: gates <Gates>' -ForEach @(
        @{ Project = 'plain'; Line = 'build'; Gates = $false }
        @{ Project = 'plain'; Line = 'b'; Gates = $false }
        @{ Project = 'plain'; Line = 'build --profile dev'; Gates = $false }
        @{ Project = 'plain'; Line = 'build --profile=quick-dev'; Gates = $false }
        @{ Project = 'plain'; Line = 'build --gates'; Gates = $true }
        @{ Project = 'plain'; Line = 'b --gates'; Gates = $true }
        @{ Project = 'plain'; Line = 'build'; Variable = '1'; Gates = $true }
        @{ Project = 'plain'; Line = 'build --gates'; Variable = '0'; Gates = $true }
        @{ Project = 'plain'; Line = 'build --release'; Gates = $true }
        @{ Project = 'plain'; Line = 'build -r'; Gates = $true }
        @{ Project = 'plain'; Line = 'b -r'; Gates = $true }
        @{ Project = 'plain'; Line = 'build --profile dist'; Gates = $true }
        @{ Project = 'plain'; Line = 'build --profile=release'; Gates = $true }
        @{ Project = 'off'; Line = 'build -rj1'; Gates = $true }
        @{ Project = 'plain'; Line = 'build --release'; Variable = '0'; Gates = $false }
        @{ Project = 'workspace'; Line = 'build'; Gates = $true }
        @{ Project = 'workspace/member'; Line = 'build'; Gates = $true }
        @{ Project = 'workspace'; Line = 'build'; Variable = '0'; Gates = $false }
        @{ Project = 'package'; Line = 'build'; Gates = $true }
        @{ Project = 'plain'; Line = 'build --manifest-path ../package/Cargo.toml'; Gates = $true }
        @{ Project = 'package'; Line = 'build --manifest-path=../plain/Cargo.toml'; Gates = $false }
        @{ Project = 'off'; Line = 'build'; Gates = $false }
        @{ Project = 'off'; Line = 'build --release'; Gates = $true }
        @{ Project = 'other'; Line = 'build'; Gates = $false }
        @{ Project = 'unchecked'; Line = 'build'; Gates = $true }
        @{ Project = 'unchecked'; Line = 'build'; Variable = '0'; Gates = $false }
        @{ Project = 'loose'; Line = 'build'; Gates = $true }
        @{ Project = 'workspace/nested'; Line = 'build'; Gates = $false }
    ) {
        Set-TestEnvVariable -Name 'CARGOTOOLS_ENFORCE_QUALITY' -Value $Variable
        $result = @(Invoke-InProject $Project ($Line -split ' '))
        $result[-1] | Should -Be 0
        $calls = @(Read-NativeCall)
        @($calls | Where-Object { $_[3] -eq 'build' }).Count | Should -Be 1
        foreach ($gate in 'check', 'clippy', 'fmt') { @($calls | Where-Object { $_[3] -eq $gate }).Count | Should -Be ([int]$Gates) -Because $gate }
        @($calls | Where-Object { $_ -contains 'nextest' -and $_ -contains '--no-fail-fast' }).Count | Should -Be ([int]$Gates)
        if (-not $Gates) { $calls.Count | Should -Be 1 }
    }

    It 'leaves <Command> as it was' -ForEach @(
        @{ Command = 'check'; First = 'check', 'clippy', 'fmt', 'check' }
        @{ Command = 'bench'; First = 'check', 'clippy', 'fmt', 'bench' }
        @{ Command = 'clippy'; First = @('clippy') }
        @{ Command = 'test'; First = @('test') }
    ) {
        $null = @(Invoke-InProject 'plain' @($Command))
        @(Read-NativeCall | ForEach-Object { $_[3] }) | Should -Be $First
    }

    # Protects: that nobody takes a build for a checked one.
    # Detects: a build that ran no gates and says nothing, a line that names a gate that did run, and a line after a
    #   build that ran them all. With --quiet the line goes to stderr.
    # Needs: the native Cargo shim. Breadcrumb: Public/Invoke-CargoWrapper.ps1 (the notice after the build).
    It 'says whether the gates ran, and why: <Line> <Tests>' -ForEach @(
        @{ Line = 'build'; Says = 'Only built: clippy and fmt and the tests did not run (.github/workflows/ci.yml runs clippy and the tests on every pull request)*cargo build --gates' }
        @{ Line = 'build'; Tests = '1'; Says = 'Only built: clippy and fmt did not run (.github/workflows/ci.yml *' }
        @{ Line = 'build --gates'; Tests = '0'; Says = 'Only built: the tests did not run (switched off by *' }
        @{ Line = 'build --gates --no-preflight'; Says = 'Only built: clippy and fmt did not run (switched off by *' }
        @{ Line = 'build --gates'; Says = 'Built, and clippy, fmt and the tests ran (--gates was given).' }
        @{ Line = 'build --release'; Says = 'Built, and * ran (this is a release build).' }
        @{ Line = 'build --manifest-path ../package/Cargo.toml'; Says = 'Built, and * ran (Cargo.toml says gates = true).' }
        @{ Line = 'build --manifest-path ../off/Cargo.toml'; Says = 'Only built: * (Cargo.toml says gates = false)*' }
        @{ Line = 'build --manifest-path ../unchecked/Cargo.toml'; Says = 'Built, and * ran (no workflow here is known to *' }
        @{ Line = 'check' }
    ) {
        Set-TestEnvVariable -Name 'CARGOTOOLS_RUN_TESTS_AFTER_BUILD' -Value $Tests
        $said = "$env:CARGOTOOLS_CONTRACT_LOG.said"; Set-Content -LiteralPath $said -Value ''
        Mock Write-CargoStatus -ModuleName CargoTools { Add-Content -LiteralPath "$env:CARGOTOOLS_CONTRACT_LOG.said" -Value $Message }
        $null = @(Invoke-InProject 'plain' ($Line -split ' '))
        $lines = @(@(Get-Content -LiteralPath $said) -match '^(Only built|Built)')
        if ($Says) { $lines.Count | Should -Be 1; $lines[0] | Should -BeLike $Says } else { $lines.Count | Should -Be 0 }
    }

    It 'says it with --quiet, too, on stderr' {
        $before = [Console]::Error; $text = [IO.StringWriter]::new()
        try {
            [Console]::SetError($text)
            $null = @(Invoke-InProject 'plain' @('build', '--quiet'))
        } finally { [Console]::SetError($before) }
        $text.ToString() | Should -BeLike 'Only built: *'
    }

    It 'the machine-readable result of <Line>: checked <Checked>, tested <Tested>' -ForEach @(
        @{ Line = 'build'; Checked = $false; Tested = $false; File = '.github/workflows/ci.yml'; Reason = '*every pull request' }
        @{ Line = 'build --gates'; Checked = $true; Tested = $true; Reason = '--gates was given' }
        @{ Line = 'check'; Checked = $null; Tested = $null }
    ) {
        $lines = Invoke-InProject 'plain' (@($Line -split ' ') + '--llm-output') 6>&1
        $status = @($lines | ForEach-Object { "$_" } | Where-Object { $_ -like 'CARGO_LLM_STATUS:*' })
        $status.Count | Should -Be 1
        $result = $status[0].Substring(17) | ConvertFrom-Json
        $result.status | Should -Be 'success'
        $result.checked | Should -Be $Checked
        $result.tested | Should -Be $Tested
        if ($Reason) { $result.gate_reason | Should -BeLike $Reason; @($result.gate_files) -join ',' | Should -Be "$File" }
        else { $result.PSObject.Properties.Name | Should -Not -Contain 'gate_reason' }
    }

    It 'a failed gate still stops the build' {
        $env:CARGOTOOLS_CONTRACT_FAIL_COMMAND = 'clippy'
        $result = @(Invoke-InProject 'plain' @('build', '--gates') 2>$null)
        $result[-1] | Should -Be 37
        @(Read-NativeCall | Where-Object { $_[3] -eq 'build' }).Count | Should -Be 0
    }

    It 'CARGO_QUICK_CHECK does not turn a plain build into a check' {
        # Before, the gates of the default held it off. A caller who builds expects a binary.
        $env:CARGO_QUICK_CHECK = '1'
        $null = @(Invoke-InProject 'plain' @('build'))
        @(Read-NativeCall | ForEach-Object { $_[3] }) | Should -Be @('build')
    }
}
