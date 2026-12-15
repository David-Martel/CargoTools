# Native helper cache

Return to the [README](../README.md). Code: [`Private/Common.ps1`](../Private/Common.ps1)
(`Import-CargoToolsNativeHelpers`). Tests: [`Tests/NativeHelperCache.Tests.ps1`](../Tests/NativeHelperCache.Tests.ps1).

## Why

The cargo wrappers import this module in a fresh PowerShell process for every cargo command, so
anything the import does is paid on every build, test and check, by every agent. Profiling the import
by dot-sourcing each file in turn showed one file dominating: `Private/Common.ps1` took about 0.9 s of a
2.0 s import, because it compiled the C# helpers (`ShellEscape`, `ProcessMutex`, `FileCopy`) with
`Add-Type -TypeDefinition` each time. Roslyn (PowerShell 7) or `csc.exe` (Windows PowerShell 5.1) is
started, the source is compiled, and the result is thrown away when the process exits.

## What changed

The first import compiles the source once with `Add-Type -OutputAssembly` into
`%LOCALAPPDATA%\CargoTools\native\CargoTools.Native-<source hash>-<core|desktop>.dll`. Later imports
read that file and load it with `Assembly.Load(byte[])`.

* **Keyed by source and edition.** The name carries a hash of the C# text, so editing the helpers makes
  a new file, and the old one is simply unused. A PowerShell 7 assembly does not load in Windows
  PowerShell 5.1, so each edition gets its own file in the same directory.
* **No file lock.** Loading from bytes leaves the file closed, so another session can replace or
  delete a cache entry while this one is running. `Add-Type -Path` would hold it open.
* **Written atomically.** The compile writes to a unique temporary name and then moves it into place,
  so a second session that starts cold at the same time should never read a half-written assembly. This is
  by design; no test starts concurrent cold imports.
* **Never required.** A missing, unwritable, damaged or absent cache falls back to the previous
  in-memory `Add-Type`, and if that fails too, to the PowerShell fallbacks the callers already had.
  `$script:CargoToolsNativeLoad` records which path was taken (`present`, `cache`, `compiled-cache`,
  `inline`, `unavailable`).
* **Separate assemblies per source.** The free-space probes used by the target-drive guard (`CargoTools.DiskSpace`, see
  [disk-space-guard.md](disk-space-guard.md)) are a second source with their own hash and cache file, and the loader
  checks each by type name. A long-lived session that already holds an older `CargoTools.ShellEscape` therefore still
  loads `DiskSpace`; a loaded type name cannot be redefined, so one combined source would never have been loaded there.
* **Override.** `CARGOTOOLS_NATIVE_CACHE` names another directory (the tests use it).

The cache directory is under the user's profile, the same trust level as the module files themselves.

## Measured

Host dtm-p1gen9 while other agents kept it at 100% CPU, so read the differences, not the absolute
numbers. Interleaved round-robin, 15 runs after 2 warm-ups, `-NoProfile`, wall clock per process
(`CpuP50` is the PowerShell process only; Windows PowerShell's `csc.exe` child is not in it).

| Variant | p50 ms | min ms | CpuP50 ms |
|---|---|---|---|
| PowerShell 7, import on `main` (inline `Add-Type`) | 3335 | 2141 | 2078 |
| PowerShell 7, import with warm cache | 2221 | 1616 | 1531 |
| Windows PowerShell 5.1, import on `main` | 2959 | 1911 | 1234 |
| Windows PowerShell 5.1, import with warm cache | 2217 | 1546 | 1234 |
| PowerShell 7 start, no import (floor) | 737 | 424 | 469 |

About 0.55 s of CPU and 0.5 to 1.1 s of wall time per cargo invocation. The first import on a machine
pays the compile plus the write (about 20 ms more than before); every later one does not. The raw
numbers are in the review that motivated this change, `~/.machine/PS_TOOLING_PERF_REVIEW.md`.

The import is still about 1.1 s above the floor. The rest is parsing about 10,000 lines across 28
files; lazy loading of rarely used private files is the next candidate.
