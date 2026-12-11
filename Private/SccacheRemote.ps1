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
function Get-SccacheRemoteStampPath { Join-Path (Get-SccacheRemoteStateDir) 'sccache-remote.server.json' }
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
    try { return (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json) } catch { return $null }
}

function Get-SccacheRemoteField {
    # Optional fields: the module runs under StrictMode Latest, where reading an absent property throws.
    param($Object, [string]$Name, $Default)
    if ($null -eq $Object) { return $Default }
    $p = $Object.PSObject.Properties[$Name]
    if ($p -and $null -ne $p.Value -and "$($p.Value)" -ne '') { return $p.Value }
    return $Default
}

function Get-SccacheRemoteConfig {
    <#
    .SYNOPSIS
    Reads and validates the host's remote-cache config. Returns $null when none is configured or it is off.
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

    $backend = [string](Get-SccacheRemoteField $raw 'backend' 'redis')
    if ($backend -ne 'redis') {
        Write-Warning "[sccache-remote] Unsupported backend '$backend' in $Path; only 'redis' is implemented."
        return $null
    }
    $parsed = [System.Collections.Generic.List[object]]::new()
    foreach ($e in @(Get-SccacheRemoteField $raw 'endpoints' @())) {
        if (-not $e) { continue }
        if ([string]$e -notmatch '^(?<host>\[[^\]]+\]|[^:\[\]]+):(?<port>\d{1,5})$' -or [int]$Matches['port'] -notin 1..65535) {
            Write-Warning "[sccache-remote] Endpoint '$e' in $Path must be host:port; remote level disabled."
            return $null
        }
        $parsed.Add([pscustomobject]@{ Host = $Matches['host'].Trim('[', ']'); Port = [int]$Matches['port'] })
    }
    if ($parsed.Count -eq 0) {
        Write-Warning "[sccache-remote] $Path lists no endpoints; remote level disabled."
        return $null
    }
    $passwordFile = Resolve-SccacheRemoteUserPath ([string](Get-SccacheRemoteField $raw 'passwordFile' ''))
    if (-not $passwordFile -or -not (Test-Path -LiteralPath $passwordFile)) {
        Write-Warning "[sccache-remote] Password file named in $Path not found; remote level disabled."
        return $null
    }
    [pscustomobject]@{
        Path               = $Path
        Backend            = $backend
        Endpoints          = $parsed.ToArray()
        Username           = [string](Get-SccacheRemoteField $raw 'username' '')
        PasswordFile       = $passwordFile
        ReadOnly           = [bool](Get-SccacheRemoteField $raw 'readOnly' $false)
        KeyPrefix          = [string](Get-SccacheRemoteField $raw 'keyPrefix' 'sccache')
        IoTimeoutSecs      = [Math]::Max(1, [int](Get-SccacheRemoteField $raw 'ioTimeoutSecs' 1))
        PreflightTimeoutMs = [Math]::Max(50, [int](Get-SccacheRemoteField $raw 'preflightTimeoutMs' 400))
        VerbatimEnvDeps    = [string](Get-SccacheRemoteField $raw 'verbatimEnvDeps' 'CARGO_MANIFEST_DIR,CARGO_MANIFEST_PATH')
    }
}

