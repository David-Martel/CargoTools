#Requires -Modules Pester
<#
.SYNOPSIS
Tests for fleet store selection in the remote sccache level (Private/SccacheRemote.ps1): named stores with their
own credentials, priority, measured latency, skip-not-disable, failover and the recorded choice.
docs/remote-sccache.md ("Fleet stores") describes the behaviour.
.DESCRIPTION
Why these tests exist:
- One config file is copied unchanged to every host, but not every host holds every store's credential. A store
  this host cannot use must be skipped; it must never turn the other stores off.
- The owner's rule is that the MS01 store is used whenever it answers. Priority therefore beats latency, and
  latency only decides between stores of equal priority. A test in which the faster store wins by accident
  would pass without the priority rule, so each ordering test has a control that the delay is real.
- A store that answers TCP but rejects the server's start must not leave the host without a cache while another
  store works, and must not make every following build restart the shared server back onto it.
- The store a build used (or that none answered) must be visible, because a silent fall-back to the local disk
  is a slower build that nobody sees.
Fake stores are loopback listeners. A loopback connect completes instantly, so "slow" is simulated through the
module's connect seam ($script:SccacheRemoteConnect) with a real delayed connect to a real listener. "Down" is a
port with no listener (refused at once). Addresses are 127.0.0.x and RFC 5737 documentation addresses only.
#>

BeforeAll {
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'CargoTools.psd1') -Force
    . (Join-Path $PSScriptRoot 'Support/SccacheRemoteIsolation.ps1')
    Enter-SccacheRemoteTestIsolation
    $script:M = Get-Module CargoTools

    if (-not ('CargoToolsTestDelayedConnect' -as [type])) {
        Add-Type -TypeDefinition @'
using System.Net;
using System.Net.Sockets;
using System.Threading.Tasks;
public static class CargoToolsTestDelayedConnect {
    public static Task Run(TcpClient client, IPAddress address, int port, int delayMs) {
        return Task.Delay(delayMs).ContinueWith(t => client.ConnectAsync(address, port)).Unwrap();
    }
}
'@
    }

    function script:New-Listener {
        param([string]$Address = '127.0.0.1')
        $l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Parse($Address), 0)
        $l.Start()
        $l
    }
    function script:Get-ClosedPort {
        $l = New-Listener; $p = $l.LocalEndpoint.Port; $l.Stop(); $p
    }
    function script:Set-ConnectDelay {
        # Makes connects to the given ports take the given time on top of the real connect.
        param([hashtable]$DelayByPort)
        $sb = {
            param($Client, $Address, $Port)
            if ($DelayByPort.ContainsKey([int]$Port)) { [CargoToolsTestDelayedConnect]::Run($Client, $Address, $Port, [int]$DelayByPort[[int]$Port]) }
            else { $Client.ConnectAsync($Address, $Port) }
        }.GetNewClosure()
        & $script:M { param($b) $script:SccacheRemoteConnect = $b } $sb
    }
    function script:Reset-ConnectSeam {
        & $script:M { $script:SccacheRemoteConnect = { param([System.Net.Sockets.TcpClient]$Client, [System.Net.IPAddress]$Address, [int]$Port) $Client.ConnectAsync($Address, $Port) } }
    }
    function script:New-EndpointFixture {
        param([string]$Store, [int]$Priority, [string]$HostName = '127.0.0.1', [int]$Port)
        [pscustomobject]@{ Host = $HostName; Port = $Port; Store = $Store; Priority = $Priority }
    }
    function script:Probe {
        param([object[]]$Endpoint, [string]$Prefer = '', [int]$TimeoutMs = 2500)
        & $script:M { param($e, $pref, $t) Test-SccacheRemoteEndpoint -Endpoint $e -TimeoutMs $t -PreferAddress $pref } $Endpoint $Prefer $TimeoutMs
    }
    # Writes a fleet-shaped host config. Each store: Name, Endpoints, Priority, Username, Secret, KeyPrefix,
    # ReadOnly, and NoSecretFile to leave its password file absent (a host without that credential).
    function script:New-StoresFixtureConfig {
        param([object[]]$Stores, [hashtable]$Extra = @{})
        $dir = Join-Path $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR '..'
        $entries = foreach ($s in $Stores) {
            $secretPath = Join-Path $dir ("fixture-$($s.Name).secret")
            Remove-Item -LiteralPath $secretPath -Force -ErrorAction SilentlyContinue
            if (-not $s.NoSecretFile) { [System.IO.File]::WriteAllText($secretPath, "$($s.Secret)`n") }
            $e = [ordered]@{ name = $s.Name; backend = $(if ($s.Backend) { $s.Backend } else { 'redis' }); priority = $s.Priority; endpoints = @($s.Endpoints)
                username = $s.Username; passwordFile = $secretPath; keyPrefix = $s.KeyPrefix; readOnly = [bool]$s.ReadOnly }
            $e
        }
        $body = [ordered]@{ enabled = $true; ioTimeoutSecs = 1; preflightTimeoutMs = 300; stores = @($entries) }
        foreach ($k in $Extra.Keys) { $body[$k] = $Extra[$k] }
        [System.IO.File]::WriteAllText($env:CARGOTOOLS_SCCACHE_REMOTE_CONFIG, ($body | ConvertTo-Json -Depth 6))
    }
    function script:Reset-StoresFixtureState {
        Remove-Item -LiteralPath $env:CARGOTOOLS_SCCACHE_REMOTE_CONFIG -Force -ErrorAction SilentlyContinue
        Get-ChildItem -LiteralPath $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR -Force | Remove-Item -Force -Recurse
        foreach ($n in 'SCCACHE_CONF', 'SCCACHE_BASEDIRS', 'SCCACHE_BASEDIRS_VERBATIM_ENV_DEPS') { [Environment]::SetEnvironmentVariable($n, [NullString]::Value) }
        & $script:M { $script:SccacheRemoteState = $null; $script:SccacheRemoteBasedirs = $null; $script:SccacheRemoteProbeTtlSeconds = 20 }
        Reset-ConnectSeam
    }
    $script:SecretA = 'fixture-a-' + [guid]::NewGuid().ToString('N')
    $script:SecretB = 'fixture-b-' + [guid]::NewGuid().ToString('N')
}

