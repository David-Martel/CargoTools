# CargoTools

For a source checkout, use PowerShell 7 and Pester 5. Importing the module builds
its inline helpers; there is no separate Rust build for these software tests.
Rust is needed for the final version query.

```powershell
git clone https://github.com/David-Martel/CargoTools.git
Import-Module ./CargoTools/CargoTools.psd1 -Force
Invoke-Pester -Path ./CargoTools/Tests/Invoke-CargoWrapper.WorkingDirectory.Tests.ps1
Invoke-CargoWrapper -Command '--version' -AdditionalArgs @('--raw') -WorkingDirectory ./CargoTools
```

> Routed cargo wrappers for Windows, WSL, Docker, and Apple cross-compile, with shared sccache, smart defaults, LLM-friendly diagnostics, and global Rust config management.

<!-- ci-badge -->
<!-- pester-badge -->
<!-- license-badge -->

## What it is

CargoTools is a PowerShell module that wraps `cargo` to make Rust builds on Windows fast, predictable, and AI-agent-friendly. It auto-detects and configures sccache, lld, nextest, and Ninja; sanitises PATH against well-known toolchain conflicts; and emits structured JSON diagnostics for LLM agents. The same module routes builds to WSL, Docker, or zigbuild containers based on the `--target` triple.

## Highlights

