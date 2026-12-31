#Requires -Version 5.1

function ConvertTo-ReadOnlySecureString {
    param([Parameter(Mandatory)][string]$Value)
    $sec = [System.Security.SecureString]::new()
    foreach ($ch in $Value.ToCharArray()) {
        $sec.AppendChar($ch)
    }
    $sec.MakeReadOnly()
    return $sec
}

function Invoke-RedisRespReadinessProbe {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.Net.IPAddress]$Address,
        [Parameter(Mandatory)][int]$Port,
        [System.Management.Automation.PSCredential]$Credential,
        [switch]$LegacyAuth,
        [int]$TimeoutMs = 1500
    )

    $result = [ordered]@{
        Address       = "$Address"
        AddressFamily = "$($Address.AddressFamily)"
        Port          = $Port
        TcpOpen       = $false
        AuthOk        = $null
        PingOk        = $false
        KeyCount      = $null
        LatencyMs     = $null
        Error         = $null
    }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $client = $null
    try {
        $client = New-Object System.Net.Sockets.TcpClient ($Address.AddressFamily)
        $client.ReceiveTimeout = $TimeoutMs
        $client.SendTimeout = $TimeoutMs
        $ar = $client.BeginConnect($Address, $Port, $null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) {
            $result.Error = "TCP connect timeout after ${TimeoutMs}ms"
            return [pscustomobject]$result
        }
        $client.EndConnect($ar)
        $result.TcpOpen = $true
        $stream = $client.GetStream()
        $utf8 = New-Object System.Text.UTF8Encoding $false

        $writeCmd = {
            param([string[]]$Parts)
            $sb = [System.Text.StringBuilder]::new("*$($Parts.Count)`r`n")
            foreach ($part in $Parts) {
                $len = $utf8.GetByteCount($part)
                $null = $sb.Append("`$$len`r`n$part`r`n")
            }
            $bytes = $utf8.GetBytes($sb.ToString())
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Flush()
        }
        $readLine = {
            $buf = [System.Collections.Generic.List[byte]]::new()
            while ($true) {
                $b = $stream.ReadByte()
                if ($b -lt 0) { return $null }
                if ($b -eq 10) {
                    if ($buf.Count -gt 0 -and $buf[$buf.Count - 1] -eq 13) { $buf.RemoveAt($buf.Count - 1) }
                    return $utf8.GetString($buf.ToArray())
                }
                $buf.Add([byte]$b)
                if ($buf.Count -gt 4096) { throw 'RESP reply line exceeded 4096 bytes' }
            }
        }

        if ($Credential) {
            $token = $Credential.GetNetworkCredential().Password
            if ($token) {
                $authCmd = if (-not $LegacyAuth -and $Credential.UserName) { @('AUTH', $Credential.UserName, $token) } else { @('AUTH', $token) }
                & $writeCmd $authCmd
                $token = $null
                $authReply = & $readLine
                if ($authReply -eq '+OK') {
                    $result.AuthOk = $true
                } else {
                    $result.AuthOk = $false
                    $result.Error = "AUTH failed: $authReply"
                    $result.LatencyMs = [Math]::Round($sw.Elapsed.TotalMilliseconds, 1)
                    return [pscustomobject]$result
                }
            }
        }

        & $writeCmd @('PING')
        $pingReply = & $readLine
        if ($pingReply -eq '+PONG') {
            $result.PingOk = $true
        } else {
            $result.Error = "PING failed: $pingReply"
            $result.LatencyMs = [Math]::Round($sw.Elapsed.TotalMilliseconds, 1)
            return [pscustomobject]$result
        }

        & $writeCmd @('DBSIZE')
        $dbReply = & $readLine
        if ($dbReply -and $dbReply.StartsWith(':')) {
            $n = 0L
            if ([long]::TryParse($dbReply.Substring(1), [ref]$n)) { $result.KeyCount = $n }
        }
        $result.LatencyMs = [Math]::Round($sw.Elapsed.TotalMilliseconds, 1)
    } catch {
        $result.Error = $_.Exception.Message
        $result.LatencyMs = [Math]::Round($sw.Elapsed.TotalMilliseconds, 1)
    } finally {
        if ($client) { $client.Dispose() }
    }
    return [pscustomobject]$result
}

