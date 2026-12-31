#Requires -Modules Pester
# Builds must leave the processor to the host's other work. The compilers are children of the sccache server, not of cargo,
# so lowering cargo alone changes nothing for them. Each case therefore asks a real child process for its priority.
# Code: Private/Common.ps1 Set-BuildPriority, Private/Environment.ps1 Set-SccacheServerPriority. Guide: docs/wrappers.md.

BeforeAll {
    . (Join-Path $PSScriptRoot 'Support/TestEnvironment.ps1')
    $script:Saved = $env:CARGOTOOLS_BUILD_PRIORITY
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'CargoTools.psd1') -Force
    $script:CargoModule = Get-Module CargoTools
    $script:Me = [Diagnostics.Process]::GetCurrentProcess()
    $script:MyClass = $script:Me.PriorityClass
    # A stand-in for rustup: it starts a process, as cargo does, and writes down the priority of that one.
    $script:Stub = Join-Path $TestDrive 'rustup-stub.ps1'
    $script:Seen = Join-Path $TestDrive 'seen.txt'
    Set-Content -LiteralPath $script:Stub -Value "pwsh -NoLogo -NoProfile -Command '[Diagnostics.Process]::GetCurrentProcess().PriorityClass' | Set-Content -LiteralPath '$script:Seen'; `$global:LASTEXITCODE = 0"
}

AfterAll {
    Set-TestEnvVariable -Name 'CARGOTOOLS_BUILD_PRIORITY' -Value $script:Saved
    $script:Me.PriorityClass = $script:MyClass
}