- **Smart defaults**: lld-link, cargo-nextest, Ninja, MSVC absolute paths, MAKEFLAGS — all auto-enabled when present.
- **Native build limits**. Set `CARGO_BUILD_JOBS` before [initializing CargoTools](Private/Environment.ps1). Each Make or CMake build defaults to the smaller of that budget and the host's memory-aware job limit. Negative values reserve CPUs, leaving at least one job. Existing `MAKEFLAGS` and `CMAKE_BUILD_PARALLEL_LEVEL` take precedence. These are per-process limits, so concurrent native builds can still use more jobs in total. See the [environment tests](Tests/Environment.Tests.ps1) and [review register](Tests/NATIVE_JOBS_TEST_REVIEW.csv).
- **Windows linker selection**. When LLD is disabled or unavailable, the [normal wrapper](Private/Environment.ps1) pins the existing x64 MSVC linker from the active toolchain or Visual Studio discovery. This prevents a coreutils link.exe in Cargo's target directory from taking precedence. If neither toolchain is available, the wrapper leaves resolution to the legacy bare link.exe name. Raw mode skips this setup. See the [linker tests](Tests/Environment.Tests.ps1) and [review register](Tests/MSVC_LINKER_TEST_REVIEW.csv).
- **Shared, machine-wide cache**: `T:\RustCache` (ReFS Dev Drive) hosts `cargo-home`, `cargo-target`, `sccache`, `rustup`. Falls back to `$LOCALAPPDATA\RustCache`.
- **Optional fleet cache level**: a host config adds a shared Redis store (IPv4/IPv6/DNS with failover) behind the local sccache disk cache, with a short reachability probe and `Test-CargoRemoteReadiness` pre-build checks (ports, key alignment, DNS `A`/`AAAA`, RESP `AUTH`/`PING`/`DBSIZE`, and SSH offload probes). See [`docs/remote-sccache.md`](docs/remote-sccache.md).
- **CMake readiness**. Run [`pwsh -NoProfile -File tools/Test-CargoRemoteReadiness.ps1 -CheckNative -Json`](tools/Test-CargoRemoteReadiness.ps1) from this checkout. The [check](Public/Test-CargoRemoteReadiness.ps1) compares process settings with Windows user settings (machine fallback) and the managed port. Standalone sccache defaults to 4226. Only bare `sccache` or `sccache.exe` launchers for C, C++ and CUDA trigger cache checks. Custom commands stay private. It checks the first CMake and applicable sccache applications on PATH with `--version` and lists alternatives. Findings degrade readiness. Existing build directories may retain their own CMake settings. See the [tests](Tests/RemoteReadiness.Tests.ps1).
- **Disk-space guard**: before the target directory is created, `Initialize-CargoEnv` checks the free space of its drive, warns when it is low, and routes the process to an optional overflow drive (for example a USB disk) instead of failing mid-link with `os error 112`. See [`docs/disk-space-guard.md`](docs/disk-space-guard.md).
- **Cross-target routing**: one `cargo build --target …` dispatches to Windows MSVC, WSL bash, Docker, or zigbuild automatically.
- **Self-healing wrappers**: sccache death is detected and the build retries once; OneDrive sharing violations on the module file are retried 3x; PATH conflicts (Strawberry Perl, Git mingw64) are sanitised in-process.
- **LLM-friendly output**: `--llm` flag emits NDJSON envelopes (`start`/`diagnostic`/`action`/`end`) on stderr while cargo output stays on stdout.
- **Standardised wrapper UX**: every shim supports `--help`, `--wrapper-version`, `--doctor`, `--diagnose`, `--llm`, `--list-wrappers`, `--no-wrapper` with consistent exit codes 0-4.
- **Quality gate**: clippy, fmt, nextest and doctests with every release build, with `cargo build --gates`, and with each `cargo build` in a repository whose workflows do not run them on every pull request ([when they run](docs/wrappers.md#when-the-gates-run)).
- **Global Rust config management**: `Initialize-RustDefaults` merges optimal defaults into `~/.cargo/config.toml`, `~/rustfmt.toml`, `~/.clippy.toml` without overwriting user customisations.
- **Curated acceleration toolset**: `Install-CargoAccelerationToolset -Profile Deep` installs fast Rust/Cargo diagnostics such as `cargo-nextest`, `bacon`, `cargo-expand`, `cargo-audit`, `cargo-deny`, `cargo-llvm-cov`, `cargo-machete`, `cargo-semver-checks`, `cargo-mutants`, `samply`, `flamegraph`, `hyperfine`, and daily Rust-authored CLI helpers.

## Install

### From PowerShell Gallery

```powershell
PS C:\> Install-Module CargoTools -Scope CurrentUser
PS C:\> Import-Module CargoTools
```

### From source

For optional command discovery acceleration, [the bootstrap](Private/Environment.ps1)
first tries `ProfileAccelerator` by name. When it provides native lookup and a cached
lookup with `BypassCache`, a fresh shell can resolve commands without loading the
full PC-AI suite. Missing or older installations use the existing fallback.
It tries `PC-AI.Common` by name, then the user module folders under Documents and OneDrive.
The final fallback is `C:\codedev\PC-AI\Modules\PC-AI.Common\PC-AI.Common.psm1`.
[The fallback test](Tests/AccelerationFallback.Tests.ps1) checks installed and checkout-only setups
without loading either copy.

```powershell
PS C:\> git clone <repo-url> "$env:LOCALAPPDATA\PowerShell\Modules\CargoTools"
PS C:\> Import-Module CargoTools -Force
```

Clone into `$env:LOCALAPPDATA\PowerShell\Modules`, never into `Documents\PowerShell\Modules`: PowerShell searches
Documents first, and on these hosts Documents is a OneDrive folder that syncs to every host. A copy there can shadow
the maintained one, and `Test-BuildEnvironment` reports it. Update with `git pull --ff-only`. Run the [install check](tools/Test-CargoToolsInstall.ps1) to verify that
every session on the host loads one checkout at `origin/main`. A second named module entry point in a user
module folder fails the check even when that folder is currently off `PSModulePath`. A partially synced
folder without an entry point produces a warning. The check compiles nothing.

```powershell
PS C:\> .\tools\Test-CargoToolsInstall.ps1 -BuildEnvironment            # pwsh -NoProfile and profile sessions
PS C:\> .\tools\Test-CargoToolsInstall.ps1 -SshTarget localhost          # also the same sessions over ssh
```

### Deploy CLI shims

The `cargo`, `rust-analyzer`, `maturin`, etc. wrappers in `~/bin` and `~/.local/bin` are not installed by `Install-Module`. Run the deployment script after the module is loaded:

```powershell
PS C:\> .\tools\Install-Wrappers.ps1 -DryRun    # preview
PS C:\> .\tools\Install-Wrappers.ps1            # install .ps1 + .cmd shims
PS C:\> .\tools\Install-Wrappers.ps1 -Uninstall # remove
```

The script also adds `~/bin` and `~/.local/bin` to the user PATH if absent. Restart the shell after first install.

> **Note on OneDrive paths**: this module is most commonly cloned into `~/Documents/PowerShell/Modules/CargoTools`, which is OneDrive-synced. Builds use a non-synced cache at `T:\RustCache` (or `$LOCALAPPDATA\RustCache`), so OneDrive does not see compilation artefacts. If `Import-Module` ever fails with a sharing-violation error, the wrapper retries automatically (`ONEDRIVE_LOCK` recovery — see [`docs/troubleshooting.md`](docs/troubleshooting.md#onedrive_lock)).

## Quickstart

The five most common commands using the deployed wrappers:

```powershell
PS C:\> cargo build --release                          # auto-routed Windows build
PS C:\> cargo --route wsl test --target x86_64-unknown-linux-gnu

### Install the acceleration toolset

```powershell
PS C:\> Import-Module CargoTools -Force
PS C:\> Install-CargoAccelerationToolset -Profile Deep
PS C:\> Test-CargoMachineDependencies -ToolProfile Deep
PS C:\> Initialize-RustDefaults -Scope Cargo
```

It also removes the legacy `[profile.dev.package."*"]` and syn/quote/proc-macro2 dev overrides when they hold
exactly the old values. Those overrides made builds about three times slower. The removed sections are saved
beside the config, and `-KeepLegacyDevProfile` keeps them
([details](docs/remote-sccache.md#legacy-dev-profile-overrides)).

`Initialize-RustDefaults -Scope Cargo` also adds convenience aliases:

```powershell
PS C:\> cargo nt     # cargo nextest run
PS C:\> cargo ntall  # cargo nextest run --all-targets --all-features
PS C:\> cargo cov    # cargo llvm-cov nextest
```
PS C:\> cargo --doctor                                 # full environment diagnostic
PS C:\> cargo --llm build --release 2> build.ndjson    # JSON envelope on stderr
PS C:\> rust-analyzer --memory-limit 4096              # singleton with watchdog
```

For a non-routed direct invocation (when you don't want any backend dispatch):

```powershell
PS C:\> cargo-wrapper --raw build --release            # bypass everything
```

## Documentation

- [Working-directory contract](docs/Invoke-CargoWrapper.md#-workingdirectory) — literal paths, raw/normal mode, caller restoration and bounded software tests.
- [`docs/wrappers.md`](docs/wrappers.md) — full CLI reference for every wrapper, common flags, env vars, JSON envelope schema, cross-platform notes.
- [`docs/remote-sccache.md`](docs/remote-sccache.md) — the fleet sccache store: design, measurements, host config, rollout and rollback.
- [`docs/disk-space-guard.md`](docs/disk-space-guard.md) — the target-drive free-space guard: thresholds, overflow drives, opt-in trim and rollback.
- [`docs/troubleshooting.md`](docs/troubleshooting.md) — error codes, self-healing recovery, decision table for LLM agents, common build failures.
- [`docs/AGENTS.md`](docs/AGENTS.md) — guidance for AI agents working in this repo.
- [`CHANGELOG.md`](CHANGELOG.md) — version history (current: 0.9.2).
- [`CLAUDE.md`](CLAUDE.md) — architecture, design decisions, env vars, gotchas.
- platyPS-generated cmdlet help: `Get-Help Invoke-CargoWrapper -Full`, `Get-Help Invoke-CargoRoute -Full`, etc.

## For LLM Agents

CargoTools is designed for shared use by humans and AI coding agents.

- Pass `--llm` (or set `CARGO_VERBOSITY=llm`) to receive a structured NDJSON envelope on stderr. Schema and an annotated transcript live in [`docs/wrappers.md`](docs/wrappers.md#json-envelope---llm).
- Diagnostic codes (`MODULE_NOT_FOUND`, `ONEDRIVE_LOCK`, `SCCACHE_DEAD`, `RUSTUP_NOT_FOUND`, `PATH_SHADOWED`, `STALE_MUTEX`) come with a machine-readable [decision table](docs/troubleshooting.md#decision-table-for-llm-agents) mapping code → recommended action.
- Per-agent operating instructions and rule index live under [`.claude/`](.claude/) and [`docs/AGENTS.md`](docs/AGENTS.md).
- Standardised exit codes (0 success, 1 wrapper error, 2 module missing, 3 tool missing, 4 config error, ≥128 native passthrough) make programmatic dispatch reliable.

## Architecture summary

```text
cargo.ps1 -> cargo-route.ps1 -> Invoke-CargoRoute
                                      |
                   +------------------+------------------+
                   |                  |                  |
          Invoke-CargoWrapper   Invoke-CargoWsl    Invoke-CargoDocker
          (Windows / MSVC)      (WSL / bash -lc)   (Docker container)
                                                        |
                                                Invoke-CargoMacos
                                                (Docker + zigbuild)
```

`Invoke-CargoRoute` classifies `--target` triples and dispatches. All four backend commands parse CLI-style flags in a manual `for` loop (not `param()` binding), allowing wrapper flags to mix freely with passthrough cargo arguments. Module layout, design decisions, and the list of public/private functions are in [`CLAUDE.md`](CLAUDE.md#architecture).

`cargo-macos build` targets Intel by default. Select `cargo-macos --arm64 build` on
a Mac to build for Apple Silicon. The [macOS helper](Public/Invoke-CargoMacos.ps1)
and [route selector](Public/Invoke-CargoRoute.ps1) reject Apple Silicon build
requests on non-Mac hosts before starting the backend. A default ARM target
does not reroute version queries or project creation. [Target tests](Tests/MacosTarget.Tests.ps1)
exercise both host choices without starting Docker.

## Contributing

```powershell
PS C:\> Import-Module CargoTools -Force
PS C:\> Invoke-Pester -Path .\Tests\ -Output Detailed       # ~350 tests, ~2 minutes, 5 expected skips
PS C:\> .\tools\Generate-Help.ps1                           # regenerate platyPS docs
```

Version bumps are coordinated in three places: `CargoTools.psd1` (`ModuleVersion`), `CHANGELOG.md` (new section), and `tools/Install-Wrappers.ps1` (banner). Wrapper-only changes bump the wrapper version emitted by `--wrapper-version`.

## License

License placeholder — see `LICENSE` once published.
