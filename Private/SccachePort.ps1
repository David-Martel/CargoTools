#requires -Version 5.1

Set-StrictMode -Version Latest

<#
.SYNOPSIS
    Resolve a usable sccache server port, avoiding Windows "excluded port ranges".

.DESCRIPTION
    Windows reserves TCP port ranges for Hyper-V / WSL / WinNAT (visible via
    `netsh int ipv4 show excludedportrange protocol=tcp`). If SCCACHE_SERVER_PORT lands inside one
    of these ranges, `sccache --start-server` fails with os error 10013
    ("An attempt was made to access a socket in a way forbidden by its access permissions") and every
    cached build silently runs uncached or fails. The reserved ranges shift across reboots / Windows
    updates, so a once-good port (e.g. 14400) can become blocked later.

    This function validates the desired port against the live exclusion table and, if it is reserved,
    returns the first free port in a safe band. On non-Windows hosts or if netsh is unavailable it
    still checks whether the requested port can be used locally.

.PARAMETER DesiredPort
    The configured/default sccache server port (string, e.g. from $env:SCCACHE_SERVER_PORT).

.OUTPUTS
    [string] a port guaranteed (best-effort) not to be in a Windows excluded range.
#>
function Get-SccachePortStateFile {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$CacheRoot)
    return (Join-Path $CacheRoot 'sccache\resolved-port.txt')
}

function Resolve-FreeSccachePort {
    <#
    .DESCRIPTION
    Beyond avoiding Windows-excluded port ranges (see below), this also converges every
    session on this machine onto ONE shared sccache server instead of each independently
    resolving its own port. Reproduced 2026-07-24: with no shared state, concurrent agent
    sessions each ran their own scan-for-a-free-port logic, landed on DIFFERENT ports, and
    each started its OWN sccache server - 4 simultaneous server processes observed, plus
    "os error 10048" (two servers racing to bind the same port) and repeated client
    "timed out" errors in T:\RustCache\sccache\error.log from clients whose server had
    since been replaced/killed by another session's consolidation attempt.

    Fix: persist the resolved port to $CacheRoot\sccache\resolved-port.txt. A new session
    checks that file FIRST and reuses it if a healthy server already answers there -
    skipping the scan entirely - so the whole machine converges on one server. Only when
    there's no persisted port, or the persisted server isn't responding, does this fall
    back to the original excluded-range scan, and it then persists whatever it finds for
    the next session to reuse. This is deliberately best-effort/racy under concurrent
    first-run (two sessions starting at the exact same instant could still pick different
    ports once) - not worth a cross-process lock for a cache-warming optimization; it
    self-corrects on the next call once the file exists.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$DesiredPort,
        [string]$CacheRoot
    )

    # State is opt-in: direct callers without a cache root retain their requested
    # port and do not read or change another workspace's machine-wide state.
    $stateFile = if ($CacheRoot) { Get-SccachePortStateFile -CacheRoot $CacheRoot } else { $null }

    # A healthy server already answering on the configured port wins over persisted state.
    # Otherwise a stale resolved-port.txt (a port once picked while the configured one looked
    # busy) diverts every build to a second, empty server while the shared one sits idle.
    $configuredPort = 0
    if ([int]::TryParse($DesiredPort, [ref]$configuredPort) -and $configuredPort -gt 0 -and $configuredPort -le 65535 -and
        (Test-SccacheEndpointListening -Port $configuredPort) -and (Test-SccacheHealth -Port $configuredPort).Healthy) {
        if ($stateFile) {
            try {
                $stateDir = Split-Path -Parent $stateFile
                if (-not (Test-Path -LiteralPath $stateDir)) { New-Item -ItemType Directory -Path $stateDir -Force | Out-Null }
                [System.IO.File]::WriteAllText($stateFile, "$configuredPort", [System.Text.UTF8Encoding]::new($false))
            } catch {
                Write-Verbose "Could not persist sccache port: $($_.Exception.Message)"
            }
        }
        return "$configuredPort"
    }

    if ($stateFile -and (Test-Path -LiteralPath $stateFile)) {
        try {
            $persisted = (Get-Content -LiteralPath $stateFile -Raw -ErrorAction Stop).Trim()
            $persistedPort = 0
            if ([int]::TryParse($persisted, [ref]$persistedPort) -and $persistedPort -gt 0 -and $persistedPort -le 65535) {
                if (Test-SccachePortAvailable -Port $persistedPort) {
                    return "$persistedPort"
                }
            }
        } catch {
            # Corrupt/unreadable state file - fall through to a fresh resolve below.
            Write-Verbose "Could not reuse persisted sccache port: $($_.Exception.Message)"
        }
    }

    $port = 0
    if (-not [int]::TryParse($DesiredPort, [ref]$port) -or $port -le 0 -or $port -gt 65535) { $port = 4400 }

    # Parse the live Windows TCP exclusion table. If unavailable, a local bind
    # check still detects occupied ports before selecting or persisting one.
    $ranges = @()
    try {
        $rows = & netsh int ipv4 show excludedportrange protocol=tcp 2>$null
        foreach ($line in $rows) {
            if ($line -match '^\s*(\d+)\s+(\d+)\s*$') {
                $ranges += [pscustomobject]@{ Start = [int]$Matches[1]; End = [int]$Matches[2] }
            }
        }
    } catch {
        Write-Verbose 'Windows port exclusions unavailable; checking local port availability.'
    }

    $resolved = $null
    if (
        -not (Test-SccachePortExcluded -Port $port -Ranges $ranges) -and
        (Test-SccachePortAvailable -Port $port)
    ) {
        $resolved = "$port"
    } else {
        foreach ($candidate in 4200..4599) {
            if (
                -not (Test-SccachePortExcluded -Port $candidate -Ranges $ranges) -and
                (Test-SccachePortAvailable -Port $candidate)
            ) {
                Write-Warning ("CargoTools: sccache port {0} is unavailable or in a Windows excluded port range; using free port {1} instead." -f $port, $candidate)
                $resolved = "$candidate"
                break
            }
        }
    }

    if ($resolved) {
        if ($stateFile) {
            try {
                $stateDir = Split-Path -Parent $stateFile
                if (-not (Test-Path -LiteralPath $stateDir)) { New-Item -ItemType Directory -Path $stateDir -Force | Out-Null }
                [System.IO.File]::WriteAllText($stateFile, $resolved, [System.Text.UTF8Encoding]::new($false))
            } catch {
                # Best-effort persistence; a failure here just means the next session re-scans.
                Write-Verbose "Could not persist sccache port: $($_.Exception.Message)"
            }
        }
        return $resolved
    }

    # No free port found in the preferred band; surface the original and let sccache report the bind
    # failure loudly rather than picking an arbitrary high port.
    Write-Warning ("CargoTools: sccache port {0} is excluded and no free port was found in 4200-4599." -f $port)
    return "$port"
}

