#Requires -Version 5.1
<#
.SYNOPSIS
    Optional remote level for the shared sccache server: a fleet store (Redis) behind the local disk cache.
.DESCRIPTION
    When a host has a local remote-cache config (Config/sccache-remote.example.json shows the shape;
    docs/remote-sccache.md the setup), Initialize-CargoEnv calls Set-SccacheRemoteEnv. It:
      1. decides whether the store answers: a short TCP probe of the configured endpoints, its verdict
         cached for a few seconds, and a store that answered before is dropped only after two misses in a row;
      2. writes an owner-only sccache config file: a multi-level chain (local disk, then the store) when the
         store answers, local disk only when it does not;
      3. points SCCACHE_CONF at that file and sets SCCACHE_BASEDIRS / SCCACHE_BASEDIRS_VERBATIM_ENV_DEPS so
         that hosts with different CARGO_HOME and checkout paths share keys.
    Start-SccacheServer then compares the running server with that file and restarts it, under the startup
    lock, when they disagree, or when the host was rolled back while the server still uses the store.

    The probe exists because a dead store is expensive: with sccache 0.21.0 every local-cache miss waits for
    the store's IO timeout, and with no timeout a black-holed store made server start take 10 s and the build
    fail (docs/remote-sccache.md, "Unreachable store"). The password never enters the process environment;
    it lives only in the password file and in the generated config, both readable by the owner alone.

    State files (generated config, server stamp, probe verdict) live in Get-SccacheRemoteStateDir, which
    CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR overrides; tests point it at TestDrive so they never touch a host's
    real files.
#>

$script:SccacheRemoteState = $null
# The SCCACHE_BASEDIRS value this module set last. A caller's own value is kept; ours is recomputed on each
# build, since one session can build several checkouts.
$script:SccacheRemoteBasedirs = $null
# A probe verdict younger than this is reused, so back-to-back wrapper calls do not each pay the probe.
$script:SccacheRemoteProbeTtlSeconds = 20
# A store that answered before is dropped only after this many consecutive failed probes.
$script:SccacheRemoteMissesToDrop = 2
# Name lookup used by the probe; returns a Task[IPAddress[]]. Tests replace it to simulate a stalled resolver.
$script:SccacheRemoteDnsLookup = { param([string]$HostName) [System.Net.Dns]::GetHostAddressesAsync($HostName) }
# TCP connect used by the probe; returns a Task. Tests replace it to give a loopback listener a measurable delay,
# which a real loopback connect never has.
$script:SccacheRemoteConnect = { param([System.Net.Sockets.TcpClient]$Client, [System.Net.IPAddress]$Address, [int]$Port) $Client.ConnectAsync($Address, $Port) }
# A store that rejected the server's start but then gave way to another store is not tried again for this long,
# so the shared server is not restarted on every build.
$script:SccacheRemoteSuspectSeconds = 300

function Get-SccacheRemoteConfigPath {
    if ($env:CARGOTOOLS_SCCACHE_REMOTE_CONFIG) { return $env:CARGOTOOLS_SCCACHE_REMOTE_CONFIG }
    return Join-Path (Join-Path (Join-Path $HOME '.config') 'cargotools') 'sccache-remote.json'
}

function Get-SccacheRemoteStateDir {
    if ($env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR) { return $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR }
    if ($env:LOCALAPPDATA) { return Join-Path $env:LOCALAPPDATA 'CargoTools' }
    return Join-Path (Join-Path $HOME '.config') 'cargotools'
}

function Get-SccacheRemoteGeneratedConfPath { Join-Path (Get-SccacheRemoteStateDir) 'sccache-remote.conf' }
# One stamp per server port: a private server (another SCCACHE_SERVER_PORT) must not overwrite the shared
# server's record, or the shared server stops noticing credential and endpoint changes.
function Get-SccacheRemoteStampPath([int]$Port) { Join-Path (Get-SccacheRemoteStateDir) "sccache-remote.server.$Port.json" }
function Get-SccacheRemoteStampFile { @(Get-ChildItem -LiteralPath (Get-SccacheRemoteStateDir) -Filter 'sccache-remote.server.*.json' -File -ErrorAction SilentlyContinue) }
function Get-SccacheRemoteProbePath { Join-Path (Get-SccacheRemoteStateDir) 'sccache-remote.probe.json' }