AfterAll {
    Reset-ConnectSeam
    Exit-SccacheRemoteTestIsolation
}

Describe 'Get-SccacheRemoteConfig stores' {
    BeforeEach { Reset-StoresFixtureState }

    It 'reads the original single-store shape as one store named default, unchanged' {
        # The live config of an already rolled-out host is this shape; the new code must not change what it means.
        $secret = Join-Path $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR '..\legacy.secret'
        [System.IO.File]::WriteAllText($secret, "legacy-secret`n")
        $legacy = [ordered]@{ enabled = $true; backend = 'redis'; endpoints = @('cache-store.example.invalid:6390'); username = 'sccache'
            passwordFile = $secret; keyPrefix = 'cargotools-host'; ioTimeoutSecs = 1; preflightTimeoutMs = 400 }
        [System.IO.File]::WriteAllText($env:CARGOTOOLS_SCCACHE_REMOTE_CONFIG, ($legacy | ConvertTo-Json))
        $c = & $script:M { Get-SccacheRemoteConfig }
        $c.Stores.Count | Should -Be 1
        $c.Stores[0].Name | Should -Be 'default'
        $c.Username | Should -Be 'sccache'
        $c.KeyPrefix | Should -Be 'cargotools-host'
        $c.Endpoints.Count | Should -Be 1
        $c.Endpoints[0].Host | Should -Be 'cache-store.example.invalid'
        $c.Endpoints[0].Store | Should -Be 'default'
    }
    It 'reads every usable store with its own credentials, priority and key prefix' {
        New-StoresFixtureConfig -Stores @(
            @{ Name = 'primary'; Priority = 10; Endpoints = @('store-a.example.invalid:6390'); Username = 'user-a'; Secret = $script:SecretA; KeyPrefix = 'prefix-a' },
            @{ Name = 'backup'; Priority = 20; Endpoints = @('store-b.example.invalid:6391'); Username = 'user-b'; Secret = $script:SecretB; KeyPrefix = 'prefix-b'; ReadOnly = $true })
        $c = & $script:M { Get-SccacheRemoteConfig }
        $c.Stores.Count | Should -Be 2
        ($c.Stores | Where-Object Name -eq 'backup').Username | Should -Be 'user-b'
        ($c.Stores | Where-Object Name -eq 'backup').ReadOnly | Should -BeTrue
        ($c.Stores | Where-Object Name -eq 'primary').Priority | Should -Be 10
        $c.Endpoints.Count | Should -Be 2
        @($c.Skipped).Count | Should -Be 0
    }
    It 'skips a store whose password file is absent on this host and keeps the others' {
        New-StoresFixtureConfig -Stores @(
            @{ Name = 'primary'; Priority = 10; Endpoints = @('store-a.example.invalid:6390'); Username = 'user-a'; Secret = $script:SecretA; KeyPrefix = 'p' },
            @{ Name = 'remote-only'; Priority = 20; Endpoints = @('store-b.example.invalid:6391'); Username = 'user-b'; Secret = 'x'; KeyPrefix = 'p'; NoSecretFile = $true })
        $out = & $script:M { Get-SccacheRemoteConfig } 3>&1
        $warnings = @($out | Where-Object { $_ -is [System.Management.Automation.WarningRecord] })
        $c = @($out | Where-Object { $_ -isnot [System.Management.Automation.WarningRecord] })[0]
        $c | Should -Not -BeNullOrEmpty -Because 'one missing credential must not turn the level off'
        @($c.Stores | ForEach-Object Name) | Should -Be @('primary')
        @($c.Skipped).Count | Should -Be 1
        $c.Skipped[0].Store | Should -Be 'remote-only'
        $c.Skipped[0].Reason | Should -Match 'password file'
        $warnings.Count | Should -Be 0 -Because 'a store this host never had a credential for is normal on a shared config'
    }
    It 'turns the level off, with one warning naming each store and why, when no store is usable' {
        New-StoresFixtureConfig -Stores @(
            @{ Name = 'primary'; Priority = 10; Endpoints = @('store-a.example.invalid:6390'); Secret = 'x'; NoSecretFile = $true },
            @{ Name = 'backup'; Priority = 20; Endpoints = @('store-b.example.invalid:6391'); Secret = 'x'; NoSecretFile = $true })
        $out = & $script:M { Get-SccacheRemoteConfig } 3>&1
        $warnings = @($out | Where-Object { $_ -is [System.Management.Automation.WarningRecord] })
        @($out | Where-Object { $_ -isnot [System.Management.Automation.WarningRecord] }) | Should -BeNullOrEmpty
        $warnings.Count | Should -Be 1
        $warnings[0].Message | Should -Match 'primary: password file'
        $warnings[0].Message | Should -Match 'backup: password file'
    }
    It 'skips a store of a backend this module does not implement, with a warning, and keeps the others' {
        New-StoresFixtureConfig -Stores @(
            @{ Name = 'objects'; Backend = 's3'; Priority = 5; Endpoints = @('store-s3.example.invalid:3900'); Secret = 'x'; KeyPrefix = 'p' },
            @{ Name = 'primary'; Priority = 10; Endpoints = @('store-a.example.invalid:6390'); Secret = $script:SecretA; KeyPrefix = 'p' })
        $out = & $script:M { Get-SccacheRemoteConfig } 3>&1
        @($out | Where-Object { $_ -is [System.Management.Automation.WarningRecord] } | Where-Object { $_.Message -match "'s3'" }).Count | Should -Be 1
        $c = @($out | Where-Object { $_ -isnot [System.Management.Automation.WarningRecord] })[0]
        @($c.Stores | ForEach-Object Name) | Should -Be @('primary')
    }
    It 'ships an example in the fleet shape that parses and holds only documentation values' {
        $examplePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'Config/sccache-remote.example.json'
        $example = Get-Content -LiteralPath $examplePath -Raw | ConvertFrom-Json
        $example.stores.Count | Should -BeGreaterThan 1
        foreach ($st in $example.stores) {
            foreach ($ep in $st.endpoints) {
                $hostPart = ($ep -split ':')[0]
                ($hostPart -like '*.invalid' -or $hostPart -match '^(192\.0\.2|198\.51\.100|203\.0\.113)\.\d+$') | Should -BeTrue -Because "$ep must be a documentation value"
            }
        }
        $copy = $example | ConvertTo-Json -Depth 6 | ConvertFrom-Json
        $secret = Join-Path $TestDrive 'example.secret'
        Set-Content -LiteralPath $secret -Value 'x'
        foreach ($st in $copy.stores) { $st.passwordFile = $secret }
        $copy | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $env:CARGOTOOLS_SCCACHE_REMOTE_CONFIG
        @((& $script:M { Get-SccacheRemoteConfig }).Stores).Count | Should -Be $example.stores.Count
    }
}

