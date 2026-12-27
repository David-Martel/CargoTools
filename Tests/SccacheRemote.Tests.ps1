#Requires -Modules Pester
<#
.SYNOPSIS
Tests for the optional remote sccache level (Private/SccacheRemote.ps1) and its hooks in Initialize-CargoEnv and
Start-SccacheServer. docs/remote-sccache.md describes the feature.
.DESCRIPTION
Why these tests exist:
- A dead store is expensive: every local miss waits for its IO timeout, and with no timeout a black-holed store
  failed the build. The probe, the disk-only fallback and the restart decision are what prevent that.
- The generated config holds the store password. The tests check it is owner-only, never in the environment,
  absent from the disk-only config, and removed from disk on rollback.
- The shared server is restarted only under the startup lock and only when it disagrees with the host state;
  flapping (one lost probe, a DNS reorder) must not restart a working server.
Unit tests use loopback listeners and RFC 5737 documentation addresses only (192.0.2.1 is never routed).
The fleet-store positive control at the end is opt-in: it runs only when CARGOTOOLS_SCCACHE_REMOTE_IT_CONFIG
names a real host config, and it is tagged Integration so CI skips it.
#>

BeforeAll {
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'CargoTools.psd1') -Force
    . (Join-Path $PSScriptRoot 'Support/SccacheRemoteIsolation.ps1')
    Enter-SccacheRemoteTestIsolation
    $script:M = Get-Module CargoTools
    $script:Secret = 'fixture-' + [guid]::NewGuid().ToString('N')

    function script:New-RemoteFixtureConfig {
        param([string[]]$Endpoints, [bool]$ReadOnly = $false, [bool]$Enabled = $true, [hashtable]$Extra = @{})
        $secretPath = Join-Path $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR '..\fixture.secret'
        [System.IO.File]::WriteAllText($secretPath, $script:Secret + "`n")
        $body = [ordered]@{ enabled = $Enabled; backend = 'redis'; endpoints = $Endpoints; username = 'sccache-rw'
            passwordFile = $secretPath; readOnly = $ReadOnly; preflightTimeoutMs = 300 }
        foreach ($k in $Extra.Keys) { $body[$k] = $Extra[$k] }
        [System.IO.File]::WriteAllText($env:CARGOTOOLS_SCCACHE_REMOTE_CONFIG, ($body | ConvertTo-Json))
    }
    function script:Reset-RemoteFixtureState {
        Remove-Item -LiteralPath $env:CARGOTOOLS_SCCACHE_REMOTE_CONFIG -Force -ErrorAction SilentlyContinue
        Get-ChildItem -LiteralPath $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR -Force | Remove-Item -Force -Recurse
        foreach ($n in 'SCCACHE_CONF', 'SCCACHE_BASEDIRS', 'SCCACHE_BASEDIRS_VERBATIM_ENV_DEPS') { [Environment]::SetEnvironmentVariable($n, [NullString]::Value) }
        & $script:M { $script:SccacheRemoteState = $null; $script:SccacheRemoteBasedirs = $null; $script:SccacheRemoteProbeTtlSeconds = 20 }
    }
    function script:New-Listener {
        param([string]$Address = '127.0.0.1')
        $l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Parse($Address), 0)
        $l.Start()
        $l
    }
}

AfterAll {
    Exit-SccacheRemoteTestIsolation
}

Describe 'Get-SccacheRemoteConfig' {
    BeforeEach { Reset-RemoteFixtureState }

    It 'returns nothing when the host has no config (the default for every host)' {
        & $script:M { Get-SccacheRemoteConfig } | Should -BeNullOrEmpty
    }
    It 'returns nothing when the config is switched off' {
        New-RemoteFixtureConfig -Endpoints 'cache-store.example.invalid:6390' -Enabled $false
        & $script:M { Get-SccacheRemoteConfig } | Should -BeNullOrEmpty
    }
    It 'parses endpoints and fills defaults' {
        New-RemoteFixtureConfig -Endpoints 'cache-store.example.invalid:6390', '192.0.2.10:6391'
        $c = & $script:M { Get-SccacheRemoteConfig }
        $c.Endpoints.Count | Should -Be 2
        $c.Endpoints[0].Host | Should -Be 'cache-store.example.invalid'
        $c.Endpoints[1].Port | Should -Be 6391
        $c.IoTimeoutSecs | Should -Be 1
        $c.KeyPrefix | Should -Be 'sccache'
        $c.VerbatimEnvDeps | Should -Be 'CARGO_MANIFEST_DIR,CARGO_MANIFEST_PATH'
        $c.ReadOnly | Should -BeFalse
    }
    It 'rejects a malformed endpoint instead of guessing a port' {
        New-RemoteFixtureConfig -Endpoints 'cache-store.example.invalid'
        & $script:M { Get-SccacheRemoteConfig -WarningAction SilentlyContinue } | Should -BeNullOrEmpty
    }
    It 'turns the level off for a non-numeric timeout and clamps out-of-range ones' {
        # Review finding (PR #34): a hand-edited timeout must neither throw out of environment setup nor reach
        # the generated config as 0 (no IO timeout) or as a probe so long that a dead store stalls every build.
        New-RemoteFixtureConfig -Endpoints '192.0.2.10:6390' -Extra @{ ioTimeoutSecs = 'soon' }
        $out = & $script:M { Get-SccacheRemoteConfig } 3>&1
        @($out | Where-Object { $_ -is [System.Management.Automation.WarningRecord] }).Count | Should -Be 1
        @($out | Where-Object { $_ -isnot [System.Management.Automation.WarningRecord] }) | Should -BeNullOrEmpty
        New-RemoteFixtureConfig -Endpoints '192.0.2.10:6390' -Extra @{ preflightTimeoutMs = 'x' }
        & $script:M { Get-SccacheRemoteConfig -WarningAction SilentlyContinue } | Should -BeNullOrEmpty
        New-RemoteFixtureConfig -Endpoints '192.0.2.10:6390' -Extra @{ ioTimeoutSecs = 0; preflightTimeoutMs = 999999 }
        $c = & $script:M { Get-SccacheRemoteConfig }
        $c.IoTimeoutSecs | Should -Be 1
        $c.PreflightTimeoutMs | Should -Be 60000
        New-RemoteFixtureConfig -Endpoints '192.0.2.10:6390' -Extra @{ preflightTimeoutMs = 1 }
        (& $script:M { Get-SccacheRemoteConfig }).PreflightTimeoutMs | Should -Be 50
        # Positive control: in-range values pass through unchanged.
        New-RemoteFixtureConfig -Endpoints '192.0.2.10:6390' -Extra @{ ioTimeoutSecs = 3; preflightTimeoutMs = 700 }
        $c = & $script:M { Get-SccacheRemoteConfig }
        $c.IoTimeoutSecs | Should -Be 3
        $c.PreflightTimeoutMs | Should -Be 700
    }
    It 'uses an open store without a login when no password file is named' {
        # Why: a store that asks for no password needs no secret on the host. A user without a password is no login. The next test is the control: a file that is named has to exist.
        New-RemoteFixtureConfig -Endpoints '192.0.2.10:6390' -Extra @{ passwordFile = ''; username = 'someone' }
        $config = & $script:M { Get-SccacheRemoteConfig }
        $config | Should -Not -BeNullOrEmpty
        $config.PasswordFile | Should -BeNullOrEmpty
        $text = & $script:M {
            param($config)
            $endpoint = [pscustomobject]@{ Address = [System.Net.IPAddress]::Parse('192.0.2.10'); Port = 6390 }
            Get-SccacheRemoteConfText -DiskDir 'cache' -DiskSize '1G' -Config $config -Endpoint $endpoint
        } $config
        $text | Should -Match '(?m)^chain = \["disk", "redis"\]$'
        $text | Should -Match '(?m)^endpoint = "redis://192\.0\.2\.10:6390"$'
        $text | Should -Not -Match '(?m)^(username|password) ='
    }

    It 'disables the level when the password file is missing' {
        New-RemoteFixtureConfig -Endpoints '192.0.2.10:6390' -Extra @{ passwordFile = (Join-Path $TestDrive 'absent.secret') }
        & $script:M { Get-SccacheRemoteConfig -WarningAction SilentlyContinue } | Should -BeNullOrEmpty
    }
    It 'ships an example that parses and holds only documentation values' {
        # Fleet rule: real addresses and host names stay in local config; examples use RFC 5737 / .invalid.
        $examplePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'Config/sccache-remote.example.json'
        $example = Get-Content -LiteralPath $examplePath -Raw | ConvertFrom-Json
        foreach ($ep in $example.endpoints) {
            $hostPart = ($ep -split ':')[0]
            ($hostPart -like '*.invalid' -or $hostPart -match '^(192\.0\.2|198\.51\.100|203\.0\.113)\.\d+$') | Should -BeTrue -Because "$ep must be a documentation value"
        }
        $copy = $example | ConvertTo-Json | ConvertFrom-Json
        $copy.passwordFile = Join-Path $TestDrive 'example.secret'
        Set-Content -LiteralPath $copy.passwordFile -Value 'x'
        $copy | ConvertTo-Json | Set-Content -LiteralPath $env:CARGOTOOLS_SCCACHE_REMOTE_CONFIG
        (& $script:M { Get-SccacheRemoteConfig }).Endpoints.Count | Should -Be $example.endpoints.Count
    }
}