function Resolve-SccacheRemoteUserPath {
    param([string]$Path)
    if (-not $Path) { return $null }
    if ($Path -eq '~' -or $Path.StartsWith('~/') -or $Path.StartsWith('~\')) {
        return Join-Path $HOME $Path.Substring([Math]::Min(2, $Path.Length))
    }
    return $Path
}

function Read-SccacheRemoteJson {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    # Shared read, so a concurrent atomic replace of the probe or stamp file does not hit a sharing violation.
    try { return (Read-SccacheRemoteSharedText -Path $Path | ConvertFrom-Json) } catch { return $null }
}

function Get-SccacheRemoteField {
    # Optional fields: the module runs under StrictMode Latest, where reading an absent property throws.
    param($Object, [string]$Name, $Default)
    if ($null -eq $Object) { return $Default }
    $p = $Object.PSObject.Properties[$Name]
    if ($p -and $null -ne $p.Value -and "$($p.Value)" -ne '') { return $p.Value }
    return $Default
}

function ConvertTo-SccacheRemoteEndpoint {
    # "host:port" strings -> endpoint objects tagged with their store. Returns $null for a malformed entry.
    param($Raw, [string]$StoreName, [int]$Priority, [string]$Path)
    $parsed = [System.Collections.Generic.List[object]]::new()
    foreach ($e in @($Raw)) {
        if (-not $e) { continue }
        if ([string]$e -notmatch '^(?<host>\[[^\]]+\]|[^:\[\]]+):(?<port>\d{1,5})$' -or [int]$Matches['port'] -notin 1..65535) {
            Write-Warning "[sccache-remote] Endpoint '$e' of store '$StoreName' in $Path must be host:port; that store is skipped."
            return $null
        }
        $parsed.Add([pscustomobject]@{ Host = $Matches['host'].Trim('[', ']'); Port = [int]$Matches['port']; Store = $StoreName; Priority = $Priority })
    }
    # The leading comma keeps a one-element (or empty) array an array on its way out of the function.
    return ,$parsed.ToArray()
}

function Get-SccacheRemoteConfig {
    <#
    .SYNOPSIS
    Reads and validates the host's remote-cache config. Returns $null when none is configured or it is off.
    .DESCRIPTION
    Two shapes. The original one describes a single store with top-level endpoints, username, passwordFile and
    keyPrefix; it is read as a store named "default". The fleet shape adds a "stores" array, each entry with its
    own name, priority, endpoints, credentials and key prefix, so one file can be copied unchanged to every host.
    A store this host cannot use (no password file here, a backend this module does not implement, a malformed
    endpoint) is skipped and listed in .Skipped; it never turns the other stores off. The level is off only when
    no store is usable. The top-level Endpoints, Username, PasswordFile, ReadOnly, KeyPrefix and IoTimeoutSecs
    are the first store's values, kept for callers of the original shape; Endpoints holds every store's.
    #>
    [CmdletBinding()]
    param([string]$Path = (Get-SccacheRemoteConfigPath))

    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try {
        $raw = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    } catch {
        Write-Warning "[sccache-remote] Ignoring unreadable config ${Path}: $($_.Exception.Message)"
        return $null
    }
    if ($null -eq $raw) { return $null }
    if (-not [bool](Get-SccacheRemoteField $raw 'enabled' $true)) { return $null }

    try {
        $defaultIo = [int](Get-SccacheRemoteField $raw 'ioTimeoutSecs' 1)
        $preflight = [int](Get-SccacheRemoteField $raw 'preflightTimeoutMs' 400)
    } catch {
        Write-Warning "[sccache-remote] ioTimeoutSecs and preflightTimeoutMs in $Path must be whole numbers; remote level disabled."
        return $null
    }

    $storeRaws = @(Get-SccacheRemoteField $raw 'stores' @())
    $legacy = ($storeRaws.Count -eq 0)
    if ($legacy) { $storeRaws = @($raw) }

    $stores = [System.Collections.Generic.List[object]]::new()
    $skipped = [System.Collections.Generic.List[object]]::new()
    $seen = @{}
    $order = 0
    foreach ($sr in $storeRaws) {
        $order++
        $name = [string](Get-SccacheRemoteField $sr 'name' $(if ($legacy) { 'default' } else { "store$order" }))
        if ($seen.ContainsKey($name)) {
            Write-Warning "[sccache-remote] Store name '$name' appears twice in $Path; the second entry is skipped."
            $skipped.Add([pscustomobject]@{ Store = $name; Reason = 'duplicate name' }); continue
        }
        $seen[$name] = $true
        if (-not [bool](Get-SccacheRemoteField $sr 'enabled' $true)) {
            $skipped.Add([pscustomobject]@{ Store = $name; Reason = 'disabled in the config' }); continue
        }
        $backend = [string](Get-SccacheRemoteField $sr 'backend' 'redis')
        if ($backend -ne 'redis') {
            Write-Warning "[sccache-remote] Unsupported backend '$backend' for store '$name' in $Path; only 'redis' is implemented."
            $skipped.Add([pscustomobject]@{ Store = $name; Reason = "backend '$backend' is not implemented" }); continue
        }
        try { $priority = [int](Get-SccacheRemoteField $sr 'priority' 100) } catch {
            Write-Warning "[sccache-remote] priority of store '$name' in $Path must be a whole number; remote level disabled."
            return $null
        }
        $endpoints = ConvertTo-SccacheRemoteEndpoint -Raw (Get-SccacheRemoteField $sr 'endpoints' @()) -StoreName $name -Priority $priority -Path $Path
        if ($null -eq $endpoints) { $skipped.Add([pscustomobject]@{ Store = $name; Reason = 'malformed endpoint' }); continue }
        if (@($endpoints).Count -eq 0) {
            Write-Warning "[sccache-remote] Store '$name' in $Path lists no endpoints; that store is skipped."
            $skipped.Add([pscustomobject]@{ Store = $name; Reason = 'no endpoints' }); continue
        }
        $passwordFile = Resolve-SccacheRemoteUserPath ([string](Get-SccacheRemoteField $sr 'passwordFile' ''))
        if (-not $passwordFile -or -not (Test-Path -LiteralPath $passwordFile -PathType Leaf)) {
            Write-Verbose "[sccache-remote] Password file of store '$name' not found on this host; store skipped."
            $skipped.Add([pscustomobject]@{ Store = $name; Reason = 'password file not found on this host' }); continue
        }
        try {
            $passwordText = "$(Get-Content -LiteralPath $passwordFile -Raw -ErrorAction Stop)"
        } catch {
            $skipped.Add([pscustomobject]@{ Store = $name; Reason = 'password file cannot be read' }); continue
        }
        if (-not $passwordText.Trim()) {
            $skipped.Add([pscustomobject]@{ Store = $name; Reason = 'password file is empty' }); continue
        }
        $passwordText = $null
        try { $io = [int](Get-SccacheRemoteField $sr 'ioTimeoutSecs' $defaultIo) } catch {
            Write-Warning "[sccache-remote] ioTimeoutSecs of store '$name' in $Path must be a whole number; remote level disabled."
            return $null
        }
        $stores.Add([pscustomobject]@{
            Name          = $name
            Backend       = $backend
            Priority      = $priority
            Order         = $order
            Endpoints     = $endpoints
            Username      = [string](Get-SccacheRemoteField $sr 'username' '')
            PasswordFile  = $passwordFile
            ReadOnly      = [bool](Get-SccacheRemoteField $sr 'readOnly' $false)
            KeyPrefix     = [string](Get-SccacheRemoteField $sr 'keyPrefix' 'sccache')
            IoTimeoutSecs = [Math]::Max(1, $io)
        })
    }
    if ($stores.Count -eq 0) {
        # The common reason on a fresh host is a missing password file; say which stores and why, never a path value.
        $why = ($skipped | ForEach-Object { "$($_.Store): $($_.Reason)" }) -join '; '
        Write-Warning "[sccache-remote] $Path has no usable store on this host ($why); remote level disabled."
        return $null
    }
    $first = $stores[0]
    [pscustomobject]@{
        Path               = $Path
        Backend            = $first.Backend
        Stores             = $stores.ToArray()
        Skipped            = $skipped.ToArray()
        Endpoints          = @($stores | ForEach-Object { $_.Endpoints })
        Username           = $first.Username
        PasswordFile       = $first.PasswordFile
        ReadOnly           = $first.ReadOnly
        KeyPrefix          = $first.KeyPrefix
        IoTimeoutSecs      = $first.IoTimeoutSecs
        PreflightTimeoutMs = [Math]::Min(60000, [Math]::Max(50, $preflight))
        VerbatimEnvDeps    = [string](Get-SccacheRemoteField $raw 'verbatimEnvDeps' 'CARGO_MANIFEST_DIR,CARGO_MANIFEST_PATH')
    }
}

function Test-SccacheRemoteEndpoint {
    <#
    .SYNOPSIS
    Returns the best store endpoint that accepts a TCP connection within the timeout, with the measured latency.
    .DESCRIPTION
    All candidate addresses are probed at once, so the total wait is at most one timeout. The choice is made in
    this order:
      1. Priority. An endpoint's Priority (its store's, lower is preferred; absent counts as equal) is the first
         key: a less preferred store is considered only when every more preferred one has finished without
         answering.
      2. The address in use. Within a priority, -PreferAddress (the address already in use, so a working server
         is not restarted because another store is a few milliseconds faster) wins whenever it answers.
      3. Measured latency. Without an answering address in use, the store whose first answering endpoint
         connected fastest wins. A store's own endpoints stay in configuration order (LAN name before tailnet
         name): its first endpoint that answers represents it.
    A probe that never finishes does not delay a decision that no more preferred probe can still change. Returns
    $null when nothing answers. The result is the endpoint (Address, Port, Host, and Store, Priority when the
    caller supplied them) plus LatencyMs, the time from starting that connect to seeing it finish (name lookups
    are not counted), and Probed, one
    record per probed address with Ok = $true, $false, or $null for a probe still pending at the decision.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object[]]$Endpoint,
        [ValidateRange(1, 60000)][int]$TimeoutMs = 400,
        [string]$PreferAddress
    )

    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    # All name lookups start at once and get at most half the budget, so one stalled name (a LAN name while
    # off-site) cannot use up the time a later endpoint needs to connect.
    $lookups = @(foreach ($ep in $Endpoint) {
        $ip = $null
        if ([System.Net.IPAddress]::TryParse($ep.Host, [ref]$ip)) {
            [pscustomobject]@{ Endpoint = $ep; Addresses = @($ip); Task = $null }
        } else {
            $task = $null
            try { $task = & $script:SccacheRemoteDnsLookup $ep.Host } catch { Write-Verbose "[sccache-remote] $($ep.Host) did not resolve: $($_.Exception.Message)" }
            [pscustomobject]@{ Endpoint = $ep; Addresses = @(); Task = $task }
        }
    })
    $dnsTasks = [System.Threading.Tasks.Task[]]@($lookups | Where-Object { $_.Task } | ForEach-Object { $_.Task })
    if ($dnsTasks.Count -gt 0) {
        try { $null = [System.Threading.Tasks.Task]::WaitAll($dnsTasks, [Math]::Max(1, [int]($TimeoutMs / 2))) } catch { Write-Verbose '[sccache-remote] a name lookup failed' }
    }
    $connectDeadlineMs = [Math]::Max($TimeoutMs, [int]$clock.ElapsedMilliseconds + [int]($TimeoutMs / 2))
    $candidates = [System.Collections.Generic.List[object]]::new()
    $seq = 0
    foreach ($l in $lookups) {
        $ep = $l.Endpoint
        $addresses = $l.Addresses
        if ($l.Task) {
            if ($l.Task.Status -eq [System.Threading.Tasks.TaskStatus]::RanToCompletion) { $addresses = @($l.Task.Result) }
            elseif ($l.Task.IsFaulted) { $null = $l.Task.Exception; Write-Verbose "[sccache-remote] $($ep.Host) did not resolve" }
            else { Write-Verbose "[sccache-remote] $($ep.Host) did not resolve within the probe budget" }
        }
        foreach ($a in $addresses) {
            if ($a.AddressFamily -in [System.Net.Sockets.AddressFamily]::InterNetwork, [System.Net.Sockets.AddressFamily]::InterNetworkV6) {
                $seq++
                $candidates.Add([pscustomobject]@{
                    Address  = $a; Port = [int]$ep.Port; Host = $ep.Host
                    Store    = [string](Get-SccacheRemoteField $ep 'Store' '')
                    Priority = [int](Get-SccacheRemoteField $ep 'Priority' 0)
                    Seq      = $seq
                })
            }
        }
    }
    if ($candidates.Count -eq 0) { return $null }

    # Probe order: priority, then configuration order. Stores of one priority are then raced on latency.
    $ordered = @($candidates | Sort-Object -Property Priority, Seq)
    $probes = [System.Collections.Generic.List[object]]::new()
    $winner = $null
    try {
        foreach ($c in $ordered) {
            # A candidate whose socket cannot be made (an IPv6 address on an IPv4-only host) is skipped, not fatal.
            $client = $null
            try {
                $client = New-Object System.Net.Sockets.TcpClient ($c.Address.AddressFamily)
                $started = [int]$clock.ElapsedMilliseconds
                $probes.Add([pscustomobject]@{ Candidate = $c; Client = $client; Task = (& $script:SccacheRemoteConnect $client $c.Address $c.Port); Started = $started; Done = $false; Ok = $false; LatencyMs = $null })
            } catch {
                if ($client) { $client.Dispose() }
                Write-Verbose "[sccache-remote] cannot probe $($c.Address): $($_.Exception.Message)"
            }
        }
        # Stores in probe order, each with its probes in configuration order. Endpoints with no store name (a
        # caller that passes plain endpoints) form one store, which keeps the original configuration-order rule.
        $groups = [System.Collections.Generic.List[object]]::new()
        $byKey = @{}
        foreach ($p in $probes) {
            $key = "$($p.Candidate.Priority)|$($p.Candidate.Store)"
            if (-not $byKey.ContainsKey($key)) {
                $g = [pscustomobject]@{ Priority = $p.Candidate.Priority; Probes = [System.Collections.Generic.List[object]]::new(); First = $groups.Count }
                $byKey[$key] = $g; $groups.Add($g)
            }
            $byKey[$key].Probes.Add($p)
        }
        if ($PreferAddress) {
            # Within a store the address in use is tried first, so a working server is not restarted because DNS
            # or configuration order would put another address of the same store ahead of it.
            foreach ($g in $groups) {
                $first = @($g.Probes | Where-Object { "$($_.Candidate.Address)" -eq $PreferAddress })
                if ($first.Count -gt 0) {
                    $rest = @($g.Probes | Where-Object { "$($_.Candidate.Address)" -ne $PreferAddress })
                    $g.Probes = [System.Collections.Generic.List[object]]::new()
                    foreach ($p in @($first + $rest)) { $g.Probes.Add($p) }
                }
            }
        }
        $resolve = {
            # A store is settled by its first answering endpoint in configuration order, once every earlier
            # endpoint has finished; it has failed when all of its endpoints finished without answering.
            param($Group)
            foreach ($p in $Group.Probes) {
                if (-not $p.Done) { return [pscustomobject]@{ State = 'pending'; Probe = $null } }
                if ($p.Ok) { return [pscustomobject]@{ State = 'ok'; Probe = $p } }
            }
            return [pscustomobject]@{ State = 'failed'; Probe = $null }
        }
        while ($probes.Count -gt 0) {
            foreach ($p in $probes) {
                if (-not $p.Done -and $p.Task.IsCompleted) {
                    $p.Done = $true
                    $p.LatencyMs = [Math]::Max(0, [int]$clock.ElapsedMilliseconds - $p.Started)
                    $p.Ok = ($p.Task.Status -eq [System.Threading.Tasks.TaskStatus]::RanToCompletion -and $p.Client.Connected)
                }
            }
            $decided = $false
            foreach ($prio in @($groups | ForEach-Object { $_.Priority } | Sort-Object -Unique)) {
                $tier = @($groups | Where-Object { $_.Priority -eq $prio })
                $verdicts = @($tier | ForEach-Object { [pscustomobject]@{ Group = $_; V = (& $resolve $_) } })
                $inUse = @($verdicts | Where-Object { $PreferAddress -and @($_.Group.Probes | Where-Object { "$($_.Candidate.Address)" -eq $PreferAddress }).Count -gt 0 })
                if ($inUse.Count -gt 0 -and $inUse[0].V.State -eq 'ok') { $winner = $inUse[0].V.Probe; $decided = $true; break }
                if ($inUse.Count -gt 0 -and $inUse[0].V.State -eq 'pending') { break }
                $answering = @($verdicts | Where-Object { $_.V.State -eq 'ok' } | Sort-Object { $_.V.Probe.LatencyMs }, { $_.Group.First })
                if ($answering.Count -gt 0) { $winner = $answering[0].V.Probe; $decided = $true; break }
                if (@($verdicts | Where-Object { $_.V.State -eq 'pending' }).Count -gt 0) { break }
            }
            if ($decided) { break }
            $pending = [System.Threading.Tasks.Task[]]@($probes | Where-Object { -not $_.Done } | ForEach-Object { $_.Task })
            $remaining = $connectDeadlineMs - [int]$clock.ElapsedMilliseconds
            if ($pending.Count -eq 0 -or $remaining -le 0) { break }
            $null = [System.Threading.Tasks.Task]::WaitAny($pending, $remaining)
        }
        if (-not $winner) {
            # Timed out with more preferred probes still pending: take the best address that did answer.
            foreach ($p in $probes) { if (-not $p.Done -and $p.Task.IsCompleted) { $p.Done = $true; $p.LatencyMs = [Math]::Max(0, [int]$clock.ElapsedMilliseconds - $p.Started); $p.Ok = ($p.Task.Status -eq [System.Threading.Tasks.TaskStatus]::RanToCompletion -and $p.Client.Connected) } }
            $winner = @($probes | Where-Object { $_.Done -and $_.Ok } | Sort-Object { $_.Candidate.Priority }, { $_.LatencyMs }, { $_.Candidate.Seq }) | Select-Object -First 1
        }
        if (-not $winner) { return $null }
        $probed = @($probes | ForEach-Object {
            [pscustomobject]@{
                Store     = $_.Candidate.Store
                Address   = "$($_.Candidate.Address)"
                Port      = $_.Candidate.Port
                Priority  = $_.Candidate.Priority
                Ok        = if ($_.Done) { [bool]$_.Ok } else { $null }
                LatencyMs = if ($_.Done -and $_.Ok) { $_.LatencyMs } else { $null }
            }
        })
        $result = $winner.Candidate | Select-Object -Property Address, Port, Host, Store, Priority
        Add-Member -InputObject $result -NotePropertyName LatencyMs -NotePropertyValue $winner.LatencyMs
        Add-Member -InputObject $result -NotePropertyName Probed -NotePropertyValue $probed
        return $result
    } finally {
        foreach ($p in $probes) {
            $p.Client.Dispose()
            # Observe faults (refused, unreachable) so they are not reported as unobserved task exceptions.
            if ($p.Task.IsFaulted) { $null = $p.Task.Exception }
        }
    }
}