function Test-SccacheRemoteEndpoint {
    <#
    .SYNOPSIS
    Returns the preferred address of the given endpoints that accepts a TCP connection within the timeout.
    .DESCRIPTION
    All candidate addresses are probed at once, so the total wait is at most one timeout. Preference is
    -PreferAddress first (the address already in use, so a working server is not restarted because DNS
    reordered), then configuration order, then DNS order, so a LAN address wins over a tailnet one when both
    answer. The result is returned as soon as a probe succeeds and every more-preferred probe has finished.
    Returns $null when nothing answers.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object[]]$Endpoint,
        [ValidateRange(1, 60000)][int]$TimeoutMs = 400,
        [string]$PreferAddress
    )

    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $candidates = [System.Collections.Generic.List[object]]::new()
    foreach ($ep in $Endpoint) {
        $addresses = @()
        $ip = $null
        if ([System.Net.IPAddress]::TryParse($ep.Host, [ref]$ip)) {
            $addresses = @($ip)
        } else {
            try {
                $lookup = [System.Net.Dns]::GetHostAddressesAsync($ep.Host)
                if ($lookup.Wait([Math]::Max(1, $TimeoutMs - [int]$clock.ElapsedMilliseconds))) { $addresses = @($lookup.Result) }
            } catch {
                Write-Verbose "[sccache-remote] $($ep.Host) did not resolve: $($_.Exception.Message)"
            }
        }
        foreach ($a in $addresses) {
            if ($a.AddressFamily -in [System.Net.Sockets.AddressFamily]::InterNetwork, [System.Net.Sockets.AddressFamily]::InterNetworkV6) {
                $candidates.Add([pscustomobject]@{ Address = $a; Port = [int]$ep.Port; Host = $ep.Host })
            }
        }
    }
    if ($PreferAddress) {
        $preferred = @($candidates | Where-Object { "$($_.Address)" -eq $PreferAddress })
        if ($preferred) {
            $rest = @($candidates | Where-Object { "$($_.Address)" -ne $PreferAddress })
            $candidates = [System.Collections.Generic.List[object]]::new()
            foreach ($c in @($preferred + $rest)) { $candidates.Add($c) }
        }
    }
    if ($candidates.Count -eq 0) { return $null }

    $probes = @(foreach ($c in $candidates) {
        $client = New-Object System.Net.Sockets.TcpClient ($c.Address.AddressFamily)
        [pscustomobject]@{ Candidate = $c; Client = $client; Task = $client.ConnectAsync($c.Address, $c.Port) }
    })
    $winner = $null
    try {
        while ($true) {
            # Settled once some probe succeeded and every probe ahead of it in preference order has finished;
            # a slow or black-holed later address need not be waited for.
            $settled = $false
            foreach ($p in $probes) {
                if (-not $p.Task.IsCompleted) { break }
                if ($p.Task.Status -eq [System.Threading.Tasks.TaskStatus]::RanToCompletion -and $p.Client.Connected) {
                    $winner = $p.Candidate; $settled = $true; break
                }
            }
            if ($settled) { break }
            $pending = [System.Threading.Tasks.Task[]]@($probes | Where-Object { -not $_.Task.IsCompleted } | ForEach-Object { $_.Task })
            $remaining = $TimeoutMs - [int]$clock.ElapsedMilliseconds
            if ($pending.Count -eq 0 -or $remaining -le 0) { break }
            $null = [System.Threading.Tasks.Task]::WaitAny($pending, $remaining)
        }
        if (-not $winner) {
            # Timed out with more-preferred probes still pending: take the best address that did answer.
            foreach ($p in $probes) {
                if ($p.Task.Status -eq [System.Threading.Tasks.TaskStatus]::RanToCompletion -and $p.Client.Connected) { $winner = $p.Candidate; break }
            }
        }
    } finally {
        foreach ($p in $probes) {
            $p.Client.Dispose()
            # Observe faults (refused, unreachable) so they are not reported as unobserved task exceptions.
            if ($p.Task.IsFaulted) { $null = $p.Task.Exception }
        }
    }
    return $winner
}

function Resolve-SccacheRemoteEndpoint {
    <#
    .SYNOPSIS
    The store endpoint this build should use, or $null for local only, with probe caching and hysteresis.
    .DESCRIPTION
    Reuses a verdict younger than the probe TTL. Otherwise probes, preferring the address in use. A store that
    answered last time but misses now keeps its endpoint until the miss count reaches the drop threshold: one
    lost probe on a busy network should not restart a working server twice.
    #>
    param([Parameter(Mandatory)]$Config, [string]$ProbePath = (Get-SccacheRemoteProbePath))

    $previous = Read-SccacheRemoteJson -Path $ProbePath
    $prevAddress = [string](Get-SccacheRemoteField $previous 'address' '')
    $prevPort = [int](Get-SccacheRemoteField $previous 'port' 0)
    $prevMisses = [int](Get-SccacheRemoteField $previous 'misses' 0)
    $prevAt = [long](Get-SccacheRemoteField $previous 'at' 0)
    $prevEndpoint = $null
    $parsedIp = $null
    if ($prevAddress -and $prevPort -and [System.Net.IPAddress]::TryParse($prevAddress, [ref]$parsedIp)) {
        $prevEndpoint = [pscustomobject]@{ Address = $parsedIp; Port = $prevPort; Host = $prevAddress }
    }
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $configKey = ($Config.Endpoints | ForEach-Object { "$($_.Host):$($_.Port)" }) -join ','
    $sameConfig = [string](Get-SccacheRemoteField $previous 'config' '') -eq $configKey
    if ($previous -and $sameConfig -and ($now - $prevAt) -ge 0 -and ($now - $prevAt) -lt ($script:SccacheRemoteProbeTtlSeconds * 1000)) {
        # The cached verdict is the last decision, misses included: an endpoint kept through grace stays.
        $kept = [bool](Get-SccacheRemoteField $previous 'use' $false)
        return $(if ($kept) { $prevEndpoint } else { $null })
    }

    $found = Test-SccacheRemoteEndpoint -Endpoint $Config.Endpoints -TimeoutMs $Config.PreflightTimeoutMs -PreferAddress $prevAddress
    $wasUsed = $sameConfig -and [bool](Get-SccacheRemoteField $previous 'use' $false)
    if ($found) {
        $use = $found; $misses = 0
    } else {
        $misses = $prevMisses + 1
        $use = if ($wasUsed -and $prevEndpoint -and $misses -lt $script:SccacheRemoteMissesToDrop) { $prevEndpoint } else { $null }
    }
    $record = [ordered]@{
        at      = $now
        config  = $configKey
        address = if ($use) { "$($use.Address)" } elseif ($prevEndpoint) { $prevAddress } else { '' }
        port    = if ($use) { $use.Port } else { $prevPort }
        use     = [bool]$use
        misses  = $misses
    }
    try {
        $null = Write-SccacheRemoteStateFile -Path $ProbePath -Text ($record | ConvertTo-Json -Compress)
    } catch {
        Write-Verbose "[sccache-remote] could not record the probe verdict: $($_.Exception.Message)"
    }
    return $use
}

