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
    fail (docs/remote-sccache.md, "Unreachable store"). A store can be open or ask for a login. A password never
    enters the process environment; it lives only in the password file and in the generated config, both
    readable by the owner alone.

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
# The signed-in user's profile folder as the operating system records it. On Windows this is the known folder, which
# HOME and USERPROFILE do not move; on Linux and macOS .NET returns $HOME. Tests replace it.
$script:SccacheRemoteProfileDirLookup = { [Environment]::GetFolderPath([Environment+SpecialFolder]::UserProfile) }

function Get-SccacheRemoteProfileDir {
    <#
    .SYNOPSIS
    Base folder for the host config and for "~" in it: the OS profile folder, else $HOME.
    .DESCRIPTION
    Not $HOME: agent sessions redirect HOME and USERPROFILE to a private folder while LOCALAPPDATA, where the
    generated config and stamps live, stays shared. A build that resolved the host config under the redirected
    home saw none and rolled the shared config back to disk-only (gen9, 2026-12-15; docs/remote-sccache.md).
    #>
    $dir = & $script:SccacheRemoteProfileDirLookup
    if ($dir) { return $dir }
    return $HOME
}

function Get-SccacheRemoteConfigPath {
    if ($env:CARGOTOOLS_SCCACHE_REMOTE_CONFIG) { return $env:CARGOTOOLS_SCCACHE_REMOTE_CONFIG }
    return Join-Path (Join-Path (Join-Path (Get-SccacheRemoteProfileDir) '.config') 'cargotools') 'sccache-remote.json'
}