function Get-SccacheRemoteConfigKey {
    # Identity of the configured stores: a cached verdict is reused only for the same stores and endpoints.
    param([Parameter(Mandatory)]$Config)
    $stores = @(Get-SccacheRemoteField $Config 'Stores' @())
    if ($stores.Count -eq 0) { return ($Config.Endpoints | ForEach-Object { "$($_.Host):$($_.Port)" }) -join ',' }
    return (($stores | ForEach-Object { "$($_.Name)@$($_.Priority)=" + (($_.Endpoints | ForEach-Object { "$($_.Host):$($_.Port)" }) -join ',') }) -join ';')
}

function ConvertTo-SccacheRemoteEndpointObject {
    param([string]$Address, [int]$Port, [string]$Store, [int]$Priority = 0, $LatencyMs = $null)
    $ip = $null
    if (-not $Address -or -not $Port -or -not [System.Net.IPAddress]::TryParse($Address, [ref]$ip)) { return $null }
    [pscustomobject]@{ Address = $ip; Port = $Port; Host = $Address; Store = $Store; Priority = $Priority; LatencyMs = $LatencyMs }
}

function Get-SccacheRemoteAlternate {
    <#
    .SYNOPSIS
    The other stores that answered the last probe, best first, one endpoint each. Start-SccacheServer falls over
    to these, in order, when the chosen store accepts TCP but the server will not start with it.
    #>
    param($Probed, [string]$ChosenStore, [string]$SuspectStore)
    $seen = @{ $ChosenStore = $true }
    if ($SuspectStore) { $seen[$SuspectStore] = $true }
    $alts = foreach ($p in @($Probed)) {
        $st = [string](Get-SccacheRemoteField $p 'Store' '')
        if (-not $st -or $seen.ContainsKey($st) -or -not [bool](Get-SccacheRemoteField $p 'Ok' $false)) { continue }
        $seen[$st] = $true
        ConvertTo-SccacheRemoteEndpointObject -Address ([string]$p.Address) -Port ([int]$p.Port) -Store $st -Priority ([int](Get-SccacheRemoteField $p 'Priority' 0)) -LatencyMs (Get-SccacheRemoteField $p 'LatencyMs' $null)
    }
    return @($alts | Where-Object { $_ })
}