function Format-SccacheRemoteTomlString {
    param([AllowEmptyString()][string]$Value)
    # TOML basic string: escape backslash and quote; control characters are not expected here.
    return '"' + $Value.Replace('\', '\\').Replace('"', '\"') + '"'
}

function ConvertTo-SccacheSizeBytes {
    param([string]$Size)
    if ($Size -match '^\s*(?<n>\d+)\s*(?<u>[KMGT]?)i?B?\s*$') {
        $mult = @{ '' = 1; 'K' = 1KB; 'M' = 1MB; 'G' = 1GB; 'T' = 1TB }[$Matches['u'].ToUpperInvariant()]
        return [long]$Matches['n'] * $mult
    }
    return [long]30GB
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
        $hostText = if ($Endpoint.Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6) { "[$($Endpoint.Address)]" } else { "$($Endpoint.Address)" }
        $password = (Get-Content -LiteralPath $Config.PasswordFile -Raw).Trim()
        $lines.Add('')
        $lines.Add('[cache.redis]')
        $lines.Add('endpoint = ' + (Format-SccacheRemoteTomlString "redis://${hostText}:$($Endpoint.Port)"))
        if ($Config.Username) { $lines.Add('username = ' + (Format-SccacheRemoteTomlString $Config.Username)) }
        $lines.Add('password = ' + (Format-SccacheRemoteTomlString $password))
        $lines.Add('key_prefix = ' + (Format-SccacheRemoteTomlString $Config.KeyPrefix))
        $lines.Add("io_timeout_secs = $($Config.IoTimeoutSecs)")
        $lines.Add('rw_mode = ' + $(if ($Config.ReadOnly) { '"READ_ONLY"' } else { '"READ_WRITE"' }))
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
    if ((Test-Path -LiteralPath $Path) -and ([System.IO.File]::ReadAllText($Path) -ceq $Text)) { return $false }
    $tmp = Join-Path $dir ('.' + [System.IO.Path]::GetFileName($Path) + '.' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [System.IO.File]::WriteAllText($tmp, '')
        Set-SccacheRemoteFileAcl -Path $tmp
        [System.IO.File]::WriteAllText($tmp, $Text, (New-Object System.Text.UTF8Encoding $false))
        Move-Item -LiteralPath $tmp -Destination $Path -Force
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
    return $true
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
    param([bool]$Configured, $DesiredLevels = $null, [string]$ConfPath = $null, [string]$ConfHash = $null, [bool]$ReadOnly = $false, $RollbackPort = $null)
    [pscustomobject]@{
        Configured    = $Configured
        Reachable     = ($DesiredLevels -eq 2)
        DesiredLevels = $DesiredLevels
        ConfPath      = $ConfPath
        ConfHash      = $ConfHash
        ReadOnly      = $ReadOnly
        # Set when the host is no longer configured but the stamp says the server on this port used the store.
        RollbackPort  = $RollbackPort
    }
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
    if (-not $config) {
        # Unconfigured: never set up, switched off, or rolled back. Drop our own pointer and basedirs. If a
        # generated config exists, replace it with a disk-only one: it no longer holds the password, and an
        # SCCACHE_CONF still naming it (user environment) stays valid. A stamp saying the server on some port
        # runs the store makes Start-SccacheServer restart that server without it.
        if ($env:SCCACHE_CONF -and $env:SCCACHE_CONF -eq $confPath) { Remove-Item Env:SCCACHE_CONF -ErrorAction SilentlyContinue }
        if ($script:SccacheRemoteBasedirs -and $env:SCCACHE_BASEDIRS -eq $script:SccacheRemoteBasedirs) { Remove-Item Env:SCCACHE_BASEDIRS -ErrorAction SilentlyContinue }
        $script:SccacheRemoteBasedirs = $null
        if (Test-Path -LiteralPath $confPath) {
            $diskDir = if ($env:SCCACHE_DIR) { $env:SCCACHE_DIR } else { Join-Path (Resolve-CacheRoot) 'sccache' }
            $diskSize = if ($env:SCCACHE_CACHE_SIZE) { $env:SCCACHE_CACHE_SIZE } else { '30G' }
            $null = Write-SccacheRemoteStateFile -Path $confPath -Text (Get-SccacheRemoteConfText -DiskDir $diskDir -DiskSize $diskSize)
        }
        $probe = Get-SccacheRemoteProbePath
        if (Test-Path -LiteralPath $probe) { Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue }
        $stamp = Read-SccacheRemoteJson -Path (Get-SccacheRemoteStampPath)
        $rollbackPort = if ($stamp -and [int](Get-SccacheRemoteField $stamp 'levels' 1) -gt 1) { [int](Get-SccacheRemoteField $stamp 'port' 0) } else { $null }
        $script:SccacheRemoteState = New-SccacheRemoteState -Configured $false -RollbackPort $rollbackPort
        return $script:SccacheRemoteState
    }
    if ($env:SCCACHE_CONF -and $env:SCCACHE_CONF -ne $confPath) {
        Write-Warning "[sccache-remote] SCCACHE_CONF is set by the caller ($env:SCCACHE_CONF); leaving it and skipping the remote level."
        $script:SccacheRemoteState = New-SccacheRemoteState -Configured $false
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
        -ConfPath $confPath -ConfHash (Get-SccacheRemoteTextHash $text) -ReadOnly $config.ReadOnly
    if (-not $endpoint) { Write-Verbose '[sccache-remote] the store did not answer; using the local disk cache only' }
    return $script:SccacheRemoteState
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
        return ($null -ne $State.RollbackPort -and $State.RollbackPort -eq $Port -and $RunningLevels -gt 1)
    }
    if ($RunningLevels -ne $State.DesiredLevels) { return $true }
    $recorded = Read-SccacheRemoteJson -Path (Get-SccacheRemoteStampPath)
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
    if (-not $State) { return }
    $stampPath = Get-SccacheRemoteStampPath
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
    $port = Get-SccacheServerPort
    $running = $null
    if (Test-SccacheEndpointListening -Port $port) {
        $stats = Invoke-SccacheControl -Command '--show-stats' -Port $port
        if ($stats.ExitCode -eq 0 -and $stats.PSObject.Properties['Output']) { $running = Get-SccacheCacheLevelCount -StatsText $stats.Output }
    }
    $reachable = if ($config) { [bool](Test-SccacheRemoteEndpoint -Endpoint $config.Endpoints -TimeoutMs $config.PreflightTimeoutMs) } else { $false }
    $userConf = if (Test-IsWindows) { [Environment]::GetEnvironmentVariable('SCCACHE_CONF', 'User') } else { $env:SCCACHE_CONF }
    [pscustomobject]@{
        Configured          = [bool]$config
        ConfigPath          = Get-SccacheRemoteConfigPath
        ReadOnly            = if ($config) { $config.ReadOnly } else { $null }
        StoreReachable      = $reachable
        ServerPort          = $port
        RunningServerLevels = $running
        ExpectedLevels      = if (-not $config) { 1 } elseif ($reachable) { 2 } else { 1 }
        GeneratedConfPath   = Get-SccacheRemoteGeneratedConfPath
        UserEnvConfMatches  = ($userConf -eq (Get-SccacheRemoteGeneratedConfPath))
    }
}