Describe 'Get-SccacheRemoteConfText for a chosen store' {
    BeforeEach { Reset-StoresFixtureState }

    It 'renders the chosen store''s credentials, prefix and mode and nothing of the other store' {
        New-StoresFixtureConfig -Stores @(
            @{ Name = 'primary'; Priority = 10; Endpoints = @('192.0.2.10:6390'); Username = 'user-a'; Secret = $script:SecretA; KeyPrefix = 'prefix-a' },
            @{ Name = 'backup'; Priority = 20; Endpoints = @('192.0.2.11:6391'); Username = 'user-b'; Secret = $script:SecretB; KeyPrefix = 'prefix-b'; ReadOnly = $true })
        $text = & $script:M {
            $ep = [pscustomobject]@{ Address = [System.Net.IPAddress]::Parse('192.0.2.11'); Port = 6391; Host = 'x'; Store = 'backup' }
            Get-SccacheRemoteConfText -DiskDir 'D' -DiskSize '1G' -Config (Get-SccacheRemoteConfig) -Endpoint $ep
        }
        $text | Should -Match '(?m)^username = "user-b"$'
        $text | Should -Match '(?m)^key_prefix = "prefix-b"$'
        $text | Should -Match '(?m)^rw_mode = "READ_ONLY"$'
        $text | Should -Match ('(?m)^password = "' + [regex]::Escape($script:SecretB) + '"$')
        $text | Should -Not -Match ([regex]::Escape($script:SecretA))
        $text | Should -Not -Match 'user-a|prefix-a'
    }
    It 'refuses an endpoint whose store is not in the config instead of guessing credentials' {
        New-StoresFixtureConfig -Stores @(@{ Name = 'primary'; Priority = 10; Endpoints = @('192.0.2.10:6390'); Secret = $script:SecretA; KeyPrefix = 'p' })
        {
            & $script:M {
                $ep = [pscustomobject]@{ Address = [System.Net.IPAddress]::Parse('192.0.2.11'); Port = 6391; Host = 'x'; Store = 'renamed' }
                Get-SccacheRemoteConfText -DiskDir 'D' -DiskSize '1G' -Config (Get-SccacheRemoteConfig) -Endpoint $ep
            }
        } | Should -Throw '*renamed*'
    }
}