function Get-CargoConfigKeyAudit {
    [CmdletBinding()]
    param([string]$CargoHome, [string]$ProfileDir)

    $candidates = [System.Collections.Generic.List[string]]::new()
    if ($CargoHome) {
        foreach ($name in 'config', 'config.toml') {
            $p = Join-Path $CargoHome $name
            if (Test-Path -LiteralPath $p -PathType Leaf) { $candidates.Add($p) }
        }
    }
    if ($ProfileDir) {
        foreach ($name in 'config', 'config.toml') {
            $p = Join-Path (Join-Path $ProfileDir '.cargo') $name
            if (Test-Path -LiteralPath $p -PathType Leaf) {
                $full = [System.IO.Path]::GetFullPath($p)
                if ($candidates -notcontains $full) { $candidates.Add($full) }
            }
        }
    }

    $findings = [System.Collections.Generic.List[string]]::new()
    $forcedPorts = [System.Collections.Generic.List[object]]::new()
    $linkers = [System.Collections.Generic.List[object]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($file in $candidates) {
        $full = [System.IO.Path]::GetFullPath($file)
        if (-not $seen.Add($full)) { continue }
        $text = Get-Content -LiteralPath $full -Raw -ErrorAction SilentlyContinue
        if (-not $text) { continue }
        if ($text -match '(?m)^\s*SCCACHE_SERVER_PORT\s*=\s*\{\s*value\s*=\s*"(?<p>\d+)"[^}]*force\s*=\s*true') {
            $forcedPorts.Add([pscustomobject]@{ File = $full; Port = [int]$Matches['p'] })
        }
        foreach ($m in [regex]::Matches($text, '(?m)^\s*linker\s*=\s*"(?<l>[^"]+)"')) {
            $val = $m.Groups['l'].Value
            $linkers.Add([pscustomobject]@{ File = $full; Linker = $val })
            if ($val -eq 'lld-link') {
                $findings.Add("Legacy linker 'lld-link' in $full (prefer 'rust-lld' for cross-host sccache hits)")
            } elseif ($val -match '^[A-Za-z]:\\' -or $val -match '^/') {
                $findings.Add("Absolute linker path '$val' in $full breaks cross-host sccache key sharing (prefer 'rust-lld')")
            }
        }
        foreach ($m in [regex]::Matches($text, '(?m)^\s*\[(?<s>profile\.(dev|test|release|bench)(\.[^\]]+)?)\]')) {
            $findings.Add("[$($m.Groups['s'].Value)] in $full outranks every project's own profile and splits this host's sccache keys from the others")
        }
        if ($text -match '(?ms)^\s*\[(build|target\.x86_64-pc-windows-msvc)\][^\[]*?^\s*rustflags\s*=') {
            $findings.Add("rustflags in [$($Matches[1])] of $full are part of every sccache key; a host without them shares nothing with this one")
        }
    }
    if ($env:CARGO_USE_LLD -and -not (Test-Truthy $env:CARGO_USE_LLD)) {
        $findings.Add("CARGO_USE_LLD=$env:CARGO_USE_LLD is set; wrapper builds then name this host's own link.exe by its path, so no other host shares their crates")
    }
    if ($seen.Count -gt 1) {
        $findings.Add("Multiple Cargo config files active: $(@($seen) -join ', ') (risk of duplicated rustflags or conflicting ports)")
    }
    if ($forcedPorts.Count -gt 1) {
        $distinct = @($forcedPorts.Port | Sort-Object -Unique)
        if ($distinct.Count -gt 1) {
            $findings.Add("Conflicting forced SCCACHE_SERVER_PORT values across Cargo configs: $($distinct -join ', ')")
        }
    }
    if ($env:CARGO_USE_NATIVE -eq '1') {
        $findings.Add("CARGO_USE_NATIVE=1 is set; -C target-cpu=native prevents cross-host sccache sharing")
    }
    [pscustomobject]@{
        ConfigFiles = @($seen)
        ForcedPorts = @($forcedPorts)
        Linkers     = @($linkers)
        Findings    = @($findings)
    }
}

function Get-CargoNativeSetting {
    param([string]$Name, [string]$Scope)
    if ($Scope -eq 'Process') { return [Environment]::GetEnvironmentVariable($Name) }
    $value = [Environment]::GetEnvironmentVariable($Name, 'User')
    if ($null -eq $value) { $value = [Environment]::GetEnvironmentVariable($Name, 'Machine') }
    return $value
}

function Get-CargoNativeTool {
    param([ValidateSet('cmake','sccache')][string]$Name, [int]$TimeoutMs)
    # Probe only the first application. A working later copy cannot fix a broken shim.
    $paths = @(Get-Command -Name $Name -CommandType Application -All -ErrorAction SilentlyContinue |
        Select-Object -ExpandProperty Source -Unique)
    $tool = [pscustomobject]@{ Name = $Name; Path = $null; Alternatives = @(); Status = 'Missing' }
    if (!$paths.Count) { return $tool }
    $tool.Path = $paths[0]
    $tool.Alternatives = @($paths | Select-Object -Skip 1)
    $tool.Status = 'Failed'
    $p = [Diagnostics.Process]::new()
    $p.StartInfo = [Diagnostics.ProcessStartInfo]::new($tool.Path, '--version')
    $p.StartInfo.UseShellExecute = $false
    $p.StartInfo.CreateNoWindow = $true
    $p.StartInfo.RedirectStandardOutput = $true
    $p.StartInfo.RedirectStandardError = $true
    try {
        $timer = [Diagnostics.Stopwatch]::StartNew()
        if (!$p.Start()) { return $tool }
        $stdout = $p.StandardOutput.ReadToEndAsync()
        $stderr = $p.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)
        $tool.Status = 'Timeout'
        if (!$p.WaitForExit($TimeoutMs)) { $p.Kill(); return $tool }
        $left = [int][Math]::Max(0, $TimeoutMs - $timer.ElapsedMilliseconds)
        if (![Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($stdout, $stderr), $left)) { return $tool }
        $tool.Status = 'Failed'
        if ($p.ExitCode -eq 0 -and $stdout.Result -match "^$Name (?:version )?\d+\.") { $tool.Status = 'OK' }
    } catch { $tool.Status = 'Failed' } finally { $p.Dispose() }
    return $tool
}

