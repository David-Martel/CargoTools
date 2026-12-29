# Target-drive free-space guard

A full target drive does not fail a build cleanly. rustc and the linker die partway with `os error 112` (disk
full) or `LNK1318`/`LNK1140`, usually after minutes of work. On 2026-12-14 the shared cache drive `T:` reached
0.0 GB free (`T:\RustCache\cargo-target` alone held 362 GB) and every Rust build on DTM-P1GEN9 failed that way.

`Initialize-CargoEnv` now checks the free space of the drive that holds `CARGO_TARGET_DIR` before it creates the
directory. Code: [`Private/DiskSpaceGuard.ps1`](../Private/DiskSpaceGuard.ps1). Tests:
[`Tests/DiskSpaceGuard.Tests.ps1`](../Tests/DiskSpaceGuard.Tests.ps1).

## What it does

| Free space on the target volume | Action | Effect |
|---|---|---|
| at or above the warning level (twice the minimum, 20 GB by default) | `Ok` | nothing |
| below the warning level, at or above the minimum (10 GB by default) | `Warn` | one warning naming the target and the free space |
| below the minimum, target inside the cache root or equal to or inside the machine's `CargoTargetDir` | `Reroute` | `CARGO_TARGET_DIR` points at the first overflow directory on a different volume with at least the warning level free; one warning says so |
| below the minimum, nothing can take the build, or the target is not one CargoTools manages | `Blocked` | one warning that names the cause (`os error 112`), so a later failure is not a mystery; the build still runs |
| free space of the target cannot be read (drive not mounted, not ready, access refused) | `Unmeasured` | a warning that the target is not guarded; the build still runs |
| rerouted, and the original is still below the warning level, but the overflow is measurable with at least the minimum free | `Stay` | the process stays on the overflow; one warning per call |
| no `CARGO_TARGET_DIR` is set | `Skip` | a verbose line |

The change is for the current process only. The user and machine environment are never written.

**Sticky, re-decided reroute.** The first reroute remembers the original target in a process variable. Every later
call (each `Initialize-CargoEnv` in the same process) judges the original target again, warns again while the
reroute is still needed, and puts `CARGO_TARGET_DIR` back only when the original is at or above the warning level.
A caller who sets a different `CARGO_TARGET_DIR` in between drops the remembered state.

**Hysteresis.** While rerouted, `Warn`, `Blocked` and `Unmeasured` on the original all mean `Stay`, as long as the
overflow directory is measurable with at least the minimum free. A target hovering around the minimum (9.9, 10.1,
9.9 GB), an unplugged `T:`, or an overflow that has shrunk below the warning level therefore does not flip the build
between volumes (every flip is a cold target directory) or send it back to the drive that is nearly full. If the
overflow is itself below the minimum or unreadable, the normal decision applies again.

**Managed targets.** A target is moved only when it equals or lies below the resolved cache root (the one
`Initialize-CargoEnv` uses, for example `T:\RustCache` or `%LOCALAPPDATA%\RustCache`) or the machine's
`CargoTargetDir`. Paths are compared after `GetFullPath`, so forward slashes, `.`/`..` segments, case and a trailing
separator do not matter, and a sibling such as `T:\RustCacheOther` is not managed. A target the caller chose
elsewhere is never moved (the same rule `Repair-CargoToolsCacheEnvironment` follows for an unmounted cache drive).

**Relative paths** are resolved against PowerShell's current location, not the folder the process started in (`[System.IO.Path]::GetFullPath` uses the latter, and `Set-Location` does not change it), because that is where cargo runs.

**Measurement.** Free space comes from `GetDiskFreeSpaceEx` on the nearest existing ancestor of the path, so a
target that does not exist yet is measured on the volume that would hold it, and junctions and volume mount points
are followed (`CargoTools.DiskSpace`, loaded from its own cached assembly; see [native-helper-cache.md](native-helper-cache.md)). If it cannot be loaded the guard falls back to `System.IO.DriveInfo`, which does not follow links, and warns once per process. Volumes are compared by handle-based volume serial number scoped by host authority (falling back to `GetVolumePathName` plus the volume GUID name), so a second path onto the full
volume (another letter, a mount point, a junction, or a loopback/self UNC share) is never accepted as an overflow.

**Never silent.** Every skipped overflow candidate is named in the verbose stream (`-Verbose`), an unmeasurable
configured target is a warning, and with `--llm` every guard decision (`Ok`, `Warn`, `Reroute`, `Stay`, `Blocked`,
`Unmeasured`) is emitted as a structured `DiskGuard` `decision` record (`action`, `target_dir`, `new_target_dir`,
`free_bytes`, `reason`) in the NDJSON stream alongside the warning status line. An unexpected error becomes a warning that names the exception type and line, and
the build goes on.

A rerouted build starts with a cold target directory, so it recompiles every crate. With sccache that is mostly
cache hits (see [remote-sccache.md](remote-sccache.md)); without it the first build is a full build.

## What is not covered

Be clear about these before relying on the guard:

* **Project-local targets.** The guard runs only when `CARGO_TARGET_DIR` is set. In local target mode (cargo's own
  `<project>\target`) nothing is checked or moved.
* **`CARGO_HOME` and `SCCACHE_DIR`.** They normally sit under the same cache root (`T:\RustCache\cargo-home`,
  `T:\RustCache\sccache`), so a full drive can still fail registry downloads or sccache writes even when the target
  was rerouted. Those directories are not checked and not moved; free the drive or relocate the cache root.
* **Mid-build growth.** The check runs once per call, before the build. A build that needs more than the free space
  it saw can still fill the drive.
## Optional overflow drives

`CARGOTOOLS_TARGET_OVERFLOW_DIRS` lists candidate target directories, separated by `;`, most preferred first.
Without it the only candidate is `%LOCALAPPDATA%\RustCache\cargo-target`.

A candidate is used only when its volume answers, differs from the full target's volume and has at least the warning level
free, and it must be writable: the folder is created if missing and a probe file is written and deleted, so a read-only disk or
a folder without write access is skipped and the next candidate is tried. The probe delete is retried briefly (a virus scanner can hold a new file for a moment); a probe that cannot be deleted makes the candidate unusable, and the leftover file is named in the verbose stream. A drive that does not answer is skipped without an
error (and named in the verbose stream), so a USB disk that is unplugged or asleep costs nothing:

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
