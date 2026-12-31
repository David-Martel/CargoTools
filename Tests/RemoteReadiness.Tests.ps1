#Requires -Modules Pester
<#
.SYNOPSIS
Tests for Test-CargoRemoteReadiness (pre-build port audit, key alignment, DNS/IPv6/TCP, and Redis RESP probes).
#>

BeforeAll {
    $script:RepoRoot = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:RepoRoot 'CargoTools.psd1') -Force

    function script:Start-MockServer([string]$AuthReply = '+OK', [string]$PingReply = '+PONG', [string]$DbReply = ':42') {
        $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $listener.Start()
        $port = $listener.LocalEndpoint.Port
        $ps = [PowerShell]::Create()
        $null = $ps.AddScript({
            param($Listener, $AuthReply, $PingReply, $DbReply)
            try {
                $ar = $Listener.AcceptTcpClientAsync()
                if (-not $ar.Wait(5000)) { return }
                $client = $ar.Result
                try {
                    $client.ReceiveTimeout = 3000
                    $stream = $client.GetStream()
                    $utf8 = New-Object System.Text.UTF8Encoding $false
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
                        }
                    }
                    $readCmd = {
                        $hdr = & $readLine
                        if (-not $hdr -or -not $hdr.StartsWith('*')) { return $null }
                        $count = [int]$hdr.Substring(1)
                        $parts = @()
                        for ($i = 0; $i -lt $count; $i++) {
                            $null = & $readLine
                            $parts += & $readLine
                        }
                        return ,$parts
                    }
                    $send = { param([string]$Line) $b = $utf8.GetBytes("$Line`r`n"); $stream.Write($b, 0, $b.Length); $stream.Flush() }
                    while ($true) {
                        $cmd = & $readCmd
                        if (-not $cmd) { break }
                        switch ($cmd[0].ToUpperInvariant()) {
                            'AUTH'   { & $send $AuthReply; if ($AuthReply -ne '+OK') { return } }
                            'PING'   { & $send $PingReply }
                            'DBSIZE' { & $send $DbReply; return }
                            default  { & $send '-ERR unknown' }
                        }
                    }
                } finally { $client.Dispose() }
            } catch { $null = $_ }
        }).AddArgument($listener).AddArgument($AuthReply).AddArgument($PingReply).AddArgument($DbReply)
        $async = $ps.BeginInvoke()
        [pscustomobject]@{ Listener = $listener; Port = $port; PowerShell = $ps; Async = $async }
    }

    function script:Stop-MockServer($Mock) {
        try { $Mock.Listener.Stop() } catch { $null = $_ }
        try { $null = $Mock.Async.AsyncWaitHandle.WaitOne(1000) } catch { $null = $_ }
        try { $Mock.PowerShell.Dispose() } catch { $null = $_ }
    }
}

Describe 'Invoke-RedisRespReadinessProbe' {
    It 'passes positive control with AUTH +OK, PING +PONG, and DBSIZE' {
        $mock = Start-MockServer -AuthReply '+OK' -PingReply '+PONG' -DbReply ':42'
        try {
            $res = InModuleScope CargoTools -Parameters @{ Port = $mock.Port } {
                param($Port)
                $sec = ConvertTo-ReadOnlySecureString -Value 'secret-token'
                $cred = [System.Management.Automation.PSCredential]::new('sccache', $sec)
                Invoke-RedisRespReadinessProbe -Address ([System.Net.IPAddress]::Loopback) -Port $Port -Credential $cred -TimeoutMs 2000
            }
            $res.Error | Should -BeNullOrEmpty
            $res.TcpOpen | Should -BeTrue
            $res.AuthOk | Should -BeTrue
            $res.PingOk | Should -BeTrue
            $res.KeyCount | Should -Be 42
        } finally { Stop-MockServer $mock }
    }

    It 'fails closed on -WRONGPASS negative control without leaking password' {
        $mock = Start-MockServer -AuthReply '-WRONGPASS invalid username-password pair'
        try {
            $res = InModuleScope CargoTools -Parameters @{ Port = $mock.Port } {
                param($Port)
                $sec = ConvertTo-ReadOnlySecureString -Value 'super-secret-value'
                $cred = [System.Management.Automation.PSCredential]::new('sccache', $sec)
                Invoke-RedisRespReadinessProbe -Address ([System.Net.IPAddress]::Loopback) -Port $Port -Credential $cred -TimeoutMs 2000
            }
            $res.TcpOpen | Should -BeTrue
            $res.AuthOk | Should -BeFalse
            $res.PingOk | Should -BeFalse
            $res.Error | Should -Match 'WRONGPASS'
            $res.Error | Should -Not -Match 'super-secret-value'
        } finally { Stop-MockServer $mock }
    }

    It 'reports TcpOpen=false for an unreachable loopback port' {
        $probe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $probe.Start(); $unusedPort = $probe.LocalEndpoint.Port; $probe.Stop()
        $res = InModuleScope CargoTools -Parameters @{ Port = $unusedPort } {
            param($Port)
            Invoke-RedisRespReadinessProbe -Address ([System.Net.IPAddress]::Loopback) -Port $Port -TimeoutMs 400
        }
        $res.TcpOpen | Should -BeFalse
        $res.PingOk | Should -BeFalse
    }
}