Describe 'Host config location' {
    # Regression (2026-12-15, gen9): the host config was read from $HOME, but the generated config and stamps live in
    # the shared LOCALAPPDATA\CargoTools. Agent sessions redirect HOME and USERPROFILE to a private folder, so their
    # builds saw no host config and rolled the shared config back to disk-only. The default location now comes
    # from the operating system's profile folder, which those variables do not move.
    It 'resolves the default host config from the profile folder, not from HOME' {
        $saved = $env:CARGOTOOLS_SCCACHE_REMOTE_CONFIG
        $savedLookup = & $script:M { $script:SccacheRemoteProfileDirLookup }
        $profileDir = Join-Path $TestDrive 'os-profile'
        try {
            Remove-Item Env:CARGOTOOLS_SCCACHE_REMOTE_CONFIG
            & $script:M { param($d) $script:SccacheRemoteProfileDirLookup = { $d }.GetNewClosure() } $profileDir
            & $script:M { Get-SccacheRemoteConfigPath } | Should -Be (Join-Path $profileDir '.config\cargotools\sccache-remote.json')
            & $script:M { Resolve-SccacheRemoteUserPath '~/.config/x.secret' } | Should -Be (Join-Path $profileDir '.config/x.secret')
            # Control: an explicit path still wins.
            $env:CARGOTOOLS_SCCACHE_REMOTE_CONFIG = Join-Path $TestDrive 'explicit.json'
            & $script:M { Get-SccacheRemoteConfigPath } | Should -Be (Join-Path $TestDrive 'explicit.json')
        } finally {
            & $script:M { param($l) $script:SccacheRemoteProfileDirLookup = $l } $savedLookup
            Set-SccacheTestEnv 'CARGOTOOLS_SCCACHE_REMOTE_CONFIG' $saved
        }
    }
    It 'ignores a redirected HOME and USERPROFILE in a fresh process' -Skip:(-not $IsWindows) {
        # End to end, as an agent session starts: a new pwsh whose HOME and USERPROFILE name another folder. Only
        # the path is computed; nothing is read or written.
        $fake = Join-Path $TestDrive 'agent-home'
        New-Item -ItemType Directory -Path $fake -Force | Out-Null
        $manifest = Join-Path (Split-Path -Parent $PSScriptRoot) 'CargoTools.psd1'
        $script = "Import-Module '$manifest' -Force; 'HOME=' + `$HOME; 'CONFIG=' + (& (Get-Module CargoTools) { Get-SccacheRemoteConfigPath })"
        $saved = @{}; foreach ($n in 'USERPROFILE', 'HOME', 'CARGOTOOLS_SCCACHE_REMOTE_CONFIG') { $saved[$n] = [Environment]::GetEnvironmentVariable($n) }
        try {
            $env:USERPROFILE = $fake; $env:HOME = $fake
            Remove-Item Env:CARGOTOOLS_SCCACHE_REMOTE_CONFIG -ErrorAction SilentlyContinue
            $out = @(& (Get-Process -Id $PID).Path -NoLogo -NoProfile -NonInteractive -Command $script 2>&1)
        } finally { foreach ($n in $saved.Keys) { Set-SccacheTestEnv $n $saved[$n] } }
        $childHome = @($out | Where-Object { "$_" -like 'HOME=*' } | ForEach-Object { "$_".Substring(5) })
        $childConfig = @($out | Where-Object { "$_" -like 'CONFIG=*' } | ForEach-Object { "$_".Substring(7) })
        $childConfig.Count | Should -Be 1 -Because ($out -join "`n")
        $childHome[0] | Should -Be $fake -Because 'positive control: the child process really has the redirected HOME'
        $expected = Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::UserProfile)) '.config\cargotools\sccache-remote.json'
        $childConfig[0] | Should -Be $expected
        $childConfig[0] | Should -Not -BeLike "$fake*"
    }
}

Describe 'Test-SccacheRemoteEndpoint' {
    It 'finds a listening store (positive control for the probe)' {
        $l = New-Listener
        try {
            $r = & $script:M { param($p) Test-SccacheRemoteEndpoint -Endpoint @([pscustomobject]@{ Host = '127.0.0.1'; Port = $p }) -TimeoutMs 2000 } $l.LocalEndpoint.Port
            $r.Port | Should -Be $l.LocalEndpoint.Port
        } finally { $l.Stop() }
    }
    It 'gives up on a black-holed address within the timeout' {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = & $script:M { Test-SccacheRemoteEndpoint -Endpoint @([pscustomobject]@{ Host = '192.0.2.1'; Port = 6390 }) -TimeoutMs 300 }
        $sw.Stop()
        $r | Should -BeNullOrEmpty
        $sw.ElapsedMilliseconds | Should -BeLessThan 1500
    }
    It 'returns a reachable address without waiting for a black-holed later one' {
        $l = New-Listener
        try {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $r = & $script:M { param($p) Test-SccacheRemoteEndpoint -TimeoutMs 3000 -Endpoint @(
                    [pscustomobject]@{ Host = '127.0.0.1'; Port = $p }, [pscustomobject]@{ Host = '192.0.2.1'; Port = 6390 }) } $l.LocalEndpoint.Port
            $sw.Stop()
            $r.Port | Should -Be $l.LocalEndpoint.Port
            $sw.ElapsedMilliseconds | Should -BeLessThan 1500
        } finally { $l.Stop() }
    }
    It 'falls through a black-holed first address to a reachable second one' {
        $l = New-Listener
        try {
            $r = & $script:M { param($p) Test-SccacheRemoteEndpoint -TimeoutMs 400 -Endpoint @(
                    [pscustomobject]@{ Host = '192.0.2.1'; Port = 6390 }, [pscustomobject]@{ Host = '127.0.0.1'; Port = $p }) } $l.LocalEndpoint.Port
            $r.Port | Should -Be $l.LocalEndpoint.Port
        } finally { $l.Stop() }
    }
    It 'prefers configuration order, and the address already in use over it' {
        $a = New-Listener '127.0.0.1'; $b = New-Listener '127.0.0.2'
        try {
            $eps = @([pscustomobject]@{ Host = '127.0.0.2'; Port = $b.LocalEndpoint.Port }, [pscustomobject]@{ Host = '127.0.0.1'; Port = $a.LocalEndpoint.Port })
            (& $script:M { param($e) Test-SccacheRemoteEndpoint -Endpoint $e -TimeoutMs 2000 } $eps).Address.ToString() | Should -Be '127.0.0.2'
            (& $script:M { param($e) Test-SccacheRemoteEndpoint -Endpoint $e -TimeoutMs 2000 -PreferAddress '127.0.0.1' } $eps).Address.ToString() | Should -Be '127.0.0.1'
        } finally { $a.Stop(); $b.Stop() }
    }
    It 'still reaches a later address when an earlier name never resolves' {
        # Review finding (PR #34): lookups ran one by one on the shared budget, so a stalled LAN name used it all
        # and the tailnet address behind it was never tried. The fake resolver below never answers.
        $l = New-Listener
        $saved = & $script:M { $script:SccacheRemoteDnsLookup }
        try {
            $script:DnsAsked = [System.Collections.Generic.List[string]]::new()
            $asked = $script:DnsAsked
            & $script:M { param($log) $script:SccacheRemoteDnsLookup = { param($h) $log.Add($h); [System.Threading.Tasks.TaskCompletionSource[System.Net.IPAddress[]]]::new().Task }.GetNewClosure() } $asked
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $r = & $script:M { param($p) Test-SccacheRemoteEndpoint -TimeoutMs 400 -Endpoint @(
                    [pscustomobject]@{ Host = 'lan-store.example.invalid'; Port = 6390 }, [pscustomobject]@{ Host = '127.0.0.1'; Port = $p }) } $l.LocalEndpoint.Port
            $sw.Stop()
            # Positive control: the stalled resolver really was asked, so the timing below covers a stall.
            $asked | Should -Contain 'lan-store.example.invalid'
            $r.Port | Should -Be $l.LocalEndpoint.Port
            $sw.ElapsedMilliseconds | Should -BeLessThan 1500
        } finally {
            & $script:M { param($s) $script:SccacheRemoteDnsLookup = $s } $saved
            $l.Stop()
        }
    }
    It 'skips a candidate it cannot connect to at all and probes the rest' {
        # ConnectAsync throws synchronously for an out-of-range port; that used to abort the whole probe.
        $l = New-Listener
        try {
            $r = & $script:M { param($p) Test-SccacheRemoteEndpoint -TimeoutMs 2000 -Endpoint @(
                    [pscustomobject]@{ Host = '127.0.0.1'; Port = 70000 }, [pscustomobject]@{ Host = '127.0.0.1'; Port = $p }) } $l.LocalEndpoint.Port
            $r.Port | Should -Be $l.LocalEndpoint.Port
        } finally { $l.Stop() }
    }
}

