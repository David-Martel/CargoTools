# Remote sccache level

CargoTools can add a fleet-wide store behind each host's local sccache disk cache. A compile first looks in
the local disk cache, then in the store; a result compiled anywhere in the fleet is then a hit on every other
host that builds the same crate with the same toolchain and flags. The store is optional: a host with no
config, or a store that does not answer, builds exactly as before from the local disk cache.

Code: [`Private/SccacheRemote.ps1`](../Private/SccacheRemote.ps1), wired into `Initialize-CargoEnv` and
`Start-SccacheServer` in [`Private/Environment.ps1`](../Private/Environment.ps1). Store installer:
[`tools/Install-SccacheRemoteStore.ps1`](../tools/Install-SccacheRemoteStore.ps1) and its bind watchdog
[`tools/Test-SccacheRemoteStoreBind.ps1`](../tools/Test-SccacheRemoteStoreBind.ps1). Tests:
[`Tests/SccacheRemote.Tests.ps1`](../Tests/SccacheRemote.Tests.ps1). Example host config:
[`Config/sccache-remote.example.json`](../Config/sccache-remote.example.json).

## Design

**Backend: a dedicated Redis instance, used as sccache's second cache level.** sccache 0.21.0 supports a
multi-level chain (`[cache.multilevel] chain = ["disk", "redis"]`). Reads try the local disk first, then the
store, and copy store hits back to disk. Writes go to both; with `write_error_policy = "l0"` only a failed
local write fails a compile.

Why Redis rather than the alternatives:

| Need | Redis (chosen) | WebDAV / S3 (MinIO, Garage) | sccache-dist |
|---|---|---|---|
| Size control | `maxmemory` + `allkeys-lru` evicts least-recently-used entries on its own | needs a lifecycle or cleanup job | not a cache store |
| Auth | per-user ACLs: a read-write user and a read-only user, both limited to `sccache*` keys and to the commands sccache needs, enforced by the server | per-bucket keys | separate scheduler auth |
| Windows client | built into sccache on Windows | built in | Linux build servers only |
| Read-only clients | `rw_mode = "READ_ONLY"` on the client, and the store refuses writes from the read-only user anyway | bucket policy | n/a |
| Host keeps items long | the store host has the memory; entries stay until evicted | disk-backed, slower per request | n/a |

The store is its own Redis service (`sccache-redis`, port 6390). It is never the agent-bus Redis: an eviction
or flush there would hit the bus.

**Sizing.** `maxmemory` is 16 GB by default (`-MaxMemory`). Raise it only once hit-rate and eviction numbers
from at least two hosts show that a larger store would pay.

**Persistence.** The store snapshots to disk every 6 hours (`save 21600 1`, `-SaveSeconds`) so a reboot
does not empty it. Measured on the store host with 11,331 one-MiB entries (11.1 GB): a background save took
48 s, the worst `PING` during it was 66 ms, and resident memory peaked at 23.5 GB against 11.2 GB before,
because the save forks. Size `maxmemory` at under half the memory you can give it. A restart reloaded all
entries in 23.4 s.

The Redis service wrapper does **not** save on a clean stop. It sends an unauthenticated `SHUTDOWN`, which
the store refuses because the default user is off; after 10 s it kills the process (measured on the store
host). Redis writes each snapshot to a temporary file and renames it, so a kill never damages the last one, but
writes made since that snapshot are lost: up to 6 hours. Losing them costs recompiles, not correctness.

**Memory and priority bound.** The installer puts `redis-server` in a Windows job object
(`Global\CargoTools-sccache-redis`): BelowNormal priority and a job-wide commit limit of 36 GB
(`-JobMemoryLimitGB`, at least twice `maxmemory` plus 2 GB, because the save fork is in the same job). A
runaway store then fails its own allocations instead of starving WSL and other services. The job has no
kill-on-close. The bind-check task puts a restarted process back in the job and records the job's peak commit
in `job-peak.json` in the ops folder.

## Unreachable store

A dead store must not slow or break builds. Measured with sccache 0.21.0, 12 cacheable units, cold:

| Store state | Server start | Build |
|---|---|---|
| none configured (disk only) | 0.45 s | 12.4 s |
| black-holed address, `io_timeout_secs = 2` | 2.1 s | 30.9 s |
| refused port, `io_timeout_secs = 2` | 2.1 s | 28.5 s |
| black-holed address, no timeout | 10 s | **failed** (exit 101, 0 compiles) |

Every local miss waits for the store's IO timeout, so CargoTools never hands the server a store that is not
answering:

1. **Probe.** Before each wrapped build, `Set-SccacheRemoteEnv` opens a TCP connection to each configured
   endpoint (all at once, 400 ms by default). The address already in use is preferred, then configuration
   order, then DNS order. The verdict is reused for 20 s, and a store that answered before is dropped only
   after two misses in a row, so one lost probe does not restart a working server.