function Resolve-SccacheRemoteEndpoint {
    <#
    .SYNOPSIS
    The store endpoint this build should use, or $null for local only, with probe caching and hysteresis.
    .DESCRIPTION
    Reuses a verdict younger than the probe TTL. Otherwise probes (Test-SccacheRemoteEndpoint: priority, then
    the address in use, then measured latency). The verdict, the store chosen, its latency and every probed
    address are written to the probe file, so a build can say which store it used and why.

    A store that answered last time but misses now keeps its endpoint until the miss count reaches the drop
    threshold, unless a more preferred store answers: one lost probe on a busy network should not restart a
    working server twice, and a store that returns to a better priority is taken back at once. A store that
    answered TCP but rejected the server's start (Save-SccacheRemoteChoice -Suspect) is left out of the probe for
    SccacheRemoteSuspectSeconds, so the server is not restarted on every build.
    The endpoint carries .Alternates, the other stores that answered, for failover at server start.
    #>
    param([Parameter(Mandatory)]$Config, [string]$ProbePath = (Get-SccacheRemoteProbePath))

    $previous = Read-SccacheRemoteJson -Path $ProbePath
    $prevAddress = [string](Get-SccacheRemoteField $previous 'address' '')
    $prevPort = [int](Get-SccacheRemoteField $previous 'port' 0)
    $prevStore = [string](Get-SccacheRemoteField $previous 'store' '')
    $prevMisses = [int](Get-SccacheRemoteField $previous 'misses' 0)
    $prevAt = [long](Get-SccacheRemoteField $previous 'at' 0)
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $configKey = Get-SccacheRemoteConfigKey -Config $Config
    $sameConfig = [string](Get-SccacheRemoteField $previous 'config' '') -eq $configKey
    $suspect = Get-SccacheRemoteField $previous 'suspect' $null
    $suspectStore = ''
    if ($sameConfig -and $suspect -and ($now - [long](Get-SccacheRemoteField $suspect 'at' 0)) -lt ($script:SccacheRemoteSuspectSeconds * 1000)) {
        $suspectStore = [string](Get-SccacheRemoteField $suspect 'store' '')
    }
    $prevPriority = 0
    foreach ($st in @(Get-SccacheRemoteField $Config 'Stores' @())) { if ($st.Name -eq $prevStore) { $prevPriority = [int]$st.Priority } }
    $prevEndpoint = ConvertTo-SccacheRemoteEndpointObject -Address $prevAddress -Port $prevPort -Store $prevStore -Priority $prevPriority -LatencyMs (Get-SccacheRemoteField $previous 'latencyMs' $null)
    if ($previous -and $sameConfig -and ($now - $prevAt) -ge 0 -and ($now - $prevAt) -lt ($script:SccacheRemoteProbeTtlSeconds * 1000)) {
        # The cached verdict is the last decision, misses included: an endpoint kept through grace stays.
        $kept = [bool](Get-SccacheRemoteField $previous 'use' $false)
        if (-not ($kept -and $prevEndpoint)) { return $null }
        Add-Member -InputObject $prevEndpoint -NotePropertyName Grace -NotePropertyValue ([bool](Get-SccacheRemoteField $previous 'grace' $false)) -Force
        Add-Member -InputObject $prevEndpoint -NotePropertyName Alternates -NotePropertyValue @(Get-SccacheRemoteAlternate -Probed (Get-SccacheRemoteField $previous 'probed' @()) -ChosenStore $prevStore -SuspectStore $suspectStore)
        return $prevEndpoint
    }

    $candidates = @($Config.Endpoints | Where-Object { -not $suspectStore -or [string](Get-SccacheRemoteField $_ 'Store' '') -ne $suspectStore })
    $found = if ($candidates.Count -gt 0) { Test-SccacheRemoteEndpoint -Endpoint $candidates -TimeoutMs $Config.PreflightTimeoutMs -PreferAddress $prevAddress } else { $null }
    $wasUsed = $sameConfig -and [bool](Get-SccacheRemoteField $previous 'use' $false)
    $probed = @(Get-SccacheRemoteField $found 'Probed' @())
    $reason = ''
    $grace = $false
    if ($found) {
        $foundStore = [string](Get-SccacheRemoteField $found 'Store' '')
        $prevAnswered = @($probed | Where-Object { [string](Get-SccacheRemoteField $_ 'Store' '') -eq $prevStore -and [bool](Get-SccacheRemoteField $_ 'Ok' $false) }).Count -gt 0
        if ($wasUsed -and $prevEndpoint -and $prevStore -and $foundStore -ne $prevStore -and -not $prevAnswered `
                -and [int](Get-SccacheRemoteField $found 'Priority' 0) -ge $prevPriority -and ($prevMisses + 1) -lt $script:SccacheRemoteMissesToDrop) {
            # The store in use missed once and only an equal or less preferred one answers: keep it one more round.
            $use = $prevEndpoint; $misses = $prevMisses + 1; $grace = $true; $reason = "kept '$prevStore' through one missed probe"
        } else {
            $use = $found; $misses = 0
            $reason = if (-not $prevStore -or $foundStore -eq $prevStore) { 'answered' } elseif ($prevAnswered) { "'$foundStore' is preferred over '$prevStore'" } else { "'$prevStore' did not answer" }
        }
    } else {
        $misses = $prevMisses + 1
        $use = if ($wasUsed -and $prevEndpoint -and $misses -lt $script:SccacheRemoteMissesToDrop) { $prevEndpoint } else { $null }
        $grace = [bool]$use
        $reason = if ($use) { "kept '$prevStore' through one missed probe" } else { 'no store answered' }
    }
    $chosenStore = [string](Get-SccacheRemoteField $use 'Store' '')
    $record = [ordered]@{
        at        = $now
        config    = $configKey
        address   = if ($use) { "$($use.Address)" } elseif ($prevEndpoint) { $prevAddress } else { '' }
        port      = if ($use) { $use.Port } else { $prevPort }
        store     = if ($use) { $chosenStore } else { $prevStore }
        # A store kept through a missed probe has no fresh latency; the old figure would be a stale claim.
        latencyMs = if ($use -and -not $grace) { Get-SccacheRemoteField $use 'LatencyMs' $null } else { $null }
        grace     = $grace
        use       = [bool]$use
        misses    = $misses
        reason    = $reason
        probed    = $probed
        skipped   = @(Get-SccacheRemoteField $Config 'Skipped' @() | ForEach-Object { [ordered]@{ store = $_.Store; reason = $_.Reason } })
    }
    if ($suspectStore) { $record['suspect'] = $suspect }
    try {
        $null = Write-SccacheRemoteStateFile -Path $ProbePath -Text ($record | ConvertTo-Json -Compress -Depth 5)
    } catch {
        Write-Verbose "[sccache-remote] could not record the probe verdict: $($_.Exception.Message)"
    }
    if ($use) {
        if ($grace) { $use.LatencyMs = $null }
        Add-Member -InputObject $use -NotePropertyName Grace -NotePropertyValue $grace -Force
        Add-Member -InputObject $use -NotePropertyName Alternates -NotePropertyValue @(Get-SccacheRemoteAlternate -Probed $probed -ChosenStore $chosenStore -SuspectStore $suspectStore) -Force
    }
    return $use
}

function Save-SccacheRemoteChoice {
    <#
    .SYNOPSIS
    Records that the server runs on another store than the probe chose, and optionally marks the failed store.
    .DESCRIPTION
    Start-SccacheServerWithFallback calls this after it fell over to an alternate store because the server
    would not start with the chosen one. Without it the next build would read the old verdict, regenerate the
    config for the failed store and restart the shared server again.
    #>
    param([Parameter(Mandatory)]$Endpoint, [string]$SuspectStore, [string]$ProbePath = (Get-SccacheRemoteProbePath))
    try {
        $rec = Read-SccacheRemoteJson -Path $ProbePath
        if (-not $rec) { return }
        $ordered = [ordered]@{}
        foreach ($p in $rec.PSObject.Properties) { $ordered[$p.Name] = $p.Value }
        $ordered['at'] = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        $ordered['address'] = "$($Endpoint.Address)"
        $ordered['port'] = [int]$Endpoint.Port
        $ordered['store'] = [string](Get-SccacheRemoteField $Endpoint 'Store' '')
        $ordered['latencyMs'] = Get-SccacheRemoteField $Endpoint 'LatencyMs' $null
        $ordered['use'] = $true
        $ordered['misses'] = 0
        $ordered['reason'] = if ($SuspectStore) { "server would not start with '$SuspectStore'" } else { 'failover' }
        if ($SuspectStore) { $ordered['suspect'] = [ordered]@{ store = $SuspectStore; at = $ordered['at'] } }
        $null = Write-SccacheRemoteStateFile -Path $ProbePath -Text ($ordered | ConvertTo-Json -Compress -Depth 5)
    } catch {
        Write-Verbose "[sccache-remote] could not record the failover: $($_.Exception.Message)"
    }
}

function Format-SccacheRemoteTomlString {
    param([AllowEmptyString()][string]$Value)
    # TOML basic string: backslash, quote and every control character escaped, so a value (a password with a
    # stray newline) can never end the string early or add a key.
    $sb = [System.Text.StringBuilder]::new('"')
    foreach ($ch in $Value.ToCharArray()) {
        switch ($ch) {
            '\' { $null = $sb.Append('\\') }
            '"' { $null = $sb.Append('\"') }
            "`n" { $null = $sb.Append('\n') }
            "`r" { $null = $sb.Append('\r') }
            "`t" { $null = $sb.Append('\t') }
            default {
                if ([int]$ch -lt 0x20 -or [int]$ch -eq 0x7F) { $null = $sb.AppendFormat('\u{0:X4}', [int]$ch) } else { $null = $sb.Append($ch) }
            }
        }
    }
    return $sb.Append('"').ToString()
}