Describe 'Test-SccacheRemoteEndpoint store selection' {
    BeforeEach { Reset-StoresFixtureState; $script:Open = @() }
    AfterEach { foreach ($l in $script:Open) { $l.Stop() }; Reset-ConnectSeam }
    function script:New-OpenListener { param([string]$Address = '127.0.0.1') $l = New-Listener $Address; $script:Open += $l; $l }

    It 'measures connect latency (control: the simulated delay is really observed)' {
        $slow = New-OpenListener
        Set-ConnectDelay @{ $slow.LocalEndpoint.Port = 250 }
        $r = Probe @(New-EndpointFixture -Store 'slow' -Priority 100 -Port $slow.LocalEndpoint.Port)
        $r.Store | Should -Be 'slow'
        $r.LatencyMs | Should -BeGreaterOrEqual 200
    }
    It 'does not count a stalled name lookup in another store''s latency' {
        # The probe waits up to half its budget for names to resolve before it connects. LatencyMs is the connect
        # time, so a store with an address literal must not be reported as slow because another store's name hung.
        $fast = New-OpenListener
        & $script:M { $script:SccacheRemoteDnsLookup = { param([string]$HostName) [System.Threading.Tasks.Task]::Delay(1500) } }
        try {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $r = Probe @((New-EndpointFixture -Store 'named' -Priority 10 -HostName 'stalled.example.invalid' -Port 6390), (New-EndpointFixture -Store 'literal' -Priority 10 -Port $fast.LocalEndpoint.Port)) -TimeoutMs 2000
            $sw.Stop()
            $r.Store | Should -Be 'literal'
            $sw.ElapsedMilliseconds | Should -BeGreaterThan 700 -Because 'control: the lookup really did hold the probe back'
            $r.LatencyMs | Should -BeLessThan 300
        } finally {
            & $script:M { $script:SccacheRemoteDnsLookup = { param([string]$HostName) [System.Net.Dns]::GetHostAddressesAsync($HostName) } }
        }
    }
    It 'prefers the higher-priority store even when a lower-priority store is much faster' {
        $preferred = New-OpenListener; $fast = New-OpenListener
        Set-ConnectDelay @{ $preferred.LocalEndpoint.Port = 250 }
        $eps = @((New-EndpointFixture -Store 'ms01' -Priority 10 -Port $preferred.LocalEndpoint.Port), (New-EndpointFixture -Store 'other' -Priority 20 -Port $fast.LocalEndpoint.Port))
        (Probe $eps).Store | Should -Be 'ms01'
        # Control: without the preferred store the fast one is used, so the result above is the priority rule.
        (Probe @($eps[1])).Store | Should -Be 'other'
    }
    It 'picks the fastest of equal-priority stores, whatever their configuration order' {
        $slow = New-OpenListener; $fast = New-OpenListener
        Set-ConnectDelay @{ $slow.LocalEndpoint.Port = 250 }
        $a = New-EndpointFixture -Store 'slow' -Priority 10 -Port $slow.LocalEndpoint.Port
        $b = New-EndpointFixture -Store 'fast' -Priority 10 -Port $fast.LocalEndpoint.Port
        (Probe @($a, $b)).Store | Should -Be 'fast'
        (Probe @($b, $a)).Store | Should -Be 'fast'
        # Control: the slow store does win when it is the only one, so "fast" above was chosen on latency.
        (Probe @($a)).Store | Should -Be 'slow'
    }
    It 'keeps the store in use among equal-priority stores even when another is faster' {
        $inUse = New-OpenListener '127.0.0.2'; $faster = New-OpenListener '127.0.0.1'
        Set-ConnectDelay @{ $inUse.LocalEndpoint.Port = 250 }
        $eps = @((New-EndpointFixture -Store 'in-use' -Priority 10 -HostName '127.0.0.2' -Port $inUse.LocalEndpoint.Port), (New-EndpointFixture -Store 'faster' -Priority 10 -Port $faster.LocalEndpoint.Port))
        (Probe $eps -Prefer '127.0.0.2').Store | Should -Be 'in-use'
        (Probe $eps).Store | Should -Be 'faster' -Because 'without a store in use the faster one is chosen (control)'
    }
    It 'falls through a store that is down to the next, and to nothing when all are down' {
        $backup = New-OpenListener
        $down = Get-ClosedPort
        $eps = @((New-EndpointFixture -Store 'ms01' -Priority 10 -Port $down), (New-EndpointFixture -Store 'backup' -Priority 20 -Port $backup.LocalEndpoint.Port))
        $r = Probe $eps
        $r.Store | Should -Be 'backup'
        ($r.Probed | Where-Object Store -eq 'ms01').Ok | Should -BeFalse
        ($r.Probed | Where-Object Store -eq 'backup').Ok | Should -BeTrue
        Probe @((New-EndpointFixture -Store 'ms01' -Priority 10 -Port $down), (New-EndpointFixture -Store 'backup' -Priority 20 -Port (Get-ClosedPort))) | Should -BeNullOrEmpty
    }
    It 'does not wait out a slow store of lower priority once the preferred one answered' {
        $preferred = New-OpenListener; $slow = New-OpenListener
        Set-ConnectDelay @{ $slow.LocalEndpoint.Port = 1500 }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Probe @((New-EndpointFixture -Store 'ms01' -Priority 10 -Port $preferred.LocalEndpoint.Port), (New-EndpointFixture -Store 'slow' -Priority 20 -Port $slow.LocalEndpoint.Port)) -TimeoutMs 3000
        $sw.Stop()
        $r.Store | Should -Be 'ms01'
        $sw.ElapsedMilliseconds | Should -BeLessThan 1000
    }
    It 'keeps an address of the same store in configuration order' {
        $a = New-OpenListener '127.0.0.2'; $b = New-OpenListener '127.0.0.1'
        $eps = @((New-EndpointFixture -Store 'ms01' -Priority 10 -HostName '127.0.0.2' -Port $a.LocalEndpoint.Port), (New-EndpointFixture -Store 'ms01' -Priority 10 -Port $b.LocalEndpoint.Port))
        (Probe $eps).Address.ToString() | Should -Be '127.0.0.2'
    }
}