Describe 'Priority of a build' -Skip:(-not $IsWindows) {
    BeforeEach { $script:Me.PriorityClass = 'Normal'; Set-TestEnvVariable -Name 'CARGOTOOLS_BUILD_PRIORITY' -Value $null }

    It 'starts what cargo <Command> starts at <Expected> when asked for <Asked>, and gets its own priority back' -TestCases @(
        # Detects: a build at normal priority; a session that stays low after the build; and a program of the user, or a
        # measurement, that is slowed down with it.
        @{ Command = 'build'; Asked = ''; Expected = 'BelowNormal' }
        @{ Command = 'build'; Asked = 'Idle'; Expected = 'Idle' }
        @{ Command = 'build'; Asked = 'Normal'; Expected = 'Normal' }
        @{ Command = 'run'; Asked = ''; Expected = 'Normal' }
        @{ Command = 'bench'; Asked = ''; Expected = 'Normal' }
    ) {
        param($Command, $Asked, $Expected)
        if ($Asked) { $env:CARGOTOOLS_BUILD_PRIORITY = $Asked }
        & $script:CargoModule { param($stub, $command) Invoke-RustupCargo -RustupPath $stub -Toolchain stable -CargoArgs @($command) } $script:Stub $Command
        Get-Content $script:Seen | Should -Be $Expected
        $script:Me.Refresh(); $script:Me.PriorityClass | Should -Be 'Normal'
    }

    It 'never raises a session that is lower already, asked for <Asked>' -TestCases @(
        # Detects: the asked word compared with its case: `belownormal` was in no place of the order, so Idle counted as higher.
        @{ Asked = 'BelowNormal' }, @{ Asked = 'belownormal' }, @{ Asked = 'Normal' }
    ) {
        param($Asked)
        $env:CARGOTOOLS_BUILD_PRIORITY = $Asked
        $script:Me.PriorityClass = 'Idle'
        & $script:CargoModule { param($stub) Invoke-RustupCargo -RustupPath $stub -Toolchain stable -CargoArgs @('build') } $script:Stub
        Get-Content $script:Seen | Should -Be 'Idle'
        $script:Me.Refresh(); $script:Me.PriorityClass | Should -Be 'Idle'
    }

    It 'changes nothing at all when asked for Normal, also for a process above it' {
        # Detects: the switch that turns this off lowering a session or a server that somebody has raised.
        $env:CARGOTOOLS_BUILD_PRIORITY = 'Normal'
        $script:Me.PriorityClass = 'AboveNormal'
        & $script:CargoModule { param($me) Set-BuildPriority $me } $script:Me | Should -BeNullOrEmpty
        $script:Me.Refresh(); $script:Me.PriorityClass | Should -Be 'AboveNormal'
    }

    It 'says so when the wanted priority is a word it does not know' {
        $env:CARGOTOOLS_BUILD_PRIORITY = 'low'
        $said = & $script:CargoModule { Get-BuildPriorityClass } 3>&1
        "$said" | Should -Match 'low is not Normal, BelowNormal or Idle'
        $said[-1] | Should -Be 'BelowNormal'
    }

    It 'starts the sccache server low, and lowers one that runs at normal priority, on the port of the build only' {
        # Detects: compilers at normal priority, because a server that somebody else started keeps its priority. The server
        # on the other port is the control.
        if (-not (Get-Command sccache -CommandType Application -ErrorAction SilentlyContinue)) { Set-ItResult -Skipped -Because 'sccache is not installed'; return }
        $names = 'SCCACHE_SERVER_PORT', 'SCCACHE_DIR', 'SCCACHE_CONF', 'SCCACHE_IDLE_TIMEOUT'
        $before = @{}; foreach ($n in $names) { $before[$n] = [Environment]::GetEnvironmentVariable($n) }
        $ports = @(1..3 | ForEach-Object { $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0); $l.Start(); $l } | ForEach-Object { $p = $_.LocalEndpoint.Port; $_.Stop(); $p })
        $class = { param($port) $id = (Get-NetTCPConnection -State Listen -LocalPort $port).OwningProcess | Select-Object -First 1; "$((Get-Process -Id $id).PriorityClass)" }
        try {
            $env:SCCACHE_CONF = Join-Path $TestDrive 'none.toml'; $env:SCCACHE_IDLE_TIMEOUT = '120'
            foreach ($port in $ports[1], $ports[2]) {
                $env:SCCACHE_SERVER_PORT = "$port"; $env:SCCACHE_DIR = Join-Path $TestDrive "cache-$port"
                & sccache --start-server *> $null
                & $class $port | Should -Be 'Normal'
            }
            $env:SCCACHE_DIR = Join-Path $TestDrive 'cache-own'
            & $script:CargoModule { param($port) $null = Invoke-SccacheControl -Command '--start-server' -Port $port } $ports[0]
            & $class $ports[0] | Should -Be 'BelowNormal'
            # A dry run leaves the shared server alone. The call after it is the control.
            $env:SCCACHE_SERVER_PORT = "$($ports[1])"
            $null = Start-SccacheServer -WhatIf 6>$null
            & $class $ports[1] | Should -Be 'Normal'
            & $script:CargoModule { param($port) Set-SccacheServerPriority -Port $port } $ports[1]
            & $class $ports[1] | Should -Be 'BelowNormal'
            & $class $ports[2] | Should -Be 'Normal'
            $script:Me.Refresh(); $script:Me.PriorityClass | Should -Be 'Normal'
        } finally {
            foreach ($port in $ports) { $env:SCCACHE_SERVER_PORT = "$port"; & sccache --stop-server *> $null }
            foreach ($n in $names) { Set-TestEnvVariable -Name $n -Value $before[$n] }
        }
    }
}

Describe 'Jobs of a host that is set up anew' {
    It 'takes at most half of the processors' {
        # Detects: a first setup that writes one job per processor into the host's settings, where it stays.
        $config = & $script:CargoModule { Get-DefaultMachineConfig }
        $config['BuildJobs'] | Should -BeGreaterThan 0
        $config['BuildJobs'] | Should -BeLessOrEqual ([math]::Max(1, [math]::Floor([Environment]::ProcessorCount / 2)))
    }
}