function ConvertTo-SccacheSizeBytes {
    param([string]$Size)
    if ($Size -match '^\s*(?<n>\d+)\s*(?<u>[KMGT]?)i?B?\s*$') {
        $mult = @{ '' = 1; 'K' = 1KB; 'M' = 1MB; 'G' = 1GB; 'T' = 1TB }[$Matches['u'].ToUpperInvariant()]
        return [long]$Matches['n'] * $mult
    }
    return [long]30GB
}

function Get-SccacheRemoteStoreOf {
    # The store an endpoint belongs to, from the config; the config itself for an endpoint with no store name
    # (the original single-store shape, whose top-level fields are the store's).
    param($Config, $Endpoint)
    $storeName = [string](Get-SccacheRemoteField $Endpoint 'Store' '')
    if (-not $storeName) { return $Config }
    $match = @(Get-SccacheRemoteField $Config 'Stores' @() | Where-Object { $_.Name -eq $storeName })
    if ($match.Count -eq 0) { throw "store '$storeName' is not in the remote-cache config" }
    return $match[0]
}

function Get-SccacheRemoteConfText {
    <#
    .SYNOPSIS
    Renders the sccache config file. With -Config and -Endpoint: disk then the store; otherwise disk only.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$DiskDir,
        [Parameter(Mandatory)][string]$DiskSize,
        $Config,
        $Endpoint
    )
    $remote = $Config -and $Endpoint
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('# Generated by CargoTools (Private/SccacheRemote.ps1) on every wrapped build. Do not edit;')
    $lines.Add('# change the host config named by CARGOTOOLS_SCCACHE_REMOTE_CONFIG instead. docs/remote-sccache.md')
    $lines.Add('[cache.multilevel]')
    $lines.Add('chain = ' + $(if ($remote) { '["disk", "redis"]' } else { '["disk"]' }))
    # l0: a failed write to the store never fails a compile; only the local disk level must succeed.
    $lines.Add('write_error_policy = "l0"')
    $lines.Add('')
    $lines.Add('[cache.disk]')
    $lines.Add('dir = ' + (Format-SccacheRemoteTomlString $DiskDir))
    $lines.Add('size = ' + (ConvertTo-SccacheSizeBytes $DiskSize))
    if ($remote) {
        # The endpoint names its store; credentials, key prefix, mode and timeout are that store's. An endpoint
        # with no store name (the original single-store shape) uses the config's own top-level values.
        $store = Get-SccacheRemoteStoreOf -Config $Config -Endpoint $Endpoint
        $hostText = if ($Endpoint.Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6) { "[$($Endpoint.Address)]" } else { "$($Endpoint.Address)" }
        $password = (Get-Content -LiteralPath $store.PasswordFile -Raw).Trim()
        $lines.Add('')
        $lines.Add('[cache.redis]')
        $lines.Add('endpoint = ' + (Format-SccacheRemoteTomlString "redis://${hostText}:$($Endpoint.Port)"))
        if ($store.Username) { $lines.Add('username = ' + (Format-SccacheRemoteTomlString $store.Username)) }
        $lines.Add('password = ' + (Format-SccacheRemoteTomlString $password))
        $lines.Add('key_prefix = ' + (Format-SccacheRemoteTomlString $store.KeyPrefix))
        $lines.Add("io_timeout_secs = $($store.IoTimeoutSecs)")
        $lines.Add('rw_mode = ' + $(if ($store.ReadOnly) { '"READ_ONLY"' } else { '"READ_WRITE"' }))
    }
    return ($lines -join "`n") + "`n"
}