Describe 'Resolve-SccacheRemoteEndpoint probe cache and hysteresis' {
    BeforeEach {
        Reset-RemoteFixtureState
        New-RemoteFixtureConfig -Endpoints '192.0.2.10:6390'
        $script:Up = [pscustomobject]@{ Address = [System.Net.IPAddress]::Parse('192.0.2.10'); Port = 6390; Host = '192.0.2.10' }
        $script:Answer = $script:Up
        Mock Test-SccacheRemoteEndpoint -ModuleName CargoTools { $script:Answer }
    }
    It 'reuses a fresh verdict instead of probing on every build' {
        & $script:M { Resolve-SccacheRemoteEndpoint -Config (Get-SccacheRemoteConfig) } | Should -Not -BeNullOrEmpty
        & $script:M { Resolve-SccacheRemoteEndpoint -Config (Get-SccacheRemoteConfig) } | Should -Not -BeNullOrEmpty
        Should -Invoke Test-SccacheRemoteEndpoint -ModuleName CargoTools -Times 1 -Exactly
    }
    It 'keeps a store that answered before through one missed probe, then drops it after the second' {
        & $script:M { $script:SccacheRemoteProbeTtlSeconds = 0 }
        (& $script:M { Resolve-SccacheRemoteEndpoint -Config (Get-SccacheRemoteConfig) }).Port | Should -Be 6390
        $script:Answer = $null
        (& $script:M { Resolve-SccacheRemoteEndpoint -Config (Get-SccacheRemoteConfig) }).Port | Should -Be 6390
        & $script:M { Resolve-SccacheRemoteEndpoint -Config (Get-SccacheRemoteConfig) } | Should -BeNullOrEmpty
        $script:Answer = $script:Up
        (& $script:M { Resolve-SccacheRemoteEndpoint -Config (Get-SccacheRemoteConfig) }).Port | Should -Be 6390
        Should -Invoke Test-SccacheRemoteEndpoint -ModuleName CargoTools -Times 4 -Exactly
    }
    It 'never uses a store that has not answered yet' {
        $script:Answer = $null
        & $script:M { Resolve-SccacheRemoteEndpoint -Config (Get-SccacheRemoteConfig) } | Should -BeNullOrEmpty
    }
    It 'passes the address in use as the preferred one' {
        & $script:M { $script:SccacheRemoteProbeTtlSeconds = 0 }
        $null = & $script:M { Resolve-SccacheRemoteEndpoint -Config (Get-SccacheRemoteConfig) }
        $null = & $script:M { Resolve-SccacheRemoteEndpoint -Config (Get-SccacheRemoteConfig) }
        Should -Invoke Test-SccacheRemoteEndpoint -ModuleName CargoTools -Times 1 -Exactly -ParameterFilter { $PreferAddress -eq '192.0.2.10' }
    }
    It 'probes again when the endpoint list changes' {
        $null = & $script:M { Resolve-SccacheRemoteEndpoint -Config (Get-SccacheRemoteConfig) }
        New-RemoteFixtureConfig -Endpoints '192.0.2.11:6390'
        $null = & $script:M { Resolve-SccacheRemoteEndpoint -Config (Get-SccacheRemoteConfig) }
        Should -Invoke Test-SccacheRemoteEndpoint -ModuleName CargoTools -Times 2 -Exactly
    }
}

Describe 'Get-SccacheRemoteConfText' {
    BeforeEach { Reset-RemoteFixtureState; New-RemoteFixtureConfig -Endpoints '192.0.2.10:6390' }

    It 'chains the local disk before the store and carries the credentials' {
        $text = & $script:M {
            $ep = [pscustomobject]@{ Address = [System.Net.IPAddress]::Parse('192.0.2.10'); Port = 6390; Host = 'x' }
            Get-SccacheRemoteConfText -DiskDir 'T:\Cache\sccache' -DiskSize '30G' -Config (Get-SccacheRemoteConfig) -Endpoint $ep
        }
        $text | Should -Match '(?m)^chain = \["disk", "redis"\]$'
        $text | Should -Match '(?m)^write_error_policy = "l0"$'
        $text | Should -Match '(?m)^dir = "T:\\\\Cache\\\\sccache"$'
        $text | Should -Match '(?m)^size = 32212254720$'
        $text | Should -Match '(?m)^endpoint = "redis://192\.0\.2\.10:6390"$'
        $text | Should -Match '(?m)^username = "sccache-rw"$'
        $text | Should -Match ('(?m)^password = "' + [regex]::Escape($script:Secret) + '"$')
        $text | Should -Match '(?m)^io_timeout_secs = 1$'
        $text | Should -Match '(?m)^rw_mode = "READ_WRITE"$'
    }
    It 'marks a read-only client so the store refuses its writes as well' {
        New-RemoteFixtureConfig -Endpoints '192.0.2.10:6390' -ReadOnly $true
        $text = & $script:M {
            $ep = [pscustomobject]@{ Address = [System.Net.IPAddress]::Parse('192.0.2.10'); Port = 6390; Host = 'x' }
            Get-SccacheRemoteConfText -DiskDir 'D' -DiskSize '1G' -Config (Get-SccacheRemoteConfig) -Endpoint $ep
        }
        $text | Should -Match '(?m)^rw_mode = "READ_ONLY"$'
    }
    It 'renders local disk only, without any credential, when the store is unreachable' {
        $text = & $script:M { Get-SccacheRemoteConfText -DiskDir 'D' -DiskSize '1G' -Config (Get-SccacheRemoteConfig) -Endpoint $null }
        $text | Should -Match '(?m)^chain = \["disk"\]$'
        $text | Should -Not -Match 'cache\.redis'
        $text | Should -Not -Match ([regex]::Escape($script:Secret))
    }
}

