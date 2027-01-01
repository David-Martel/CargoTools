# Changelog

## Unreleased
- **Fix: the format and licence checks of a build look at the manifest that it names.** `cargo build --manifest-path
  crates/Cargo.toml` from the root of a repository passed check and clippy, and then failed, because `cargo fmt` looked for a
  `Cargo.toml` in the folder of the call. The same counts for `cargo deny` and for the format step of `--fix`.
- **Changed: `cargo build` only builds where a workflow checks each pull request.** It also ran check, clippy, fmt and all
  tests, which took 3.5 to 6 times the processor time of the build. Now a plain build leaves them out when an active GitHub
  workflow of the repository runs clippy and the tests on every pull request. In doubt they run, and they always run with
  `--gates` and in a release build. `gates = true` or `false` in the `Cargo.toml` decides before that look. Every build says in
  one line whether they ran and why; `--llm-output` has it in `checked`, `tested`, `gate_reason` and `gate_files`.
  `CARGOTOOLS_ENFORCE_QUALITY=1` brings the old default back. `check`, `clippy`, `test` and `bench` are as they were
  ([guide](docs/wrappers.md#when-the-gates-run)).
- **Fix: `cargo b` is the same command as `cargo build`.** It never ran the gates.
- **Fix: a short toolchain name no longer changes the linker.** With `RUSTUP_TOOLCHAIN=1.101.0` or `stable` the wrapper did not
  find that toolchain's `rust-lld` and took an installed LLVM instead. The linker is part of the cache key, so such a build
  shared no crate with other hosts.
- **Changed: a session loads the Visual Studio environment from a file.** The Visual Studio script takes about 5 s, and every
  new session ran it. What it changes is kept now, until an installation of Visual Studio or a Windows SDK changes
  ([guide](docs/wrappers.md#the-kept-visual-studio-environment)).
- **Fix: the Linux wrapper passes on every variable.** It ran under dash, which drops names with a hyphen, so a test that uses
  `env!("CARGO_BIN_EXE_my-tool")` did not compile.
- **New: the shared store as the default on Linux hosts** (`linux/install.sh`). A user service runs the sccache server with disk,
  Redis and S3, and `~/.cargo/config.toml` names a wrapper that compiles without the cache when that fails. Half of the
  processors are used as jobs, below other work. `--uninstall` removes exactly what it added
  ([guide](docs/remote-sccache.md#linux-hosts)).
- **Changed: builds leave the processor to the host's other work.** The wrapper starts cargo, and the sccache server that
  starts the compilers, at BelowNormal priority. A server that already runs at normal priority on the build's port is lowered
  too. `cargo run` and `cargo bench` keep the caller's priority. `CARGOTOOLS_BUILD_PRIORITY=Normal` turns it off, `Idle` goes
  lower ([guide](docs/wrappers.md#build-priority)). A host that is set up anew builds with at most half of its processors.
- **Fix: a host that has an old hand-written cargo config shares compiled crates with the others.** `Initialize-RustDefaults`
  now also removes the exact old `[profile.dev]`, `[profile.test]` and the rustflag `/DEBUG:FULL`, and saves them. Each one alone
  gave every crate a cache key that no other host has: 0 of 6 crates from the store with it, 6 of 6 without
  ([measured](docs/remote-sccache.md#what-still-split-the-keys-measured-2026-12-31)).
- **Fix: a direct `cargo` call gets the same cache key on every host.** The managed `[env]` gives rustc one value for
  CargoTools' own `CARGO_*` switches, whatever the host has set. The local cache starts cold once.
- **New: `Test-CargoRemoteReadiness` names `[profile.*]`, `rustflags` and `CARGO_USE_LLD=0`** as reasons why a host shares nothing.
- **New: `tools/Measure-SharedCache.ps1`** measures what wrapper builds get from the compiler cache in a second folder and
  on a second host: hits of the disk and of the store, misses, crates that cargo compiled again, and the linker. It uses a
  server, a disk cache and a store prefix of its own and leaves the host as it was
  ([guide](docs/remote-sccache.md#measure-what-two-hosts-share)). It also reports the processor seconds of each build,
  which say what a hit saves also on a busy host.
- **Changed: one linker name on every Windows host.** The managed cargo config and the wrapper now name `rust-lld`, the
  linker of the Rust toolchain itself, instead of `lld-link` or a full path. The linker is part of sccache's key, so
  hosts with different names never shared a compiled crate. `Initialize-RustDefaults` replaces a linker that an earlier
  version wrote and keeps any other.
- **Fix: a project's own linker is used.** The wrapper set `CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_LINKER` on every build,
  which outranks the `linker` in the project's `.cargo/config.toml`. Now it leaves that project alone unless the caller
  passes `--use-lld` or `--no-lld`. It also gives the variable back after each build, so that the choice of one
  build does not reach the next project in the same session.
- **Changed: the remote sccache level works with a store that asks for no login.** A host config without `passwordFile`
  used to turn the level off. Now it means an open store: the generated sccache config names neither a user nor a
  password. A password file that is named but missing, empty or unreadable still turns the level off, with a warning.
- **Fix: AutoCopy stages the outputs of this workspace and nothing from other projects.** `Copy-ProfileDirectory`
  took every top-level `.exe`/`.dll`/`.pdb`/`.lib`/`.rlib` of the shared `CARGO_TARGET_DIR` profile folder, so one
  build left hundreds of files (about 7 GB in one project) that belong to other projects in `.\target\<profile>`.
  Now the set is what a private target directory would hold: every target of every member of the workspace that
  `cargo metadata --no-deps` reports for the manifest the build used (`--manifest-path` / `-m`, else the checkout's;
  nothing after a bare `--` is read), stale sibling outputs included. Files are matched by whole name per crate type:
  an executable keeps its exact name, only `.pdb` and library files use the underscore crate name, an rlib-only library
  takes no `.dll`/`.lib`, and `examples\` is matched against example targets only. Metadata keys that differ only in case
  are read. When metadata is unavailable the names come from the manifest, which copies fewer files, never more; with no
  name nothing is copied and a warning says so. Any staging problem is a warning, never a failed build, even under
  `$WarningPreference = 'Stop'`. Runtime files that no target produces are left behind unless the new
  `CARGO_AUTO_COPY_EXTRA` (wildcard file names, `;` or `,` separated; an invalid one is skipped) names them; it is hidden
  from cargo like the other private `CARGO_*` switches. Also: `--profile dev` maps to the `debug` folder, `.a` files are
  staged for staticlibs, `cargo install` is not staged, and `cargo run` program arguments no longer change the profile
  or target. `Copy-ProfileDirectory` now requires `-OutputNames`. `Tests/CONTRACT_TEST_REVIEW.csv` binds
  `Private/BuildOutput.ps1`, so its recorded hash is stale until that manual review is repeated.- **Fix: CargoTools manages the sccache server that cargo actually compiles through (#51).** cargo applies an
  `[env]` entry with `force = true` over the process environment. On gen7, `$CARGO_HOME/config.toml` forced
  `SCCACHE_SERVER_PORT=4810` while `resolved-port.txt` said 4293, so a session without the user variable checked,
  restarted and stamped the server on 4293 while every compile went to 4810. `Initialize-CargoEnv` and
  `Get-SccacheRemoteStatus` now use a port forced by `$CARGO_HOME/config` or `config.toml` (inline or table form,
  `config` first as cargo does), and warn when an explicit `SCCACHE_SERVER_PORT` disagrees. The forced port is not
  written to the shared state file. `Tests/SccacheCacheKey.Tests.ps1`: five cases that failed before, with a
  non-forced key as positive control.
- **Changed: a wrapped build no longer restarts the shared sccache server on its own (#49).** When the running
  server did not match the remote-cache config, `Start-SccacheServer` stopped and restarted it under the startup
  lock. sccache cannot report compiles in flight, so on gen9 (2026-12-15) the first build after a module update
  restarted the shared server under other builds, and a session still holding the old module could flip it
  back. Now the default is to warn with the port and the command (`Start-SccacheServer -Force`) and keep the
  running server. `CARGOTOOLS_SCCACHE_REMOTE_RESTART=idle` restores an automatic restart, but only when no
  `rustc`/`cargo`/`clippy-driver`/`rustdoc` process runs and the server's compile-request total holds still for
  2 s; `0` still turns the check off. A rollback with `"enabled": false` also leaves the restart to the explicit
  command. `Tests/SccacheRemote.Tests.ps1`: the default, the explicit restart, and three idle-mode deferrals, each
  against the idle-host restart as positive control; the existing restart-mechanics tests run in `idle` mode.
- **Removed: `Private/Environment-dtm-p1gen7.ps1` (#48).** It never ran. The module dot-sources every `Private`
  file on every host in name order, and `Environment.ps1` loads after it and replaced all 22 of its functions,
  each one an older, diverged copy. The `.gitignore` note that kept per-host copies "to reproduce a machine's build
  issues" is replaced: host-specific behaviour goes in the one file behind a host check. The PSScriptAnalyzer step
  no longer filters the file out, and `Tests/ModuleStructure.Tests.ps1` now scans every source file with no
  exclusion.
- **New: `Test-BuildEnvironment` reports another CargoTools that could win on PSModulePath.** PowerShell searches
  `[MyDocuments]\PowerShell\Modules` before `$env:LOCALAPPDATA\PowerShell\Modules`, and Documents is a OneDrive
  folder on the fleet's Windows hosts, so a CargoTools folder there (inert without a manifest, a silent
  replacement once a sync restores one) goes unnoticed. The new `ModuleResolution` line and the `Shadowed`,
  `SyncedCopy` and `LoadedSynced` entries under Issues name both folders. A junction to the loaded copy counts as
  that copy. Nothing is deleted. The README and troubleshooting guide now say to clone into
  `$env:LOCALAPPDATA\PowerShell\Modules`, and the wrappers look there before Documents.
  `Tests/ModuleResolution.Tests.ps1`: 14 tests on a fake PSModulePath, each finding with a positive control.
  `Tests/ModuleStructure.Tests.ps1` fails when two module source files define the same function: the module
  dot-sources them in name order, so the later one silently wins (a helper here first replaced the disk guard's
  `Test-CargoToolsPathUnder`).
- **Fix: a build that cannot see the host's remote-sccache config no longer switches the fleet store off.** The
  host config was read from `$HOME`, but the generated config and stamps live in the shared
  `%LOCALAPPDATA%\CargoTools`. Agent sessions redirect `HOME` and `USERPROFILE`, so their builds found no config and
  rolled the shared generated config back to disk-only. On gen9 (2026-12-15) the store sat unused while it was
  reachable. The default config path and `~` in `passwordFile` now come from the OS profile folder
  (`Get-SccacheRemoteProfileDir`). A build that finds no host config leaves a generated config that uses the store
  as it is, with a warning, so rollback is `"enabled": false`, no longer deleting the file. Tests in
  `Tests/SccacheRemote.Tests.ps1` ("Host config location", and "leaves a shared two-level config alone...") fail
  on the previous source; docs/remote-sccache.md ("Host config", "Rollback") updated.
- **Fix: the disk guard's write probe no longer leaves a file behind when its delete fails.** The probe file written by `Test-CargoToolsDirectoryWritable` is now removed by `Remove-CargoToolsProbeFile`, which retries briefly (a virus scanner or indexer can hold a freshly written file) and reports every failed attempt in the verbose stream. A probe that still cannot be deleted makes the candidate unusable and the verbose message names the leftover file. Tests in `Tests/DiskSpaceGuard.Tests.ps1` hold a file open to prove both the retry and the give-up path.
- **Tests: environment cleanup no longer leaves empty variables, and a suite-wide guard keeps it that way.** On
  PowerShell 7.5+, `[Environment]::SetEnvironmentVariable(name, $null)` leaves the variable set to an empty string.
  Ten sites in nine test files did that or restored a possibly-null saved value that way (found while reviewing the
  disk-guard PR, whose new tests broke `Invoke-CargoWrapper.ExitStatus.Tests.ps1` with `CARGO_BUILD_JOBS=""`). They
  now use `Set-TestEnvVariable` (`Tests/Support/TestEnvironment.ps1`). `SccacheCacheKey.Tests.ps1` also snapshotted
  its environment after the remote-sccache isolation had set `CARGOTOOLS_SCCACHE_REMOTE_*`, and restored them in
  `AfterAll`; the snapshot is now taken first. `Tests/ZZ.EnvironmentHygiene.Tests.ps1` runs last and fails on a raw
  `$null` call, on any variable (of any name) left empty that was not already empty before the suite ran (`Tests/AA.EnvironmentBaseline.Tests.ps1` records those), and on a variable still pointing into a test
  isolation directory, each with a positive control.
- **Feature: a free-space guard for the target drive.** On 2026-12-14 `T:` reached 0.0 GB free and every build on
  DTM-P1GEN9 died with `os error 112` or `LNK1318`. `Initialize-CargoEnv` now checks the drive that holds
  `CARGO_TARGET_DIR` before creating it: below 20 GB it warns, below 10 GB it points the process at the first
  optional overflow directory (`CARGOTOOLS_TARGET_OVERFLOW_DIRS`, default
  `%LOCALAPPDATA%\RustCache\cargo-target`) whose drive is present and has room, and when nothing can take the
  build it says so. Process scope only; only a target under the cache root or the machine's `CargoTargetDir` is
  moved (paths compared normalized); an overflow must be on a different volume (measured with
  `GetDiskFreeSpaceEx`, junctions and mount points followed); an absent overflow drive is skipped. A reroute is
  re-decided on every call and returns to the original target when it has room. Unmeasurable targets warn.
  Local target mode, `CARGO_HOME` and `SCCACHE_DIR` are not guarded. `CARGOTOOLS_DISK_GUARD_TRIM=1` (opt-in) first removes incremental session dirs idle
  for two days. Off with `CARGOTOOLS_DISK_GUARD=0`. See `docs/disk-space-guard.md`; tests in
  `Tests/DiskSpaceGuard.Tests.ps1`.
  While rerouted, the process returns to the original only at or above the warning level and otherwise stays on the
  overflow while it has the minimum free (no flapping around the minimum, no return to an unplugged or nearly full
  drive). A relative target is resolved against PowerShell's current location. The free-space probes load from their
  own cached assembly checked by type name, so a long-lived session holding an older helper library still gets them.
  An overflow candidate must also be writable (folder created, probe file written and deleted), or the next one is tried.
- **Perf: `Initialize-RustDefaults -Scope Cargo` removes the legacy dev-profile dependency overrides.**
  `[profile.dev.package."*"] opt-level = 2, debug = false` and `opt-level = 3` for syn, quote and proc-macro2
  are removed only when a section holds exactly those values and types, matched case-sensitively, so a custom
  `[profile.Dev.package."*"]` is kept. CargoTools never wrote them, but
  merge-not-overwrite kept them. They compile every proc-macro optimised, and sccache cannot cache proc-macros.
  On dtm-carbon-two, the block alone made cold builds about 3 times slower (123 to 145 s against 42 to 43 s)
  and warm sccache rebuilds 3.2 times slower (57.4 s against 17.7 s). The removed sections are saved once to
  `config.toml.legacy-dev-profile.toml` (an existing copy is never overwritten); `-KeepLegacyDevProfile` keeps
  them. See "Legacy dev-profile overrides" in `docs/remote-sccache.md`. `Tests/ConfigFiles.Tests.ps1`: 9 new
  tests. The customised-section test is the positive control that fails when the exact-match guard is removed.
  The `Dev`-profile and existing-restore-file tests fail on the first review head (0322461). `Write-ConfigFile`
  now stops (instead of promoting a stale temp file) when the temp write fails, and a failed restore-file write
  stops `Initialize-RustDefaults` before `config.toml` is touched; that test fails on ae7e01f.
- **Fix: a comment after a quoted TOML value is no longer folded into the value.** `ConvertFrom-TomlValue`
  matched `^".*"` and so read `split-debuginfo = "packed"  # Better for Windows` as the bare text
  `"packed"  # Better for Windows`. `Initialize-RustDefaults` then wrote it back as the escaped string
  `"\"packed\"  # Better for Windows"`, which is what dtm-p1gen7's managed `config.toml` holds today (the same
  happened to `lto = "thin"  # ...` in `[profile.release-dev]`). The parser now finds the closing quote
  (honouring backslash escapes) and allows only whitespace and a comment after it. The next
  `Initialize-RustDefaults` run repairs an already-mangled file, but only for `split-debuginfo` and `lto` in a
  `[profile.<name>]` section, and only when the stored text is one of those keys' valid words in quotes
  followed by a comment. Those are the only mangled values found on the fleet. The same shape in any other key
  is real data and is kept, for example `[env] BUILD_LABEL = "\"release\" #42"`. `Tests/ConfigFiles.Tests.ps1`:
  new tests for the comment handling, the scoped repair, the `[env]` counterexample (which the first version of
  this fix changed to `release`) and positive controls.
- **Feature: optional fleet sccache store behind the local disk cache.** A host config
  (`~/.config/cargotools/sccache-remote.json`, shape in `Config/sccache-remote.example.json`) makes
  `Initialize-CargoEnv` probe the store, write an owner-only sccache config (disk, then Redis; disk only when the
  store does not answer) and point `SCCACHE_CONF` at it. `Start-SccacheServer` restarts the shared server under
  the startup lock when its cache levels no longer match. The probe has a 20 s verdict cache, and a store that
  answered before is dropped only after two misses in a row. `SCCACHE_BASEDIRS` (CARGO_HOME and the checkout
  root) and `SCCACHE_BASEDIRS_VERBATIM_ENV_DEPS` let checkouts at different paths share keys. Hosts share
  only when their rustc flags match, and today's managed configs and linker settings do not (measured; see
  the docs). `SCCACHE_IGNORE_SERVER_IO_ERROR=1` joins
  the managed cargo `[env]`. New command `Get-SccacheRemoteStatus`. Hosts without a config are unchanged.
  The store installer and its bind watchdog are in `tools/`. Measured: with no probe, a black-holed store
  failed the build, and a 2 s IO timeout took a 12 s cold build to 31 s. An empty local disk got 12 of 12 hits
  from the store. `Tests/SccacheRemote.Tests.ps1`: 61 tests, all failing on the previous main, plus an opt-in
  fleet-store positive control with a negative control. Files that run the real `Initialize-CargoEnv` now
  isolate the remote state (`Tests/Support/SccacheRemoteIsolation.ps1`). See `docs/remote-sccache.md`.
  The store defaults to 16 GB `maxmemory` and one snapshot every 6 hours. The installer puts `redis-server` in a
  job object (BelowNormal priority, 36 GB job-wide commit limit, re-applied by the bind watchdog after a
  restart), replaces each store folder's whole access list before writing, and reconciles an existing service.
  sccache backend environment variables turn the remote level off (sccache would merge them into the chain),
  server state is kept per port, and a server that will not start with the store is started disk-only, on a
  first start as on a restart. The job admits only SYSTEM and Administrators and the store holds a query-only
  handle to it. The folder reset skips junctions and symbolic links (`icacls /reset /T` followed them, measured).
  On Windows PowerShell 5.1 the state-file replace failed outright (`File.Replace` got `""` for its backup
  path) and would have kept a widened ACL; both are fixed. The store service depends on `Tcpip` only: with a
  `Tailscale` dependency, the 2026-12-11 Tailscale upgrade on the store host stopped the store, and the bind
  watchdog already adds the tailnet address once it exists. An existing job is used only when its access list
  admits nobody the expected one does not and its owner is one of the expected accounts, access denied on a job
  is an error instead of "no job", the folder reset makes Administrators the owner of every item below, and
  `-Uninstall` takes `-Port`.
  `Tests/SccacheRemoteStore.Tests.ps1`: 33 tests for the store helpers and the installer's service definition,
  including a job-object allocation that fails over its limit while an unbounded control succeeds; the job
  tests also pass unelevated, except the existing-owner test, which needs an elevated token and skips.
- **Perf: the C# helper assembly is cached on disk instead of compiled on every import.** `Private/Common.ps1`
  compiled `ShellEscape`, `ProcessMutex` and `FileCopy` with `Add-Type` in each new process, about 0.9 s of a
  2.0 s import, and the cargo wrappers import the module for every command. The first import now compiles once
  into `%LOCALAPPDATA%\CargoTools\native` (keyed by a hash of the source and the PowerShell edition) and later
  imports load the bytes. A missing, unwritable or damaged cache falls back to the old in-memory compile.
  Interleaved measurement on a loaded host: import CPU 2078 to 1531 ms in PowerShell 7, wall p50 3335 to 2221 ms
  (PowerShell 5.1: 2959 to 2217 ms). `Tests/NativeHelperCache.Tests.ps1` covers cold, warm, damaged, unwritable and
  cross-edition caches, with the cold import as the positive control. See `docs/native-helper-cache.md`.
- **Fix: a second checkout of the same source now hits the first checkout's sccache entries.** sccache
  hashes every `CARGO_*` variable that rustc inherits. The wrapper exported a per-checkout
  `CARGO_TARGET_DIR` and left its own switches (`CARGO_USE_LLD`, `CARGO_PREFLIGHT_*`,
  `CARGO_AUTO_COPY`, ...) in cargo's environment, so each checkout got a private cache. `Invoke-RustupCargo`
  now passes the target directory with `Add-CargoTargetDirArg` (before a bare `--`, never when the caller
  already passed `--target-dir`, and only to subcommands that take it) and hides the private switches
  for the call, restoring both afterwards. Measured on a private sccache server: 0 of 57 units hit on a
  second checkout before, 51 of 57 after. `Tests/SccacheCacheKey.Tests.ps1` covers the argument
  rewrite, the hide-and-restore (including when cargo throws) and a guard that fails when the module
  starts reading a new `CARGO_*` variable the pattern does not cover.
- **Fix: `CARGO_BUILD_RUSTC_WRAPPER` uses the same sccache spelling as `RUSTC_WRAPPER`.** cargo reads
  both, and sccache hashes the wrapper as written, so the same `sccache.exe` given as a full path in one
  shell and as `sccache` in another made a second, disjoint cache (0 of 57 hits on an identical repeat).
  `Initialize-CargoEnv` now rewrites a full-path sccache value to `sccache` when sccache is in use; a
  different wrapper is left alone. Covered in `Tests/SccacheCacheKey.Tests.ps1`.
- **Fix: an explicit `SCCACHE_SERVER_PORT` is kept.** `Initialize-CargoEnv` ran every port through
  `Resolve-FreeSccachePort` with the machine cache root, so a private port with no server on it yet was
  replaced by the port in `resolved-port.txt`, and a free private port was written into that file. A
  session that meant to use a private sccache server was silently on the machine-wide one, and a later
  `sccache --stop-server` stopped it (port 4810). `Set-SccacheServerPortEnv` now checks an explicit port
  without any shared state, keeps it, and warns if it is not usable (the build then runs without
  sccache). An unset port, and a port CargoTools chose on an earlier call, still converge on the shared
  server. Both `Environment.ps1` and `Environment-dtm-p1gen7.ps1` use it.
- **Fix: an explicit `--target-dir` is respected by AutoCopy and by the post-build nextest run.**
  `Copy-BuildOutputToLocal` copied the shared target into `.\target\<profile>` even when the caller had
  built into its own `--target-dir`, and an instrumented `sort.exe` overwrote the shared copy that way. It
  now returns without copying when the arguments carry `--target-dir` (either spelling). The nextest run
  that follows a build rebuilt its arguments from a fixed list of scope flags and dropped
  `--target-dir`, so it compiled the tests into the default target; the flag is now forwarded. Covered
  in `Tests/BuildOutput.Tests.ps1` and the wrapper contract tests.
- **Fix: `Add-RustFlags` no longer appends a flag twice or drops the second flag.** `RUSTFLAGS` is part
  of every sccache key. The helper appended unconditionally, so repeated calls in one session grew the
  string and every length was a new key. It also took a single parameter, so
  `Add-RustFlags '-C lto=thin' '-C codegen-units=1'` (`--release-optimized`) silently dropped
  `codegen-units=1`. It now accepts several flags and adds each only if that word sequence is not
  already present. Covered in `Tests/SccacheCacheKey.Tests.ps1`.
- **New: `tools/Test-CargoToolsInstall.ps1` checks a host's install.** In fresh `pwsh -NoProfile`,
  `pwsh` and Windows PowerShell 5.1 sessions (and over ssh with `-SshTarget`) it requires exactly
  one CargoTools on PSModulePath, no other copy in a per-user module folder (`<Documents>\PowerShell`
  or `<Documents>\WindowsPowerShell`, where a OneDrive-synced clone from another host would land), a
  git checkout with no tracked changes at a freshly fetched `origin/main` (a failed fetch fails), an
  import of that copy at its manifest version and, with `-BuildEnvironment`, a working
  `Test-BuildEnvironment -Detailed`. It exits 1 on any failure. Paths are compared after following junctions and
  symbolic links, so a junction to the checkout (dtm-work's route for Windows PowerShell 5.1) is not
  a second copy. Why: dtm-p1gen7 loaded a hand-copied, locally patched 0.9.0 long after
  main reached 0.9.2, and nothing reported it. `Tests/InstallCheck.Tests.ps1` proves each failure
  is reported and that a clean checkout passes.

## 0.9.2
- **Fix: `cargo --version` now reaches cargo.** `--version` was claimed as a wrapper flag, so
  `cargo --version` printed the wrapper banner while `cargo -V` printed cargo's version. It is the
  wrapped tool's own flag (cargo, maturin, rust-analyzer), so the wrappers now forward it. The
  wrapper banner moves to `--wrapper-version` (wrapper, module, cargo and rustc versions). Updated
  `--help`, `docs/wrappers.md`, `docs/troubleshooting.md` and `README.md`. **Behaviour change:**
  scripts that read the wrapper version from `--version` must use `--wrapper-version`.
- **Fix: a negative sccache probe no longer stalls a cold start.** The loopback connect fallback
  added in 0.9.1 waited 1000 ms on a refused port (1016 ms measured), once per probe. It now waits
  250 ms; a live loopback accept takes well under a millisecond. Covered by a bound of 600 ms in
  `Tests/SccacheLifecycle.Tests.ps1`.
- **Removed `CargoTools-dtm-p1gen7.psd1`.** Nothing loads it (no code or doc references
  it; `Import-Module CargoTools` resolves `CargoTools.psd1`), and it had drifted: it lacked the
  exports and files added since, so it could not stand in for the real manifest. The tracked
  `Private/Environment-dtm-p1gen7.ps1` variant stays. Stale 0.9.0 mentions in the docs are updated.
- **Test fix: `Initialize-RustDefaults` merge and `-Force` tests no longer depend on the host.** They
  planted `jobs = 16` and expected the code's default of 4, which is also what a 16-job host
  produces, so the `-Force` test failed there and the merge test could not detect an overwrite.
  They now plant `jobs = 977` (never a default) and derive the expected default from the same
  machine-config source the code uses. Mutation check: with `-Force` ignored the test fails.

## 0.9.0
- **Wrapper rewrite**: Replaced 9 ad-hoc wrapper shims with smart, self-healing scripts backed by a shared `wrappers/_WrapperHelpers.psm1` module. Each wrapper is now ≤60 lines of entry-point code.
- **Standardized wrapper flags**: All wrappers now support `--help`, `-h`, `-?`, `/?`, `--version`, `--doctor`, `--diagnose`, `--llm`/`--json-output`, `--list-wrappers`, and `--no-wrapper`. Flags are stripped before forwarding to cargo.
- **LLM JSON envelope**: `--llm` flag emits structured JSON events to stderr (`phase=start/diagnostic/action/end`) with `wrapper`, `wrapper_version`, `timestamp`, `exit_code`, `duration_ms`, and `actions_taken`.
- **Self-healing recovery**: Six failure modes handled with structured codes — `MODULE_NOT_FOUND`, `ONEDRIVE_LOCK` (retry 3x with 200ms backoff), `SCCACHE_DEAD`, `RUSTUP_NOT_FOUND`, `PATH_SHADOWED`, `STALE_MUTEX`.
- **Standardized exit codes**: 0=success, 1=wrapper internal error, 2=module not found, 3=required tool missing (rustup/cargo/maturin/rust-analyzer), 4=config error (--doctor red), ≥128 passed through from cargo.
- **`--doctor` and `--diagnose`**: On-demand environment diagnostic that checks module loadability, PSModulePath, wrapper deployment, PATH, rustup, sccache, lld-link, and OneDrive .psd1 lock risk.
- **Install-Wrappers.ps1 v0.9.0**: Deploys `_WrapperHelpers.psm1` alongside .ps1 wrappers to both `~/.local/bin` and `~/bin`. Added post-deploy verification step that imports the helper and asserts version matches manifest.
- **Pester test suite**: New `Tests/Wrappers.Tests.ps1` covering flag parsing, LlmEvent JSON shape, MODULE_NOT_FOUND recovery, argument pass-through fidelity, per-wrapper --help/--version/--list-wrappers, and --doctor JSON schema.

## 0.9.1
- **Fix: cargo's `-V` and `-vV` no longer collide with the wrapper's `-v`/`-vv`.** PowerShell
  `switch` and `-contains` ignore case, so `cargo -V` was swallowed as verbose mode (cargo then
  printed its help) and `cargo -vV` switched on debug output. `Initialize-CargoVerbosity` and
  `Get-VerbosityArgs` now match case-sensitively, as do the rust-analyzer standalone check and
  the `cargo run` separator logic. Covered by new cases in `Tests/Invoke-CargoWrapper.Tests.ps1`
  and `Tests/Invoke-CargoWrapper.Contract.Tests.ps1` (`-V`, `-vV`, `-p x`, `-- --flag` reach
  cargo unchanged; the wrapper's own `-v`, `-vv`, `--verbose`, `-q` are still consumed).
- **Fix: sccache servers that were healthy were treated as absent, so builds ran uncached.**
  On Windows build 26300 `GetActiveTcpListeners()` omits live loopback listeners, even one the
  same process just bound. `Test-SccacheEndpointListening` trusted it alone, so every wrapped
  run chose another port, started a second server, then reported "listener disappeared" and
  built without a cache. It now falls back to a closed-at-once loopback connect, which sends no
  protocol bytes. `Resolve-FreeSccachePort` also prefers a healthy server on the configured
  port over a stale `resolved-port.txt`, and rewrites the state file to match. Covered by
  `Tests/SccacheLifecycle.Tests.ps1` (the previously failing "exact live listener" test plus
  closed-port control) and `Tests/Reconciliation.Tests.ps1`.

### Also in this release (previously Unreleased)
- **DTM-P1GEN9 Dev Drive profile and cache-drive fallback** (rebuilt from the unique parts
  of PR #15 on top of current main; the NUC entry there is superseded by #16 and was not
  carried over).
  - `Config/machines-cargo.json` registers DTM-P1GEN9 with its `T:\RustCache` Dev Drive
    layout, so a fresh deploy keeps the profile instead of re-deriving it.
  - Default cache-drive selection only accepts a ready, local, fixed drive
    (`Test-CargoToolsLocalCacheDrive`). Mapped rclone/FUSE drives report `Fixed`, so the
    drive type alone is not enough.
  - At import, `CARGO_HOME`, `RUSTUP_HOME` and `SCCACHE_DIR` that point into a
    `<drive>:\RustCache` folder on a drive that is not mounted move, for the process only,
    to the persisted user value if usable, otherwise `~\.cargo`, `~\.rustup` or
    `%LOCALAPPDATA%\RustCache\sccache`. Paths outside the RustCache layout, UNC paths and
    present drives are never touched. The user and machine scopes are never written.
  - `Get-MachineConfig` keeps the usable local default for any registry path in the
    RustCache layout whose drive is not mounted, so a registered Dev Drive profile cannot
    point `Initialize-CargoEnv` at an absent `T:\`.
  Covered by `Tests/CacheDriveFallback.Tests.ps1`.
- **Fix: `Invoke-CargoWrapper` now fails `$?` when cargo fails.** The exit code used to
  reach callers only through the output stream and `$LASTEXITCODE`, so
  `pwsh -c "Import-Module CargoTools; Invoke-CargoWrapper test"` exited 0 even with
  failing tests or a failed build, and the documented build gate could not fail. A
  non-zero result now also writes a non-terminating `CargoToolsNonZeroExit` error:
  `$?` is false, `&&` short-circuits and `-Command` exits 1 (use
  `; exit $LASTEXITCODE` for the exact code). Callers running under
  `$ErrorActionPreference = 'Stop'` (the wrapper scripts, Pester) still receive the
  returned code instead of an exception. Plain `;` chains remain independent in
  PowerShell: chain gates with `&&`. Covered by
  `Tests/Invoke-CargoWrapper.ExitStatus.Tests.ps1`. Documents that `-p` is ambiguous
  in PowerShell (`--package` works).
- **Queued top-level builds**: Added `Private/BuildQueue.ps1` and public
  `Get-CargoQueueStatus` to serialize top-level Cargo invocations through a
  shared queue. Wrapper status output now reports when a build is queued and
  how deep the queue is, reducing the appearance of random failures during
  concurrent multi-project builds.
- **Shared cache, local outputs**: `Initialize-CargoEnv` now keeps
  `CARGO_HOME`, `RUSTUP_HOME`, and `SCCACHE_DIR` under the shared machine cache
  root while leaving `CARGO_TARGET_DIR` unset by default so project builds use
  normal local `target/` directories unless shared mode is explicitly requested.
- **Machine tuning defaults**: Added machine-config defaults for
  `MaxConcurrentBuilds`, queue polling, stale-ticket cleanup,
  `SCCACHE_CACHE_SIZE`, and `SCCACHE_IDLE_TIMEOUT` so CargoTools can act as a
  single policy point for aggressive sccache reuse.
- **Build output resolution**: Build output copy logic now resolves profile and
  target-triple paths from the current project root and effective Cargo args,
  which preserves normal Cargo layout for debug, release, and cross-target
  builds.

## 0.8.0
- **TOML config infrastructure**: New `Private/ConfigFiles.ps1` with TOML read/write/merge
  primitives (`Read-TomlSections`, `ConvertTo-TomlString`, `Merge-TomlConfig`, `Write-ConfigFile`).
  Merge-not-overwrite strategy preserves user customizations; `.bak` backups on every write.
- **Initialize-RustDefaults**: New public function to generate/update global config files
  (`~/.cargo/config.toml`, `~/rustfmt.toml`, `~/.clippy.toml`). Supports `-Scope`, `-Force`,
  `-PassThru`, and `-WhatIf`. Adds sparse registry, lld-link linker, sccache wrapper, and
  formatting defaults.
- **LLM JSON message format**: When `--llm-output` or `CARGO_VERBOSITY=llm` is active,
  auto-injects `--message-format=json` into build/check/clippy/test/bench commands. New
  `ConvertFrom-CargoJson` parses cargo JSON diagnostics into structured output. New
  `Format-LlmBuildSummary` emits single-line JSON status after builds.
- **Quick-check fast path**: Added `--quick-check` flag and `CARGO_QUICK_CHECK=1` env var to
  rewrite `build` to `check` for fast validation without producing binaries.
- **Preflight cargo-deny**: Added `deny` as a preflight mode (`--preflight-mode deny`) for
  dependency license/advisory auditing. Gracefully skips when `cargo-deny` is not installed.
  Integrated into `all` mode.
- **rust-analyzer memory watchdog**: Added `--memory-limit <MB>` flag and `RA_MEMORY_LIMIT_MB`
  env var. Background job polls every 60s and kills rust-analyzer if memory exceeds the limit.
- **rust-analyzer proc-macro toggle**: Added `--no-proc-macros` flag to set
  `RA_PROC_MACRO_WORKERS=0`, saving ~500MB on large projects.
- **rust-analyzer config generation**: Added `--generate-config` flag to create/merge
  `rust-analyzer.toml` in the current directory with optimal defaults (clippy check, proc-macro
  enabled, cache priming threads).
- **Test-BuildEnvironment enhancements**: Now checks for `~/.cargo/config.toml` (sparse registry)
  and `~/rustfmt.toml` presence. Suggests `Initialize-RustDefaults` when configs are missing.

## 0.7.0
- **Bundled rust-lld support**: Auto-detects `rust-lld.exe` bundled in the active Rust toolchain
  as a fallback when external `lld-link.exe` is not installed. Sets `-C linker-flavor=lld-link`
  RUSTFLAG automatically. No external LLVM install required for fast linking.
- **sccache auto-retry**: When a build fails and sccache is detected as dead (common with
  concurrent LLM agents), automatically restarts sccache and retries the build once before
  reporting failure.
- **CARGO_INCREMENTAL conflict detection**: Warns and resets `CARGO_INCREMENTAL=1` to `0` when
  `RUSTC_WRAPPER=sccache` is active, preventing silently destroyed cache hit rates (sccache#236).
- **Build timings**: Added `--timings` flag and `CARGO_TIMINGS=1` env var to append `--timings`
  to cargo build commands, generating HTML timing reports.
- **Release-optimized builds**: Added `--release-optimized` flag and `CARGO_RELEASE_LTO=1` env
  var to enable thin LTO (`-C lto=thin -C codegen-units=1`) for release builds, producing
  4-20% faster binaries at the cost of longer compile times.
- **Test-BuildEnvironment**: New public diagnostic function that checks Dev Drive (ReFS),
  Windows Defender exclusions, linker availability, sccache health, PATH conflicts, and
  reports optimization opportunities.

## 0.6.0
- **Smart defaults**: `CARGO_USE_LLD` auto-enables when `lld-link.exe` is detected at
  `C:\Program Files\LLVM\bin\lld-link.exe` or via `CARGO_LLD_PATH`. No longer defaults to `'0'`.
- **Smart defaults**: `CARGO_USE_NEXTEST` auto-enables when `cargo-nextest` is found on PATH.
- **Smart defaults**: `CMAKE_GENERATOR` auto-sets to `Ninja` when `ninja` is installed.
- **Smart defaults**: `MAKEFLAGS` and `CMAKE_BUILD_PARALLEL_LEVEL` auto-set to optimal job count
  for native C/C++ dependency builds.
- **PATH sanitization**: Added `Get-SanitizedPath` function that strips Strawberry Perl
  (`C:\Strawberry\c\bin`, `C:\Strawberry\perl\bin`) and Git mingw64 (`\Git\mingw64\bin`,
  `\Git\usr\bin`) from PATH during builds to prevent shadowing MSVC `cl.exe`/`link.exe`.
- **MSVC resolution**: Added `Get-MsvcClExePath` function that resolves the absolute path to
  MSVC `cl.exe`. `CC`/`CXX` env vars now set to absolute paths instead of bare `cl.exe`.
- **Enhanced auto-copy**: Replaced per-package-name pattern matching with full profile directory
  copy. Now copies all `.exe`, `.dll`, `.pdb`, `.lib`, `.rlib`, `.so`, `.dylib`, `.wasm` files
  from the shared profile directory, regardless of package name.
- **Enhanced auto-copy**: Added `Copy-SingleFile` helper with C# `FileCopy` accelerator support.
- **Enhanced auto-copy**: Added `Copy-ProfileDirectory` helper with extension-based filtering,
  newer-only logic, and optional examples/ subdirectory copy.
- **Enhanced auto-copy**: Support `CARGO_AUTO_COPY_EXAMPLES=1` to include examples/ in auto-copy.
- **Install script**: Added `tools/Install-Wrappers.ps1` to deploy wrapper scripts to
  `~/.local/bin/` and `~/bin/` with `.cmd` shim generation and PATH validation.
- **Wrapper sources**: Added `wrappers/` directory containing canonical wrapper script sources.
- Added `Tests/BuildOutput.Tests.ps1` with comprehensive tests for build output copy functions.

## 0.5.0
- **BREAKING**: Removed unconditional TRACE hex dump from Invoke-CargoWrapper. Build output is
  now clean by default. Use `-vv` or `CARGO_VERBOSITY=3` to see argument debug output.
- Fixed `Convert-ArgsToShell` shell escaping: switched from blacklist to whitelist regex.
  Now properly quotes `$`, backticks, `!`, `()`, `&`, `|`, `;`, `<>`, `*`, `?`, `~`, `{}`.
- Fixed WSL argument joining in `Invoke-CargoWsl`: uses `Convert-ArgsToShell` instead of
  bare space-join, preventing argument corruption with special characters.
- Added `--raw`/`--passthrough` mode to `Invoke-CargoWrapper`: bypasses all wrapper behavior
  (no preflight, no env setup, no auto-copy). Also available via `CARGO_RAW=1` env var.
- Added `--nextest`/`--no-nextest` flags and `CARGO_USE_NEXTEST` env var: automatically
  rewrites `cargo test` to `cargo nextest run` when enabled. Graceful fallback if
  cargo-nextest is not installed.
- Added `--llm-output` flag and `CARGO_VERBOSITY=llm` mode: emits single-line JSON status
  messages for LLM agent consumption instead of decorated text.
- Aligned sccache defaults with `.cargo/config.toml`: `SCCACHE_STARTUP_TIMEOUT=30`,
  `SCCACHE_REQUEST_TIMEOUT=180`, `SCCACHE_MAX_CONNECTIONS=8`.
- Fixed `Normalize-ArgsList` type signature: changed from `[object]` to untyped parameter
  to avoid boxing issues.
- Added maturin wrapper (`~/.local/bin/maturin.ps1`) with auto venv detection, sccache
  support, and `--no-sccache` flag.
- Added comprehensive Pester test suite: Common.Tests.ps1, Invoke-CargoWrapper.Tests.ps1,
  Environment.Tests.ps1, Integration.Tests.ps1.

## 0.4.0
- Added preflight build system with configurable check/clippy/fmt modes.
- Added rust-analyzer singleton enforcement via Invoke-RustAnalyzerWrapper.
- Added LLM-friendly output helpers (Format-CargoOutput, ConvertTo-LlmContext, etc.).
- Added build output auto-copy from shared CARGO_TARGET_DIR to local ./target/.
- Added verbosity system (0-3 levels) with progress phase indicators.

## 0.3.0
- Added memory management helper functions to prevent paging file exhaustion:
  - `Initialize-CargoEnv` - Sets sccache, rust-analyzer, and cargo environment with memory-optimized defaults
  - `Start-SccacheServer` - Starts sccache with memory limit monitoring (auto-restart if >2GB)
  - `Stop-SccacheServer` - Gracefully stops sccache server
  - `Get-SccacheMemoryMB` - Returns current sccache memory usage
  - `Get-OptimalBuildJobs` - Returns 2 or 4 build jobs based on available system RAM
- Added rust-analyzer memory optimization settings (RA_LRU_CAPACITY, CHALK_SOLVER_MAX_SIZE)
- Added CARGO_BUILD_JOBS default of 4 to prevent memory exhaustion on large builds
- Added sccache process priority management (BelowNormal) to reduce system impact

## 0.2.1
- Added platyPS-generated external help and docs folder.
- Added argument validation for conflicting flags and env overrides.
- Expanded Pester coverage for invalid argument handling.
- Normalized argument list handling for single-argument invocations.

## 0.2.0
- Split monolithic module into Public/Private functions for SOLID separation.
- Added module loader with explicit exports.
- Added about_CargoTools help and module README.
- Updated wrapper scripts to import CargoTools module.
- Expanded Pester coverage for module import and help.

## 0.1.0
- Initial CargoTools module with routing and wrapper commands.