function Get-SccacheRemoteStateDir {
    if ($env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR) { return $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR }
    if ($env:LOCALAPPDATA) { return Join-Path $env:LOCALAPPDATA 'CargoTools' }
    return Join-Path (Join-Path (Get-SccacheRemoteProfileDir) '.config') 'cargotools'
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
        return Join-Path (Get-SccacheRemoteProfileDir) $Path.Substring([Math]::Min(2, $Path.Length))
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
    # No passwordFile: the store is open, and no login is sent. A file that is named must be there and hold a
    # password, or a mistyped path would look like an open store.
    $passwordFile = Resolve-SccacheRemoteUserPath ([string](Get-SccacheRemoteField $raw 'passwordFile' ''))
    if ($passwordFile) {
        if (-not (Test-Path -LiteralPath $passwordFile -PathType Leaf)) {
            Write-Warning "[sccache-remote] Password file named in $Path not found; remote level disabled."
            return $null
        }
        try {
            $passwordText = "$(Get-Content -LiteralPath $passwordFile -Raw -ErrorAction Stop)"
        } catch {
            Write-Warning "[sccache-remote] Password file named in $Path cannot be read; remote level disabled."
            return $null
        }
        if (-not $passwordText.Trim()) {
            Write-Warning "[sccache-remote] Password file named in $Path is empty; remote level disabled."
            return $null
        }
        $passwordText = $null
    }
    try {
        $ioTimeout = [int](Get-SccacheRemoteField $raw 'ioTimeoutSecs' 1)
        $preflight = [int](Get-SccacheRemoteField $raw 'preflightTimeoutMs' 400)
    } catch {
        Write-Warning "[sccache-remote] ioTimeoutSecs and preflightTimeoutMs in $Path must be whole numbers; remote level disabled."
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
        IoTimeoutSecs      = [Math]::Max(1, $ioTimeout)
        PreflightTimeoutMs = [Math]::Min(60000, [Math]::Max(50, $preflight))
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

    $probes = [System.Collections.Generic.List[object]]::new()
    $winner = $null
    try {
        foreach ($c in $candidates) {
            # A candidate whose socket cannot be made (an IPv6 address on an IPv4-only host) is skipped, not fatal.
            $client = $null
            try {
                $client = New-Object System.Net.Sockets.TcpClient ($c.Address.AddressFamily)
                $probes.Add([pscustomobject]@{ Candidate = $c; Client = $client; Task = $client.ConnectAsync($c.Address, $c.Port) })
            } catch {
                if ($client) { $client.Dispose() }
                Write-Verbose "[sccache-remote] cannot probe $($c.Address): $($_.Exception.Message)"
            }
        }
        while ($probes.Count -gt 0) {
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
            $remaining = $connectDeadlineMs - [int]$clock.ElapsedMilliseconds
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
        $lines.Add('')
        $lines.Add('[cache.redis]')
        $lines.Add('endpoint = ' + (Format-SccacheRemoteTomlString "redis://${hostText}:$($Endpoint.Port)"))
        # A user without a password is no login, so neither is named then.
        if ($Config.PasswordFile) {
            $password = (Get-Content -LiteralPath $Config.PasswordFile -Raw).Trim()
            if ($Config.Username) { $lines.Add('username = ' + (Format-SccacheRemoteTomlString $Config.Username)) }
            $lines.Add('password = ' + (Format-SccacheRemoteTomlString $password))
        }
        $lines.Add('key_prefix = ' + (Format-SccacheRemoteTomlString $Config.KeyPrefix))
        $lines.Add("io_timeout_secs = $($Config.IoTimeoutSecs)")
        $lines.Add('rw_mode = ' + $(if ($Config.ReadOnly) { '"READ_ONLY"' } else { '"READ_WRITE"' }))
    }
    return ($lines -join "`n") + "`n"
}

function Set-SccacheRemoteFileAcl {
    # Owner-only access: the generated config can hold a store password.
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

function Test-SccacheRemoteConfMultiLevel {
    # True when the generated config at $Path has a store level (the [cache.redis] section Get-SccacheRemoteConfText
    # writes only for two levels). A missing or unreadable file is not multi-level.
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    try { return [bool]((Read-SccacheRemoteSharedText -Path $Path) -match '(?m)^\s*\[cache\.redis\]\s*$') }
    catch { return $false }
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
    param([bool]$Configured, $DesiredLevels = $null, [string]$ConfPath = $null, [string]$ConfHash = $null, [bool]$ReadOnly = $false, $RollbackPort = $null, [bool]$Skipped = $false)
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
    if (-not (Test-Path -LiteralPath $ConfigPath) -and (Test-SccacheRemoteConfMultiLevel -Path $confPath)) {
        # This build sees no host config, yet the shared generated config uses the store, so another build on this
        # host does see one. A missing file cannot tell "removed" from "not visible here" (a redirected home, a
        # caller's CARGOTOOLS_SCCACHE_REMOTE_CONFIG), so leave the shared config, stamps and server alone.
        # Rollback is "enabled": false, which every build sees.
        Write-Warning "[sccache-remote] no host config at $ConfigPath, but $confPath uses the fleet store; leaving it as it is. To switch the store off, set `"enabled`": false in the host config."
        $script:SccacheRemoteState = New-SccacheRemoteState -Configured $false -Skipped $true
        return $script:SccacheRemoteState
    }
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
        return ($null -ne $State.RollbackPort -and $Port -in @($State.RollbackPort) -and $RunningLevels -gt 1)
    }
    if ($RunningLevels -ne $State.DesiredLevels) { return $true }
    $recorded = Read-SccacheRemoteJson -Path (Get-SccacheRemoteStampPath -Port $Port)
    if (-not $recorded) { return $false }
    return ([int](Get-SccacheRemoteField $recorded 'port' 0) -eq $Port -and [string](Get-SccacheRemoteField $recorded 'confHash' '') -ne $State.ConfHash)
}

function Get-SccacheRemoteRestartMode {
    <#
    .SYNOPSIS
    What Start-SccacheServer does with a running server that does not match the remote state (issue #49).
    .DESCRIPTION
    CARGOTOOLS_SCCACHE_REMOTE_RESTART:
      unset or any other value  'explicit': warn and keep the server; `Start-SccacheServer -Force` restarts it.
      '0'                       'off': keep the server and say nothing above Verbose (the original opt-out).
      'idle'                    restart only when Get-SccacheHostBusyReason finds the host idle.
    The automatic restart used to be the default. sccache 0.21 cannot report compiles in flight, so a wrapped
    build restarted the shared server under other builds' compiles (gen9, 2026-12-15).
    #>
    [OutputType([string])]
    param()
    switch (([string]$env:CARGOTOOLS_SCCACHE_REMOTE_RESTART).Trim().ToLowerInvariant()) {
        '0' { return 'off' }
        'idle' { return 'idle' }
        default { return 'explicit' }
    }
}

function Get-SccacheForeignCompileProcess {
    # Compiler processes on this host. Start-SccacheServer runs before the wrapper launches cargo, so none of
    # these belong to the calling build, except when the wrapper itself runs under cargo (a build script); the
    # restart is then deferred, which is the safe direction.
    @(Get-Process -Name 'rustc', 'cargo', 'clippy-driver', 'rustdoc' -ErrorAction SilentlyContinue |
        Where-Object { $_.Id -ne $PID })
}

function Get-SccacheCompileRequestCount {
    # The server's "Compile requests" total from `sccache --show-stats`, or $null when it cannot be read.
    param([int]$Port)
    try {
        $stats = Invoke-SccacheControl -Command '--show-stats' -Port $Port
    } catch {
        return $null
    }
    if ($stats.ExitCode -ne 0 -or -not $stats.Output) { return $null }
    foreach ($line in ($stats.Output -split "`r?`n")) {
        if ($line -match '^\s*Compile requests\s+(?<n>\d+)\s*$') { return [long]$Matches['n'] }
    }
    return $null
}

function Get-SccacheHostBusyReason {
    <#
    .SYNOPSIS
    Why the shared server on $Port should not be restarted now, or $null when the host looks idle.
    .DESCRIPTION
    A heuristic, because sccache reports totals only: any rustc/cargo/clippy-driver/rustdoc process on the host,
    or a change in the server's compile-request total across $SampleMilliseconds, counts as busy. Stats that
    cannot be read count as busy too. A build between two crates can still look idle; such a build's compiles
    fall back to plain rustc while the server restarts (SCCACHE_IGNORE_SERVER_IO_ERROR=1).
    #>
    param([int]$Port, [int]$SampleMilliseconds = 2000)
    $compilers = @(Get-SccacheForeignCompileProcess)
    if ($compilers.Count -gt 0) {
        $names = ($compilers | ForEach-Object { "$($_.Name) ($($_.Id))" } | Select-Object -First 5) -join ', '
        return "$($compilers.Count) compiler process(es) running: $names"
    }
    $before = Get-SccacheCompileRequestCount -Port $Port
    if ($null -eq $before) { return 'the server compile-request count could not be read' }
    Start-Sleep -Milliseconds $SampleMilliseconds
    $after = Get-SccacheCompileRequestCount -Port $Port
    if ($null -eq $after) { return 'the server compile-request count could not be read' }
    if ($after -ne $before) { return "the server took $($after - $before) compile requests in $SampleMilliseconds ms" }
    return $null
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
    # A port the cargo config forces comes first: a wrapped build uses it whatever else is set (issue #51).
    try {
        $cargoHome = $env:CARGO_HOME
        if (-not $cargoHome) {
            $mc = Get-MachineConfig
            $cargoHome = if ($mc['CargoHome']) { $mc['CargoHome'] } else { Join-Path (Resolve-CacheRoot) 'cargo-home' }
        }
        $forced = Get-CargoConfigForcedSccachePort -CargoHome $cargoHome
        if ($forced) { return [int]$forced.Port }
    } catch {
        Write-Verbose "[sccache-remote] could not check the cargo config for a forced port: $($_.Exception.Message)"
    }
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