function Test-SccachePortAvailable {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][ValidateRange(1, 65535)][int]$Port
    )

    $listener = $null
    try {
        $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $Port)
        $listener.Start()
        return $true
    } catch {
        try {
            # A failed bind is reusable only when this exact endpoint responds.
            # Native stats can return synthetic success without a cache server.
            return (Test-SccacheHealth -Port $Port).Healthy
        } catch {
            return $false
        }
    } finally {
        if ($listener) { $listener.Stop() }
    }
}

function Test-SccachePortExcluded {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][int]$Port,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Ranges
    )
    foreach ($r in $Ranges) {
        if ($Port -ge $r.Start -and $Port -le $r.End) { return $true }
    }
    return $false
}

function Get-CargoConfigForcedSccachePort {
    <#
    .SYNOPSIS
    The SCCACHE_SERVER_PORT that $CargoHome's cargo config forces on every build, or $null.
    .DESCRIPTION
    cargo applies an `[env]` entry with `force = true` over the process environment, so rustc, and the sccache
    client it runs, use that port whatever CargoTools put in SCCACHE_SERVER_PORT (issue #51). Without `force`
    cargo keeps the process value, which CargoTools always sets, so only forced entries matter. Both spellings are
    read: `SCCACHE_SERVER_PORT = { value = "4810", force = true }` under `[env]`, and an
    `[env.SCCACHE_SERVER_PORT]` table. When both `config` and `config.toml` exist cargo uses `config`, so it is
    read first. Project `.cargo/config.toml` files are not read.
    Returns @{ Port = '<n>'; Path = '<file>' }.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$CargoHome)
    if (-not $CargoHome) { return $null }
    foreach ($name in 'config', 'config.toml') {
        $path = Join-Path $CargoHome $name
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        try {
            $sections = Read-TomlSections -Path $path
        } catch {
            Write-Verbose "Could not read $path for a forced SCCACHE_SERVER_PORT: $($_.Exception.Message)"
            return $null
        }
        $value = $null
        $forced = $false
        $table = $sections['env.SCCACHE_SERVER_PORT']
        if ($table) {
            $value = [string]$table['value']
            $forced = [string]$table['force'] -eq 'True'
        } elseif ($sections['env'] -and $sections['env'].Contains('SCCACHE_SERVER_PORT')) {
            $raw = [string]$sections['env']['SCCACHE_SERVER_PORT']
            $forced = $raw -match '^\s*\{.*\bforce\s*=\s*true\b'
            if ($raw -match '\bvalue\s*=\s*"(?<v>[^"]*)"') { $value = $Matches['v'] }
        }
        $port = 0
        if ($forced -and [int]::TryParse($value, [ref]$port) -and $port -ge 1 -and $port -le 65535) {
            return @{ Port = "$port"; Path = $path }
        }
        # cargo reads only the first of the two files, so the other one cannot force anything.
        return $null
    }
    return $null
}