Describe 'Get-CargoConfigKeyAudit' {
    It 'flags duplicate configs, legacy lld-link, absolute linker path, and conflicting forced ports' {
        $cargoHome = Join-Path $TestDrive 'cargo-home'
        $profileDir = Join-Path $TestDrive 'profile'
        $userCargo = Join-Path $profileDir '.cargo'
        New-Item -ItemType Directory -Path $cargoHome, $userCargo -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $cargoHome 'config.toml') -Value @"
[env]
SCCACHE_SERVER_PORT = { value = "4810", force = true }
[target.x86_64-pc-windows-msvc]
linker = "lld-link"
"@
        Set-Content -LiteralPath (Join-Path $userCargo 'config.toml') -Value @"
[env]
SCCACHE_SERVER_PORT = { value = "4293", force = true }
[target.x86_64-pc-windows-msvc]
linker = "C:\\Users\\demo\\.rustup\\rust-lld.exe"
"@
        $audit = InModuleScope CargoTools -Parameters @{ CargoHome = $cargoHome; ProfileDir = $profileDir } {
            param($CargoHome, $ProfileDir)
            Get-CargoConfigKeyAudit -CargoHome $CargoHome -ProfileDir $ProfileDir
        }
        $audit.ConfigFiles.Count | Should -Be 2
        ($audit.Findings -join "`n") | Should -Match 'Multiple Cargo config files'
        ($audit.Findings -join "`n") | Should -Match 'lld-link'
        ($audit.Findings -join "`n") | Should -Match 'Absolute linker path'
        ($audit.Findings -join "`n") | Should -Match 'Conflicting forced SCCACHE_SERVER_PORT'
    }

    It 'names what gives this host keys that no other has: <Name>' -TestCases @(
        # Detects: a readiness check that says Ready on a host that takes nothing from the store (dtm-p1gen7 until 2026-12-31).
        @{ Name = 'a profile'; Text = "[profile.dev]`ndebug = 1"; Use = $null; Says = '\[profile\.dev\].*outranks' }
        @{ Name = 'rustflags'; Text = "[target.x86_64-pc-windows-msvc]`nlinker = `"rust-lld`"`nrustflags = [`"-C`", `"x`"]"; Use = $null; Says = 'rustflags in \[target\.x86_64-pc-windows-msvc\]' }
        @{ Name = 'CARGO_USE_LLD=0'; Text = "[build]`njobs = 2"; Use = '0'; Says = 'CARGO_USE_LLD=0 is set' }
        @{ Name = 'nothing of another target or a named profile'; Text = "[build]`njobs = 2`n[target.thumbv7em-none-eabihf]`nrustflags = [`"-C`", `"x`"]`n[profile.quick-dev]`ninherits = `"dev`""; Use = '1'; Says = $null }
    ) {
        param($Text, $Use, $Says)
        $cargoHome = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force $cargoHome
        Set-Content -LiteralPath (Join-Path $cargoHome 'config.toml') -Value $Text
        $before = $env:CARGO_USE_LLD
        try {
            $env:CARGO_USE_LLD = $Use
            $audit = InModuleScope CargoTools -Parameters @{ CargoHome = $cargoHome } { param($CargoHome) Get-CargoConfigKeyAudit -CargoHome $CargoHome -ProfileDir '' }
        } finally { $env:CARGO_USE_LLD = $before }
        if ($Says) { $audit.Findings.Count | Should -Be 1; $audit.Findings[0] | Should -Match $Says } else { $audit.Findings | Should -BeNullOrEmpty }
    }

    It 'accepts a single config with linker = rust-lld cleanly' {
        $cargoHome = Join-Path $TestDrive 'clean-home'
        $profileDir = Join-Path $TestDrive 'clean-profile'
        New-Item -ItemType Directory -Path $cargoHome, $profileDir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $cargoHome 'config.toml') -Value @"
[target.x86_64-pc-windows-msvc]
linker = "rust-lld"
"@
        $audit = InModuleScope CargoTools -Parameters @{ CargoHome = $cargoHome; ProfileDir = $profileDir } {
            param($CargoHome, $ProfileDir)
            Get-CargoConfigKeyAudit -CargoHome $CargoHome -ProfileDir $ProfileDir
        }
        $audit.Findings.Count | Should -Be 0
    }
}