function Get-CargoNativeReadiness {
    param([int]$ManagedPort, [int]$TimeoutMs)
    $issues = [Collections.Generic.List[string]]::new()
    $scopes = @('Process')
    if (Test-IsWindows) { $scopes += 'Persistent' }
    $needsCache = $false
    $launchers = @(foreach ($scope in $scopes) {
        $raw = Get-CargoNativeSetting SCCACHE_SERVER_PORT $scope
        $port = 4226
        if ($raw -and (![int]::TryParse($raw, [ref]$port) -or $port -lt 1 -or $port -gt 65535)) { $port = $null }
        $row = [ordered]@{ Scope = $scope; Port = $port }
        $usesCache = $false
        foreach ($lang in 'C','CXX','CUDA') {
            $value = Get-CargoNativeSetting "CMAKE_${lang}_COMPILER_LAUNCHER" $scope
            # Launcher lists may contain secrets. Never print or execute them.
            $row[$lang] = if (!$value) { 'Unset' } elseif ($value -match '^sccache(?:\.exe)?(?:;|$)') {
                $usesCache = $true
                'sccache'
            } else { 'Custom' }
        }
        if ($usesCache) {
            $needsCache = $true
            if (!$port) { $issues.Add("$scope SCCACHE_SERVER_PORT is invalid") }
            elseif ($port -ne $ManagedPort) { $issues.Add("$scope CMake uses sccache port $port but CargoTools selects $ManagedPort") }
        }
        [pscustomobject]$row
    })
    if ($launchers.Count -gt 1) {
        foreach ($lang in 'C','CXX','CUDA') {
            if ($launchers[1].$lang -eq 'sccache' -and $launchers[0].$lang -eq 'Unset') {
                $issues.Add("Open a new shell to inherit the $lang sccache launcher")
            }
        }
    }
    $tools = @(Get-CargoNativeTool cmake $TimeoutMs
        if ($needsCache) { Get-CargoNativeTool sccache $TimeoutMs })
    foreach ($tool in $tools) {
        if ($tool.Status -ne 'OK') { $issues.Add("Check PATH for $($tool.Name) ($($tool.Status))") }
    }
    [pscustomobject]@{ Launchers = $launchers; Tools = $tools; Findings = $issues.ToArray() }
}