2. **Generated config.** It writes an owner-only sccache config (`%LOCALAPPDATA%\CargoTools\sccache-remote.conf`):
   disk then store when the store answered, disk only when it did not. `SCCACHE_CONF` points at it. The
   write is atomic (temporary file, then rename).
3. **Server reconciliation.** sccache reads its storage config only at server start. `Start-SccacheServer`
   reads the running server's levels from `sccache --show-stats` ("Cache location: Multi-level (2 levels)")
   and compares them with the generated config, along with the endpoint and credentials it last started the
   server with. sccache cannot report compiles in flight, so a restart can pull the shared server out from
   under another build (gen9, 2026-12-15, issue #49). What happens on a mismatch depends on
   `CARGOTOOLS_SCCACHE_REMOTE_RESTART`:
   - unset (the default): a warning names the port and the command, and builds keep the running server.
     Restart it when nothing is compiling: `$env:SCCACHE_SERVER_PORT = '<port>'; Start-SccacheServer -Force`.
     `Get-SccacheRemoteStatus` shows `RunningServerLevels` against `ExpectedLevels` until then.
   - `idle`: restart automatically, under the startup lock and only this endpoint, when the host looks idle:
     no `rustc`, `cargo`, `clippy-driver` or `rustdoc` process, and the server's compile-request total unchanged
     over 2 s. Otherwise the restart is deferred with a warning and the next wrapped build tries again. This is a
     heuristic: a build between two crates can look idle, and its compiles then fall back to plain rustc (item 4).
   - `0`: no restart and no warning.

   A refused stop leaves the running server in use.
4. **Fallback for in-flight compiles.** `SCCACHE_IGNORE_SERVER_IO_ERROR=1` is set for wrapped builds and in
   the managed `[env]` of `~/.cargo/config.toml`, so a compile whose server is being restarted runs rustc
   directly instead of failing.
5. `io_timeout_secs = 1` bounds the cost of a store that dies between the probe and the next restart.
6. **A server that will not start with the store** (rejected credentials, a store still loading its snapshot)
   is started again with the disk level only, so the build keeps a cache. That holds for a first start and for
   a restart. The next build retries the store. Before starting again after a stop (a restart, or
   `Start-SccacheServer -Force`) CargoTools waits up to 3 s for the old server to close its port. A password
   file that is empty or cannot be read turns the remote level off with a warning; it never fails the build.
   A build whose caller set `SCCACHE_CONF` is left entirely alone, before any other check.

sccache lets environment variables override the config file per backend. If any `SCCACHE_REDIS*`,
`SCCACHE_MEMCACHED`, `SCCACHE_WEBDAV_*`, `SCCACHE_GCS_*`, `SCCACHE_AZURE_*`, `SCCACHE_GHA_*`, `SCCACHE_OSS_*`,
`SCCACHE_COS_*`, `SCCACHE_S3_*`, `SCCACHE_MULTILEVEL_*`, `SCCACHE_BUCKET`, `SCCACHE_REGION` or
`SCCACHE_ENDPOINT` variable is set, CargoTools skips the generated configuration for that process
and warns with the variable names only. It clears an inherited `SCCACHE_CONF` pointing at that file
even if the process cannot see the host configuration. A caller's own file takes precedence.
The shared configuration, probe and server stamp stay intact. An already running server keeps
its current backend. To roll back the host, set `"enabled": false` in the host configuration.

The state of each server is kept per port (`sccache-remote.server.<port>.json` next to the generated config), so
a private server on another port cannot hide a change from the shared one. `Get-SccacheRemoteStatus` reports
the port a wrapped build uses, in this order:

1. a port that `$CARGO_HOME/config` or `$CARGO_HOME/config.toml` forces;
2. `SCCACHE_SERVER_PORT`;
3. the port persisted in `<cache root>\sccache\resolved-port.txt`;
4. 4293.

A forced port is written either as `[env] SCCACHE_SERVER_PORT = { value = "4810", force = true }` or as an
`[env.SCCACHE_SERVER_PORT]` table with `force = true`. cargo hands that port to rustc, and so to the sccache
client, whatever the process environment says. `Initialize-CargoEnv` therefore uses it too, and warns when an
explicit `SCCACHE_SERVER_PORT` disagrees. Without that, the wrapper checked, restarted and stamped one server
while every compile went to another (gen7, issue #51). When both files exist, cargo reads `config`, so CargoTools
does too. Project `.cargo/config.toml` files are not checked.

## Keys that match across hosts

sccache hashes the compiler, flags, environment and paths. Hosts share hits only when these match:

- **Toolchain.** The same rustc version (the `rustc -vV` output is hashed). Keep hosts on the same stable.
- **Target and flags.** The same target triple, profile and `RUSTFLAGS`. A host whose cargo config adds a
  linker or `-C target-cpu=native` gets its own keys for every crate.
- **Paths.** `SCCACHE_BASEDIRS` strips path prefixes before hashing. CargoTools sets it to `CARGO_HOME` and
  the checkout root (the nearest directory with `.git`), recomputed for each build. A caller's own value is
  kept. `SCCACHE_BASEDIRS_VERBATIM_ENV_DEPS=CARGO_MANIFEST_DIR,CARGO_MANIFEST_PATH` keeps those two
  variables in the hash as written. Without it, a crate that bakes `env!("CARGO_MANIFEST_DIR")` into its
  output could receive an artifact holding another checkout's path; with it, such crates do not share across
  checkouts. Debug info and panic messages in a shared artifact still name the directory it was built in.

Measured on one host with two empty local disks against the store: 9 of 12 units hit from the store without
`SCCACHE_BASEDIRS`, 12 of 12 with it. Turning `SCCACHE_BASEDIRS` on changes every key once, so each host's
local cache starts cold the first time.

### Measure what two hosts share

Two hosts can look alike in their settings and share nothing, or look different and share everything.
[`tools/Measure-SharedCache.ps1`](../tools/Measure-SharedCache.ps1) builds one small generated crate through the wrapper
and counts the hits ([tests](../Tests/MeasureSharedCache.Tests.ps1)):

```powershell
PS C:\> .\tools\Measure-SharedCache.ps1 -Name try1                                 # first host
PS C:\> .\tools\Measure-SharedCache.ps1 -Name try1 -LockFile C:\path\to\try1.lock   # second host, with the first one's lock file
```

- **`store_hits` of `first-folder` on the second host** is the answer: compiles of the first host that this one could use.
  0 means that the keys differ or that the store was not reached; the script refuses (exit 2) when the server runs
  without the store that the host config names.
- **`processor_seconds`** is what the build cost the processor: the time of everything it started, the compilers under the
  sccache server included. Compare hosts and settings with it, because the seconds on the clock depend on the host's other work.
- **It refuses (exit 2) before the first build** when a cargo config forces another `SCCACHE_SERVER_PORT` on every build
  (`force = true` under `[env]`, in `CARGO_HOME` or in a folder above `-Root`): the builds would use that server, and the
  counts would come from another one. Take the entry out for the measurement.
- **To compare two versions of the module,** give both runs the same `-Name` and another `-Module` and `-Label`. The row
  `same-output` then shows how much cargo compiles again after the change.
- **To test one suspected variable,** hide it with `-ClearVariable`. The script keeps every other setting of the host,
  because each one can be the reason for a miss.
- **What it does not show.** The crate has no cargo config of its own, so flags or a linker that a real project sets stay
  unseen. It measures wrapper builds only: a direct `cargo` call also passes the host's own `CARGO_*` variables to rustc.

### What still split the keys (measured 2026-12-31)

The test was `Measure-SharedCache.ps1` through the installed wrapper 0.9.2 with sccache 0.22.0 and an empty disk cache on each
host; 6 crates can be stored. The first host of each comparison compiled, the second one asked the store:

| First host | Second host | rustc | Settings of the second host | From the store |
|---|---|---|---|---:|
| dtm-super-nuc | dtm-work | 1.100.1 on both | its own | 6 of 6 |
| dtm-super-nuc | dtm-p1gen7 | 1.100.1 and 1.101.0 | its own | 0 of 6 |
| dtm-work | dtm-p1gen7 | 1.101.0 on both | its own | 0 of 6 |
| dtm-work | dtm-p1gen7 | 1.101.0 on both | without the three below | 6 of 6 |
| dtm-work | dtm-p1gen7 | 1.101.0 on both | only the rustflag `/DEBUG:FULL` | 0 of 6 |
| dtm-work | dtm-p1gen7 | 1.101.0 on both | only its `[profile.dev]`, `[profile.test]` and `[profile.dev.package]` sections | 0 of 6 |
| dtm-work | dtm-p1gen7 | 1.101.0 on both | only `CARGO_USE_LLD=0` | 0 of 6 |

So one difference is enough, and a host shares nothing until all of them are gone. Other jobs, forced `SCCACHE_*` entries and
another `CARGO_HOME` did not matter. What follows from it:

- **One Rust version.** `stable` moves on each host at another time. Until all have moved, the hosts share nothing.
- **`Initialize-RustDefaults -Scope Cargo` removes the two profiles and the rustflag** from `$CARGO_HOME/config.toml` when they are
  exactly the old hand-written ones, like the [legacy overrides](#legacy-dev-profile-overrides), and saves them in the same file, or in
  `config.toml.legacy-dev-profile.2.toml` when an earlier version has written the first one without them.
  rustc asks the MSVC linker for debug information by itself. A `[profile.release]` stays: it decides what a released program is.
- **`CARGO_USE_LLD=0` is a user variable**, which the function does not touch. Remove it on the host. Then wrapper builds take
  `rust-lld`.
- **`Test-CargoRemoteReadiness` names all of these**, except another Rust version, as reasons why a host shares nothing.

These numbers say that the keys agree. They do not say how much a real project gets: nobody else may have compiled its crates.

### One key for a direct cargo call

sccache puts nearly every `CARGO_*` variable into the key. The wrapper hides its own switches (`CARGO_PREFLIGHT_*`, `CARGO_USE_*`,
`CARGO_ROUTE_*` and others) from cargo. A direct `cargo` call does not, so a host that has set them for good gets keys of its own.
The managed `[env]` therefore gives rustc one fixed value for each. cargo and the wrapper still read the host's own values. A
switch that is missing from `Get-ManagedCargoEnvDefaults` splits the key again. Each host's cache starts cold once after the change.

### What the fleet shares today (measured 2026-12-11)

The test was `sentinel-utils/rust/sentinel_merge_train` (25 Rust units) at one commit, built with sccache 0.21.0 and
rustc 1.100.1 on two hosts. The checkouts were at different paths, and each run used an empty local disk:

These runs called `cargo` directly after `Initialize-CargoEnv`, on a private sccache port:

| Run | Units hit | Time |
|---|---|---|
| Host A, store off, empty disk (cold) | 0 / 25 | 19.0 s |
| Host A, store on, empty disk: readback on the host that wrote the entries | 25 / 25 | 4.4 s |
| Host A, store on, empty disk, a later rerun with the read-write user | 24 / 25 | 9.9 s |
| Host A, the same rerun with the read-only user | 24 / 25 | 10.0 s |
| Host B, read-only user, with its own cargo config and flags | 0 / 25 | 7.6 s |
| Host B, read-only user, with host A's config layered as on host A and its `CARGO_*` values | 25 / 25 | 4.7 s |

The single miss and the extra 5 s in the later reruns on host A are not explained yet. The read-write and
read-only users behaved the same, so the user is not the cause.

Toolchain, sysroot and registry paths matched across the hosts, and `SCCACHE_BASEDIRS` absorbed the different
checkout paths. Every cross-host hit was lost to the rustc argument list and the `CARGO_*` environment. With
both aligned, host B hit everything host A wrote.

**Through the wrapper (the product path) the hosts do not share yet.** For the same leaf crate,
`Invoke-CargoWrapper` gave these rustc arguments:

| | Host A (its existing managed config) | Host B (the config `Initialize-RustDefaults` writes today) |
|---|---|---|
| Linker | `-C linker=link.exe` (lld off) | `-C linker=C:\Program Files\LLVM\bin\lld-link.exe` (lld on, absolute path) |
| Profile flags | `opt-level=2`, `codegen-units=256`, `debug-assertions=on`, `strip=debuginfo` | none of these; `debuginfo=2` |
| Target `rustflags` | `-C link-arg=/DEBUG:FULL` | none |

`Initialize-RustDefaults` merges into an existing config and keeps the keys already there, so running it does
not bring an older config into line. Cross-host hits need:

1. **One managed cargo config, identical on every host, in `$CARGO_HOME/config.toml` only.** Cargo also reads
   `~/.cargo/config.toml` for any build under the home folder. It concatenates `rustflags` arrays across files,
   so a second copy there doubles them.
2. **The same linker choice, spelled the same way.** CargoTools names the linker `rust-lld`, which rustc finds in
   its own toolchain, so every host with the toolchain has the same word (see "One linker").
3. **No `-C target-cpu=native`** (`CARGO_USE_NATIVE`). Its keys are never shared.

Until the hosts converge, the store serves: a host reading back its own entries after its local disk was wiped
or evicted, other checkouts of the same repository on that host, and hosts whose rustc flags already match. The
wrapper hides its own `CARGO_*` switches and `CARGO_TARGET_DIR` from rustc ([wrappers.md](wrappers.md)), so those
do not split keys. A direct `cargo` call made after `Initialize-CargoEnv` still passes them, which splits the keys.

## Legacy dev-profile overrides

Some hand-written managed configs carry this block, which no CargoTools version writes but which
`Initialize-RustDefaults` kept under merge-not-overwrite:

```toml
[profile.dev.package."*"]
opt-level = 2
debug = false

[profile.dev.package."syn"]          # also "quote" and "proc-macro2"
opt-level = 3
```

`package."*"` outranks `build-override` in cargo's
[profile precedence](https://doc.rust-lang.org/cargo/reference/profiles.html#overrides), so every proc-macro
and build script compiles optimised in dev. sccache does not cache proc-macro crates (it counts them as
non-cacheable, not as misses), so they recompile, optimised, on every warm build.

Measured on one Windows host (12 cores, rustc 1.100.1, sccache 0.21.0, `--jobs 12`). The bench is a bin crate
using serde (derive), serde_json, tokio (macros, rt-multi-thread), thiserror, clap (derive) and regex. A is the
block above plus `rustflags = ["-C", "link-arg=/DEBUG:FULL"]`; B is cargo defaults. Only `--config` differs.

| Run | A (legacy block) | B (defaults) |
|---|---|---|
| Cold, wrapper off (0 sccache requests in each run), round 1 | 180.4 s | 63.8 s |
| Cold, wrapper off, round 2 | 224.7 s | 66.0 s |
| Warm: sccache populated, `cargo clean`, rebuild | 66.3 s (35 hits, 0 misses) | 22.4 s (35 hits, 0 misses) |

A second run on the same host separated the two parts of A. C is the profile block alone, the part this
change removes. D is the `/DEBUG:FULL` link argument alone. The host was faster overall during this run, so
compare within a table, not across tables.

| Run | C (profile block only) | D (`/DEBUG:FULL` only) |
|---|---|---|
| Cold, wrapper off (0 sccache requests in each run), round 1 | 123.0 s | 41.7 s |
| Cold, wrapper off, round 2 | 144.6 s | 43.0 s |
| Warm: sccache populated, `cargo clean`, rebuild | 57.4 s (35 hits, 0 misses) | 17.7 s (35 hits, 0 misses) |

The profile block alone carries the cost: about 3 times slower both cold and warm. The `/DEBUG:FULL` argument
is not the cause, and this change leaves it alone.

An earlier, uncontrolled comparison pointed the same way. A larger workspace's warm rebuild took 60 to 66 s on a
Windows host with the block (sccache 0.19.0) and 6.1 s on a Linux host without it. The hosts, operating systems and
sccache versions all differ, so only the A/B above isolates the block.

`Initialize-RustDefaults -Scope Cargo` now removes each of these sections when it holds exactly the values
above, of the same types, and nothing else. A section with any other key, value or type is left alone (for
example `opt-level = "2"` or `debug = 0`). Matching is case-sensitive, so a custom profile named `Dev`, which
Cargo treats as separate from `dev`, keeps its block. One known limit remains: CargoTools' TOML reader keys
sections case-insensitively, so a file that holds both `[profile.dev.package."*"]` and
`[profile.Dev.package."*"]` has them merged when it is read, before this step runs, whether or not the block
is removed. If the restore file cannot be written, the run stops and `config.toml` is left unchanged. The removed sections are saved once to
`config.toml.legacy-dev-profile.toml` beside the config, and the usual `config.toml.bak` is written too. If
that file already exists from an earlier run, it is left as it is, and that run's removed sections are only in
`config.toml.bak`. To keep the block, pass `-KeepLegacyDevProfile`. To restore it,
paste the saved sections back into `config.toml` and run with `-KeepLegacyDevProfile` from then on.

## One linker

rustc's `-C linker=` is part of sccache's key for every crate, also for a library that is never linked. Until this
change the managed config held `lld-link`, the path of an LLVM installation or the path of `rust-lld.exe` below a
profile folder, so two hosts rarely had the same key.

- **What CargoTools writes now.** `linker = "rust-lld"` for `x86_64-pc-windows-msvc`, and the wrapper sets the same
  word. rustc 1.100.1 finds it in its own toolchain, without a path, a `linker-flavor` flag or `LIB`.
- **Existing configs.** `Initialize-RustDefaults -Scope Cargo` replaces a linker that an earlier CargoTools wrote and
  says so. Any other linker stays, `link.exe` included.
- **A project that needs another linker** names it in its own `.cargo/config.toml`, and the wrapper leaves that alone.
  Before, the wrapper's environment variable won over the project's file. `--use-lld` and `--no-lld` still decide.
- **To keep another linker on a host,** name it in a `.cargo/config.toml` in a folder above the projects. cargo reads
  it, the wrapper follows it, and `Initialize-RustDefaults` never touches it. Do not write `lld-link` into
  `$CARGO_HOME/config.toml`: the next `Initialize-RustDefaults` takes it for the value of an earlier version and
  replaces it. `link.exe` stays there, but the wrapper still links with lld unless `CARGO_USE_LLD=0`.
- **For one build,** use `--no-lld`, or set `CARGO_LLD_PATH` to the full path of an `lld-link.exe`.
- **A host that has `CARGO_LLD_PATH` in its environment for good** keeps that path in every wrapper build and shares
  nothing with the others. Remove the variable there to get `rust-lld`.

## Host config

Copy [`Config/sccache-remote.example.json`](../Config/sccache-remote.example.json) to
`~/.config/cargotools/sccache-remote.json` (or point `CARGOTOOLS_SCCACHE_REMOTE_CONFIG` at another path) and
replace the documentation values. Real host names and a password stay in local files, never in this
repository.

Here `~` is the operating system's profile folder (`[Environment]::GetFolderPath('UserProfile')`), for the
config path and for a `~` in `passwordFile`. On Windows that is `C:\Users\<name>` whatever `HOME` or
`USERPROFILE` say. On Linux and macOS it is `$HOME`. Agent sessions redirect `HOME` and `USERPROFILE` to a
private folder while the generated config stays in the shared `%LOCALAPPDATA%\CargoTools`. When the config was
read from `$HOME`, an agent's build found none and rolled the shared config back to disk-only (gen9,
2026-12-15).

A build that finds no host config leaves a generated config that uses the store as it is, and warns. A missing
file cannot tell "removed" from "not visible to this process", so only `"enabled": false` rolls back (see
"Rollback").

| Field | Meaning |
|---|---|
| `endpoints` | `host:port` list, most preferred first (LAN name before tailnet name) |
| `username` | the store's user for this host; used only together with a password |
| `passwordFile` | file holding only the password; make it readable by its owner only. Leave the field out for a store that asks for no login; a file that is named and missing turns the level off |
| `readOnly` | `true` for read-only clients; the store also refuses their writes |
| `ioTimeoutSecs` | per-request timeout handed to sccache (default 1) |
| `preflightTimeoutMs` | TCP probe timeout (default 400) |
| `verbatimEnvDeps` | see "Keys that match across hosts" |
| `enabled` | `false` turns the level off without deleting the file |

Public and fork-PR CI runners get no config and no credential.

## Pre-build readiness check (`Test-CargoRemoteReadiness`)

Before kicking off a heavy or cross-host build, run the read-only pre-build readiness check:

```powershell
PS C:\> Import-Module CargoTools -Force
PS C:\> Test-CargoRemoteReadiness -OffloadHost dtm-work,dtm-p1gen7
PS C:\> pwsh -NoProfile -File tools\Test-CargoRemoteReadiness.ps1 -Json -Strict
```

It validates five areas without printing any secret:

1. **Port audit**: compares `$env:SCCACHE_SERVER_PORT`, persisted `resolved-port.txt`, forced Cargo config pins, and the active `Get-SccacheRemoteStatusPort`.
2. **Cross-host key alignment**: flags duplicate Cargo configs (`$CARGO_HOME/config.toml` + `~/.cargo/config.toml`), hardcoded absolute linker paths, legacy `lld-link` (use `rust-lld`), `CARGO_USE_NATIVE=1`, and running `sccache` servers whose `Base directories` point to missing paths.
3. **DNS (`A` + `AAAA`), IPv4/IPv6 TCP, and Redis RESP handshake**: resolves every configured endpoint (IPv4/IPv6 literals and DNS names), measures TCP latency, and verifies real `AUTH` (if `passwordFile` is set), `PING`, and `DBSIZE`.
4. **Local `sccache` daemon health**: compares running vs expected cache levels (`2/2` when remote is healthy) and checks user `SCCACHE_CONF`.
5. **Optional `-OffloadHost` probe**: checks SSH reachability, free RAM/disk, CargoTools queue depth, and `rs-du` availability so heavy builds can be steered off interactive workstations.

Exit codes: `0` (`Ready`), `1` (`Degraded`), `2` (`NotReady`).

## IPv6, DNS, and dual-store failover

`Install-SccacheRemoteStore.ps1` and `Test-SccacheRemoteStoreBind.ps1` support dual-stack IPv4 + IPv6 binding and DNS-resolved firewall rules:

- Pass `-IncludeIPv6` to `Install-SccacheRemoteStore.ps1` to bind `127.0.0.1`, optional `-::1`, and all Preferred stable IPv6 addresses (excluding link-local `fe80:*` and random privacy temporary addresses) alongside IPv4. `IncludeIPv6 = true` is persisted in `bind.json` for the 15-minute bind watchdog.
- `-AllowedRemoteHost` resolves both `A` and (with `-IncludeIPv6`) `AAAA` records into the Windows Firewall rule.
- Pass `-KeyPrefixes @('cargotools', 'sccache')` and optional `-SharedUser` / `-SharedHash` when configuring a Windows failover store (such as `dtm-work`) behind a primary Linux store (such as `minisforum-ms01`) so fleet clients authenticate cleanly against both without changing credentials.
- List preferred LAN/IPv6/DNS/tailnet endpoints in order inside `endpoints` in `~/.config/cargotools/sccache-remote.json` (bracket IPv6 literals: `"[2001:db8::1]:6390"`).

> **Note:** CargoTools implements **2-level remote `sccache` caching** (local disk + shared Redis store), not Windows `sccache-dist` remote compilation. To keep interactive workstations responsive, offload heavy builds via SSH to dedicated build hosts (`dtm-work`, `dtm-super-nuc`, `dtm-p1gen7`) that share the same Redis cache and `rust-lld` key settings.

## Rollout on a Windows host

1. Upgrade sccache to 0.21.0 or later when no build is running (the `SCCACHE_IGNORE_SERVER_IO_ERROR` fallback
   for connect failures is new in 0.21).
2. Write the host config, and the password file if the store asks for a login.
3. Point the user environment at the generated config, so a server that bare `cargo` or rust-analyzer starts
   reads the same file as wrapped builds (a missing file is ignored by sccache):
   `[Environment]::SetEnvironmentVariable('SCCACHE_CONF', "$env:LOCALAPPDATA\CargoTools\sccache-remote.conf", 'User')`
4. Run `Initialize-RustDefaults -Scope Cargo` to add `SCCACHE_IGNORE_SERVER_IO_ERROR` to `$CARGO_HOME/config.toml`.
   For hits from other hosts, check that this host's rustc flags match theirs (see "What the fleet shares
   today").
5. Run one wrapped build, then `Get-SccacheRemoteStatus`: `StoreReachable`, `RunningServerLevels = 2` and
   `UserEnvConfMatches` should all be true. If the build warned that a server was already running with one
   level, restart it when nothing is compiling (`Start-SccacheServer -Force`, with `SCCACHE_SERVER_PORT` set to
   the port the warning names) and check again.

## Linux hosts

`bash linux/install.sh` makes the same store the default for this user's `cargo` on a Linux host, or in a WSL distribution with
systemd. It needs no root. `bash linux/install.sh --uninstall` takes away exactly what it added. First copy
[`linux/stores.example`](../linux/stores.example) to `~/.config/cargotools/stores.env` and name your stores there: this repository
is public, so real addresses stay on the host.

| Part | What it does |
|---|---|
| [`fleet-sccache.service`](../linux/fleet-sccache.service) | runs the user's sccache server on the default port 4226: disk, then Redis, then S3 |
| [`fleet-sccache-server`](../linux/fleet-sccache-server) | asks each store before the start and leaves out one that does not answer. All settings stay in this process, so no `AWS_*` or `SCCACHE_*` variable reaches a shell |
| [`fleet-rustc`](../linux/fleet-rustc) | cargo's `rustc-wrapper`: compiles through the cache, and without it when that fails |
| [`fleetbuild.slice`](../linux/fleetbuild.slice) | gives the compilers a fifth of the default processor share while the user's other services want it. They are children of the server. It does not weigh them against a login session, which systemd keeps elsewhere |
| `~/.cargo/config.toml` | gets `rustc-wrapper`, `jobs` with half of the processors, and `incremental = false`. A value that is there already stays |

A host whose compiles are seldom read back sets `FLEET_SCCACHE_S3_RW_MODE=READ_ONLY` in its `stores.env`: sccache
([S3 settings](https://github.com/mozilla/sccache/blob/v0.22.0/docs/S3.md)) then reads the S3 store and skips it on writes,
and what the host compiles stays on its disk and in Redis. Restart the service to apply it; remove the line to undo it.
Any value but `READ_ONLY` and `READ_WRITE` is refused: the service does not start (its journal says why).

Measured on one Linux host on 2026-12-31 with sccache 0.22.0 and rustc 1.101.0, a small crate with 13 crates to store, each
run with an empty disk cache and four jobs, on a busy host:

| Case | Result |
|---|---|
| first folder | 13 compiled, 13.8 s |
| second folder | 13 of 13 from Redis, 2.7 s |
| no store reachable | builds, disk alone |
| the server is killed while crates compile, six times | builds each time |
| something that is no sccache holds the port | builds; with sccache itself as the wrapper every build failed |

- **On the host of the store** the LAN addresses do not answer from the host itself, only loopback and the tailnet name do. The
  file should name loopback first.
- **No incremental compilation**, because sccache stores no crate that is compiled so. A build after a small edit compiles the whole
  crate again. Whoever edits one large crate all day sets `incremental = true` in `~/.cargo/config.toml`; dependencies still come
  from the store.
- **Not covered:** a server that takes the connection and never answers. The build then waits. `systemctl --user restart
  fleet-sccache` ends that.
- **A store that comes back** is used after the next start of the service, not before.
- A build with a wrapper or a server port of its own, such as a CI runner's or a push relay's, is not touched.
- The key prefix is `sccache/`. For the reason to use one prefix everywhere see [One prefix](#one-prefix).

Tests: [Tests/linux/install.test.sh](../Tests/linux/install.test.sh), 42 cases with home folders and programs of their own.

## One prefix

A store keeps each result under a prefix, and two prefixes never share one. Some Windows hosts used `cargotools`, other
builds and the Linux hosts `sccache`. Use `"keyPrefix": "sccache"` in `~/.config/cargotools/sccache-remote.json` on every
host. The change makes each host's first build ask the store anew; the old entries age out.

## Store service

`tools/Install-SccacheRemoteStore.ps1` (elevated) installs Redis for Windows as the `sccache-redis` service
(virtual account `NT SERVICE\sccache-redis`, delayed auto-start, restart on failure), with:

- data and ACL files under `-DataDir` on a non-system volume. Each folder's whole access list is replaced
  before anything is written: SYSTEM and Administrators full, the service account read (`ops`, the data root)
  or modify (`data`, where the snapshot lives), nothing else, and Administrators as owner. Files below `ops`
  and `data` are reset to inherit only that, with Administrators as their owner too (an owner can always
  rewrite an access list, and a reinstall overwrites `ops` files in place). The reset never enters or changes a junction or symbolic link,
  because the service can write `data` and could plant one there; `icacls /reset /T` was measured to reset
  the files behind a junction even with `/L`. The data root is set without that reset, so the live `data`
  folder never loses its write access during a reinstall;
- the default user off, `sccache-rw` and `sccache-ro` users from SHA-256 password digests (the passwords are
  never written to the host);
- `bind` limited to loopback and the named LAN and tailnet interfaces, and a firewall rule scoped to the named
  fleet hosts and addresses. Windows Firewall allow rules add up, so any broader allow rule on the host also
  admits the port. On the current store host that includes a tailnet-wide rule and a rule for one LAN /24, so the
  firewall alone is not the boundary. The Redis ACL users and their passwords are the control that always
  applies; only a block rule would narrow the firewall further;
- a SYSTEM task, `sccache-redis-bind-check`, that runs at startup and every 15 minutes. It rewrites `bind`
  when a preferred interface address changes, and restarts only this service when a wanted address is not
  listening. It does not restart while nothing listens yet (the store is still loading its snapshot), starts
  the service only when it is Stopped (a start or stop already in progress is left to service control), and
  does nothing when the config has no `bind` line. Its log, `bind-check.log`, is in the ops folder, which the
  service account cannot write;
- the job-object bound described under "Memory and priority bound" above. The job's own access list admits
  only SYSTEM and Administrators, and the store process holds a query-only handle to it, so it cannot lift its
  own limits. When the job name already exists, the watchdog and installer use that job only if its access list
  admits nobody else and its owner is SYSTEM or Administrators: the service account may create global objects
  and could otherwise create the name first, with a wide list or with itself as owner (an owner can always
  rewrite the list). It cannot make another account the owner, so a job it created, and any handle it kept to
  that job, is refused. A job that cannot be opened (access denied) is reported as an error, never as "no job".

  **Upgrade note.** A job created by an earlier version of this code has the creating account's default access
  list. If that list names any other account (an interactive installer's logon SID, for example), or its owner
  is neither SYSTEM nor Administrators, the new watchdog refuses the job and logs it until the store restarts. Restarting the service ends the old job with
  its process; the next watchdog run creates the job with the expected list. Check the access list first with
  `Get-SccacheStoreJobSddl -JobName 'Global\CargoTools-sccache-redis'` (elevated, after dot-sourcing
  `tools/SccacheRemoteStoreLib.ps1`). It shows the access list only, not the owner; a refused owner shows up
  in `bind-check.log` as a `job bound failed` line that contains `already exists with owner <SID>`.

Rerunning the installer reconciles an existing service: binary path, start type, account, description,
restart actions, SID type and dependencies are all set again, and each `sc.exe` call is checked. The service
depends on Tcpip only, not on Tailscale: with that dependency a Tailscale upgrade on the store host stopped the
store for LAN clients as well (2026-12-11). The bind watchdog adds the tailnet address once it exists. `-Uninstall`
waits for the service to reach Stopped (the Redis wrapper's stop is often reported as failed although it
completes), releases its own service handles, and checks the delete. Pass the same `-Port` as the install when
it was not 6390: the firewall rule's name carries the port.

Traffic to the store is plain Redis protocol, not TLS. The ACL passwords are sent in the clear on the LAN, and
a host on the path could read or replace cache entries. A replaced entry is a compiled object that a client
links into its build, so poisoning the store means running code on every host that reads it. The boundary is
the private LAN and tailnet plus the ACL users. Moving one host to the tailnet endpoint protects only that
host's traffic: while any host sends the shared `sccache-rw` password across the LAN, someone who captures
it can write entries that tailnet-only hosts then read. Closing that needs every read-write host on the
tailnet (or TLS), which is an owner decision, not a default.

## Rollback

On a client host:

1. Set `"enabled": false` in `~/.config/cargotools/sccache-remote.json`. Deleting the file is not enough: a
   build that sees no host config leaves a generated config that uses the store alone (see "Host config").
2. Run one wrapped build. CargoTools rewrites the generated config disk-only (the password leaves the disk)
   and removes `SCCACHE_CONF` from the session. A shared server that still runs the store keeps running: when
   nothing is compiling, restart it with `$env:SCCACHE_SERVER_PORT = '<port>'; Start-SccacheServer -Force` (see
   "Unreachable store", item 3).
3. Optionally delete the host config, and remove the user `SCCACHE_CONF` variable and the password file.

On the store host: `tools/Install-SccacheRemoteStore.ps1 -Uninstall` removes the service, firewall rule and
task; add `-RemoveData` to delete the snapshot and ACL files.