Describe 'Set-SccacheRemoteEnv' {
    BeforeEach {
        Reset-RemoteFixtureState
        $script:Listener = New-Listener
        New-RemoteFixtureConfig -Endpoints "127.0.0.1:$($script:Listener.LocalEndpoint.Port)"
        $env:SCCACHE_DIR = Join-Path $TestDrive 'disk'
    }
    AfterEach { $script:Listener.Stop() }

    It 'points SCCACHE_CONF at a two-level config when the store answers' {
        $state = & $script:M { Set-SccacheRemoteEnv }
        $state.Configured | Should -BeTrue
        $state.DesiredLevels | Should -Be 2
        $env:SCCACHE_CONF | Should -Be (& $script:M { Get-SccacheRemoteGeneratedConfPath })
        $env:SCCACHE_CONF | Should -BeLike "$($env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR)*"
        Get-Content -LiteralPath $env:SCCACHE_CONF -Raw | Should -Match 'chain = \["disk", "redis"\]'
    }
    It 'keeps the password out of every environment variable' {
        $null = & $script:M { Set-SccacheRemoteEnv }
        Get-ChildItem Env: | Where-Object { $_.Value -like "*$($script:Secret)*" } | Should -BeNullOrEmpty
    }
    It 'makes the generated config readable by its owner only' -Skip:(-not $IsWindows) {
        $null = & $script:M { Set-SccacheRemoteEnv }
        $acl = Get-Acl -LiteralPath $env:SCCACHE_CONF
        $acl.AreAccessRulesProtected | Should -BeTrue
        $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $sids = @($acl.Access | ForEach-Object { $_.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value } | Select-Object -Unique)
        $sids | Should -Be @($me)
    }
    It 'removes default-DACL entries, not only inherited ones' -Skip:(-not $IsWindows) {
        # Regression (CI runner): in a directory with no inheritable entries a new file takes the creating
        # token's default DACL (SYSTEM, Administrators, ...) as explicit entries; icacls /inheritance:r kept them.
        $savedState = $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR
        $dir = Join-Path $TestDrive ('noinherit-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        New-Item -ItemType Directory -Path $dir | Out-Null
        $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
        $dirSec = New-Object System.Security.AccessControl.DirectorySecurity
        $dirSec.SetAccessRuleProtection($true, $false)
        $dirSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($me, 'FullControl', 'None', 'None', 'Allow')))
        [System.IO.FileSystemAclExtensions]::SetAccessControl((New-Object System.IO.DirectoryInfo $dir), $dirSec)
        try {
            $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR = $dir
            $probe = Join-Path $dir 'probe.txt'
            [System.IO.File]::WriteAllText($probe, '')
            # Positive control: the setup must reproduce the case, or the assertion below proves nothing.
            @((Get-Acl -LiteralPath $probe).Access).Count | Should -BeGreaterThan 1
            $null = & $script:M { Set-SccacheRemoteEnv }
            $sids = @((Get-Acl -LiteralPath $env:SCCACHE_CONF).Access | ForEach-Object { $_.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value } | Select-Object -Unique)
            $sids | Should -Be @($me.Value)
        } finally {
            $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR = $savedState
        }
    }
    It 'sets basedirs for CARGO_HOME and the checkout, with manifest paths kept verbatim' {
        $savedHome = $env:CARGO_HOME
        try {
            $env:CARGO_HOME = Join-Path $TestDrive 'cargo-home'
            $repo = Join-Path $TestDrive 'repo'; New-Item -ItemType Directory -Path (Join-Path $repo '.git'), (Join-Path $repo 'crates\a') -Force | Out-Null
            Push-Location (Join-Path $repo 'crates\a')
            try { $null = & $script:M { Set-SccacheRemoteEnv } } finally { Pop-Location }
            ($env:SCCACHE_BASEDIRS -split ';') | Should -Be @($env:CARGO_HOME, $repo)
            $env:SCCACHE_BASEDIRS_VERBATIM_ENV_DEPS | Should -Be 'CARGO_MANIFEST_DIR,CARGO_MANIFEST_PATH'
        } finally { $env:CARGO_HOME = $savedHome }
    }
    It 'recomputes its own basedirs for the next checkout but keeps a caller value' {
        $savedHome = $env:CARGO_HOME
        try {
            $env:CARGO_HOME = Join-Path $TestDrive 'cargo-home'
            foreach ($r in 'one', 'two') { New-Item -ItemType Directory -Path (Join-Path $TestDrive "$r\.git") -Force | Out-Null }
            Push-Location (Join-Path $TestDrive 'one'); try { $null = & $script:M { Set-SccacheRemoteEnv } } finally { Pop-Location }
            Push-Location (Join-Path $TestDrive 'two'); try { $null = & $script:M { Set-SccacheRemoteEnv } } finally { Pop-Location }
            $env:SCCACHE_BASEDIRS | Should -BeLike '*two'
            $env:SCCACHE_BASEDIRS = 'C:\caller-choice'
            $null = & $script:M { Set-SccacheRemoteEnv }
            $env:SCCACHE_BASEDIRS | Should -Be 'C:\caller-choice'
        } finally { $env:CARGO_HOME = $savedHome }
    }
    It 'falls back to a disk-only config with no password when the store is down' {
        $script:Listener.Stop()
        New-RemoteFixtureConfig -Endpoints '192.0.2.1:6390'
        $state = & $script:M { Set-SccacheRemoteEnv }
        $state.DesiredLevels | Should -Be 1
        $text = Get-Content -LiteralPath $env:SCCACHE_CONF -Raw
        $text | Should -Match 'chain = \["disk"\]'
        $text | Should -Not -Match ([regex]::Escape($script:Secret))
    }
    It 'leaves a caller SCCACHE_CONF alone and skips the remote level' {
        $env:SCCACHE_CONF = Join-Path $TestDrive 'callers.toml'
        $state = & $script:M { Set-SccacheRemoteEnv -WarningAction SilentlyContinue }
        $state.Configured | Should -BeFalse
        $env:SCCACHE_CONF | Should -Be (Join-Path $TestDrive 'callers.toml')
    }
    It 'leaves the host config alone for a caller SCCACHE_CONF even while a backend variable is set' {
        # Review finding (PR #34): the backend check ran first and rolled the host's config back to disk-only
        # for a one-off build that brought its own sccache config.
        $null = & $script:M { Set-SccacheRemoteEnv }
        $generated = & $script:M { Get-SccacheRemoteGeneratedConfPath }
        Get-Content -LiteralPath $generated -Raw | Should -Match 'chain = \["disk", "redis"\]'   # positive control
        $env:SCCACHE_CONF = Join-Path $TestDrive 'callers.toml'
        $env:SCCACHE_REDIS_ENDPOINT = 'redis://198.51.100.7:6379'
        try {
            $state = & $script:M { Set-SccacheRemoteEnv -WarningAction SilentlyContinue }
            $state.Skipped | Should -BeTrue
            $env:SCCACHE_CONF | Should -Be (Join-Path $TestDrive 'callers.toml')
            Get-Content -LiteralPath $generated -Raw | Should -Match 'chain = \["disk", "redis"\]'
        } finally { Remove-Item Env:SCCACHE_REDIS_ENDPOINT -ErrorAction SilentlyContinue }
    }
    It 'keeps the server stamp when one build skips the remote level for a caller SCCACHE_CONF' {
        # Review finding (PR #34): the skipped build deleted the stamp, so the shared server stopped noticing
        # later credential changes.
        $null = & $script:M { Set-SccacheRemoteEnv }
        & $script:M { Save-SccacheRemoteStamp -State $script:SccacheRemoteState -Port 43125 }
        $env:SCCACHE_CONF = Join-Path $TestDrive 'callers.toml'
        $state = & $script:M { Set-SccacheRemoteEnv -WarningAction SilentlyContinue }
        $state.Skipped | Should -BeTrue
        & $script:M { param($s) Save-SccacheRemoteStamp -State $s -Port 43125 -IfAbsent } $state
        Test-Path -LiteralPath (& $script:M { Get-SccacheRemoteStampPath -Port 43125 }) | Should -BeTrue
    }
    It 'keeps one stamp per server port, so a private server cannot hide a change from the shared one' {
        & $script:M {
            Save-SccacheRemoteStamp -State (New-SccacheRemoteState -Configured $true -DesiredLevels 2 -ConfHash 'old') -Port 43123
            Save-SccacheRemoteStamp -State (New-SccacheRemoteState -Configured $true -DesiredLevels 2 -ConfHash 'new') -Port 43200
        }
        $now = & $script:M { New-SccacheRemoteState -Configured $true -DesiredLevels 2 -ConfHash 'new' }
        & $script:M { param($s) Test-SccacheRemoteRestartNeeded -State $s -RunningLevels 2 -Port 43123 } $now | Should -BeTrue
        & $script:M { param($s) Test-SccacheRemoteRestartNeeded -State $s -RunningLevels 2 -Port 43200 } $now | Should -BeFalse
    }
    It 'skips the generated chain only for the build with a backend variable' {
        # #47: Private/SccacheRemote.ps1 must isolate a process override. Seed a real two-level
        # fixture and server stamp so losing either one, or requesting a restart, is observable.
        $first = & $script:M { Set-SccacheRemoteEnv }
        $first.Configured | Should -BeTrue   # positive control: the same fixture is configured without the variable
        $first.DesiredLevels | Should -Be 2
        & $script:M { Save-SccacheRemoteStamp -State $script:SccacheRemoteState -Port 43124 }
        $stamp = & $script:M { Get-SccacheRemoteStampPath -Port 43124 }
        $probe = & $script:M { Get-SccacheRemoteProbePath }
        $paths = @($first.ConfPath, $stamp, $probe)
        $before = (Get-FileHash -LiteralPath $paths).Hash
        $before.Count | Should -Be 3
        $env:SCCACHE_REDIS_ENDPOINT = 'redis://198.51.100.7:6379'
        try {
            $out = & $script:M { Set-SccacheRemoteEnv } 3>&1
            $state = @($out | Where-Object { $_ -isnot [System.Management.Automation.WarningRecord] })[-1]
            $warning = (@($out | Where-Object { $_ -is [System.Management.Automation.WarningRecord] }) | ForEach-Object Message) -join ' '
            $state.Configured | Should -BeFalse
            $state.RollbackPort | Should -BeNullOrEmpty
            $state.Skipped | Should -BeTrue
            $env:SCCACHE_CONF | Should -BeNullOrEmpty
            $warning | Should -Match 'SCCACHE_REDIS_ENDPOINT'
            $warning | Should -Not -Match '198\.51\.100\.7'
            $warning | Should -Not -Match ([regex]::Escape($script:Secret))
            & $script:M { Test-SccacheRemoteRestartNeeded -State $script:SccacheRemoteState -RunningLevels 2 -Port 43124 } | Should -BeFalse
            & $script:M { Save-SccacheRemoteStamp -State $script:SccacheRemoteState -Port 43124 -IfAbsent }
            (Get-FileHash -LiteralPath $paths).Hash | Should -Be $before
        } finally {
            Remove-Item Env:SCCACHE_REDIS_ENDPOINT -ErrorAction SilentlyContinue
        }
        $next = & $script:M { Set-SccacheRemoteEnv }
        $next.DesiredLevels | Should -Be 2
        $env:SCCACHE_CONF | Should -Be $first.ConfPath
    }
    It 'detaches an inherited chain on a backend override even when the host config is hidden' {
        # #47 and #45 overlap when a worker inherits SCCACHE_CONF but uses a redirected home.
        # Exercise Set-SccacheRemoteEnv against a missing config with a working loopback store.
        $first = & $script:M { Set-SccacheRemoteEnv }
        $first.DesiredLevels | Should -Be 2
        $env:SCCACHE_CONF | Should -Be $first.ConfPath
        $before = (Get-FileHash -LiteralPath $first.ConfPath).Hash
        $env:SCCACHE_GHA_ENABLED = 'true'
        try {
            $state = & $script:M { param($p) Set-SccacheRemoteEnv -ConfigPath $p -WarningAction SilentlyContinue } (Join-Path $TestDrive 'missing.json')
            $env:SCCACHE_CONF | Should -BeNullOrEmpty
            $state.Skipped | Should -BeTrue
            $state.RollbackPort | Should -BeNullOrEmpty
            (Get-FileHash -LiteralPath $first.ConfPath).Hash | Should -Be $before
        } finally { Remove-Item Env:SCCACHE_GHA_ENABLED -ErrorAction SilentlyContinue }
    }
    It 'recognises each backend family by name and ignores unrelated sccache settings' {
        $names = 'SCCACHE_BUCKET', 'SCCACHE_GCS_BUCKET', 'SCCACHE_GHA_ENABLED', 'SCCACHE_MEMCACHED', 'SCCACHE_MULTILEVEL_CHAIN', 'SCCACHE_WEBDAV_ENDPOINT'
        $savedDirect = $env:SCCACHE_DIRECT
        try {
            foreach ($n in $names) { [Environment]::SetEnvironmentVariable($n, 'x') }
            $env:SCCACHE_DIRECT = 'true'
            & $script:M { Get-SccacheBackendEnvName } | Should -Be ($names | Sort-Object)
        } finally {
            foreach ($n in $names) { [Environment]::SetEnvironmentVariable($n, [NullString]::Value) }
            $env:SCCACHE_DIRECT = $savedDirect
        }
    }
    It 'on rollback strips the password from disk, drops SCCACHE_CONF and asks for a restart of a two-level server' {
        $null = & $script:M { Set-SccacheRemoteEnv }
        & $script:M { Save-SccacheRemoteStamp -State $script:SccacheRemoteState -Port 43123 }
        # Rollback is "enabled": false. Deleting the file is not: a build that cannot see the host config must
        # leave the shared config alone (next test), so a missing file cannot mean "roll back".
        New-RemoteFixtureConfig -Endpoints "127.0.0.1:$($script:Listener.LocalEndpoint.Port)" -Enabled $false
        $state = & $script:M { Set-SccacheRemoteEnv }
        $state.Configured | Should -BeFalse
        $state.RollbackPort | Should -Be 43123
        $env:SCCACHE_CONF | Should -BeNullOrEmpty
        $conf = & $script:M { Get-SccacheRemoteGeneratedConfPath }
        Get-Content -LiteralPath $conf -Raw | Should -Not -Match ([regex]::Escape($script:Secret))
        & $script:M { param($s) Test-SccacheRemoteRestartNeeded -State $s -RunningLevels 2 -Port 43123 } $state | Should -BeTrue
        & $script:M { param($s) Test-SccacheRemoteRestartNeeded -State $s -RunningLevels 1 -Port 43123 } $state | Should -BeFalse
    }
    It 'leaves a shared two-level config alone when this build cannot see the host config' {
        # Regression (2026-12-15, gen9): agent sessions run with HOME and USERPROFILE redirected and without
        # CARGOTOOLS_SCCACHE_REMOTE_CONFIG. Their builds found no host config, took the rollback path and rewrote
        # the shared generated config to disk-only, switching the fleet store off for every build on the host.
        $null = & $script:M { Set-SccacheRemoteEnv }
        & $script:M { Save-SccacheRemoteStamp -State $script:SccacheRemoteState -Port 43126 }
        $conf = & $script:M { Get-SccacheRemoteGeneratedConfPath }
        $before = Get-Content -LiteralPath $conf -Raw
        $before | Should -Match '\[cache\.redis\]'   # positive control: the shared config is two-level
        $savedConfig = $env:CARGOTOOLS_SCCACHE_REMOTE_CONFIG
        try {
            # What such a build sees: no host config at the path it resolves.
            $env:CARGOTOOLS_SCCACHE_REMOTE_CONFIG = Join-Path $TestDrive 'not-visible\sccache-remote.json'
            $out = & $script:M { Set-SccacheRemoteEnv } 3>&1
            $state = @($out | Where-Object { $_ -isnot [System.Management.Automation.WarningRecord] })[-1]
            $warning = (@($out | Where-Object { $_ -is [System.Management.Automation.WarningRecord] }) | ForEach-Object Message) -join ' '
        } finally { $env:CARGOTOOLS_SCCACHE_REMOTE_CONFIG = $savedConfig }
        Get-Content -LiteralPath $conf -Raw | Should -BeExactly $before
        $state.Skipped | Should -BeTrue
        $state.RollbackPort | Should -BeNullOrEmpty
        & $script:M { param($s) Test-SccacheRemoteRestartNeeded -State $s -RunningLevels 2 -Port 43126 } $state | Should -BeFalse
        & $script:M { param($s) Save-SccacheRemoteStamp -State $s -Port 43126 } $state
        Test-Path -LiteralPath (& $script:M { Get-SccacheRemoteStampPath -Port 43126 }) | Should -BeTrue
        $warning | Should -Match 'enabled'
        $warning | Should -Not -Match ([regex]::Escape($script:Secret))
    }
    It 'still refreshes a disk-only config when the host config is not visible' {
        # Control for the test above: only a two-level config is protected; a disk-only one is rewritten as before.
        $script:Listener.Stop()
        New-RemoteFixtureConfig -Endpoints '192.0.2.1:6390'
        $null = & $script:M { Set-SccacheRemoteEnv }
        $conf = & $script:M { Get-SccacheRemoteGeneratedConfPath }
        Get-Content -LiteralPath $conf -Raw | Should -Match 'chain = \["disk"\]'
        Remove-Item -LiteralPath $env:CARGOTOOLS_SCCACHE_REMOTE_CONFIG
        $savedSize = $env:SCCACHE_CACHE_SIZE
        $env:SCCACHE_CACHE_SIZE = '7G'
        try { $state = & $script:M { Set-SccacheRemoteEnv } } finally { Set-SccacheTestEnv 'SCCACHE_CACHE_SIZE' $savedSize }
        $state.Skipped | Should -BeFalse
        Get-Content -LiteralPath $conf -Raw | Should -Match ('size = ' + 7GB)
    }
    It 'stays inert and writes nothing on a host that was never configured' {
        Remove-Item -LiteralPath $env:CARGOTOOLS_SCCACHE_REMOTE_CONFIG
        $state = & $script:M { Set-SccacheRemoteEnv }
        $state.Configured | Should -BeFalse
        $state.RollbackPort | Should -BeNullOrEmpty
        @(Get-ChildItem -LiteralPath $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR -Force) | Should -BeNullOrEmpty
    }
}