Describe 'Resolve-SccacheRemoteEndpoint with several stores' {
    BeforeEach {
        Reset-StoresFixtureState
        New-StoresFixtureConfig -Stores @(
            @{ Name = 'ms01'; Priority = 10; Endpoints = @('192.0.2.10:6390'); Username = 'u'; Secret = $script:SecretA; KeyPrefix = 'p' },
            @{ Name = 'work'; Priority = 20; Endpoints = @('192.0.2.20:6390'); Username = 'u'; Secret = $script:SecretB; KeyPrefix = 'p' })
        & $script:M { $script:SccacheRemoteProbeTtlSeconds = 0 }
        function script:New-Answer {
            param([string]$Store, [string]$Ip, [int]$Priority, [string[]]$AlsoOk = @(), [string[]]$Down = @())
            $probed = @()
            foreach ($n in @(@('ms01', '192.0.2.10', 10), @('work', '192.0.2.20', 20))) {
                $ok = if ($n[0] -eq $Store) { $true } elseif ($n[0] -in $Down) { $false } elseif ($n[0] -in $AlsoOk) { $true } else { $null }
                $probed += [pscustomobject]@{ Store = $n[0]; Address = $n[1]; Port = 6390; Priority = $n[2]; Ok = $ok; LatencyMs = $(if ($ok) { 5 } else { $null }) }
            }
            [pscustomobject]@{ Address = [System.Net.IPAddress]::Parse($Ip); Port = 6390; Host = $Ip; Store = $Store; Priority = $Priority; LatencyMs = 5; Probed = $probed }
        }
        $script:Next = $null
        Mock Test-SccacheRemoteEndpoint -ModuleName CargoTools { $script:Next }
        function script:Resolve { & $script:M { Resolve-SccacheRemoteEndpoint -Config (Get-SccacheRemoteConfig) } }
        function script:Record { Get-Content -LiteralPath (& $script:M { Get-SccacheRemoteProbePath }) -Raw | ConvertFrom-Json }
    }

    It 'records the chosen store, its latency, the reason and every probe result' {
        $script:Next = New-Answer -Store 'ms01' -Ip '192.0.2.10' -Priority 10 -AlsoOk 'work'
        (Resolve).Store | Should -Be 'ms01'
        $r = Record
        $r.store | Should -Be 'ms01'
        $r.latencyMs | Should -Be 5
        $r.use | Should -BeTrue
        $r.probed.Count | Should -Be 2
        @($r.probed | Where-Object { $_.store -eq 'work' -or $_.Store -eq 'work' }).Count | Should -Be 1
        $r.reason | Should -Not -BeNullOrEmpty
    }
    It 'hands the other answering stores to the caller as ordered alternates' {
        $script:Next = New-Answer -Store 'ms01' -Ip '192.0.2.10' -Priority 10 -AlsoOk 'work'
        $e = Resolve
        @($e.Alternates).Count | Should -Be 1
        $e.Alternates[0].Store | Should -Be 'work'
        # Also from the cached verdict, which is what most builds see.
        & $script:M { $script:SccacheRemoteProbeTtlSeconds = 20 }
        $cached = Resolve
        $cached.Store | Should -Be 'ms01'
        $cached.Alternates[0].Store | Should -Be 'work'
        Should -Invoke Test-SccacheRemoteEndpoint -ModuleName CargoTools -Times 1 -Exactly
    }
    It 'fails over at once to another store when the one in use is gone for good, after the grace round' {
        $script:Next = New-Answer -Store 'ms01' -Ip '192.0.2.10' -Priority 10
        (Resolve).Store | Should -Be 'ms01'
        $script:Next = New-Answer -Store 'work' -Ip '192.0.2.20' -Priority 20 -Down 'ms01'
        $kept = Resolve
        $kept.Store | Should -Be 'ms01' -Because 'one missed probe must not restart a working server'
        (Record).misses | Should -Be 1
        # A store kept through a missed probe carries no latency (the figure would be stale) and says so.
        $kept.Grace | Should -BeTrue
        $kept.LatencyMs | Should -BeNullOrEmpty
        (Record).latencyMs | Should -BeNullOrEmpty
        (Record).grace | Should -BeTrue
        (Resolve).Grace | Should -BeFalse -Because 'positive control: the switch itself is not a grace round'
        (Resolve).Store | Should -Be 'work'
        (Record).store | Should -Be 'work'
    }
    It 'takes the preferred store back as soon as it answers again' {
        $script:Next = New-Answer -Store 'work' -Ip '192.0.2.20' -Priority 20
        (Resolve).Store | Should -Be 'work'
        $script:Next = New-Answer -Store 'ms01' -Ip '192.0.2.10' -Priority 10 -AlsoOk 'work'
        (Resolve).Store | Should -Be 'ms01'
    }
    It 'leaves a suspect store out of the probe until its hold expires' {
        $script:Next = New-Answer -Store 'ms01' -Ip '192.0.2.10' -Priority 10 -AlsoOk 'work'
        $e = Resolve
        & $script:M { param($ep) Save-SccacheRemoteChoice -Endpoint $ep -SuspectStore 'ms01' } $e.Alternates[0]
        (Record).store | Should -Be 'work'
        (Record).suspect.store | Should -Be 'ms01'
        $script:Next = New-Answer -Store 'work' -Ip '192.0.2.20' -Priority 20
        (Resolve).Store | Should -Be 'work'
        Should -Invoke Test-SccacheRemoteEndpoint -ModuleName CargoTools -ParameterFilter { @($Endpoint | Where-Object Store -eq 'ms01').Count -eq 0 } -Times 1 -Exactly
        & $script:M { $script:SccacheRemoteSuspectSeconds = 0 }
        try {
            $script:Next = New-Answer -Store 'ms01' -Ip '192.0.2.10' -Priority 10
            (Resolve).Store | Should -Be 'ms01' -Because 'a hold that has expired lets the preferred store back in'
        } finally { & $script:M { $script:SccacheRemoteSuspectSeconds = 300 } }
    }
}

