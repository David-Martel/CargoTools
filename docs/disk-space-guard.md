# Target-drive free-space guard

A full target drive does not fail a build cleanly. rustc and the linker die partway with `os error 112` (disk
full) or `LNK1318`/`LNK1140`, usually after minutes of work. On 2026-12-14 the shared cache drive `T:` reached
0.0 GB free (`T:\RustCache\cargo-target` alone held 362 GB) and every Rust build on DTM-P1GEN9 failed that way.

`Initialize-CargoEnv` now checks the free space of the drive that holds `CARGO_TARGET_DIR` before it creates the
directory. Code: [`Private/DiskSpaceGuard.ps1`](../Private/DiskSpaceGuard.ps1). Tests:
[`Tests/DiskSpaceGuard.Tests.ps1`](../Tests/DiskSpaceGuard.Tests.ps1).

## What it does

| Free space on the target drive | Action | Effect |
|---|---|---|
| at or above the warning level (twice the minimum, 20 GB by default) | `Ok` | nothing |
| below the warning level, at or above the minimum (10 GB by default) | `Warn` | one warning naming the drive and the free space |
| below the minimum, target inside `<drive>:\RustCache` | `Reroute` | `CARGO_TARGET_DIR` points at the first overflow directory whose drive is present and has at least the warning level free; one warning says so |
| below the minimum, nothing can take the build, or the target is outside the `RustCache` layout | `Blocked` | one warning that names the cause (`os error 112`), so a later failure is not a mystery; the build still runs |
| free space cannot be read (UNC path, drive not mounted, drive not ready) | `Skip` | nothing |

The change is for the current process only. The user and machine environment are never written, and a target
the caller chose outside the `RustCache` layout is never moved (the same rule `Repair-CargoToolsCacheEnvironment`
follows for an unmounted cache drive). The guard never throws: any internal error becomes a warning and the
build goes on.

A rerouted build starts with a cold target directory, so it recompiles every crate. With sccache that is mostly
cache hits (see [remote-sccache.md](remote-sccache.md)); without it the first build is a full build.

## Optional overflow drives

`CARGOTOOLS_TARGET_OVERFLOW_DIRS` lists candidate target directories, separated by `;`, most preferred first.
Without it the only candidate is `%LOCALAPPDATA%\RustCache\cargo-target`.

A candidate is used only when its drive answers and has at least the warning level free. A drive that does not
answer is skipped without an error, so a USB disk that is unplugged or asleep costs nothing:

```powershell
# DTM-P1GEN9: prefer the USB SSD (K:), then the system drive.
[Environment]::SetEnvironmentVariable('CARGOTOOLS_TARGET_OVERFLOW_DIRS',
  'K:\DevCache\cargotools-overflow\cargo-target;C:\Users\david\AppData\Local\RustCache\cargo-target', 'User')
```

USB storage is slower than the Dev Drive, and a disk that vanishes mid-build fails that build. The guard picks the
overflow only when the primary drive is already below the minimum, which is a build that would have failed.

## Settings

| Variable | Default | Meaning |
|---|---|---|
| `CARGOTOOLS_DISK_GUARD` | on | `0` turns the guard off |
| `CARGOTOOLS_DISK_GUARD_MIN_FREE_GB` | `10` | minimum free space in GB; the warning level is twice this |
| `CARGOTOOLS_TARGET_OVERFLOW_DIRS` | `%LOCALAPPDATA%\RustCache\cargo-target` | candidate target dirs, `;`-separated |
| `CARGOTOOLS_DISK_GUARD_TRIM` | off | `1` removes stale incremental session directories before the decision |

## Trimming (opt-in)

With `CARGOTOOLS_DISK_GUARD_TRIM=1`, a drive below the warning level first has its stale incremental session
directories removed (`Invoke-CargoToolsIncrementalTrim`), then the decision is made again with the new free space.
A session is stale when no file in it was written for two days. Only
`<target>\<profile>\incremental` and `<target>\<triple>\<profile>\incremental` are searched. `deps\`, `build\` and
`.fingerprint\` are never touched, because an old rlib there can still be linked by a build running now.

Age is judged by write time. Last-access time is not used: Windows updates it lazily, and a sample of 40,000
files in the shared target on DTM-P1GEN9 showed no access time later than its write time.

Run it by hand to see what it would remove:

```powershell
Import-Module CargoTools
& (Get-Module CargoTools) { Invoke-CargoToolsIncrementalTrim -TargetDir $env:CARGO_TARGET_DIR -OlderThanDays 2 -WhatIf }
```

## Cleaning up a full cache drive by hand

The guard prevents a failure; it does not free the drive. What is safe to remove, in order:

1. Per-task target directories beside `debug\` and `release\` that no build has written for days (for example
   `c83-*` or `stm32n6570-*` under `T:\RustCache\cargo-target`). Check that no `cargo` or `rustc` process names
   them first.
2. Incremental session directories (the trim above).
3. Whole hash units in `deps\`, `.fingerprint\` and `build\` together, only after confirming the unit is unused.
   Deleting single files by age leaves fingerprints that cargo then has to repair.

Everything under `cargo-target` is rebuildable. Do not delete `rustup`, `cargo-home` or `sccache`.

## Rollback

Set `CARGOTOOLS_DISK_GUARD=0`, or remove `CARGOTOOLS_TARGET_OVERFLOW_DIRS`, `CARGOTOOLS_DISK_GUARD_TRIM` and
`CARGOTOOLS_DISK_GUARD_MIN_FREE_GB` from the environment.