Describe 'Remote-level hardening (review findings, PR #34)' {
    BeforeEach { Reset-RemoteFixtureState }

    It 'escapes control characters in TOML strings so a value cannot add a key' {
        # [char]1, not the `u{} escape: Windows PowerShell 5.1 has no such escape and would pass the text through.
        $out = & $script:M { Format-SccacheRemoteTomlString ("pw`"`nrw_mode = `"READ_WRITE`"`t\" + [char]1) }
        $out | Should -Be '"pw\"\nrw_mode = \"READ_WRITE\"\t\\\u0001"'
        $out | Should -Not -Match "[`r`n]"
    }
    It 'turns the remote level off for an empty password file instead of failing the build' {
        New-RemoteFixtureConfig -Endpoints '127.0.0.1:6390'
        $secretPath = Join-Path $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR '..\fixture.secret'
        [System.IO.File]::WriteAllText($secretPath, "  `n")
        $out = & $script:M { Get-SccacheRemoteConfig } 3>&1
        @($out | Where-Object { $_ -isnot [System.Management.Automation.WarningRecord] }) | Should -BeNullOrEmpty
        (@($out | Where-Object { $_ -is [System.Management.Automation.WarningRecord] }) | ForEach-Object Message) -join ' ' | Should -Match 'empty'
    }
    It 'turns the remote level off for a password file it cannot read instead of failing the build' -Skip:(-not $IsWindows) {
        # Review finding (PR #34): a read error escaped Get-SccacheRemoteConfig and failed environment setup.
        New-RemoteFixtureConfig -Endpoints '127.0.0.1:6390'
        $secretPath = Join-Path $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR '..\fixture.secret'
        $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
        $acl = Get-Acl -LiteralPath $secretPath
        $deny = [System.Security.AccessControl.FileSystemAccessRule]::new($me, 'ReadData', 'Deny')
        $acl.AddAccessRule($deny)
        Set-Acl -LiteralPath $secretPath -AclObject $acl
        try {
            # Positive control: the file really cannot be read now.
            { [System.IO.File]::ReadAllText($secretPath) } | Should -Throw
            $out = & $script:M { Get-SccacheRemoteConfig } 3>&1
            @($out | Where-Object { $_ -isnot [System.Management.Automation.WarningRecord] }) | Should -BeNullOrEmpty
            (@($out | Where-Object { $_ -is [System.Management.Automation.WarningRecord] }) | ForEach-Object Message) -join ' ' | Should -Match 'cannot be read'
        } finally {
            $acl = Get-Acl -LiteralPath $secretPath
            $null = $acl.RemoveAccessRule($deny)
            Set-Acl -LiteralPath $secretPath -AclObject $acl
        }
    }
    It 'on Windows PowerShell 5.1 does not keep a wider ACL of the file it replaces' -Skip:(-not $IsWindows -or -not (Get-Command powershell.exe -ErrorAction SilentlyContinue)) {
        # Review finding (PR #34): .NET Framework has no File.Move overwrite, and File.Replace gives the new
        # content the replaced file's DACL, so a target someone had widened would carry the password under it.
        $path = Join-Path $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR 'ps51-probe.txt'
        [System.IO.File]::WriteAllText($path, 'old')
        $acl = Get-Acl -LiteralPath $path
        $acl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new([System.Security.Principal.SecurityIdentifier]::new('S-1-1-0'), 'Read', 'Allow'))
        Set-Acl -LiteralPath $path -AclObject $acl
        $everyoneOn = { @((Get-Acl -LiteralPath $path).Access | Where-Object { $_.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value -eq 'S-1-1-0' }).Count }
        & $everyoneOn | Should -Be 1   # positive control
        $psd1 = Join-Path (Split-Path -Parent $PSScriptRoot) 'CargoTools.psd1'
        $cmd = "`$ErrorActionPreference = 'Stop'; Import-Module '$psd1'; if ([System.IO.File].GetMethod('Move', [type[]]@([string], [string], [bool]))) { exit 3 }; & (Get-Module CargoTools) { param(`$p) `$null = Write-SccacheRemoteStateFile -Path `$p -Text 'new' } '$path'"
        $p = Start-Process -FilePath powershell.exe -ArgumentList '-NoProfile', '-NonInteractive', '-Command', $cmd -PassThru -Wait -WindowStyle Hidden
        $p.ExitCode | Should -Be 0 -Because 'the child must run the .NET Framework path (exit 3 means it had File.Move overwrite)'
        [System.IO.File]::ReadAllText($path) | Should -Be 'new'
        & $everyoneOn | Should -Be 0
    }
    It 'tightens the ACL of an existing state file even when its content is unchanged' -Skip:(-not $IsWindows) {
        $path = Join-Path $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR 'acl-probe.txt'
        & $script:M { param($p) $null = Write-SccacheRemoteStateFile -Path $p -Text 'same' } $path
        $acl = Get-Acl -LiteralPath $path
        $everyone = [System.Security.Principal.SecurityIdentifier]::new('S-1-1-0')
        $acl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new($everyone, [System.Security.AccessControl.FileSystemRights]::Read, [System.Security.AccessControl.AccessControlType]::Allow))
        Set-Acl -LiteralPath $path -AclObject $acl
        # Positive control: the widened entry is really there before the second write.
        @((Get-Acl -LiteralPath $path).Access | Where-Object { $_.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value -eq 'S-1-1-0' }).Count | Should -Be 1
        & $script:M { param($p) Write-SccacheRemoteStateFile -Path $p -Text 'same' } $path | Should -BeFalse
        @((Get-Acl -LiteralPath $path).Access | Where-Object { $_.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value -eq 'S-1-1-0' }).Count | Should -Be 0
    }
    It 'reports the port a wrapped build uses, not sccache''s own default' {
        $savedPort = $env:SCCACHE_SERVER_PORT
        try {
            Remove-Item Env:SCCACHE_SERVER_PORT -ErrorAction SilentlyContinue
            $root = Join-Path $TestDrive 'cache-root'
            $script:StatusRoot = $root
            New-Item -ItemType Directory -Path (Join-Path $root 'sccache') -Force | Out-Null
            Mock Resolve-CacheRoot -ModuleName CargoTools { $script:StatusRoot }
            & $script:M { Get-SccacheRemoteStatusPort } | Should -Be 4293
            [System.IO.File]::WriteAllText((Join-Path $root 'sccache\resolved-port.txt'), '43999')
            & $script:M { Get-SccacheRemoteStatusPort } | Should -Be 43999
            $env:SCCACHE_SERVER_PORT = '43777'
            & $script:M { Get-SccacheRemoteStatusPort } | Should -Be 43777
        } finally { Set-SccacheTestEnv 'SCCACHE_SERVER_PORT' $savedPort }
    }
}