function Set-SccacheRemoteFileAcl {
    # Owner-only access: the generated config holds the store password.
    param([string]$Path)
    if (Test-IsWindows) {
        # Replace the whole DACL with one entry for the current user. icacls /inheritance:r only drops
        # inherited entries: a file created by an elevated token also carries the token's default DACL
        # (SYSTEM, Administrators) as explicit entries, which survived it (seen on the CI runner).
        $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
        $sec = New-Object System.Security.AccessControl.FileSecurity
        $sec.SetAccessRuleProtection($true, $false)
        $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($me, 'FullControl', 'Allow')))
        # Persists only the DACL (the section this object changed); the owner is left as it is.
        if ('System.IO.FileSystemAclExtensions' -as [type]) {
            [System.IO.FileSystemAclExtensions]::SetAccessControl((New-Object System.IO.FileInfo $Path), $sec)
        } else {
            [System.IO.File]::SetAccessControl($Path, $sec)
        }
    } else {
        & chmod 600 $Path
        if ($LASTEXITCODE -ne 0) { throw "chmod failed on $Path (exit $LASTEXITCODE)" }
    }
}

function Read-SccacheRemoteSharedText {
    # Reads while letting another build replace the file: ReadAllText opens without FileShare.Delete, so a
    # concurrent rename over it failed with a sharing violation and that build lost its remote level.
    param([Parameter(Mandatory)][string]$Path)
    $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
    $stream = [System.IO.FileStream]::new($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
    try {
        $reader = [System.IO.StreamReader]::new($stream, (New-Object System.Text.UTF8Encoding $false))
        try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
    } finally { $stream.Dispose() }
}

function Write-SccacheRemoteStateFile {
    <#
    .SYNOPSIS
    Atomically replaces a state file with owner-only content; returns $false when it already held $Text.
    .DESCRIPTION
    The text goes to an owner-only temporary file in the same directory, which is then renamed over the
    target, so a server starting at that moment reads the old file or the new one, never a partial one.
    #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    # Another build can delete the file (rollback) between the check and the read; treat that as changed.
    $current = try { if (Test-Path -LiteralPath $Path) { Read-SccacheRemoteSharedText -Path $Path } } catch [System.IO.FileNotFoundException] { $null }
    if ($null -ne $current -and $current -ceq $Text) {
        # Same content, but the file may have been restored or pre-created with a wider ACL: tighten it anyway.
        Set-SccacheRemoteFileAcl -Path $Path
        return $false
    }
    $tmp = Join-Path $dir ('.' + [System.IO.Path]::GetFileName($Path) + '.' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [System.IO.File]::WriteAllText($tmp, '')
        Set-SccacheRemoteFileAcl -Path $tmp
        [System.IO.File]::WriteAllText($tmp, $Text, (New-Object System.Text.UTF8Encoding $false))
        # One rename that replaces the target. Move-Item -Force on Windows PowerShell 5.1 deletes the target
        # first, so a server starting in between would find no config.
        if ([System.IO.File].GetMethod('Move', [type[]]@([string], [string], [bool]))) {
            [System.IO.File]::Move($tmp, $Path, $true)
        } else {
            # Windows PowerShell 5.1 (.NET Framework): File.Replace copies the REPLACED file's DACL onto the new
            # content, so a target with a wider ACL would carry the password under it. Tighten the target first
            # (review finding, PR #34). A target created by another build after the check is replaced instead.
            $moved = $false
            if (-not (Test-Path -LiteralPath $Path)) {
                try { [System.IO.File]::Move($tmp, $Path); $moved = $true } catch [System.IO.IOException] { $moved = $false }
            }
            if (-not $moved) {
                Set-SccacheRemoteFileAcl -Path $Path
                # [NullString]::Value: a bare $null reaches a .NET string parameter as "" (no backup file
                # wanted), which File.Replace rejects as an illegal path.
                [System.IO.File]::Replace($tmp, $Path, [NullString]::Value)
            }
            # No tightening afterwards: Move keeps the temp file's owner-only DACL, and Replace copies the DACL
            # tightened just above. A second call here would also hide a missing first one from the test.
        }
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
    return $true
}

function Write-SccacheRemoteDiskOnlyConf {
    # The generated config with the local disk level only and no credential (rollback, or a store the server
    # would not start with).
    param([Parameter(Mandatory)][string]$Path)
    $diskDir = if ($env:SCCACHE_DIR) { $env:SCCACHE_DIR } else { Join-Path (Resolve-CacheRoot) 'sccache' }
    $diskSize = if ($env:SCCACHE_CACHE_SIZE) { $env:SCCACHE_CACHE_SIZE } else { '30G' }
    Write-SccacheRemoteStateFile -Path $Path -Text (Get-SccacheRemoteConfText -DiskDir $diskDir -DiskSize $diskSize)
}

function Get-SccacheWorkspaceRoot {
    # The checkout root: nearest ancestor holding .git (a directory, or a file in a worktree), else the
    # directory itself. SCCACHE_BASEDIRS strips it so two checkouts of a repository share keys.
    param([string]$Start = (Get-Location).ProviderPath)
    $dir = $Start
    while ($dir) {
        if (Test-Path -LiteralPath (Join-Path $dir '.git')) { return $dir }
        $parent = Split-Path -Parent $dir
        if (-not $parent -or $parent -eq $dir) { break }
        $dir = $parent
    }
    return $Start
}

function Get-SccacheRemoteTextHash {
    param([string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return ([System.BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text)))).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}

function New-SccacheRemoteState {
    param([bool]$Configured, $DesiredLevels = $null, [string]$ConfPath = $null, [string]$ConfHash = $null, [bool]$ReadOnly = $false, $RollbackPort = $null, [bool]$Skipped = $false,
        $Endpoint = $null, $Config = $null, [string]$DiskDir = $null, [string]$DiskSize = $null)
    [pscustomobject]@{
        Configured    = $Configured
        Reachable     = ($DesiredLevels -eq 2)
        DesiredLevels = $DesiredLevels
        ConfPath      = $ConfPath
        ConfHash      = $ConfHash
        ReadOnly      = $ReadOnly
        # Ports whose stamps say their server used the store, set when the host is no longer configured.
        RollbackPort  = $RollbackPort
        # This build skipped the remote level (a caller's own SCCACHE_CONF); the host is still configured, so
        # the stamps must stay.
        Skipped       = $Skipped
        # The store chosen for this build (name, address, port, latency) and what failover needs: the other
        # stores that answered, the config to render them from, and where the local disk level lives.
        Endpoint      = $Endpoint
        Store         = [string](Get-SccacheRemoteField $Endpoint 'Store' '')
        Alternates    = @(Get-SccacheRemoteField $Endpoint 'Alternates' @())
        Config        = $Config
        DiskDir       = $DiskDir
        DiskSize      = $DiskSize
        # What actually happened at server start, which can differ from the plan: stores the server refused,
        # and 'disk' once it fell back to the local disk only.
        FailedStores  = @()
        Fallback      = ''
    }
}

function Get-SccacheBackendEnvName {
    <#
    .SYNOPSIS
    Names of environment variables that configure an sccache storage backend (sccache docs: Redis.md, S3.md,
    Gcs.md, Azure.md, Memcached.md, Webdav.md, GHA.md, OSS.md, COS.md, MultiLevel.md).
    #>
    $pattern = '^SCCACHE_(REDIS|MEMCACHED|WEBDAV|GCS|AZURE|GHA|OSS|COS|S3|MULTILEVEL)(_|$)|^SCCACHE_(BUCKET|REGION|ENDPOINT)$'
    @(Get-ChildItem Env: | Where-Object { $_.Name -match $pattern } | ForEach-Object Name | Sort-Object)
}

function Set-SccacheRemoteEnv {
    <#
    .SYNOPSIS
    Applies the remote-cache config to this process's environment (see the file header).
    .OUTPUTS
    State object, also kept in $script:SccacheRemoteState for Start-SccacheServer.
    #>
    [CmdletBinding()]
    param([string]$ConfigPath = (Get-SccacheRemoteConfigPath))

    $confPath = Get-SccacheRemoteGeneratedConfPath
    $config = Get-SccacheRemoteConfig -Path $ConfigPath
    if ($config -and $env:SCCACHE_CONF -and $env:SCCACHE_CONF -ne $confPath) {
        # A build with its own sccache config is left alone entirely, before any other check: the backend
        # check below would otherwise roll back the host's generated config for a one-off build.
        Write-Warning "[sccache-remote] SCCACHE_CONF is set by the caller ($env:SCCACHE_CONF); leaving it and skipping the remote level."
        $script:SccacheRemoteState = New-SccacheRemoteState -Configured $false -Skipped $true
        return $script:SccacheRemoteState
    }
    $backendVars = @(if ($config) { Get-SccacheBackendEnvName })
    if ($backendVars.Count -gt 0) {
        # sccache lets environment variables override its config file, backend by backend. A leftover
        # SCCACHE_REDIS_ENDPOINT would send the store level to another Redis; SCCACHE_REDIS_EXPIRATION and
        # SCCACHE_REDIS_TTL together make the server refuse to start. Names only: values can hold credentials.
        Write-Warning "[sccache-remote] $($backendVars -join ', ') set in the environment; sccache would merge them into the store config, so the remote level is off until they are removed."
        $config = $null
    }
    if (-not $config) {
        # Unconfigured: never set up, switched off, or rolled back. Drop our own pointer and basedirs. If a
        # generated config exists, replace it with a disk-only one: it no longer holds the password, and an
        # SCCACHE_CONF still naming it (user environment) stays valid. A stamp saying the server on some port
        # runs the store makes Start-SccacheServer restart that server without it.
        if ($env:SCCACHE_CONF -and $env:SCCACHE_CONF -eq $confPath) { Remove-Item Env:SCCACHE_CONF -ErrorAction SilentlyContinue }
        if ($script:SccacheRemoteBasedirs -and $env:SCCACHE_BASEDIRS -eq $script:SccacheRemoteBasedirs) { Remove-Item Env:SCCACHE_BASEDIRS -ErrorAction SilentlyContinue }
        $script:SccacheRemoteBasedirs = $null
        if (Test-Path -LiteralPath $confPath) { $null = Write-SccacheRemoteDiskOnlyConf -Path $confPath }
        $probe = Get-SccacheRemoteProbePath
        if (Test-Path -LiteralPath $probe) { Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue }
        $rollbackPorts = @(foreach ($file in Get-SccacheRemoteStampFile) {
            $stamp = Read-SccacheRemoteJson -Path $file.FullName
            if ($stamp -and [int](Get-SccacheRemoteField $stamp 'levels' 1) -gt 1) { [int](Get-SccacheRemoteField $stamp 'port' 0) }
        })
        $rollbackPort = if ($rollbackPorts.Count -gt 0) { $rollbackPorts } else { $null }
        $script:SccacheRemoteState = New-SccacheRemoteState -Configured $false -RollbackPort $rollbackPort
        return $script:SccacheRemoteState
    }

    $endpoint = Resolve-SccacheRemoteEndpoint -Config $config
    $diskDir = if ($env:SCCACHE_DIR) { $env:SCCACHE_DIR } else { Join-Path (Resolve-CacheRoot) 'sccache' }
    $diskSize = if ($env:SCCACHE_CACHE_SIZE) { $env:SCCACHE_CACHE_SIZE } else { '30G' }
    $text = Get-SccacheRemoteConfText -DiskDir $diskDir -DiskSize $diskSize -Config $config -Endpoint $endpoint
    $null = Write-SccacheRemoteStateFile -Path $confPath -Text $text
    $env:SCCACHE_CONF = $confPath

    # Keys must not depend on where a host keeps CARGO_HOME or the checkout. CARGO_MANIFEST_DIR and
    # CARGO_MANIFEST_PATH stay verbatim so a crate that keeps env!("CARGO_MANIFEST_DIR") is never handed
    # another checkout's path (sccache docs/Rust.md, "basedirs").
    if (-not $env:SCCACHE_BASEDIRS -or $env:SCCACHE_BASEDIRS -eq $script:SccacheRemoteBasedirs) {
        $sep = if (Test-IsWindows) { ';' } else { ':' }
        $dirs = @(@($env:CARGO_HOME, (Get-SccacheWorkspaceRoot)) | Where-Object { $_ -and [System.IO.Path]::IsPathRooted($_) } | Select-Object -Unique)
        if ($dirs.Count -gt 0) {
            $env:SCCACHE_BASEDIRS = $dirs -join $sep
            $script:SccacheRemoteBasedirs = $env:SCCACHE_BASEDIRS
        }
    }
    if (-not $env:SCCACHE_BASEDIRS_VERBATIM_ENV_DEPS -and $config.VerbatimEnvDeps) {
        $env:SCCACHE_BASEDIRS_VERBATIM_ENV_DEPS = $config.VerbatimEnvDeps
    }

    $script:SccacheRemoteState = New-SccacheRemoteState -Configured $true -DesiredLevels $(if ($endpoint) { 2 } else { 1 }) `
        -ConfPath $confPath -ConfHash (Get-SccacheRemoteTextHash $text) -ReadOnly $(if ($endpoint) { [bool](Get-SccacheRemoteStoreOf -Config $config -Endpoint $endpoint).ReadOnly } else { $config.ReadOnly }) `
        -Endpoint $endpoint -Config $config -DiskDir $diskDir -DiskSize $diskSize
    if (-not $endpoint) { Write-Verbose '[sccache-remote] the store did not answer; using the local disk cache only' }
    return $script:SccacheRemoteState
}

function Get-SccacheRemoteChoiceText {
    <#
    .SYNOPSIS
    One line saying which fleet store this build uses (or why none), for the build output.
    .DESCRIPTION
    Names only the store label from the host config, its measured connect latency and the other stores that
    answered or were skipped; never an address, a user name or a path. Returns $null when the remote level is
    not configured for this build.
    #>
    param($State = $script:SccacheRemoteState)
    if (-not $State -or -not $State.Configured) { return $null }
    $names = @(Get-SccacheRemoteField $State.Config 'Stores' @() | ForEach-Object { $_.Name })
    $skipped = @(Get-SccacheRemoteField $State.Config 'Skipped' @() | ForEach-Object { "$($_.Store) ($($_.Reason))" })
    $tail = if ($skipped.Count -gt 0) { "; skipped on this host: $($skipped -join ', ')" } else { '' }
    if (-not $State.Endpoint) {
        $tried = if ($names.Count -gt 0) { " (probed: $($names -join ', '))" } else { '' }
        return "Remote cache: no store answered$tried; local disk cache only$tail"
    }
    $failed = @(Get-SccacheRemoteField $State 'FailedStores' @())
    $failedText = if ($failed.Count -gt 0) { "; the server refused store(s) $(($failed | ForEach-Object { "'$_'" }) -join ', ')" } else { '' }
    if ((Get-SccacheRemoteField $State 'Fallback' '') -eq 'disk') {
        return "Remote cache: the server would not start with any store$failedText; local disk cache only$tail"
    }
    $label = if ($State.Store) { $State.Store } else { 'default' }
    $lat = Get-SccacheRemoteField $State.Endpoint 'LatencyMs' $null
    $latText = if ($null -ne $lat) { ", $lat ms" } else { '' }
    $graceText = if ([bool](Get-SccacheRemoteField $State.Endpoint 'Grace' $false)) { ', missed its last probe and kept for one more round' } else { '' }
    $others = @($State.Alternates | ForEach-Object { $_.Store } | Where-Object { $_ -and $_ -ne $State.Store })
    $alt = if ($others.Count -gt 0) { "; also answering: $($others -join ', ')" } else { '' }
    $mode = if ($State.ReadOnly) { ', read-only' } else { '' }
    return "Remote cache: store '$label'$latText$graceText$mode (2 levels)$alt$failedText$tail"
}

function Get-SccacheCacheLevelCount {
    <#
    .SYNOPSIS
    Number of cache levels a running server reports in `sccache --show-stats` ("Cache location").
    .DESCRIPTION
    "Multi-level (N levels)" gives N; any single-backend location (e.g. "Local disk: ...") gives 1.
    Returns $null when the output has no Cache location line.
    #>
    param([AllowNull()][string]$StatsText)
    if (-not $StatsText) { return $null }
    foreach ($line in ($StatsText -split "`r?`n")) {
        if ($line -match '^\s*Cache location\s+(?<loc>.+?)\s*$') {
            if ($Matches['loc'] -match 'Multi-level \((?<n>\d+) levels?\)') { return [int]$Matches['n'] }
            return 1
        }
    }
    return $null
}

function Test-SccacheRemoteRestartNeeded {
    <#
    .SYNOPSIS
    True when the running server on $Port does not match the remote-cache state and should be restarted.
    .DESCRIPTION
    Configured host: a level-count mismatch needs a restart (a server holding an unreachable store makes every
    local miss wait for the IO timeout; one started while the store was down never uses it). With equal
    counts, the stamp from the last CargoTools start on this port says whether the endpoint or credentials
    changed. Without a stamp, matching counts are accepted.
    Unconfigured host: restart only a multi-level server on the port the stamp names (rollback).
    #>
    param($State, [AllowNull()][Nullable[int]]$RunningLevels, [int]$Port)
    if (-not $State -or $null -eq $RunningLevels) { return $false }
    if (-not $State.Configured) {
        return ($null -ne $State.RollbackPort -and $Port -in @($State.RollbackPort) -and $RunningLevels -gt 1)
    }
    if ($RunningLevels -ne $State.DesiredLevels) { return $true }
    $recorded = Read-SccacheRemoteJson -Path (Get-SccacheRemoteStampPath -Port $Port)
    if (-not $recorded) { return $false }
    return ([int](Get-SccacheRemoteField $recorded 'port' 0) -eq $Port -and [string](Get-SccacheRemoteField $recorded 'confHash' '') -ne $State.ConfHash)
}

function Save-SccacheRemoteStamp {
    <#
    .SYNOPSIS
    Records which config the server on $Port runs. Call after a start or restart, or with -IfAbsent when an
    already-running server was accepted as matching. On an unconfigured host the stamp is removed instead.
    #>
    param($State, [int]$Port, [switch]$IfAbsent)
    if (-not $State -or $State.Skipped) { return }
    $stampPath = Get-SccacheRemoteStampPath -Port $Port
    try {
        if (-not $State.Configured) {
            if (Test-Path -LiteralPath $stampPath) { Remove-Item -LiteralPath $stampPath -Force -ErrorAction Stop }
            return
        }
        if ($IfAbsent -and (Test-Path -LiteralPath $stampPath)) { return }
        $text = [ordered]@{ port = $Port; confHash = $State.ConfHash; levels = $State.DesiredLevels } | ConvertTo-Json -Compress
        $null = Write-SccacheRemoteStateFile -Path $stampPath -Text $text
    } catch {
        Write-Verbose "[sccache-remote] could not update the server stamp: $($_.Exception.Message)"
    }
}

function Get-SccacheRemoteStatusPort {
    # The port a wrapped build in this session would use: an explicit SCCACHE_SERVER_PORT, else the shared
    # port persisted by Resolve-FreeSccachePort, else Initialize-CargoEnv's default (4293). sccache's own
    # default (4226, Get-SccacheServerPort) is not what CargoTools runs, so status reported no server there.
    if ($env:SCCACHE_SERVER_PORT) { return Get-SccacheServerPort }
    try {
        $file = Get-SccachePortStateFile -CacheRoot (Resolve-CacheRoot)
        if (Test-Path -LiteralPath $file) {
            $n = 0
            if ([int]::TryParse((Get-Content -LiteralPath $file -Raw).Trim(), [ref]$n) -and $n -ge 1 -and $n -le 65535) { return $n }
        }
    } catch {
        Write-Verbose "[sccache-remote] could not read the persisted server port: $($_.Exception.Message)"
    }
    return 4293
}

function Get-SccacheRemoteStatus {
    <#
    .SYNOPSIS
    Reports whether this host uses the fleet sccache store and whether the shared server matches.
    .DESCRIPTION
    Probes the configured endpoints and reads the running server's cache levels. Prints neither the password
    nor any address. UserEnvConfMatches is false when the user environment's SCCACHE_CONF does not name the
    generated config; then a server started outside CargoTools (bare cargo, rust-analyzer) runs disk-only
    and the next wrapped build restarts it. docs/remote-sccache.md, "Rollout", sets it.
    .EXAMPLE
    PS> Get-SccacheRemoteStatus
    #>
    [CmdletBinding()]
    param()
    $config = Get-SccacheRemoteConfig
    $port = Get-SccacheRemoteStatusPort
    $running = $null
    if (Test-SccacheEndpointListening -Port $port) {
        $stats = Invoke-SccacheControl -Command '--show-stats' -Port $port
        if ($stats.ExitCode -eq 0 -and $stats.PSObject.Properties['Output']) { $running = Get-SccacheCacheLevelCount -StatsText $stats.Output }
    }
    $answer = if ($config) { Test-SccacheRemoteEndpoint -Endpoint $config.Endpoints -TimeoutMs $config.PreflightTimeoutMs -PreferAddress ([string](Get-SccacheRemoteField (Read-SccacheRemoteJson -Path (Get-SccacheRemoteProbePath)) 'address' '')) } else { $null }
    $reachable = [bool]$answer
    $userConf = if (Test-IsWindows) { [Environment]::GetEnvironmentVariable('SCCACHE_CONF', 'User') } else { $env:SCCACHE_CONF }
    $record = Read-SccacheRemoteJson -Path (Get-SccacheRemoteProbePath)
    [pscustomobject]@{
        Configured          = [bool]$config
        ConfigPath          = Get-SccacheRemoteConfigPath
        ReadOnly            = if ($config) { if ($answer) { [bool](Get-SccacheRemoteStoreOf -Config $config -Endpoint $answer).ReadOnly } else { $config.ReadOnly } } else { $null }
        StoreReachable      = $reachable
        # Fleet stores: the ones this host can use, those it skipped and why, the store the last build chose
        # and the probe results behind that choice (names, latencies and the reason; no addresses or paths).
        Stores              = if ($config) { @($config.Stores | ForEach-Object { $_.Name }) } else { @() }
        SkippedStores       = if ($config) { @($config.Skipped | ForEach-Object { "$($_.Store): $($_.Reason)" }) } else { @() }
        AnsweringStore      = if ($answer) { [string](Get-SccacheRemoteField $answer 'Store' '') } else { $null }
        AnsweringLatencyMs  = if ($answer) { Get-SccacheRemoteField $answer 'LatencyMs' $null } else { $null }
        LastChosenStore     = if ($record -and [bool](Get-SccacheRemoteField $record 'use' $false)) { [string](Get-SccacheRemoteField $record 'store' '') } else { $null }
        LastChoiceReason    = [string](Get-SccacheRemoteField $record 'reason' '')
        ServerPort          = $port
        RunningServerLevels = $running
        ExpectedLevels      = if (-not $config) { 1 } elseif ($reachable) { 2 } else { 1 }
        GeneratedConfPath   = Get-SccacheRemoteGeneratedConfPath
        UserEnvConfMatches  = ($userConf -eq (Get-SccacheRemoteGeneratedConfPath))
    }
}
