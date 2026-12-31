# CargoTools Troubleshooting

This document is organised by error code, then by symptom. Every code corresponds to a `diagnostic` line emitted in the [`--llm` JSON envelope](wrappers.md#json-envelope---llm). Programmatic agents can match on `code` and consult the [Decision Table](#decision-table-for-llm-agents) for remediation.

## Table of Contents

- [Self-Healing Failure Codes](#self-healing-failure-codes)
  - [MODULE_NOT_FOUND](#module_not_found)
  - [ONEDRIVE_LOCK](#onedrive_lock)
  - [SCCACHE_DEAD](#sccache_dead)
  - [RUSTUP_NOT_FOUND](#rustup_not_found)
  - [PATH_SHADOWED](#path_shadowed)
  - [STALE_MUTEX](#stale_mutex)
- [Build queue tickets](#build-queue-tickets)
- [Reading --doctor Output](#reading---doctor-output)
- [Reading --llm JSON](#reading---llm-json)
- [Decision Table for LLM Agents](#decision-table-for-llm-agents)
- [Common Build Failures](#common-build-failures)
  - [Linker Errors](#linker-errors)
  - [MSVC Missing](#msvc-missing)
  - [sccache Not Caching](#sccache-not-caching)
  - [Quality Gate Surprises](#quality-gate-surprises)
- [Filing a Bug Report](#filing-a-bug-report)

## Self-Healing Failure Codes

Each section below documents one diagnostic code: what it means, when the wrapper emits it, what auto-recovery the wrapper attempts, and what manual steps remain if recovery fails.

### MODULE_NOT_FOUND

**Meaning:** The wrapper script could not locate the `CargoTools` module on `PSModulePath`.

**When emitted:** First action of every wrapper. The `_WrapperHelpers.psm1` helper probes `~/Documents/PowerShell/Modules/CargoTools`, `~/Documents/WindowsPowerShell/Modules/CargoTools`, `$env:PSModulePath` entries, and the `CARGOTOOLS_MODULE_PATH` override.

**Auto-recovery:** None. The wrapper cannot proceed.

**Exit code:** 2.

**Manual recovery:**

1. Confirm the module is installed:
   ```powershell
   PS C:\> Get-Module -ListAvailable CargoTools
   ```
2. If missing, install from gallery or clone:
   ```powershell
   PS C:\> Install-Module CargoTools -Scope CurrentUser
   ```
   or
   ```powershell
   PS C:\> git clone <repo-url> "$env:LOCALAPPDATA\PowerShell\Modules\CargoTools"
   ```
3. If installed but not found, set the override:
   ```powershell
   PS C:\> $env:CARGOTOOLS_MODULE_PATH = 'C:\path\to\CargoTools\CargoTools.psd1'
   ```
4. Re-run the wrapper with `--diagnose` to confirm the module loads.

### ONEDRIVE_LOCK

**Meaning:** The module's `.psd1` or a `Private/*.ps1` file is currently locked by OneDrive sync. A CargoTools copy under `~/Documents/PowerShell/Modules` is OneDrive-synced on most installs, which is why the maintained copy lives under `$env:LOCALAPPDATA\PowerShell\Modules` (see "Module resolution" below).

**When emitted:** During `Import-Module`, when PowerShell encounters a sharing violation reading a module file.

**Auto-recovery:** The wrapper retries `Import-Module` up to **3 times** with **200 ms** backoff. The retry budget and delay are constants in `_WrapperHelpers.psm1`.

**Exit code (after exhausted retries):** 1.

**Manual recovery:**

1. Pause OneDrive sync (system tray -> OneDrive -> Pause syncing -> 2 hours).
2. Mark the module folder as "Always keep on this device" so OneDrive doesn't free files mid-import:
   ```powershell
   PS C:\> attrib -p "$env:LOCALAPPDATA\PowerShell\Modules\CargoTools\*" /s
   ```
3. As a one-shot fix, copy the module to `$LOCALAPPDATA\PowerShell\Modules\CargoTools` and set `CARGOTOOLS_MODULE_PATH` to point there. That copy is not OneDrive-managed.

### Slow environment diagnostics on Windows

[The diagnostic](../Public/Test-BuildEnvironment.ps1) reads the cache drive format
and queries the Defender exclusion paths directly. It falls back to the Defender
cmdlet if the query fails. ReFS alone does not confirm a Dev Drive. The disk-space
and machine dependency checks still run on their usual paths.

Each invocation parses each managed Cargo config once. A custom CARGO_HOME supplies
the registry settings. The merge check compares the home and managed cache configs.
Run [the report tests](../Tests/Invoke-CargoWrapper.Tests.ps1) with
`Invoke-Pester ./Tests/Invoke-CargoWrapper.Tests.ps1`.

### Module resolution: another CargoTools wins

**Meaning:** `Test-BuildEnvironment` (the `ModuleResolution` line and the `[Shadowed]`, `[SyncedCopy]` or `[LoadedSynced]`
entries under Issues) found a second CargoTools folder on `PSModulePath`, or a copy under Documents or OneDrive.

**Why it matters:** PowerShell 7 adds `[MyDocuments]\PowerShell\Modules` (Windows PowerShell 5.1 adds
`\WindowsPowerShell\Modules`) and searches it before `$env:LOCALAPPDATA\PowerShell\Modules`. Documents is redirected to
OneDrive on every Windows host here, so a CargoTools folder there is synced to all of them. Without a manifest it is inert;
once a sync restores `CargoTools.psd1` it silently replaces the maintained copy on every host.

| Finding | What it says | What to do |
|---|---|---|
| `Shadowed` | A copy with a manifest is earlier on `PSModulePath` than the loaded one. | Remove or move that copy, or load the right one with `CARGOTOOLS_MODULE_PATH`. |
| `SyncedCopy` | A copy sits under Documents or OneDrive (with or without a manifest). | Remove it on one host by hand; a delete there syncs to every host, so check that nothing links into it first. |
| `LoadedSynced` | The loaded copy itself is under Documents or OneDrive. | Reinstall under `$env:LOCALAPPDATA\PowerShell\Modules`. |

Never link or junction a repository into the OneDrive module path: a synced delete follows the link and removes the repository's
tracked files. A link to the loaded copy from a non-synced folder is the same copy and is not reported. The same facts per
session come from `tools/Test-CargoToolsInstall.ps1`.

### SCCACHE_DEAD

**Meaning:** the selected sccache endpoint is unhealthy. The port comes from the current process's `SCCACHE_SERVER_PORT`, or the native default `4226` when unset. `Initialize-CargoEnv` sets that variable to the port `$CARGO_HOME`'s cargo config forces, if it forces one (see [remote-sccache.md](remote-sccache.md)), because cargo gives rustc that port regardless. Other sccache processes may belong to different endpoints or be compiler clients.

**When emitted:** During `Initialize-CargoEnv` (startup probe) or after a build failure when `Test-SccacheHealth` reports unhealthy + not running.

**Auto-recovery:**

- **At startup:** if sccache is configured (`RUSTC_WRAPPER=sccache`) but unreachable, the wrapper unsets `RUSTC_WRAPPER` for this invocation. Build proceeds without caching but does not fail.
- **After a failed command:** the wrapper reports cache health and shared-log observations without restarting the server or replaying Cargo. Shared errors and a later health failure do not establish why this particular command failed; automatic replay could duplicate side effects or hide a real test failure.

**Exit code:** The original Cargo failure is preserved through diagnostics and queue cleanup.

**Manual recovery:**

1. Inspect the selected endpoint after importing CargoTools:
   ```powershell
   PS C:\> & (Get-Module CargoTools) { Test-SccacheHealth }
   ```
   A successful `sccache --show-stats` exit alone is insufficient: some versions return synthetic zero statistics when no server exists. CargoTools requires a listener at the selected endpoint as well as a successful protocol response.
2. After coordinating with other agents using that endpoint, explicitly request its graceful restart:
   ```powershell
   PS C:\> Start-SccacheServer -Force
   ```
3. Inspect any remaining endpoint failure before explicitly rerunning the intended Cargo command. Do not kill all sccache processes or clear shared state while other builds are active. `--raw` skips CargoTools setup but does not erase repository Cargo configuration or inherited compiler-wrapper settings.

### RUSTUP_NOT_FOUND

**Meaning:** `rustup.exe` is not on PATH and CargoTools can't dispatch the build.

**When emitted:** Before any cargo invocation, when `Get-RustupPath` returns a non-existent path.

**Auto-recovery:** None.

**Exit code:** 3.

**Manual recovery:**

1. Install rustup: <https://rustup.rs/>
2. After install, restart the shell so PATH propagates.
3. Confirm:
   ```powershell
   PS C:\> rustup --version
   PS C:\> rustup show
   ```
4. If rustup is installed in a non-default location, set `RUSTUP_HOME` and put `rustup.exe` on PATH manually.

### PATH_SHADOWED

**Meaning:** A conflicting toolchain on PATH (Strawberry Perl, Git mingw64) has higher precedence than MSVC. Without sanitisation this causes `link.exe` / `cl.exe` to resolve to the wrong binary, producing inscrutable linker errors.

**When emitted:** During `Initialize-CargoEnv`, when `Get-SanitizedPath` detects `C:\Strawberry\c\bin`, `C:\Strawberry\perl\bin`, or `*\Git\mingw64\bin`, `*\Git\usr\bin` ahead of the MSVC bin directory.

**Auto-recovery:** Advisory only. The wrapper sanitises PATH for the duration of the build (the offending entries are stripped from the in-process `PATH`), but the user's shell session is not modified.

**Exit code:** N/A — diagnostic only, build continues.

**Manual recovery:**

1. Inspect PATH:
   ```powershell
   PS C:\> $env:PATH -split ';' | Select-String 'Strawberry|mingw64|Git'
   ```
2. Reorder or remove the offending entries from the User PATH:
   ```powershell
   PS C:\> [Environment]::GetEnvironmentVariable('PATH','User')
   PS C:\> # edit via System Properties or `setx PATH '...'`
   ```
3. Or accept the wrapper's per-invocation sanitisation and ignore the warning.

### STALE_MUTEX

**Meaning:** A `CargoTools.*` named mutex (sccache startup, build queue, rust-analyzer singleton) has been held for more than 60 seconds. Most legitimate operations release within 5-10 seconds, so this usually indicates a crashed earlier invocation.

**When emitted:** Advisory diagnostic during cross-process mutex acquisition. The wrapper still tries to acquire (the mutex may be released momentarily).

**Auto-recovery:** None — the wrapper does not unilaterally break a mutex held by another process.

**Exit code:** N/A — advisory only.

**Manual recovery:**

1. Identify the holder:
   ```powershell
   PS C:\> handle.exe -a CargoTools  # Sysinternals handle.exe
   ```
2. If a stale process is found, terminate it:
   ```powershell
   PS C:\> Stop-Process -Id <pid> -Force
   ```
3. Named mutexes are released automatically when the holding process exits, so killing it resolves the contention.

## Build queue tickets

Use `Get-CargoQueueStatus` to inspect a machine-local queue. Both this command and
[build admission](../Private/BuildQueue.ps1) prune orphaned tickets. Keep the queue
on the build host. Process IDs have meaning only on that machine.

Builds do not refresh their tickets. A six-hour compile still holds its slot.
A missing process releases it, as does a replacement process that started more than
two seconds after ticket creation. If Windows restricts access to the start time,
the slot stays occupied. Investigate the process before removing any ticket manually.

For a partial write, the filename supplies the process ID and the file creation
time provides a fallback timestamp. Only tickets with no identifiable owner use
`CARGOTOOLS_QUEUE_STALE_MINUTES` as a grace period (240 by default, minimum 10).
See the [isolated regression tests](../Tests/BuildQueue.Tests.ps1) and their
[review register](../Tests/QUEUE_TEST_REVIEW.csv).

## Reading `--doctor` Output

`cargo --doctor` (and any other wrapper with `--doctor`) emits a tabular report. Each row is one check with a status:

| Status | Meaning |
|---|---|
| `[OK]` | Check passed. |
| `[WARN]` | Non-fatal: build will work but is suboptimal. |
| `[ERROR]` | Fatal: build will not function correctly until resolved. |

Example:

```text
$ cargo --doctor
Rustup           [OK]    rustup 1.27.1 (54dd3d00d 2024-04-24)
ActiveToolchain  [OK]    stable-x86_64-pc-windows-msvc
SelectedToolchain[OK]    stable-x86_64-pc-windows-msvc (healthy)
VisualStudio     [OK]    Visual Studio Community 2022 (C:\Program Files\Microsoft Visual Studio\2022\Community)
MSVC             [OK]    14.39.33519 (...\link.exe)
Linker           [OK]    bundled rust-lld (C:\Users\david\.rustup\toolchains\stable-x86_64-pc-windows-msvc\bin\rust-lld.exe)
Sccache          [OK]    healthy (C:\Users\david\.cargo\bin\sccache.exe, 412MB)
Nextest          [OK]    installed
Ninja            [WARN]  not installed
CacheRoot        [OK]    T:\RustCache (ReFS Dev Drive)
DefenderExclusion[WARN]  T:\RustCache not in Windows Defender exclusion list
PATH             [OK]    no conflicting toolchains
```

To get the same data as JSON (for an agent to parse), use `--diagnose`:

```text
$ cargo --diagnose
{"check":"Rustup","status":"ok","value":"rustup 1.27.1 ..."}
{"check":"VisualStudio","status":"ok","value":"Visual Studio Community 2022"}
{"check":"Sccache","status":"ok","value":"healthy","memory_mb":412}
{"check":"Ninja","status":"warn","detail":"not installed","recovery":"choco install ninja"}
{"summary":"ok","warnings":1,"errors":0}
```

`--doctor` exits 0 when all checks are OK or WARN; it exits 4 when any ERROR is present.

## Reading `--llm` JSON

The JSON envelope is NDJSON on stderr, one object per line. To capture and parse it:

```powershell
PS C:\> cargo --llm build --release 2> build.ndjson
PS C:\> Get-Content build.ndjson | ForEach-Object { $_ | ConvertFrom-Json }
```

Or in bash:

```bash
$ cargo --llm build --release 2> build.ndjson
$ cat build.ndjson | jq -c '.'
```

For schema details and an annotated transcript, see [`wrappers.md`](wrappers.md#json-envelope---llm).

## Decision Table for LLM Agents

This table is intended to be machine-readable. An agent reading this document can match diagnostic `code` -> recommended action without prose interpretation.

```json
{
  "MODULE_NOT_FOUND": {
    "severity": "error",
    "exit_code": 2,
    "auto_recover": false,
    "actions": [
      {"step": "verify", "command": "Get-Module -ListAvailable CargoTools"},
      {"step": "install", "command": "Install-Module CargoTools -Scope CurrentUser"},
      {"step": "override", "env": "CARGOTOOLS_MODULE_PATH"}
    ]
  },
  "ONEDRIVE_LOCK": {
    "severity": "warn",
    "exit_code": 1,
    "auto_recover": true,
    "auto_recover_strategy": "retry_3x_200ms",
    "actions": [
      {"step": "pause_sync", "manual": "OneDrive system tray -> Pause syncing"},
      {"step": "pin_local", "command": "attrib -p $HOME\\Documents\\PowerShell\\Modules\\CargoTools\\* /s"},
      {"step": "relocate", "env": "CARGOTOOLS_MODULE_PATH", "to": "$LOCALAPPDATA\\PowerShell\\Modules\\CargoTools"}
    ]
  },
  "SCCACHE_DEAD": {
    "severity": "warn",
    "exit_code": "passthrough",
    "auto_recover": true,
    "auto_recover_strategy": "unset_RUSTC_WRAPPER_or_restart_and_retry_once",
    "actions": [
      {"step": "inspect", "command": "sccache --show-stats"},
      {"step": "restart", "command": "Stop-SccacheServer; Start-SccacheServer -Force"},
      {"step": "bypass", "flag": "--raw"}
    ]
  },
  "RUSTUP_NOT_FOUND": {
    "severity": "error",
    "exit_code": 3,
    "auto_recover": false,
    "actions": [
      {"step": "install", "url": "https://rustup.rs/"},
      {"step": "verify", "command": "rustup --version"}
    ]
  },
  "PATH_SHADOWED": {
    "severity": "warn",
    "exit_code": "passthrough",
    "auto_recover": true,
    "auto_recover_strategy": "sanitize_path_in_process_only",
    "actions": [
      {"step": "inspect", "command": "$env:PATH -split ';' | Select-String 'Strawberry|mingw64'"},
      {"step": "fix_user_path", "manual": "Reorder or remove offending entries from User PATH"}
    ]
  },
  "STALE_MUTEX": {
    "severity": "warn",
    "exit_code": "passthrough",
    "auto_recover": false,
    "actions": [
      {"step": "identify", "command": "handle.exe -a CargoTools"},
      {"step": "kill", "command": "Stop-Process -Id <pid> -Force"}
    ]
  }
}
```

## Common Build Failures

Failures unrelated to wrapper-level codes. These show up as native cargo exits (typically 101) and require ordinary debugging.

### Linker Errors

**Symptom:** `error: linking with 'link.exe' failed`, `LNK1181`, `LNK2019`, `LINK : fatal error LNK1104`.

**Diagnostic commands:**

```powershell
PS C:\> cargo --doctor                    # confirm linker resolution
PS C:\> $env:RUSTFLAGS                    # show injected RUSTFLAGS
PS C:\> where.exe link.exe                # confirm link.exe is the MSVC one, not Git's
```

Common causes:

- `PATH_SHADOWED` warning (see above) — fix PATH or accept per-invocation sanitisation.
- Wrong VS edition selected — set `VCINSTALLDIR` or use Developer PowerShell.
- Bundled rust-lld vs external lld-link mismatch — use `--no-lld` to fall back to `link.exe`.

### MSVC Missing

**Symptom:** `--doctor` reports `VisualStudio: NOT FOUND`. Builds fail with `link.exe not found` or `cl.exe not found`.

**Recovery:** Install VS Build Tools 2019/2022 with the "Desktop development with C++" workload, or install VS Community. After install, run `cargo --doctor` to confirm detection.

### sccache Not Caching

**Symptom:** `sccache --show-stats` shows zero cache hits over multiple builds.

**Diagnostic commands:**

```powershell
PS C:\> sccache --show-stats
PS C:\> echo $env:CARGO_INCREMENTAL       # must be 0 with sccache
PS C:\> echo $env:RUSTC_WRAPPER           # should be 'sccache'
```

Causes:

- `CARGO_INCREMENTAL=1` set externally. CargoTools forces it to `0`, but a `.cargo/config.toml` override can re-enable it. (sccache#236)
- Wrapper-level builds that change RUSTFLAGS each invocation — every cache key is unique.
- sccache disk usage hit `SCCACHE_CACHE_SIZE` and entries are evicting faster than they accumulate.

### Quality Gate Surprises

**Symptom:** `cargo build` also runs clippy, `cargo fmt --check` and the tests.

**Cause:** The build says it in its last line. Mostly no workflow of the repository is known to run them on every pull request;
`gates = false` in the `Cargo.toml` says that something else does ([when the gates run](wrappers.md#when-the-gates-run)). They
never change a file; only `--fix` and `CARGOTOOLS_AUTO_FIX=1`
do.

**Turn them off for one session:**

```powershell
PS C:\> $env:CARGOTOOLS_ENFORCE_QUALITY = '0'
PS C:\> cargo build --release
```

**Symptom:** "Only built: clippy and fmt and the tests did not run (...)."

**Cause:** The reason stands in the brackets, mostly a workflow that runs them on every pull request. Run `cargo build --gates` before you push.

## Filing a Bug Report

When wrapper behaviour is wrong, attach the JSON envelope and `--doctor` output to the issue:

```powershell
PS C:\> cargo --diagnose > diagnose.json 2>&1
PS C:\> cargo --llm <args-that-fail> > stdout.log 2> envelope.ndjson
PS C:\> Get-Module CargoTools | Format-List Name, Version, ModuleBase
```

Include in the report:

1. CargoTools module version (`Get-Module CargoTools`).
2. Wrapper script version (`cargo --wrapper-version`).
3. `diagnose.json`.
4. `envelope.ndjson` (the failing run).
5. The exact command line that triggered the issue.
6. `cargo --version`, `rustc --version`, `rustup show`.

---

See also:

- [`wrappers.md`](wrappers.md) — full CLI reference and JSON envelope schema.
- [`../CLAUDE.md`](../CLAUDE.md) — module architecture, env vars, design decisions.
- [`../CHANGELOG.md`](../CHANGELOG.md) — version history.

## Command discovery after a toolchain or PATH change

CargoTools keeps a process-local application lookup cache. It invalidates entries
when PATH, PATHEXT, or the current filesystem directory changes. Provider-only
location changes (for example Registry:) retain the last filesystem directory.
Explicit paths are resolved on every call. Removed positive paths are rechecked;
otherwise positive entries expire after 300 seconds and misses after 8 seconds,
using ProfileAccelerator's default bounded lookup lifetimes. These lifetimes are not a
guarantee that a newly installed higher-priority tool is visible immediately
when PATH itself has not changed.

The internal Find-CargoCommandPath -BypassCache switch skips CargoTools cache reads
and writes, and requests a fresh lookup through ProfileAccelerator's bypass flag.
It does not replace an existing CargoTools entry as a side effect. The inner
implementation may invalidate its own PATH context before its fresh lookup.
The installed module must be separately deployed after
source review; tests of an owned command corpus do not establish a build speedup.

On Windows, application lookups with relative PATH entries probe only the requested name at
each explicit filesystem directory, avoiding PowerShell's stale relative-name
cache. Any-command lookups retain PowerShell function/alias/cmdlet precedence
and bypass the executable-only accelerator and outer cache.
Any-command mode delegates to PowerShell and retains its own application-cache
limitations for relative PATH directories when no function or alias wins. Only
application-mode relative lookup is qualified by the literal-file controls.
Global functions and aliases with no module Source or physical Path retain their
command Name as the Any-mode identity, so presence checks remain true. This
identifier is not a physical executable path and is never cached as one.
Non-Windows hosts retain PowerShell application discovery, including executable
permission checks. These Windows command fixtures do not qualify Linux/macOS.
On an outer application-cache miss, an accelerator supporting BypassCache is
queried fresh so its own positive cache cannot re-admit removed paths or extend
the outer lifetime. Every accelerated application candidate must exist, match
the requested command name/extension, and not be an intrinsic PowerShell script.
Older accelerators without that switch use the uncached native lookup instead.
Malformed Windows PATH entries are skipped with verbose diagnostics; unmounted
drives are handled as literal filenames without provider error records.
For absolute PATH lookups, accelerated candidate suffixes are validated against
PATHEXT, but the accelerator's ordering between multiple valid suffixes is not
requalified here. Its native lookup does not receive PATHEXT ordering.