Describe 'Get-SccacheCacheLevelCount' {
    It 'reads <Expected> from "<Line>"' -ForEach @(
        @{ Line = 'Cache location                  Multi-level (2 levels)'; Expected = 2 }
        @{ Line = 'Cache location                  Local disk: "T:\\RustCache\\sccache"'; Expected = 1 }
        @{ Line = 'Cache location                  Redis, name: sccache'; Expected = 1 }
    ) {
        & $script:M { param($t) Get-SccacheCacheLevelCount -StatsText "Compile requests 0`r`n$t`r`nCache size 0" } $Line | Should -Be $Expected
    }
    It 'returns nothing when the stats carry no cache location' {
        & $script:M { Get-SccacheCacheLevelCount -StatsText 'Compile requests 0' } | Should -BeNullOrEmpty
    }
}

Describe 'Start-SccacheServer applies the remote state' {
    BeforeEach {
        Reset-RemoteFixtureState
        $script:SavedPort = $env:SCCACHE_SERVER_PORT
        $script:SavedDisable = $env:SCCACHE_DISABLE
        $env:SCCACHE_SERVER_PORT = '43123'
        $env:SCCACHE_DISABLE = '0'
        # Requests/RequestStep: the server's compile_requests total, which grows by RequestStep on every stats read
        # (a build compiling through the server between two reads).
        $script:Fake = @{ Listening = $true; Levels = 1; Started = 0; Stopped = 0; Linger = 0; LingerAfterStop = 0; FailStarts = 0
            Requests = 10; RequestStep = 0 }
        Mock Stop-Process -ModuleName CargoTools { throw 'Shared process kill attempted' }
        # Linger: the old server keeps its socket for a few checks after --stop-server returns.
        Mock Test-SccacheEndpointListening -ModuleName CargoTools {
            if ($script:Fake.Linger -gt 0) { $script:Fake.Linger--; return $true }
            $script:Fake.Listening
        }
        Mock Invoke-SccacheControl -ModuleName CargoTools {
            $loc = if ($script:Fake.Levels -gt 1) { "Multi-level ($($script:Fake.Levels) levels)" } else { 'Local disk: "D"' }
            $script:Fake.Requests += $script:Fake.RequestStep
            [pscustomobject]@{ ExitCode = 0; Output = "Compile requests                $($script:Fake.Requests)`r`nCache location                  $loc"; Error = '' }
        } -ParameterFilter { $Command -eq '--show-stats' }
        # The idle check's host-wide inputs: no compiler on the host and no real 2 s wait, unless a test says otherwise.
        Mock Get-SccacheForeignCompileProcess -ModuleName CargoTools { @() }
        Mock Start-Sleep -ModuleName CargoTools { }
        Mock Invoke-SccacheControl -ModuleName CargoTools {
            $script:Fake.Started++
            if ($script:Fake.FailStarts -gt 0) {
                $script:Fake.FailStarts--
                return [pscustomobject]@{ ExitCode = 2; Output = ''; Error = 'fixture: store refused the server' }
            }
            $script:Fake.Listening = $true; $script:Fake.Levels = $script:Fake.NextLevels
            [pscustomobject]@{ ExitCode = 0; Output = ''; Error = '' }
        } -ParameterFilter { $Command -eq '--start-server' }
        Mock Stop-SccacheServer -ModuleName CargoTools { $script:Fake.Stopped++; $script:Fake.Listening = $false; $script:Fake.Linger = $script:Fake.LingerAfterStop }
        function script:Set-RemoteState { param($State) & $script:M { param($s) $script:SccacheRemoteState = $s } $State }
        $script:WantTwo = & $script:M { New-SccacheRemoteState -Configured $true -DesiredLevels 2 -ConfPath 'x' -ConfHash 'h2' }
    }
    AfterEach {
        Set-SccacheTestEnv 'SCCACHE_SERVER_PORT' $script:SavedPort
        Set-SccacheTestEnv 'SCCACHE_DISABLE' $script:SavedDisable
        [Environment]::SetEnvironmentVariable('CARGOTOOLS_SCCACHE_REMOTE_RESTART', [NullString]::Value)
        Should -Invoke Stop-Process -ModuleName CargoTools -Times 0 -Exactly
    }

    # Issue #49: by default a mismatched server is only reported, because sccache cannot say whether another
    # build is compiling through it, and a restart under that build drops its server mid-compile.
    It 'by default keeps a mismatched server running and names the restart command' {
        Set-RemoteState $script:WantTwo
        $script:Fake.NextLevels = 2
        Start-SccacheServer -WarningVariable warned -WarningAction SilentlyContinue | Should -BeTrue
        $script:Fake.Stopped | Should -Be 0
        $script:Fake.Started | Should -Be 0
        ($warned -join ' ') | Should -Match 'Start-SccacheServer -Force'
        ($warned -join ' ') | Should -Match '43123'
        # No stamp: the next build must still see the mismatch.
        Test-Path -LiteralPath (& $script:M { Get-SccacheRemoteStampPath -Port 43123 }) | Should -BeFalse
    }
    It 'applies the remote state on the explicit restart it names' {
        Set-RemoteState $script:WantTwo
        $script:Fake.NextLevels = 2
        Start-SccacheServer -WarningAction SilentlyContinue | Should -BeTrue
        $script:Fake.Stopped | Should -Be 0
        Start-SccacheServer -Force -Confirm:$false | Should -BeTrue
        $script:Fake.Stopped | Should -Be 1
        $script:Fake.Levels | Should -Be 2
        (Get-Content -LiteralPath (& $script:M { Get-SccacheRemoteStampPath -Port 43123 }) -Raw | ConvertFrom-Json).levels | Should -Be 2
    }
    It 'in idle mode defers while a compiler runs on the host' {
        Set-RemoteState $script:WantTwo
        $env:CARGOTOOLS_SCCACHE_REMOTE_RESTART = 'idle'
        Mock Get-SccacheForeignCompileProcess -ModuleName CargoTools { [pscustomobject]@{ Name = 'rustc'; Id = 4242 } }
        Start-SccacheServer -WarningVariable warned -WarningAction SilentlyContinue | Should -BeTrue
        $script:Fake.Stopped | Should -Be 0
        ($warned -join ' ') | Should -Match 'deferred'
        ($warned -join ' ') | Should -Match 'rustc'
    }
    It 'in idle mode defers while the server is taking compile requests' {
        Set-RemoteState $script:WantTwo
        $env:CARGOTOOLS_SCCACHE_REMOTE_RESTART = 'idle'
        $script:Fake.RequestStep = 3
        Start-SccacheServer -WarningVariable warned -WarningAction SilentlyContinue | Should -BeTrue
        $script:Fake.Stopped | Should -Be 0
        ($warned -join ' ') | Should -Match 'compile requests'
    }
    It 'in idle mode treats unreadable stats as busy' {
        Set-RemoteState $script:WantTwo
        $env:CARGOTOOLS_SCCACHE_REMOTE_RESTART = 'IDLE'
        Mock Invoke-SccacheControl -ModuleName CargoTools {
            [pscustomobject]@{ ExitCode = 0; Output = 'Cache location                  Local disk: "D"'; Error = '' }
        } -ParameterFilter { $Command -eq '--show-stats' }
        Start-SccacheServer -WarningAction SilentlyContinue | Should -BeTrue
        $script:Fake.Stopped | Should -Be 0
    }
    It 'in idle mode restarts a disk-only server once the store answers, and records the new state' {
        # Positive control for the three deferrals above: the same mismatch on an idle host is restarted.
        Set-RemoteState $script:WantTwo
        $env:CARGOTOOLS_SCCACHE_REMOTE_RESTART = 'idle'
        $script:Fake.NextLevels = 2
        Start-SccacheServer | Should -BeTrue
        $script:Fake.Stopped | Should -Be 1
        $script:Fake.Started | Should -Be 1
        $stamp = Get-Content -LiteralPath (& $script:M { Get-SccacheRemoteStampPath -Port 43123 }) -Raw | ConvertFrom-Json
        $stamp.port | Should -Be 43123
        $stamp.levels | Should -Be 2
        # Positive control for "no restart": the second build sees a matching server and leaves it alone.
        Start-SccacheServer | Should -BeTrue
        $script:Fake.Stopped | Should -Be 1
    }
    It 'waits for the stopped server to close its port before starting the new one' {
        # Review finding (PR #34): the port was checked once, right after --stop-server, so a socket still
        # closing skipped the start and the build ran against a dying server.
        Set-RemoteState $script:WantTwo
        $env:CARGOTOOLS_SCCACHE_REMOTE_RESTART = 'idle'
        $script:Fake.NextLevels = 2
        $script:Fake.LingerAfterStop = 3
        Start-SccacheServer | Should -BeTrue
        $script:Fake.Started | Should -Be 1
        $script:Fake.Levels | Should -Be 2
    }
    It 'starts a disk-only server when the two-level start fails, instead of leaving no server' {
        $env:CARGOTOOLS_SCCACHE_REMOTE_RESTART = 'idle'
        $conf = Join-Path $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR 'sccache-remote.conf'
        Set-RemoteState (& $script:M { param($c) New-SccacheRemoteState -Configured $true -DesiredLevels 2 -ConfPath $c -ConfHash 'h2' } $conf)
        $savedDir = $env:SCCACHE_DIR
        try {
            $env:SCCACHE_DIR = Join-Path $TestDrive 'disk'
            $script:Fake.NextLevels = 1
            $script:Fake.FailStarts = 1
            Start-SccacheServer -WarningAction SilentlyContinue | Should -BeTrue
            $script:Fake.Started | Should -Be 2
            $text = Get-Content -LiteralPath $conf -Raw
            $text | Should -Match 'chain = \["disk"\]'
            $text | Should -Not -Match 'cache\.redis'
            # No stamp: the next build must still see a level mismatch and retry the store.
            Test-Path -LiteralPath (& $script:M { Get-SccacheRemoteStampPath -Port 43123 }) | Should -BeFalse
        } finally { Set-SccacheTestEnv 'SCCACHE_DIR' $savedDir }
    }
    It 'starts a disk-only server on a cold start when the two-level start fails' {
        # Review finding (PR #34): only the restart path fell back; a host whose first build met a store that
        # refused the server was left with no cache at all.
        $conf = Join-Path $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR 'sccache-remote.conf'
        Set-RemoteState (& $script:M { param($c) New-SccacheRemoteState -Configured $true -DesiredLevels 2 -ConfPath $c -ConfHash 'h2' } $conf)
        $savedDir = $env:SCCACHE_DIR
        try {
            $env:SCCACHE_DIR = Join-Path $TestDrive 'disk'
            $script:Fake.Listening = $false
            $script:Fake.NextLevels = 1
            $script:Fake.FailStarts = 1
            Start-SccacheServer -WarningAction SilentlyContinue | Should -BeTrue
            $script:Fake.Started | Should -Be 2
            Get-Content -LiteralPath $conf -Raw | Should -Match 'chain = \["disk"\]'
            Test-Path -LiteralPath (& $script:M { Get-SccacheRemoteStampPath -Port 43123 }) | Should -BeFalse
        } finally { Set-SccacheTestEnv 'SCCACHE_DIR' $savedDir }
    }
    It 'with -Force waits for the stopped server to close its port' {
        # Review finding (PR #34): the explicit restart checked the port once and gave up on a closing socket.
        Set-RemoteState (& $script:M { New-SccacheRemoteState -Configured $false })
        $script:Fake.NextLevels = 1
        $script:Fake.LingerAfterStop = 3
        Start-SccacheServer -Force -Confirm:$false | Should -BeTrue
        $script:Fake.Stopped | Should -Be 1
        $script:Fake.Started | Should -Be 1
    }
    It 'does not restart a matching server, and stamps it if no stamp exists' {
        Set-RemoteState $script:WantTwo
        $script:Fake.Levels = 2
        Start-SccacheServer | Should -BeTrue
        $script:Fake.Stopped | Should -Be 0
        Test-Path -LiteralPath (& $script:M { Get-SccacheRemoteStampPath -Port 43123 }) | Should -BeTrue
    }
    It 'in idle mode restarts when the endpoint or credentials changed under the same level count' {
        Set-RemoteState $script:WantTwo
        $env:CARGOTOOLS_SCCACHE_REMOTE_RESTART = 'idle'
        $script:Fake.Levels = 2; $script:Fake.NextLevels = 2
        & $script:M { Save-SccacheRemoteStamp -State (New-SccacheRemoteState -Configured $true -DesiredLevels 2 -ConfHash 'old') -Port 43123 }
        Start-SccacheServer | Should -BeTrue
        $script:Fake.Stopped | Should -Be 1
    }
    It 'honours the opt-out and leaves the server running' {
        Set-RemoteState $script:WantTwo
        $env:CARGOTOOLS_SCCACHE_REMOTE_RESTART = '0'
        Start-SccacheServer | Should -BeTrue
        $script:Fake.Stopped | Should -Be 0
    }
    It 'keeps caching on when the stop is refused' {
        Set-RemoteState $script:WantTwo
        $env:CARGOTOOLS_SCCACHE_REMOTE_RESTART = 'idle'
        Mock Stop-SccacheServer -ModuleName CargoTools { throw 'fixture stop refused' }
        Start-SccacheServer -WarningAction SilentlyContinue | Should -BeTrue
        $script:Fake.Started | Should -Be 0
    }
    It 'in idle mode restarts a two-level server after rollback and then forgets the stamp' {
        $env:CARGOTOOLS_SCCACHE_REMOTE_RESTART = 'idle'
        & $script:M { Save-SccacheRemoteStamp -State (New-SccacheRemoteState -Configured $true -DesiredLevels 2 -ConfHash 'h') -Port 43123 }
        Set-RemoteState (& $script:M { New-SccacheRemoteState -Configured $false -RollbackPort 43123 })
        $script:Fake.Levels = 2; $script:Fake.NextLevels = 1
        Start-SccacheServer | Should -BeTrue
        $script:Fake.Stopped | Should -Be 1
        Test-Path -LiteralPath (& $script:M { Get-SccacheRemoteStampPath -Port 43123 }) | Should -BeFalse
    }
    It 'leaves the server alone on an unconfigured host' {
        Set-RemoteState (& $script:M { New-SccacheRemoteState -Configured $false })
        $script:Fake.Levels = 2
        Start-SccacheServer | Should -BeTrue
        $script:Fake.Stopped | Should -Be 0
    }
}

