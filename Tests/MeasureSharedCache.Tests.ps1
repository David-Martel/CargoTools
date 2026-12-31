#Requires -Version 7.0
# tools/Measure-SharedCache.ps1 says how many compiles a second folder and a second host get from the cache. Why: the
# reason for a missing hit was once read from the settings and was wrong, and a first version of the script measured the
# installed module instead of the one it was given, because PowerShell loads a module by itself when an import fails.
# These cases prove that the script measures the module it names, that it refuses a count that is not valid, and that it
# leaves nothing behind: no variable, no login, no server. Stand-ins for the module, sccache and rustc record what they
# were given, so no compiler runs. Each case has a home folder of its own.

BeforeAll {
    $script:Measure = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools/Measure-SharedCache.ps1'

    function Set-Content8([string]$Path, [string]$Text) {
        $null = New-Item -ItemType Directory -Force (Split-Path -Parent $Path)
        [IO.File]::WriteAllText($Path, $Text)
    }

    function New-StandInModule([string]$Folder, [string]$Linker) {
        Set-Content8 (Join-Path $Folder 'CargoTools.psd1') "@{ ModuleVersion = '1.0'; RootModule = 'CargoTools.psm1'; FunctionsToExport = '*' }"
        # Each build takes the next line of plan.txt: disk hits, store hits, misses, exit code, and the processor seconds that
        # a process of its own uses up, if any. '-' starts the counts anew.
        Set-Content8 (Join-Path $Folder 'CargoTools.psm1') (@'
function Initialize-CargoEnv {
    if (-not $env:CARGO_HOME) { $env:CARGO_HOME = Join-Path $env:HOME 'cargo-home' }
    if (-not $env:SCCACHE_DISABLE) { sccache --show-stats *> $null } # As the real one does when a config forces the port.
}
function Invoke-CargoWrapper {
    $state = $env:MEASURE_TEST_STATE
    $plan = [Collections.Generic.List[string]](Get-Content (Join-Path $state 'plan.txt'))
    $restart, $disk, $store, $miss, $exit, $work = $plan[0] -split ' '
    if ($work) {
        $busy = "`$me = [Diagnostics.Process]::GetCurrentProcess(); while (`$me.TotalProcessorTime.TotalSeconds -lt $work) { `$me.Refresh() }"
        Start-Process pwsh -ArgumentList '-NoLogo', '-NoProfile', '-Command', $busy -Wait -WindowStyle Hidden
    }
    $plan.RemoveAt(0); Set-Content (Join-Path $state 'plan.txt') $plan
    $file = Join-Path $state 'counts.json'
    $c = if ($restart -eq '-' -or -not (Test-Path $file)) { @{ disk = 0; store = 0; miss = 0 } } else { Get-Content $file -Raw | ConvertFrom-Json -AsHashtable }
    $c.disk += [int]$disk; $c.store += [int]$store; $c.miss += [int]$miss; $c | ConvertTo-Json | Set-Content $file
    $config = $env:CARGOTOOLS_SCCACHE_REMOTE_CONFIG
    [ordered]@{
        arguments = $args -join ' '; folder = "$PWD"; target = $env:CARGO_TARGET_DIR; port = $env:SCCACHE_SERVER_PORT; disk = $env:SCCACHE_DIR
        conf = $env:SCCACHE_CONF; hidden = $env:MEASURE_TEST_HIDE; kept = $env:CARGO_MEASURE_TEST; lock = "$(Get-Content Cargo.lock -Raw -ErrorAction Ignore)"
        prefix = if (Test-Path $config) { (Get-Content $config -Raw | ConvertFrom-Json).keyPrefix }
    } | ConvertTo-Json -Compress | Add-Content (Join-Path $state 'builds.jsonl')
    Set-Content (Join-Path $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR 'sccache-remote.conf') 'password = "stand-in"'
    if (-not (Test-Path Cargo.lock)) { Set-Content Cargo.lock 'made by the first build' }
    '     Running `sccache rustc --crate-name itoa -C LINKER`'
    '       Fresh fnv v1.0.7'
    $global:LASTEXITCODE = [int]$exit
}
'@).Replace('LINKER', $Linker)
    }

    function New-Bench([string[]]$Plan = @('+ 0 0 6 0', '+ 6 0 0 0', '+ 6 0 0 0'), [hashtable]$Store) {
        $bench = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-StandInModule (Join-Path $bench 'checkout') '"linker=C:\Program Files\x\lld-link.exe"'
        New-StandInModule (Join-Path $bench 'installed/CargoTools') 'linker=installed'
        Set-Content8 (Join-Path $bench 'state/plan.txt') ($Plan -join "`n")
        Set-Content8 (Join-Path $bench 'bin/rustc.ps1') '"rustc in $(Split-Path -Leaf $PWD)"'
        Set-Content8 (Join-Path $bench 'bin/sccache.ps1') @'
$state = $env:MEASURE_TEST_STATE
Add-Content (Join-Path $state 'sccache.txt') "$env:SCCACHE_SERVER_PORT $args"
if ($args[0] -eq '--version') { 'sccache stand-in' }
if ($args[0] -eq '--show-stats') {
    $c = Get-Content (Join-Path $state 'counts.json') -Raw | ConvertFrom-Json
    $levels = @(@{ name = 'L0 (disk)'; hits = $c.disk }) + @(if ($env:MEASURE_TEST_LEVELS -eq '2') { @{ name = 'L1 (redis)'; hits = $c.store } })
    @{ stats = @{ cache_hits = @{ counts = @{ Rust = $c.disk + $c.store } }; cache_misses = @{ counts = @{ Rust = $c.miss } }; multi_level = $levels } } | ConvertTo-Json -Depth 6
}
'@
        if ($Store) { Set-Content8 (Join-Path $bench 'home/store.json') ($Store | ConvertTo-Json) }
        # cargo reads its config in every folder above a build, so above TestDrive the host's own files count, and a host can
        # force a port there. The script under test is a copy that sees such files only inside the case.
        $null = New-Item -ItemType Directory (Join-Path $bench 'tree/tools'), (Join-Path $bench 'tree/Private')
        Copy-Item -LiteralPath $script:Measure (Join-Path $bench 'tree/tools')
        $private = Join-Path (Split-Path -Parent (Split-Path -Parent $script:Measure)) 'Private'
        Copy-Item -LiteralPath (Join-Path $private 'ConfigFiles.ps1') (Join-Path $bench 'tree/Private')
        Set-Content8 (Join-Path $bench 'tree/Private/SccachePort.ps1') ([IO.File]::ReadAllText((Join-Path $private 'SccachePort.ps1')) + @"

`$readForced = `${function:Get-CargoConfigForcedSccachePort}
function Get-CargoConfigForcedSccachePort([string]`$CargoHome) { if (`$CargoHome.StartsWith('$bench')) { & `$readForced -CargoHome `$CargoHome } }
"@)
        $bench
    }

    function Invoke-Measure([string]$Bench, [string[]]$Arguments = @(), [string]$Levels = '1', [string]$Module = (Join-Path $Bench 'checkout'),
        [string]$Root = (Join-Path $Bench 'runs')) {
        # A session of its own; after the script it prints every variable, so that a case can compare them.
        $home2 = Join-Path $Bench 'home'; $null = New-Item -ItemType Directory -Force $home2
        $port = 20000 + (Get-Random -Maximum 20000)
        $session = @"
`$env:USERPROFILE = `$env:HOME = `$env:LOCALAPPDATA = '$home2'
`$env:PATH = '$(Join-Path $Bench 'bin')' + [IO.Path]::PathSeparator + `$env:PATH
`$env:PSModulePath = '$(Join-Path $Bench 'installed')' + [IO.Path]::PathSeparator + `$env:PSModulePath
Remove-Item Env:CARGO_HOME -ErrorAction Ignore; Set-Location '$Bench'
`$env:MEASURE_TEST_STATE = '$(Join-Path $Bench 'state')'; `$env:MEASURE_TEST_LEVELS = '$Levels'
`$env:CARGOTOOLS_SCCACHE_REMOTE_CONFIG = '$(Join-Path $home2 'store.json')'
`$env:SCCACHE_CONF = 'of the caller'; `$env:MEASURE_TEST_HIDE = 'hide me'; `$env:CARGO_MEASURE_TEST = 'keep me'
`$before = Get-ChildItem Env: | ForEach-Object { "`$(`$_.Name)=`$(`$_.Value)" }
& '$(Join-Path $Bench 'tree/tools/Measure-SharedCache.ps1')' -Module '$Module' -Name abc -Root '$Root' -Port $port $($Arguments -join ' ')
"exit code `$LASTEXITCODE"
`$after = Get-ChildItem Env: | ForEach-Object { "`$(`$_.Name)=`$(`$_.Value)" }
"changed variables: [`$((Compare-Object `$before `$after).InputObject -join ' ')]"
"@
        $file = Join-Path $Bench 'session.ps1'; [IO.File]::WriteAllText($file, $session)
        $text = & (Get-Command pwsh -CommandType Application | Select-Object -First 1).Source -NoLogo -NoProfile -File $file 2>&1 | Out-String
        $read = { param($Path) if (Test-Path $Path) { Get-Content $Path -Raw } }
        @{
            Text = $text; Port = $port
            Result = & $read (Join-Path $Bench 'runs/abc-run/result.json') | ConvertFrom-Json
            Builds = @(Get-Content (Join-Path $Bench 'state/builds.jsonl') -ErrorAction Ignore | ConvertFrom-Json)
            Sccache = @(Get-Content (Join-Path $Bench 'state/sccache.txt') -ErrorAction Ignore)
        }
    }
}

Describe 'Measure-SharedCache' {
    It 'reads the linker in either way that cargo quotes it, and asks for rustc where the builds ran' {
        # Detects: an empty linker column when the builds start from a POSIX shell, and the version of the toolchain
        # that the caller's own folder pins.
        $bench = New-Bench
        New-StandInModule (Join-Path $bench 'checkout') "''linker=C:\Program Files\x\lld-link.exe''"
        $run = Invoke-Measure $bench
        $run.Text | Should -Match 'exit code 0' -Because $run.Text
        $run.Result.builds.linker | Select-Object -Unique | Should -Be 'C:\Program Files\x\lld-link.exe'
        $run.Result.rustc | Should -Be 'rustc in one'
    }

    It 'reports hits, misses, crates and linker of each build, from the module it was given' {
        # Detects: totals instead of the counts of one build, a linker with a space in its path that is cut off, and
        # the installed module measured in place of the given one.
        $run = Invoke-Measure (New-Bench)
        $run.Text | Should -Match 'exit code 0'
        $run.Result.schema | Should -Be 'cargotools-shared-cache-measure/v1'
        $run.Result.builds.build | Should -Be @('first-folder', 'second-folder', 'same-output')
        $run.Result.builds.disk_hits | Should -Be @(0, 6, 6)
        $run.Result.builds.misses | Should -Be @(6, 0, 0)
        $run.Result.builds.compiled | Should -Be @(1, 1, 1)
        $run.Result.builds.fresh | Should -Be @(1, 1, 1)
        $run.Result.builds[0].linker | Should -Be 'C:\Program Files\x\lld-link.exe'
    }

    It 'counts the processor time of what a build starts, also when that has ended' -Skip:(-not $IsWindows) {
        # Detects: the time of the wrapper's own process alone, or only of processes that still run: the compilers are
        # children of the cache server and end with each crate. The first build is the control: it starts nothing.
        $run = Invoke-Measure (New-Bench -Plan '+ 0 0 6 0', '+ 6 0 0 0 6', '+ 6 0 0 0')
        $run.Text | Should -Match 'exit code 0' -Because $run.Text
        $quiet, $busy, $after = $run.Result.builds.processor_seconds
        $quiet | Should -BeGreaterThan 0
        $busy - $quiet | Should -BeGreaterThan 4
        $busy - $after | Should -BeGreaterThan 4 -Because 'the time of one build must not count for the next'
    }

    It 'refuses a module that brings no wrapper, although another CargoTools is installed' {
        $bench = New-Bench
        Set-Content8 (Join-Path $bench 'checkout/CargoTools.psm1') 'function Get-Nothing {}'
        $run = Invoke-Measure $bench
        $run.Text | Should -Match 'did not run the module' -Because $run.Text
        $run.Text | Should -Match 'exit code 2'
        $run.Result | Should -BeNullOrEmpty
    }

    It 'names the hits that came from the store, under a prefix of its own' {
        $bench = New-Bench -Plan '+ 0 6 0 0', '+ 6 0 0 0', '+ 6 0 0 0' -Store @{ enabled = $true; keyPrefix = 'team' }
        $run = Invoke-Measure $bench -Levels '2'
        $run.Text | Should -Match 'exit code 0' -Because $run.Text
        $run.Result.store | Should -BeTrue
        $run.Result.builds.store_hits | Should -Be @(6, 0, 0)
        $run.Result.builds.disk_hits | Should -Be @(0, 6, 6)
        $run.Builds.prefix | Should -Be @('team/measure-abc-run', 'team/measure-abc-run', 'team/measure-abc-run')
    }

    It 'refuses when the host has a store and the server runs without it' {
        $run = Invoke-Measure (New-Bench -Store @{ enabled = $true }) -Levels '1'
        $run.Text | Should -Match 'the server runs without it' -Because $run.Text
        $run.Text | Should -Match 'exit code 2'
    }

    It 'measures the disk level alone when the store is switched off' {
        $run = Invoke-Measure (New-Bench -Store @{ enabled = $false }) -Levels '1'
        $run.Text | Should -Match 'exit code 0' -Because $run.Text
        $run.Result.store | Should -BeFalse
    }

    It 'refuses counts that went back because the server restarted' {
        $run = Invoke-Measure (New-Bench -Plan '+ 0 0 6 0', '- 0 0 0 0')
        $run.Text | Should -Match 'restarted during second-folder' -Because $run.Text
        $run.Text | Should -Match 'exit code 2'
    }

    It 'stops at the first build that fails and exits 1' {
        $run = Invoke-Measure (New-Bench -Plan '+ 0 0 6 0', '+ 0 0 0 101')
        $run.Text | Should -Match 'FAILED: second-folder' -Because $run.Text
        $run.Text | Should -Match 'exit code 1'
        $run.Builds.Count | Should -Be 2
    }

    It 'leaves the caller''s variables, the login and the server as they were' {
        # Detects: a session that builds with the measure's port and prefix afterwards, and a password left in the run.
        $bench = New-Bench
        $run = Invoke-Measure $bench
        $run.Text | Should -Match 'exit code 0' -Because $run.Text
        $run.Text | Should -Match 'changed variables: \[\]'
        $run.Sccache[-1] | Should -Be "$($run.Port) --stop-server"
        @(Get-ChildItem (Join-Path $bench 'runs') -Recurse -File).Count | Should -BeGreaterThan 0
        Get-ChildItem (Join-Path $bench 'runs') -Recurse -File | Select-String -SimpleMatch 'password' | Should -BeNullOrEmpty
    }

    It 'gives the builds a server and a disk of their own and keeps the other settings of the host' {
        $bench = New-Bench
        $run = Invoke-Measure $bench -Arguments '-ClearVariable', 'MEASURE_TEST_HIDE', '-Offline'
        $run.Builds.Count | Should -Be 3 -Because $run.Text
        $run.Builds.port | Select-Object -Unique | Should -Be "$($run.Port)"
        $run.Builds.disk | Select-Object -Unique | Should -Be (Join-Path $bench 'runs/abc-run/disk')
        $run.Builds.conf | Should -Be @($null, $null, $null)
        $run.Builds.hidden | Should -Be @($null, $null, $null)
        $run.Builds.kept | Should -Be @('keep me', 'keep me', 'keep me')
        $run.Builds.arguments | Select-Object -Unique | Should -Be 'build --no-preflight --no-auto-copy --offline'
        ($run.Builds.target | Select-Object -Unique).Count | Should -Be 3
    }

    It 'uses the first host''s lock file for all builds' {
        $bench = New-Bench
        Set-Content8 (Join-Path $bench 'other.lock') 'of the first host'
        $run = Invoke-Measure $bench -Arguments '-LockFile', "'$(Join-Path $bench 'other.lock')'"
        $run.Builds.lock | Should -Be @('of the first host', 'of the first host', 'of the first host') -Because $run.Text
    }

    It 'keeps the crate and the build output of same-output for the next label' {
        # Detects: a crate written anew, which cargo compiles again although nothing changed.
        $bench = New-Bench -Plan (@('+ 0 0 6 0') * 6)
        (Invoke-Measure $bench -Arguments '-Label', 'before').Text | Should -Match 'exit code 0'
        $written = (Get-Item (Join-Path $bench 'runs/abc-same/src/main.rs')).LastWriteTimeUtc
        $after = Invoke-Measure $bench -Arguments '-Label', 'after'
        $after.Text | Should -Match 'exit code 0' -Because $after.Text
        (Get-Item (Join-Path $bench 'runs/abc-same/src/main.rs')).LastWriteTimeUtc | Should -Be $written
        $after.Builds[2].target | Should -Be $after.Builds[5].target
    }

    It 'refuses a second run under the same name, which would find its own entries' {
        $bench = New-Bench
        (Invoke-Measure $bench).Text | Should -Match 'exit code 0'
        $again = Invoke-Measure $bench
        $again.Text | Should -Match 'take another -Name'
        $again.Text | Should -Match 'exit code 2'
    }

    It 'refuses before the first build when <Case> forces another server port' -ForEach @(
        @{ Case = 'the cargo home'; File = 'home/cargo-home/config.toml'; Text = "[env]`nSCCACHE_SERVER_PORT = { value = `"4810`", force = true }`n" }
        @{ Case = 'a table in the older config file'; File = 'home/cargo-home/config'; Text = "[env.SCCACHE_SERVER_PORT]`nvalue = `"4810`"`nforce = true`n" }
        @{ Case = 'a folder above the runs'; File = '.cargo/config.toml'; Text = "[env]`nSCCACHE_SERVER_PORT = { value = `"4810`", force = true }`n" }
    ) {
        # Detects: builds that use the host's own server, while the counts and the stop at the end go to the run's port.
        $bench = New-Bench
        Set-Content8 (Join-Path $bench $File) $Text
        $run = Invoke-Measure $bench
        $run.Text | Should -Match 'forces SCCACHE_SERVER_PORT=4810' -Because $run.Text
        $run.Text | Should -Match 'exit code 2'
        $run.Builds.Count | Should -Be 0
        $run.Sccache.Count | Should -Be 0 -Because 'neither the shared server nor one of its own may be asked, started or stopped'
        # Without the entry the same name works: the refused run left nothing that looks like an earlier measurement.
        Set-Content8 (Join-Path $bench $File) ($Text -replace 'force = true', 'force = false')
        $again = Invoke-Measure $bench
        $again.Text | Should -Match 'exit code 0' -Because $again.Text
        $again.Builds.port | Select-Object -Unique | Should -Be "$($again.Port)"
    }

    It 'takes relative paths from the caller''s folder' {
        # Detects: a build output, a log and a disk cache below the generated crate, whose folder the build runs in.
        $bench = New-Bench
        Set-Content8 (Join-Path $bench 'other.lock') 'of the first host'
        $run = Invoke-Measure $bench -Root 'runs' -Module 'checkout' -Arguments '-LockFile', 'other.lock'
        $run.Text | Should -Match 'exit code 0' -Because $run.Text
        $run.Builds.target | Should -Be @(foreach ($output in 'abc-run/target-one', 'abc-run/target-two', 'abc-same-target') { Join-Path $bench "runs/$output" })
        $run.Builds.disk | Select-Object -Unique | Should -Be (Join-Path $bench 'runs/abc-run/disk')
        $run.Builds.lock | Select-Object -Unique | Should -Be 'of the first host'
        $run.Result.builds.Count | Should -Be 3
    }
}