Describe 'Test-CargoRemoteReadiness end-to-end' {
    It 'returns healthy endpoint on valid loopback mock Redis and NotReady on bad AUTH' {
        $pwFile = Join-Path $TestDrive 'pw.txt'
        Set-Content -LiteralPath $pwFile -Value 'dummy-pass'
        $good = Start-MockServer -AuthReply '+OK' -PingReply '+PONG' -DbReply ':7'
        $cfgPath = Join-Path $TestDrive 'remote.json'
        $oldPort = $env:SCCACHE_SERVER_PORT
        $oldState = $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR
        try {
            $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR = Join-Path $TestDrive 'state'
            $env:SCCACHE_SERVER_PORT = ''
            [ordered]@{
                enabled = $true
                backend = 'redis'
                endpoints = @("127.0.0.1:$($good.Port)")
                username = 'sccache'
                passwordFile = $pwFile
                keyPrefix = 'cargotools'
            } | ConvertTo-Json | Set-Content -LiteralPath $cfgPath
            $res = Test-CargoRemoteReadiness -ConfigPath $cfgPath -TimeoutMs 2000
            $res.Endpoints[0].Healthy | Should -BeTrue
            $res.Endpoints[0].Probes[0].KeyCount | Should -Be 7
        } finally {
            Stop-MockServer $good
            $env:SCCACHE_SERVER_PORT = $oldPort
            $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR = $oldState
        }

        $bad = Start-MockServer -AuthReply '-WRONGPASS bad'
        try {
            $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR = Join-Path $TestDrive 'state-bad'
            [ordered]@{
                enabled = $true
                backend = 'redis'
                endpoints = @("127.0.0.1:$($bad.Port)")
                username = 'sccache'
                passwordFile = $pwFile
                keyPrefix = 'cargotools'
            } | ConvertTo-Json | Set-Content -LiteralPath $cfgPath
            $resBad = Test-CargoRemoteReadiness -ConfigPath $cfgPath -TimeoutMs 2000
            $resBad.OverallStatus | Should -Be 'NotReady'
            $resBad.ExitCode | Should -Be 2
        } finally {
            Stop-MockServer $bad
            $env:SCCACHE_SERVER_PORT = $oldPort
            $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR = $oldState
        }
    }

    It 'reports NotReady (exit 2) for malformed JSON, missing passwordFile, and invalid endpoints' {
        $oldState = $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR
        $oldPort = $env:SCCACHE_SERVER_PORT
        try {
            $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR = Join-Path $TestDrive 'state-invalid'
            $env:SCCACHE_SERVER_PORT = ''

            $badJson = Join-Path $TestDrive 'bad.json'
            Set-Content -LiteralPath $badJson -Value '{ not valid json'
            $r1 = Test-CargoRemoteReadiness -ConfigPath $badJson -TimeoutMs 500
            $r1.OverallStatus | Should -Be 'NotReady'
            $r1.ExitCode | Should -Be 2
            $r1.ConfigError | Should -Not -BeNullOrEmpty

            $missingPw = Join-Path $TestDrive 'missing-pw.json'
            [ordered]@{
                enabled      = $true
                backend      = 'redis'
                endpoints    = @('127.0.0.1:6390')
                passwordFile = (Join-Path $TestDrive 'does-not-exist.password')
            } | ConvertTo-Json | Set-Content -LiteralPath $missingPw
            $r2 = Test-CargoRemoteReadiness -ConfigPath $missingPw -TimeoutMs 500
            $r2.OverallStatus | Should -Be 'NotReady'
            $r2.ExitCode | Should -Be 2
            $r2.ConfigError | Should -Match 'Password file'

            $emptyCfg = Join-Path $TestDrive 'empty.json'
            Set-Content -LiteralPath $emptyCfg -Value 'null'
            $r3 = Test-CargoRemoteReadiness -ConfigPath $emptyCfg -TimeoutMs 500
            $r3.OverallStatus | Should -Be 'NotReady'
            $r3.ExitCode | Should -Be 2
        } finally {
            $env:SCCACHE_SERVER_PORT = $oldPort
            $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR = $oldState
        }
    }

    It 'ignores literal (none) in Base directories while flagging missing real paths' {
        $oldState = $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR
        $oldPort = $env:SCCACHE_SERVER_PORT
        try {
            $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR = Join-Path $TestDrive 'state-basedir'
            $env:SCCACHE_SERVER_PORT = ''
            $missingCfg = Join-Path $TestDrive 'absent-remote.json'

            $rNone = InModuleScope CargoTools -Parameters @{ CfgPath = $missingCfg } {
                param($CfgPath)
                Mock Test-SccacheEndpointListening { return $true }
                Mock Invoke-SccacheControl {
                    return [pscustomobject]@{
                        ExitCode = 0
                        Output   = "Cache location  Local disk`nBase directories  (none)`n"
                    }
                }
                Test-CargoRemoteReadiness -ConfigPath $CfgPath -TimeoutMs 500
            }
            @($rNone.LocalServer.StaleBaseDirs).Count | Should -Be 0

            $rReal = InModuleScope CargoTools -Parameters @{ CfgPath = $missingCfg } {
                param($CfgPath)
                Mock Test-SccacheEndpointListening { return $true }
                Mock Invoke-SccacheControl {
                    return [pscustomobject]@{
                        ExitCode = 0
                        Output   = "Cache location  Local disk`nBase directories  (none), T:\definitely-missing-dir-pr72\`n"
                    }
                }
                Test-CargoRemoteReadiness -ConfigPath $CfgPath -TimeoutMs 500
            }
            @($rReal.LocalServer.StaleBaseDirs) | Should -Contain 'T:\definitely-missing-dir-pr72\'
            @($rReal.LocalServer.StaleBaseDirs) | Should -Not -Contain '(none)'
        } finally {
            $env:SCCACHE_SERVER_PORT = $oldPort
            $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR = $oldState
        }
    }
}