Describe 'Initialize-CargoEnv wiring' {
    BeforeEach {
        Reset-RemoteFixtureState
        $script:SavedIgnore = $env:SCCACHE_IGNORE_SERVER_IO_ERROR
        Remove-Item Env:SCCACHE_IGNORE_SERVER_IO_ERROR -ErrorAction SilentlyContinue
        $script:SavedDir = $env:SCCACHE_DIR
        $env:SCCACHE_DIR = Join-Path $TestDrive 'disk'
        # Initialize-CargoEnv sets SCCACHE_DISABLE=1 for the process when it finds no sccache, so an earlier
        # test on a host without sccache (the CI runner) would switch the remote hook off for this one.
        $script:SavedDisableWiring = $env:SCCACHE_DISABLE
        Remove-Item Env:SCCACHE_DISABLE -ErrorAction SilentlyContinue
        Mock Set-SccacheServerPortEnv -ModuleName CargoTools { }
        Mock Resolve-Sccache -ModuleName CargoTools { 'C:\fixture\sccache.exe' }
    }
    AfterEach {
        Set-SccacheTestEnv 'SCCACHE_IGNORE_SERVER_IO_ERROR' $script:SavedIgnore
        Set-SccacheTestEnv 'SCCACHE_DIR' $script:SavedDir
        Set-SccacheTestEnv 'SCCACHE_DISABLE' $script:SavedDisableWiring
    }

    It 'applies the host config: SCCACHE_CONF and the IO-error fallback are set' {
        $l = New-Listener
        try {
            New-RemoteFixtureConfig -Endpoints "127.0.0.1:$($l.LocalEndpoint.Port)"
            Initialize-CargoEnv -CacheRoot $TestDrive
            $env:SCCACHE_CONF | Should -Be (& $script:M { Get-SccacheRemoteGeneratedConfPath })
            $env:SCCACHE_IGNORE_SERVER_IO_ERROR | Should -Be '1'
            (& $script:M { $script:SccacheRemoteState }).DesiredLevels | Should -Be 2
        } finally { $l.Stop() }
    }
    It 'does not let a broken store config fail the environment setup' {
        Mock Set-SccacheRemoteEnv -ModuleName CargoTools { throw 'fixture remote failure' }
        { Initialize-CargoEnv -CacheRoot $TestDrive -WarningAction SilentlyContinue } | Should -Not -Throw
        (& $script:M { $script:SccacheRemoteState }) | Should -BeNullOrEmpty
    }
}