Describe 'Store failover when the server will not start' {
    BeforeEach {
        Reset-StoresFixtureState
        New-StoresFixtureConfig -Stores @(
            @{ Name = 'ms01'; Priority = 10; Endpoints = @('192.0.2.10:6390'); Username = 'user-a'; Secret = $script:SecretA; KeyPrefix = 'prefix-a' },
            @{ Name = 'work'; Priority = 20; Endpoints = @('192.0.2.20:6390'); Username = 'user-b'; Secret = $script:SecretB; KeyPrefix = 'prefix-b' })
        $script:SavedPort = $env:SCCACHE_SERVER_PORT; $script:SavedDisable = $env:SCCACHE_DISABLE; $script:SavedDir = $env:SCCACHE_DIR
        $env:SCCACHE_SERVER_PORT = '43124'; $env:SCCACHE_DISABLE = '0'; $env:SCCACHE_DIR = Join-Path $TestDrive 'disk'
        $script:Fake = @{ Listening = $false; Levels = 1; Started = 0; FailStarts = 0 }
        Mock Stop-Process -ModuleName CargoTools { throw 'Shared process kill attempted' }
        Mock Test-SccacheEndpointListening -ModuleName CargoTools { $script:Fake.Listening }
        Mock Invoke-SccacheControl -ModuleName CargoTools {
            $loc = if ($script:Fake.Levels -gt 1) { "Multi-level ($($script:Fake.Levels) levels)" } else { 'Local disk: "D"' }
            [pscustomobject]@{ ExitCode = 0; Output = "Cache location                  $loc"; Error = '' }
        } -ParameterFilter { $Command -eq '--show-stats' }
        Mock Invoke-SccacheControl -ModuleName CargoTools {
            $script:Fake.Started++
            if ($script:Fake.FailStarts -gt 0) { $script:Fake.FailStarts--; return [pscustomobject]@{ ExitCode = 2; Output = ''; Error = 'fixture: store refused the server' } }
            $script:Fake.Listening = $true
            # The generated config decides how many levels the fake server runs.
            $script:Fake.Levels = if ((Get-Content -LiteralPath $env:SCCACHE_CONF -Raw) -match 'cache\.redis') { 2 } else { 1 }
            [pscustomobject]@{ ExitCode = 0; Output = ''; Error = '' }
        } -ParameterFilter { $Command -eq '--start-server' }
        Mock Stop-SccacheServer -ModuleName CargoTools { $script:Fake.Listening = $false }
        $script:Answer = [pscustomobject]@{ Address = [System.Net.IPAddress]::Parse('192.0.2.10'); Port = 6390; Host = '192.0.2.10'; Store = 'ms01'; Priority = 10; LatencyMs = 3
            Probed = @([pscustomobject]@{ Store = 'ms01'; Address = '192.0.2.10'; Port = 6390; Priority = 10; Ok = $true; LatencyMs = 3 },
                [pscustomobject]@{ Store = 'work'; Address = '192.0.2.20'; Port = 6390; Priority = 20; Ok = $true; LatencyMs = 9 }) }
        Mock Test-SccacheRemoteEndpoint -ModuleName CargoTools { $script:Answer }
        $null = & $script:M { Set-SccacheRemoteEnv }
        $script:Conf = & $script:M { Get-SccacheRemoteGeneratedConfPath }
    }
    AfterEach {
        Set-SccacheTestEnv 'SCCACHE_SERVER_PORT' $script:SavedPort
        Set-SccacheTestEnv 'SCCACHE_DISABLE' $script:SavedDisable
        Set-SccacheTestEnv 'SCCACHE_DIR' $script:SavedDir
        Should -Invoke Stop-Process -ModuleName CargoTools -Times 0 -Exactly
    }

    It 'starts with the first store when it works (positive control)' {
        Start-SccacheServer | Should -BeTrue
        $script:Fake.Started | Should -Be 1
        $text = Get-Content -LiteralPath $script:Conf -Raw
        $text | Should -Match 'user-a'
        $text | Should -Not -Match 'user-b'
    }
    It 'falls over to the next answering store, records it and holds the failed store back' {
        $script:Fake.FailStarts = 1
        Start-SccacheServer -WarningAction SilentlyContinue | Should -BeTrue
        $script:Fake.Started | Should -Be 2
        $script:Fake.Levels | Should -Be 2 -Because 'the server runs the second store, not the disk only'
        $text = Get-Content -LiteralPath $script:Conf -Raw
        $text | Should -Match '(?m)^username = "user-b"$'
        $text | Should -Match '(?m)^key_prefix = "prefix-b"$'
        $text | Should -Not -Match ([regex]::Escape($script:SecretA))
        $rec = Get-Content -LiteralPath (& $script:M { Get-SccacheRemoteProbePath }) -Raw | ConvertFrom-Json
        $rec.store | Should -Be 'work'
        $rec.suspect.store | Should -Be 'ms01'
        # The stamp matches the config now on disk, so the next build sees no mismatch and does not restart.
        $stamp = Get-Content -LiteralPath (& $script:M { Get-SccacheRemoteStampPath -Port 43124 }) -Raw | ConvertFrom-Json
        $stamp.confHash | Should -Be (& $script:M { param($t) Get-SccacheRemoteTextHash $t } $text)
        # The line describes the server that runs, not the plan: the failed store is named, and the store now in
        # use is not listed as another one answering.
        $line = & $script:M { Get-SccacheRemoteChoiceText }
        $line | Should -Match "store 'work'"
        $line | Should -Match "refused store\(s\) 'ms01'"
        $line | Should -Not -Match 'also answering'
    }
    It 'does not restart the shared server on later builds after a failover' {
        $script:Fake.FailStarts = 1
        Start-SccacheServer -WarningAction SilentlyContinue | Should -BeTrue
        $started = $script:Fake.Started
        & $script:M { $script:SccacheRemoteProbeTtlSeconds = 0 }
        # The next build probes without the held-back store, so it plans the store that is running.
        $script:Answer = [pscustomobject]@{ Address = [System.Net.IPAddress]::Parse('192.0.2.20'); Port = 6390; Host = '192.0.2.20'; Store = 'work'; Priority = 20; LatencyMs = 9; Probed = @() }
        $null = & $script:M { Set-SccacheRemoteEnv }
        Start-SccacheServer -WarningAction SilentlyContinue | Should -BeTrue
        $script:Fake.Started | Should -Be $started
    }
    It 'uses the local disk only when every store refuses the server' {
        $script:Fake.FailStarts = 2
        Start-SccacheServer -WarningAction SilentlyContinue | Should -BeTrue
        $script:Fake.Started | Should -Be 3
        $text = Get-Content -LiteralPath $script:Conf -Raw
        $text | Should -Match 'chain = \["disk"\]'
        $text | Should -Not -Match 'cache\.redis'
        Test-Path -LiteralPath (& $script:M { Get-SccacheRemoteStampPath -Port 43124 }) | Should -BeFalse
        # The line must not claim a store or two levels on a server that runs on the disk only.
        $line = & $script:M { Get-SccacheRemoteChoiceText }
        $line | Should -Match "would not start with any store; the server refused store\(s\) 'ms01', 'work'|refused store\(s\) 'ms01', 'work'"
        $line | Should -Match 'local disk cache only'
        $line | Should -Not -Match '2 levels'
    }
}

