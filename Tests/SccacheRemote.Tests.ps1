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
        foreach ($n in 'SCCACHE_CONF', 'SCCACHE_BASEDIRS', 'SCCACHE_BASEDIRS_VERBATIM_ENV_DEPS') { [Environment]::SetEnvironmentVariable($n, $null) }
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
    It 'on rollback strips the password from disk, drops SCCACHE_CONF and asks for a restart of a two-level server' {
        $null = & $script:M { Set-SccacheRemoteEnv }
        & $script:M { Save-SccacheRemoteStamp -State $script:SccacheRemoteState -Port 43123 }
        Remove-Item -LiteralPath $env:CARGOTOOLS_SCCACHE_REMOTE_CONFIG
        $state = & $script:M { Set-SccacheRemoteEnv }
        $state.Configured | Should -BeFalse
        $state.RollbackPort | Should -Be 43123
        $env:SCCACHE_CONF | Should -BeNullOrEmpty
        $conf = & $script:M { Get-SccacheRemoteGeneratedConfPath }
        Get-Content -LiteralPath $conf -Raw | Should -Not -Match ([regex]::Escape($script:Secret))
        & $script:M { param($s) Test-SccacheRemoteRestartNeeded -State $s -RunningLevels 2 -Port 43123 } $state | Should -BeTrue
        & $script:M { param($s) Test-SccacheRemoteRestartNeeded -State $s -RunningLevels 1 -Port 43123 } $state | Should -BeFalse
    }
    It 'stays inert and writes nothing on a host that was never configured' {
        Remove-Item -LiteralPath $env:CARGOTOOLS_SCCACHE_REMOTE_CONFIG
        $state = & $script:M { Set-SccacheRemoteEnv }
        $state.Configured | Should -BeFalse
        $state.RollbackPort | Should -BeNullOrEmpty
        @(Get-ChildItem -LiteralPath $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR -Force) | Should -BeNullOrEmpty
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
        $script:Fake = @{ Listening = $true; Levels = 1; Started = 0; Stopped = 0 }
        Mock Stop-Process -ModuleName CargoTools { throw 'Shared process kill attempted' }
        Mock Test-SccacheEndpointListening -ModuleName CargoTools { $script:Fake.Listening }
        Mock Invoke-SccacheControl -ModuleName CargoTools {
            $loc = if ($script:Fake.Levels -gt 1) { "Multi-level ($($script:Fake.Levels) levels)" } else { 'Local disk: "D"' }
            [pscustomobject]@{ ExitCode = 0; Output = "Cache location                  $loc"; Error = '' }
        } -ParameterFilter { $Command -eq '--show-stats' }
        Mock Invoke-SccacheControl -ModuleName CargoTools {
            $script:Fake.Started++; $script:Fake.Listening = $true; $script:Fake.Levels = $script:Fake.NextLevels
            [pscustomobject]@{ ExitCode = 0; Output = ''; Error = '' }
        } -ParameterFilter { $Command -eq '--start-server' }
        Mock Stop-SccacheServer -ModuleName CargoTools { $script:Fake.Stopped++; $script:Fake.Listening = $false }
        function script:Set-RemoteState { param($State) & $script:M { param($s) $script:SccacheRemoteState = $s } $State }
        $script:WantTwo = & $script:M { New-SccacheRemoteState -Configured $true -DesiredLevels 2 -ConfPath 'x' -ConfHash 'h2' }
    }
    AfterEach {
        [Environment]::SetEnvironmentVariable('SCCACHE_SERVER_PORT', $script:SavedPort)
        [Environment]::SetEnvironmentVariable('SCCACHE_DISABLE', $script:SavedDisable)
        [Environment]::SetEnvironmentVariable('CARGOTOOLS_SCCACHE_REMOTE_RESTART', $null)
        Should -Invoke Stop-Process -ModuleName CargoTools -Times 0 -Exactly
    }

    It 'restarts a disk-only server once the store answers, and records the new state' {
        Set-RemoteState $script:WantTwo
        $script:Fake.NextLevels = 2
        Start-SccacheServer | Should -BeTrue
        $script:Fake.Stopped | Should -Be 1
        $script:Fake.Started | Should -Be 1
        $stamp = Get-Content -LiteralPath (& $script:M { Get-SccacheRemoteStampPath }) -Raw | ConvertFrom-Json
        $stamp.port | Should -Be 43123
        $stamp.levels | Should -Be 2
        # Positive control for "no restart": the second build sees a matching server and leaves it alone.
        Start-SccacheServer | Should -BeTrue
        $script:Fake.Stopped | Should -Be 1
    }
    It 'does not restart a matching server, and stamps it if no stamp exists' {
        Set-RemoteState $script:WantTwo
        $script:Fake.Levels = 2
        Start-SccacheServer | Should -BeTrue
        $script:Fake.Stopped | Should -Be 0
        Test-Path -LiteralPath (& $script:M { Get-SccacheRemoteStampPath }) | Should -BeTrue
    }
    It 'restarts when the endpoint or credentials changed under the same level count' {
        Set-RemoteState $script:WantTwo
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
        Mock Stop-SccacheServer -ModuleName CargoTools { throw 'fixture stop refused' }
        Start-SccacheServer -WarningAction SilentlyContinue | Should -BeTrue
        $script:Fake.Started | Should -Be 0
    }
    It 'restarts a two-level server after rollback and then forgets the stamp' {
        & $script:M { Save-SccacheRemoteStamp -State (New-SccacheRemoteState -Configured $true -DesiredLevels 2 -ConfHash 'h') -Port 43123 }
        Set-RemoteState (& $script:M { New-SccacheRemoteState -Configured $false -RollbackPort 43123 })
        $script:Fake.Levels = 2; $script:Fake.NextLevels = 1
        Start-SccacheServer | Should -BeTrue
        $script:Fake.Stopped | Should -Be 1
        Test-Path -LiteralPath (& $script:M { Get-SccacheRemoteStampPath }) | Should -BeFalse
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
        [Environment]::SetEnvironmentVariable('SCCACHE_IGNORE_SERVER_IO_ERROR', $script:SavedIgnore)
        [Environment]::SetEnvironmentVariable('SCCACHE_DIR', $script:SavedDir)
        [Environment]::SetEnvironmentVariable('SCCACHE_DISABLE', $script:SavedDisableWiring)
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
                    foreach ($n in 'SCCACHE_CONF', 'SCCACHE_BASEDIRS') { [Environment]::SetEnvironmentVariable($n, $null) }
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
                    foreach ($e in $saved.GetEnumerator()) { [Environment]::SetEnvironmentVariable($e.Key, $e.Value) }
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