Describe 'Test isolation for the remote level' {
    It 'redirects the config and state paths away from the host' {
        # Guards Tests/Support/SccacheRemoteIsolation.ps1: if the redirect were lost, test runs on a rolled-out
        # host would rewrite the live generated config.
        $real = Join-Path $env:LOCALAPPDATA 'CargoTools'
        (& $script:M { Get-SccacheRemoteStateDir }) | Should -Not -Be $real
        (& $script:M { Get-SccacheRemoteConfigPath }) | Should -Not -BeLike "$HOME*\.config\cargotools\*"
    }
}

Describe 'Fleet store positive control' -Tag 'Integration', 'RemoteStore' {
    # Opt-in. Set CARGOTOOLS_SCCACHE_REMOTE_IT_CONFIG to a real host config (docs/remote-sccache.md). The run
    # goes through the shipped path (Initialize-CargoEnv, the generated config, Start-SccacheServer) on a
    # private sccache port with empty local disks. A unique nonce keeps earlier runs from hitting:
    #   writer : empty disk + store          -> 0 hits, populates the store
    #   reader : another empty disk + store  -> hits, which can only come from the store (positive control)
    #   local  : another empty disk, store off -> 0 hits (negative control)
    BeforeAll {
        $script:ItConfig = $env:CARGOTOOLS_SCCACHE_REMOTE_IT_CONFIG
        $script:ItRun = [bool]($script:ItConfig -and (Test-Path -LiteralPath $script:ItConfig))
        if ($script:ItRun) {
            $script:ItRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('cargotools-remote-it-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
            $nonce = [guid]::NewGuid().ToString('N')
            $ws = Join-Path $script:ItRoot 'ws'
            New-Item -ItemType Directory -Path (Join-Path $ws '.git') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $ws 'Cargo.toml') -Value "[workspace]`nmembers = ['a', 'b', 'c']`nresolver = '2'`n"
            foreach ($c in 'a', 'b', 'c') {
                New-Item -ItemType Directory -Path (Join-Path $ws "$c\src") -Force | Out-Null
                $dep = if ($c -ne 'a') { "`n[dependencies]`na = { path = '../a' }`n" } else { '' }
                Set-Content -LiteralPath (Join-Path $ws "$c\Cargo.toml") -Value "[package]`nname = '$c'`nversion = '0.1.0'`nedition = '2021'`n$dep"
                Set-Content -LiteralPath (Join-Path $ws "$c\src\lib.rs") -Value "pub const NONCE_$($c.ToUpper()): &str = `"$nonce`";`npub fn f() -> usize { NONCE_$($c.ToUpper()).len() }`n"
            }
            $script:ItWorkspace = $ws
            $script:ItPort = 4895
            function script:Invoke-RemoteRun {
                param([string]$Name, [string]$ConfigPath)
                $saved = @{}
                foreach ($n in 'SCCACHE_DIR', 'SCCACHE_SERVER_PORT', 'CARGOTOOLS_SCCACHE_REMOTE_CONFIG', 'CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR', 'SCCACHE_CONF', 'SCCACHE_BASEDIRS', 'CARGO_TARGET_DIR') {
                    $saved[$n] = [Environment]::GetEnvironmentVariable($n)
                }
                try {
                    $env:SCCACHE_DIR = Join-Path $script:ItRoot "$Name-disk"
                    $env:SCCACHE_SERVER_PORT = "$script:ItPort"
                    $env:CARGOTOOLS_SCCACHE_REMOTE_CONFIG = $ConfigPath
                    $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR = Join-Path $script:ItRoot "$Name-state"
                    $env:CARGO_TARGET_DIR = Join-Path $script:ItRoot "$Name-target"
                    foreach ($n in 'SCCACHE_CONF', 'SCCACHE_BASEDIRS') { [Environment]::SetEnvironmentVariable($n, [NullString]::Value) }
                    & $script:M { $script:SccacheRemoteState = $null; $script:SccacheRemoteBasedirs = $null }
                    Push-Location $script:ItWorkspace
                    try {
                        Initialize-CargoEnv
                        Start-SccacheServer | Should -BeTrue
                        $cargo = (Get-Command cargo -ErrorAction Stop).Source
                        # A managed cargo config forces SCCACHE_SERVER_PORT in [env] (force = true), which beats the
                        # process environment; only a command-line --config outranks it. Without this the compiles
                        # go to the host's shared server and the private one sees none (seen on dtm-p1gen7).
                        # Dotted keys: cargo rejects an inline table in --config.
                        $script:ItBuildOutput = @(& $cargo build --quiet --config "env.SCCACHE_SERVER_PORT.value='$($script:ItPort)'" --config 'env.SCCACHE_SERVER_PORT.force=true' 2>&1 | ForEach-Object { "$_" })
                        $LASTEXITCODE | Should -Be 0 -Because (($script:ItBuildOutput | Select-Object -Last 5) -join ' | ')
                        $stats =& $script:M { param($p) Invoke-SccacheControl -Command '--show-stats' -Port $p } $script:ItPort
                    } finally {
                        Pop-Location
                        # Private port started by this test: stop it by its control command, never by process.
                        Stop-SccacheServer -Port $script:ItPort
                    }
                    $hits = if ($stats.Output -match '(?m)^Cache hits\s+(\d+)') { [int]$Matches[1] } else { -1 }
                    $requests = if ($stats.Output -match '(?m)^Compile requests executed\s+(\d+)') { [int]$Matches[1] } else { -1 }
                    [pscustomobject]@{ Levels = (& $script:M { param($t) Get-SccacheCacheLevelCount -StatsText $t } $stats.Output); Hits = $hits; Requests = $requests }
                } finally {
                    foreach ($e in $saved.GetEnumerator()) { Set-SccacheTestEnv $e.Key $e.Value }
                }
            }
        }
    }
    AfterAll {
        if ($script:ItRun -and $script:ItRoot) { Remove-Item -LiteralPath $script:ItRoot -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'serves a cold reader from the store and nothing without it' -Skip:(-not ($env:CARGOTOOLS_SCCACHE_REMOTE_IT_CONFIG -and (Test-Path -LiteralPath $env:CARGOTOOLS_SCCACHE_REMOTE_IT_CONFIG))) {
        # Every run must show its own server executing the three crates; otherwise a "0 hits" below is vacuous.
        $writer = Invoke-RemoteRun -Name 'writer' -ConfigPath $script:ItConfig
        $writer.Requests | Should -BeGreaterOrEqual 3 -Because 'the compiles must reach the private server'
        $writer.Levels | Should -Be 2 -Because 'the writer must run against the store'
        $writer.Hits | Should -Be 0 -Because 'the nonce makes every unit new'
        $reader = Invoke-RemoteRun -Name 'reader' -ConfigPath $script:ItConfig
        $reader.Requests | Should -BeGreaterOrEqual 3
        $reader.Levels | Should -Be 2
        $reader.Hits | Should -BeGreaterOrEqual 3 -Because 'an empty local disk can only hit through the store'
        $off = Join-Path $script:ItRoot 'off.json'
        $cfg = Get-Content -LiteralPath $script:ItConfig -Raw | ConvertFrom-Json
        $cfg | Add-Member -NotePropertyName enabled -NotePropertyValue $false -Force
        $cfg | ConvertTo-Json | Set-Content -LiteralPath $off
        $local = Invoke-RemoteRun -Name 'local' -ConfigPath $off
        $local.Requests | Should -BeGreaterOrEqual 3
        $local.Levels | Should -Be 1
        $local.Hits | Should -Be 0 -Because 'without the store an empty disk has nothing to hit'
    }
}