Describe 'Get-SccacheRemoteChoiceText' {
    BeforeEach { Reset-StoresFixtureState }

    It 'says nothing on a host with no remote level' {
        & $script:M { Get-SccacheRemoteChoiceText -State (New-SccacheRemoteState -Configured $false) } | Should -BeNullOrEmpty
    }
    It 'names the store, its latency, the other answering store and the skipped ones, and no address, user or secret' {
        New-StoresFixtureConfig -Stores @(
            @{ Name = 'ms01'; Priority = 10; Endpoints = @('192.0.2.10:6390'); Username = 'user-a'; Secret = $script:SecretA; KeyPrefix = 'p' },
            @{ Name = 'work'; Priority = 20; Endpoints = @('192.0.2.20:6390'); Username = 'user-b'; Secret = $script:SecretB; KeyPrefix = 'p' },
            @{ Name = 'lab'; Priority = 30; Endpoints = @('192.0.2.30:6390'); Secret = 'x'; NoSecretFile = $true })
        Mock Test-SccacheRemoteEndpoint -ModuleName CargoTools {
            [pscustomobject]@{ Address = [System.Net.IPAddress]::Parse('192.0.2.10'); Port = 6390; Host = '192.0.2.10'; Store = 'ms01'; Priority = 10; LatencyMs = 4
                Probed = @([pscustomobject]@{ Store = 'ms01'; Address = '192.0.2.10'; Port = 6390; Priority = 10; Ok = $true; LatencyMs = 4 },
                    [pscustomobject]@{ Store = 'work'; Address = '192.0.2.20'; Port = 6390; Priority = 20; Ok = $true; LatencyMs = 8 }) }
        }
        $null = & $script:M { Set-SccacheRemoteEnv }
        $line = & $script:M { Get-SccacheRemoteChoiceText }
        $line | Should -Match "store 'ms01', 4 ms"
        $line | Should -Match 'also answering: work'
        $line | Should -Match 'skipped on this host: lab \(password file'
        $line | Should -Not -Match '192\.0\.2|user-a|fixture-'
    }
    It 'says when the store in use was kept through a missed probe, without a stale latency' {
        New-StoresFixtureConfig -Stores @(@{ Name = 'ms01'; Priority = 10; Endpoints = @('192.0.2.10:6390'); Secret = $script:SecretA; KeyPrefix = 'p' })
        $config = & $script:M { Get-SccacheRemoteConfig }
        $ep = [pscustomobject]@{ Address = [System.Net.IPAddress]::Parse('192.0.2.10'); Port = 6390; Host = 'x'; Store = 'ms01'; Priority = 10; LatencyMs = $null; Grace = $true; Alternates = @() }
        $line = & $script:M { param($c, $e) Get-SccacheRemoteChoiceText -State (New-SccacheRemoteState -Configured $true -DesiredLevels 2 -Endpoint $e -Config $c) } $config $ep
        $line | Should -Match "store 'ms01', missed its last probe and kept for one more round"
        $line | Should -Not -Match ' ms\b' -Because 'no latency is claimed for a store that did not answer'
        # Positive control: a store that answered shows its latency and no grace text.
        $ep.Grace = $false; $ep.LatencyMs = 7
        $line = & $script:M { param($c, $e) Get-SccacheRemoteChoiceText -State (New-SccacheRemoteState -Configured $true -DesiredLevels 2 -Endpoint $e -Config $c) } $config $ep
        $line | Should -Match "store 'ms01', 7 ms \(2 levels\)"
        $line | Should -Not -Match 'kept for one more round'
    }
    It 'says that no store answered, and which were probed, instead of staying silent' {
        New-StoresFixtureConfig -Stores @(@{ Name = 'ms01'; Priority = 10; Endpoints = @('192.0.2.10:6390'); Secret = $script:SecretA; KeyPrefix = 'p' })
        Mock Test-SccacheRemoteEndpoint -ModuleName CargoTools { $null }
        $null = & $script:M { Set-SccacheRemoteEnv }
        $line = & $script:M { Get-SccacheRemoteChoiceText }
        $line | Should -Match 'no store answered \(probed: ms01\)'
        $line | Should -Match 'local disk cache only'
    }
}