Describe 'Native CMake readiness' {
    BeforeEach {
        # Exercise Public/Test-CargoRemoteReadiness.ps1 with an isolated managed
        # port and no live daemon, credentials, registry changes or builds.
        Mock Get-SccacheRemoteStatusPort -ModuleName CargoTools { 4810 }
        Mock Test-SccacheEndpointListening -ModuleName CargoTools { $false }
        Mock Get-CargoConfigForcedSccachePort -ModuleName CargoTools { $null }
        Mock Get-SccachePortStateFile -ModuleName CargoTools { Join-Path $TestDrive 'absent-port' }
        Mock Get-CargoConfigKeyAudit -ModuleName CargoTools { [pscustomobject]@{ Findings = @() } }
        $script:nativeParams = @{ ConfigPath = Join-Path $TestDrive 'missing-native.json'; TimeoutMs = 500 }
    }

    It 'leaves the default report unchanged and makes native findings visible to Strict' {
        $plain = Test-CargoRemoteReadiness @nativeParams -Strict
        $plain.PSObject.Properties.Name | Should -Not -Contain 'NativeTools'
        Mock Get-CargoNativeSetting -ModuleName CargoTools { 'sccache' }
        Mock Get-CargoNativeSetting -ModuleName CargoTools { $null } -ParameterFilter { $Name -eq 'SCCACHE_SERVER_PORT' }
        Mock Get-CargoNativeTool -ModuleName CargoTools { [pscustomobject]@{ Name = $Name; Status = 'OK' } }
        $r = Test-CargoRemoteReadiness @nativeParams -CheckNative -Json | ConvertFrom-Json
        $r.NativeTools.Launchers[0].Port | Should -Be 4226
        $r.NativeTools.Launchers[0].CUDA | Should -Be 'sccache'
        $r.ExitCode | Should -Be 1
        { Test-CargoRemoteReadiness @nativeParams -CheckNative -Strict } | Should -Throw '*4226*4810*'
    }

    It 'accepts an aligned launcher and never discloses or runs a custom command' {
        Mock Get-CargoNativeSetting -ModuleName CargoTools { 'sccache.exe' }
        Mock Get-CargoNativeSetting -ModuleName CargoTools { '4810' } -ParameterFilter { $Name -eq 'SCCACHE_SERVER_PORT' }
        Mock Get-CargoNativeSetting -ModuleName CargoTools { 'custom;secret-flag' } -ParameterFilter { $Name -eq 'CMAKE_C_COMPILER_LAUNCHER' }
        Mock Get-CargoNativeTool -ModuleName CargoTools { [pscustomobject]@{ Name = $Name; Status = 'OK' } }
        $json = Test-CargoRemoteReadiness @nativeParams -CheckNative -Strict -Json
        $json | Should -Not -Match 'secret-flag'
        $r = $json | ConvertFrom-Json
        $r.NativeTools.Launchers[0].C | Should -Be 'Custom'
        $r.NativeTools.Launchers[0].CXX | Should -Be 'sccache'
        $r.ExitCode | Should -Be 0
        Should -Invoke Get-CargoNativeTool -ModuleName CargoTools -Exactly -Times 2
    }

    It 'flags a stale shell with a persistent sccache launcher' {
        Mock Test-IsWindows -ModuleName CargoTools { $true }
        Mock Get-CargoNativeSetting -ModuleName CargoTools { $null }
        Mock Get-CargoNativeSetting -ModuleName CargoTools { 'sccache' } -ParameterFilter { $Scope -eq 'Persistent' -and $Name -eq 'CMAKE_C_COMPILER_LAUNCHER' }
        Mock Get-CargoNativeTool -ModuleName CargoTools { [pscustomobject]@{ Name = $Name; Status = 'OK' } }
        $r = Test-CargoRemoteReadiness @nativeParams -CheckNative
        $r.NativeTools.Launchers[0].C | Should -Be 'Unset'
        $r.NativeTools.Launchers[1].C | Should -Be 'sccache'
        $r.Remediation -join ' ' | Should -Match 'new shell'
        $r.ExitCode | Should -Be 1
    }

    It 'does not require sccache for an unconfigured standalone CMake build' {
        Mock Get-CargoNativeSetting -ModuleName CargoTools { $null }
        Mock Get-CargoNativeTool -ModuleName CargoTools { [pscustomobject]@{ Name = $Name; Status = 'OK' } }
        $r = Test-CargoRemoteReadiness @nativeParams -CheckNative -Strict
        $r.NativeTools.Tools.Count | Should -Be 1
        $r.NativeTools.Tools[0].Name | Should -Be 'cmake'
    }

    It 'reports a broken first cmake even with a later executable on PATH' {
        $bad = Join-Path $TestDrive 'missing/cmake.exe'
        $good = (Get-Process -Id $PID).Path
        InModuleScope CargoTools -Parameters @{ BadPath = $bad; GoodPath = $good } {
            param($BadPath, $GoodPath)
            Mock Get-Command {
                [pscustomobject]@{ Source = $BadPath }
                [pscustomobject]@{ Source = $GoodPath }
            } -ParameterFilter { $Name -eq 'cmake' }
            $tool = Get-CargoNativeTool -Name cmake -TimeoutMs 500
            $tool.Status | Should -Be 'Failed'
            $tool.Path | Should -Be $BadPath
            $tool.Alternatives | Should -Contain $GoodPath
        }
    }
}