function Test-CargoRemoteReadiness {
    <#
    .SYNOPSIS
    Pre-build readiness assessment for remote sccache stores, port alignment, cross-host keys, and offload hosts.
    .DESCRIPTION
    Performs read-only checks without printing secrets:
      1. Port audit (env SCCACHE_SERVER_PORT, resolved-port.txt, forced Cargo config pins, active status port).
      2. Key alignment (duplicate Cargo configs, linker spelling, CARGO_USE_NATIVE, stale server Base directories).
      3. DNS (A + AAAA) + IPv4/IPv6 TCP + Redis RESP AUTH/PING/DBSIZE probe for each configured endpoint.
      4. Local sccache daemon level health.
      5. Optional SSH offload host readiness probe when -OffloadHost is specified.
      6. With -CheckNative, standalone CMake launchers, port alignment and fixed tool version probes.
    Returns OverallStatus ('Ready' | 'Degraded' | 'NotReady') and ExitCode (0 | 1 | 2).
    #>
    [CmdletBinding()]
    param(
        [string]$ConfigPath = (Get-SccacheRemoteConfigPath),
        [ValidateRange(100, 15000)][int]$TimeoutMs = 1500,
        [string[]]$OffloadHost = @(),
        [switch]$Json,
        [switch]$Strict,
        [switch]$CheckNative
    )

    $remediation = [System.Collections.Generic.List[string]]::new()
    $profileDir = Get-SccacheRemoteProfileDir
    $cargoHome = if ($env:CARGO_HOME) { $env:CARGO_HOME } else {
        try {
            $mc = Get-MachineConfig
            if ($mc['CargoHome']) { $mc['CargoHome'] } else { Join-Path (Resolve-CacheRoot) 'cargo-home' }
        } catch { Join-Path $profileDir '.cargo' }
    }

    # 1. Port audit
    $envPort = if ($env:SCCACHE_SERVER_PORT -match '^\d+$') { [int]$env:SCCACHE_SERVER_PORT } else { $null }
    $persistedPort = $null
    try {
        $pf = Get-SccachePortStateFile -CacheRoot (Resolve-CacheRoot)
        if (Test-Path -LiteralPath $pf) {
            $rawP = (Get-Content -LiteralPath $pf -Raw -ErrorAction SilentlyContinue).Trim()
            if ($rawP -match '^\d+$') { $persistedPort = [int]$rawP }
        }
    } catch { $persistedPort = $null }
    $forcedPort = $null
    try {
        $fp = Get-CargoConfigForcedSccachePort -CargoHome $cargoHome
        if ($fp) { $forcedPort = [int]$fp.Port }
    } catch { $forcedPort = $null }
    $activePort = Get-SccacheRemoteStatusPort
    $portConflicts = [System.Collections.Generic.List[string]]::new()
    if ($envPort -and $forcedPort -and $envPort -ne $forcedPort) {
        $portConflicts.Add("Env SCCACHE_SERVER_PORT=$envPort differs from forced Cargo config port=$forcedPort")
    }
    if ($envPort -and $persistedPort -and $envPort -ne $persistedPort) {
        $portConflicts.Add("Env SCCACHE_SERVER_PORT=$envPort differs from persisted resolved-port.txt=$persistedPort")
    }
    if ($forcedPort -and $persistedPort -and $forcedPort -ne $persistedPort) {
        $portConflicts.Add("Forced Cargo config port=$forcedPort differs from persisted resolved-port.txt=$persistedPort")
    }
    $portAudit = [pscustomobject]@{
        ActivePort    = $activePort
        EnvPort       = $envPort
        PersistedPort = $persistedPort
        ForcedPort    = $forcedPort
        Conflicts     = @($portConflicts)
    }
    foreach ($c in $portConflicts) { $remediation.Add("Port mismatch: $c") }

    # 2. Key alignment
    $keyAudit = Get-CargoConfigKeyAudit -CargoHome $cargoHome -ProfileDir $profileDir
    foreach ($f in $keyAudit.Findings) { $remediation.Add($f) }

    # 3. Config + DNS (A+AAAA) + IPv4/IPv6 TCP + Redis RESP probe
    $configWarnings = $null
    $config = Get-SccacheRemoteConfig -Path $ConfigPath -WarningVariable configWarnings -WarningAction SilentlyContinue
    $configError = $null
    if (-not $config -and $configWarnings -and @($configWarnings).Count -gt 0) {
        $configError = (@($configWarnings) | ForEach-Object { "$_" }) -join '; '
        $remediation.Add("Invalid remote sccache config: $configError")
    } elseif (-not $config -and $ConfigPath -and (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
        $rawContent = Get-Content -LiteralPath $ConfigPath -Raw -ErrorAction SilentlyContinue
        if ([string]::IsNullOrWhiteSpace($rawContent) -or $rawContent.Trim() -eq 'null') {
            $configError = "Config file $ConfigPath is empty or null"
            $remediation.Add("Invalid remote sccache config: $configError")
        }
    }
    $endpointResults = [System.Collections.Generic.List[object]]::new()
    $credential = $null
    $legacyAuth = $false
    if ($config -and $config.PasswordFile) {
        $rawPw = (Get-Content -LiteralPath $config.PasswordFile -Raw).Trim()
        if ($rawPw) {
            $secPw = ConvertTo-ReadOnlySecureString -Value $rawPw
            $rawPw = $null
            if ($config.Username) {
                $credential = [System.Management.Automation.PSCredential]::new($config.Username, $secPw)
            } else {
                $credential = [System.Management.Automation.PSCredential]::new('default', $secPw)
                $legacyAuth = $true
            }
        }
    }
    $anyHealthy = $false
    $anyAuthFail = $false
    if ($config) {
        foreach ($ep in $config.Endpoints) {
            $ips = [System.Collections.Generic.List[System.Net.IPAddress]]::new()
            $dnsErr = $null
            $lit = $null
            if ([System.Net.IPAddress]::TryParse($ep.Host, [ref]$lit)) {
                $ips.Add($lit)
            } else {
                try {
                    foreach ($a in [System.Net.Dns]::GetHostAddresses($ep.Host)) {
                        if ($a.AddressFamily -in @([System.Net.Sockets.AddressFamily]::InterNetwork, [System.Net.Sockets.AddressFamily]::InterNetworkV6) -and -not $a.IsIPv6LinkLocal) {
                            $ips.Add($a)
                        }
                    }
                } catch { $dnsErr = $_.Exception.Message }
            }
            $probes = [System.Collections.Generic.List[object]]::new()
            foreach ($ip in $ips) {
                $pr = Invoke-RedisRespReadinessProbe -Address $ip -Port $ep.Port -Credential $credential -LegacyAuth:$legacyAuth -TimeoutMs $TimeoutMs
                $probes.Add($pr)
                if ($pr.TcpOpen -and $pr.PingOk -and ($null -eq $pr.AuthOk -or $pr.AuthOk)) { $anyHealthy = $true }
                if ($pr.AuthOk -eq $false) { $anyAuthFail = $true }
            }
            $endpointResults.Add([pscustomobject]@{
                Endpoint = "$($ep.Host):$($ep.Port)"
                Host     = $ep.Host
                Port     = $ep.Port
                DnsError = $dnsErr
                HasIPv4  = [bool]@($ips | Where-Object AddressFamily -eq 'InterNetwork').Count
                HasIPv6  = [bool]@($ips | Where-Object AddressFamily -eq 'InterNetworkV6').Count
                Probes   = @($probes)
                Healthy  = [bool]@($probes | Where-Object { $_.TcpOpen -and $_.PingOk -and ($null -eq $_.AuthOk -or $_.AuthOk) }).Count
            })
        }
    }
    $credential = $null

    # 4. Local sccache daemon health
    $runningLevels = $null
    $staleBaseDirs = [System.Collections.Generic.List[string]]::new()
    if (Test-SccacheEndpointListening -Port $activePort) {
        $stats = Invoke-SccacheControl -Command '--show-stats' -Port $activePort
        if ($stats.ExitCode -eq 0 -and $stats.Output) {
            $runningLevels = Get-SccacheCacheLevelCount -StatsText $stats.Output
            foreach ($line in ($stats.Output -split "`r?`n")) {
                if ($line -match '^\s*Base directories\s+(?<dirs>.+?)\s*$') {
                    foreach ($bd in ($Matches['dirs'] -split ',\s*')) {
                        if ($bd -and $bd -ine '(none)' -and -not (Test-Path -LiteralPath $bd)) {
                            $staleBaseDirs.Add($bd)
                        }
                    }
                }
            }
        }
    }
    $userConf = if (Test-IsWindows) { [Environment]::GetEnvironmentVariable('SCCACHE_CONF', 'User') } else { $env:SCCACHE_CONF }
    $genConf = Get-SccacheRemoteGeneratedConfPath
    $localServer = [pscustomobject]@{
        ServerPort          = $activePort
        RunningServerLevels = $runningLevels
        ExpectedLevels      = if (-not $config) { 1 } elseif ($anyHealthy) { 2 } else { 1 }
        UserEnvConfMatches  = ($userConf -eq $genConf)
        StaleBaseDirs       = @($staleBaseDirs)
    }
    if ($staleBaseDirs.Count -gt 0) {
        $remediation.Add("Running sccache server on port $activePort has missing Base directories: $($staleBaseDirs -join ', ') (restart server from active checkout when idle)")
    }
    if ($config -and -not $localServer.UserEnvConfMatches) {
        $remediation.Add("User SCCACHE_CONF does not point to $genConf")
    }
    if ($config -and $anyHealthy -and $null -ne $runningLevels -and $runningLevels -ne 2) {
        $remediation.Add("Running sccache server on port $activePort uses $runningLevels level(s); expected 2 (run Start-SccacheServer -Force when idle)")
    }
    if ($anyAuthFail) {
        $remediation.Add("One or more endpoints rejected AUTH credentials; verify passwordFile and store users.acl")
    }
    if ($config -and -not $anyHealthy) {
        $remediation.Add("No configured remote sccache endpoint passed TCP + RESP PING")
    }

    # 5. Optional SSH offload target probes
    $offloadResults = [System.Collections.Generic.List[object]]::new()
    if ($OffloadHost.Count -gt 0) {
        $probeScript = @'
$os = Get-CimInstance Win32_OperatingSystem
$freeRam = [math]::Round($os.FreePhysicalMemory / 1MB, 1)
$freeC = [math]::Round((Get-PSDrive C).Free / 1GB, 1)
$freeT = if (Get-PSDrive T -ErrorAction SilentlyContinue) { [math]::Round((Get-PSDrive T).Free / 1GB, 1) } else { $null }
$rsDu = [bool](Get-Command rs-du -ErrorAction SilentlyContinue)
$qDir = 'T:\RustCache\cargo-queue\tickets'
$qDepth = if (Test-Path $qDir) { @(Get-ChildItem $qDir -File -ErrorAction SilentlyContinue).Count } else { 0 }
[pscustomobject]@{ FreeRamGB = $freeRam; FreeC_GB = $freeC; FreeT_GB = $freeT; QueueDepth = $qDepth; RsDuInstalled = $rsDu } | ConvertTo-Json -Compress
'@
        $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($probeScript))
        foreach ($oh in $OffloadHost) {
            try {
                $raw = & ssh -o ConnectTimeout=4 -o BatchMode=yes $oh "pwsh -NoProfile -EncodedCommand $enc" 2>$null
                if ($LASTEXITCODE -eq 0 -and $raw) {
                    $info = ($raw -join '') | ConvertFrom-Json
                    $offloadResults.Add([pscustomobject]@{
                        Host          = $oh
                        Reachable     = $true
                        FreeRamGB     = $info.FreeRamGB
                        FreeC_GB      = $info.FreeC_GB
                        FreeT_GB      = $info.FreeT_GB
                        QueueDepth    = $info.QueueDepth
                        RsDuInstalled = [bool]$info.RsDuInstalled
                        Recommended   = ($info.FreeRamGB -ge 16 -and $info.QueueDepth -le 1)
                    })
                } else {
                    $offloadResults.Add([pscustomobject]@{ Host = $oh; Reachable = $false; Recommended = $false })
                }
            } catch {
                $offloadResults.Add([pscustomobject]@{ Host = $oh; Reachable = $false; Recommended = $false })
            }
        }
    }

    if ($CheckNative) {
        $native = Get-CargoNativeReadiness -ManagedPort $activePort -TimeoutMs $TimeoutMs
        foreach ($issue in $native.Findings) { $remediation.Add($issue) }
    }

    $overall = if ($configError -or ($config -and (-not $anyHealthy -or $anyAuthFail))) {
        'NotReady'
    } elseif ($CheckNative -and $native.Findings.Count) {
        'Degraded'
    } elseif ($portConflicts.Count -gt 0 -or $keyAudit.Findings.Count -gt 0 -or $staleBaseDirs.Count -gt 0 -or ($config -and -not $localServer.UserEnvConfMatches) -or ($config -and $anyHealthy -and $null -ne $runningLevels -and $runningLevels -ne 2) -or ($config -and @($endpointResults | Where-Object { -not $_.Healthy }).Count -gt 0)) {
        'Degraded'
    } else {
        'Ready'
    }
    $exitCode = switch ($overall) { 'Ready' { 0 } 'Degraded' { 1 } default { 2 } }

    $report = [pscustomobject]@{
        OverallStatus  = $overall
        ExitCode       = $exitCode
        Configured     = [bool]$config
        ConfigError    = $configError
        ConfigPath     = $ConfigPath
        PortAudit      = $portAudit
        KeyAlignment   = $keyAudit
        Endpoints      = @($endpointResults)
        LocalServer    = $localServer
        OffloadTargets = @($offloadResults)
        Remediation    = @($remediation)
    }

    if ($CheckNative) { $report | Add-Member -NotePropertyName NativeTools -NotePropertyValue $native }
    if ($Strict -and $exitCode -ne 0) {
        throw "Remote build cache readiness is $overall (exit $exitCode): $($remediation -join '; ')"
    }
    if ($Json) { return ($report | ConvertTo-Json -Depth 6) }
    return $report
}