# The port CargoTools itself last wrote to SCCACHE_SERVER_PORT. A value that differs from it was set by the
# caller; a value equal to it is ours and may be re-resolved on the next Initialize-CargoEnv call.
$script:CargoToolsAssignedSccachePort = $null

function Set-SccacheServerPortEnv {
    <#
    .SYNOPSIS
    Chooses SCCACHE_SERVER_PORT for this session without overriding an explicit choice.
    .DESCRIPTION
    A port the caller set explicitly is kept as is. The shared-server convergence in
    Resolve-FreeSccachePort (the persisted resolved-port.txt) is only for the default: applied to an
    explicit private port it silently re-pointed the session at the machine-wide server, so a later
    `sccache --stop-server` stopped that server (port 4810, 2026-11), and it overwrote the shared state file
    with the private port. An explicit port is still checked, with no cache root so no state is read or
    written; if it is excluded or occupied by something that is not sccache, it is kept anyway and a warning
    says what CargoTools would have chosen (the build then falls back to running without sccache).

    A port that $CargoHome's cargo config forces (Get-CargoConfigForcedSccachePort) wins over both: cargo hands
    it to rustc whatever this function chooses, so managing any other port checks, restarts and stamps a server
    no compile uses (issue #51). An explicit port that differs from it is overridden with a warning. The forced
    port is not written to the shared state file.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$DefaultPort,
        [Parameter(Mandatory)][string]$CacheRoot,
        [string]$CargoHome,
        [switch]$SkipValidation
    )

    $current = $env:SCCACHE_SERVER_PORT
    $explicit = [bool]$current -and ($current -ne $script:CargoToolsAssignedSccachePort)

    $forced = if ($CargoHome) { Get-CargoConfigForcedSccachePort -CargoHome $CargoHome } else { $null }
    if ($forced) {
        if ($explicit -and $current -ne $forced.Port) {
            Write-Warning "SCCACHE_SERVER_PORT=$current is set, but $($forced.Path) forces $($forced.Port) on every cargo build; using $($forced.Port) so CargoTools manages the server rustc uses. Remove one of the two settings."
        } else {
            Write-Verbose "sccache port $($forced.Port) is forced by $($forced.Path)."
        }
        $env:SCCACHE_SERVER_PORT = $forced.Port
        $script:CargoToolsAssignedSccachePort = $forced.Port
        if ($SkipValidation) { return }
        $checked = Resolve-FreeSccachePort -DesiredPort $forced.Port -WarningAction SilentlyContinue
        if ($checked -ne $forced.Port) {
            Write-Warning "sccache port $($forced.Port), forced by $($forced.Path), is not free or not sccache; keeping it because cargo will use it (CargoTools would have used $checked)."
        }
        return
    }
    if (-not $current) {
        $env:SCCACHE_SERVER_PORT = $DefaultPort
        $script:CargoToolsAssignedSccachePort = $DefaultPort
    }
    if ($SkipValidation) { return }

    if ($explicit) {
        $checked = Resolve-FreeSccachePort -DesiredPort $env:SCCACHE_SERVER_PORT -WarningAction SilentlyContinue
        if ($checked -ne $env:SCCACHE_SERVER_PORT) {
            Write-Warning "SCCACHE_SERVER_PORT=$($env:SCCACHE_SERVER_PORT) is set explicitly but is not free or not sccache; keeping it (CargoTools would have used $checked)."
        }
        return
    }

    $env:SCCACHE_SERVER_PORT = Resolve-FreeSccachePort -DesiredPort $env:SCCACHE_SERVER_PORT -CacheRoot $CacheRoot
    $script:CargoToolsAssignedSccachePort = $env:SCCACHE_SERVER_PORT
}
