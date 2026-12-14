#Requires -Modules Pester
<#
.SYNOPSIS
Pester tests for the target-drive free-space guard.
.DESCRIPTION
Why this file exists: on 2026-12-14 the shared cache drive T: (T:\RustCache\cargo-target, 362 GB) reached 0.0 GB
free, and every Rust build on DTM-P1GEN9 then died mid-compile or mid-link with os error 112 (disk full) or
LNK1318/LNK1140. The guard in Private/DiskSpaceGuard.ps1 must therefore:
 1. say so BEFORE the build when free space is low (warn), and when it is too low route the process to a
    drive that has room instead of failing mid-link (reroute);
 2. leave a caller's own CARGO_TARGET_DIR alone (warn only), as the cache-drive fallback does;
 3. treat an optional overflow drive (a USB disk that can be unplugged or asleep) as optional: an absent
    drive is skipped, never an error, and never chosen;
 4. never delete anything unless the caller opted in, and then only incremental-compilation session dirs.
Real drives are never filled. Free space is simulated with an injected probe; the trim tests use TestDrive.
Each decision test has a positive control (the same inputs with ample space must give 'Ok'), so a guard that
always answers 'Ok' or always answers 'Reroute' cannot pass.
#>

BeforeAll {
    $modulePath = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $modulePath 'CargoTools.psd1') -Force
    $script:module = Get-Module CargoTools

    $script:GB = [int64]1GB
    $script:savedEnv = @{}
    foreach ($name in 'CARGO_TARGET_DIR', 'CARGOTOOLS_DISK_GUARD', 'CARGOTOOLS_DISK_GUARD_MIN_FREE_GB',
        'CARGOTOOLS_TARGET_OVERFLOW_DIRS', 'CARGOTOOLS_DISK_GUARD_TRIM', 'LOCALAPPDATA') {
        $script:savedEnv[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
    }

    function script:Invoke-Decision {
        # Runs the pure decision function with a fake free-space table keyed by drive root.
        param([string]$Target, [hashtable]$Free, [string[]]$Overflow = @(), [int]$MinGB = 10)
        & $script:module {
            param($t, $f, $o, $m)
            $probe = { param($p) $root = [System.IO.Path]::GetPathRoot($p).ToUpperInvariant(); if ($f.ContainsKey($root)) { [int64]$f[$root] } else { $null } }.GetNewClosure()
            Resolve-CargoToolsDiskGuard -TargetDir $t -MinFreeBytes ([int64]$m * 1GB) -WarnFreeBytes ([int64]$m * 2GB) `
                -OverflowDirs $o -GetFreeBytes $probe
        } $Target $Free $Overflow $MinGB
    }
}

AfterAll {
    foreach ($name in $script:savedEnv.Keys) {
        [Environment]::SetEnvironmentVariable($name, $script:savedEnv[$name], 'Process')
    }
}

Describe 'Resolve-CargoToolsDiskGuard' {
    It 'answers Ok when the target drive has ample space (positive control)' {
        $d = Invoke-Decision -Target 'T:\RustCache\cargo-target' -Free @{ 'T:\' = 200 * $script:GB }
        $d.Action | Should -Be 'Ok'
        $d.TargetDir | Should -Be 'T:\RustCache\cargo-target'
    }

    It 'warns when free space is between the minimum and the warning level' {
        $d = Invoke-Decision -Target 'T:\RustCache\cargo-target' -Free @{ 'T:\' = 15 * $script:GB }
        $d.Action | Should -Be 'Warn'
        $d.NewTargetDir | Should -BeNullOrEmpty
        $d.Reason | Should -Match '15\.0 GB'
    }

    It 'reroutes to the first overflow dir that has room when the target drive is below the minimum' {
        $d = Invoke-Decision -Target 'T:\RustCache\cargo-target' `
            -Free @{ 'T:\' = 0.1 * $script:GB; 'K:\' = 500 * $script:GB; 'C:\' = 200 * $script:GB } `
            -Overflow @('K:\DevCache\cargotools-overflow\cargo-target', 'C:\Users\x\RustCache\cargo-target')
        $d.Action | Should -Be 'Reroute'
        $d.NewTargetDir | Should -Be 'K:\DevCache\cargotools-overflow\cargo-target'
    }

    It 'skips an overflow drive that is absent and uses the next one' {
        # K: is unplugged: the probe has no answer for it.
        $d = Invoke-Decision -Target 'T:\RustCache\cargo-target' `
            -Free @{ 'T:\' = 0.1 * $script:GB; 'C:\' = 200 * $script:GB } `
            -Overflow @('K:\DevCache\cargotools-overflow\cargo-target', 'C:\Users\x\RustCache\cargo-target')
        $d.Action | Should -Be 'Reroute'
        $d.NewTargetDir | Should -Be 'C:\Users\x\RustCache\cargo-target'
    }

    It 'skips an overflow drive that is itself low on space' {
        $d = Invoke-Decision -Target 'T:\RustCache\cargo-target' `
            -Free @{ 'T:\' = 0.1 * $script:GB; 'K:\' = 12 * $script:GB } `
            -Overflow @('K:\DevCache\cargotools-overflow\cargo-target')
        $d.Action | Should -Be 'Blocked'
    }

    It 'never reroutes onto the drive that is already full' {
        $d = Invoke-Decision -Target 'T:\RustCache\cargo-target' -Free @{ 'T:\' = 0.1 * $script:GB } `
            -Overflow @('T:\RustCache\other')
        $d.Action | Should -Be 'Blocked'
    }

    It 'is Blocked, not an error, when nothing can take the build' {
        $d = Invoke-Decision -Target 'T:\RustCache\cargo-target' -Free @{ 'T:\' = 0.1 * $script:GB }
        $d.Action | Should -Be 'Blocked'
        $d.Reason | Should -Match 'os error 112'
    }

    It 'leaves a target outside the RustCache layout alone (warn only), as the caller chose it' {
        $d = Invoke-Decision -Target 'D:\my-own-target' -Free @{ 'D:\' = 0.1 * $script:GB; 'K:\' = 500 * $script:GB } `
            -Overflow @('K:\DevCache\cargotools-overflow\cargo-target')
        $d.Action | Should -Be 'Blocked'
        $d.NewTargetDir | Should -BeNullOrEmpty
    }

    It 'skips the guard when free space cannot be determined (UNC or unmounted)' {
        $d = Invoke-Decision -Target 'Z:\RustCache\cargo-target' -Free @{}
        $d.Action | Should -Be 'Skip'
    }

    It 'skips the guard when no target dir is set' {
        $d = Invoke-Decision -Target '' -Free @{}
        $d.Action | Should -Be 'Skip'
    }

    It 'honours the minimum: 6 GB is fine with a 4 GB minimum and Blocked with a 10 GB minimum' {
        (Invoke-Decision -Target 'T:\RustCache\t' -Free @{ 'T:\' = 9 * $script:GB } -MinGB 4).Action | Should -Be 'Ok'
        (Invoke-Decision -Target 'T:\RustCache\t' -Free @{ 'T:\' = 9 * $script:GB } -MinGB 10).Action | Should -Be 'Blocked'
    }
}

Describe 'Get-CargoToolsFreeBytes' {
    It 'reports a positive size for a present drive (positive control)' {
        $bytes = & $script:module { param($p) Get-CargoToolsFreeBytes -Path $p } $env:SystemDrive
        $bytes | Should -BeGreaterThan 0
    }

    It 'returns $null for a drive letter nothing is mounted on instead of throwing' {
        $letter = (68..90 | ForEach-Object { [char]$_ } | Where-Object { -not (Test-Path -LiteralPath "${_}:\") } | Select-Object -Last 1)
        $bytes = & $script:module { param($p) Get-CargoToolsFreeBytes -Path $p } "${letter}:\RustCache"
        $bytes | Should -BeNullOrEmpty
    }

    It 'returns $null for a UNC path instead of throwing' {
        $bytes = & $script:module { Get-CargoToolsFreeBytes -Path '\\no-such-host\share\x' }
        $bytes | Should -BeNullOrEmpty
    }
}

Describe 'Invoke-CargoToolsIncrementalTrim' {
    BeforeEach {
        $script:root = Join-Path $TestDrive 'target'
        $script:oldInc = Join-Path $script:root 'debug\incremental\old-session'
        $script:newInc = Join-Path $script:root 'debug\incremental\new-session'
        $script:deps = Join-Path $script:root 'debug\deps'
        foreach ($d in $script:oldInc, $script:newInc, $script:deps) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
        Set-Content -LiteralPath (Join-Path $script:oldInc 'a.bin') -Value 'x'
        Set-Content -LiteralPath (Join-Path $script:newInc 'a.bin') -Value 'x'
        Set-Content -LiteralPath (Join-Path $script:deps 'libold.rlib') -Value 'x'
        (Get-Item -LiteralPath $script:oldInc).LastWriteTime = (Get-Date).AddDays(-10)
        (Get-Item -LiteralPath (Join-Path $script:oldInc 'a.bin')).LastWriteTime = (Get-Date).AddDays(-10)
        (Get-Item -LiteralPath (Join-Path $script:deps 'libold.rlib')).LastWriteTime = (Get-Date).AddDays(-30)
    }

    It 'removes only incremental session dirs older than the limit and leaves deps alone' {
        $r = & $script:module { param($t) Invoke-CargoToolsIncrementalTrim -TargetDir $t -OlderThanDays 2 } $script:root
        Test-Path -LiteralPath $script:oldInc | Should -BeFalse
        Test-Path -LiteralPath $script:newInc | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:deps 'libold.rlib') | Should -BeTrue
        @($r).Count | Should -Be 1
    }

    It 'removes nothing under -WhatIf' {
        & $script:module { param($t) Invoke-CargoToolsIncrementalTrim -TargetDir $t -OlderThanDays 2 -WhatIf } $script:root | Out-Null
        Test-Path -LiteralPath $script:oldInc | Should -BeTrue
    }
}

Describe 'Invoke-CargoToolsDiskGuard (environment wiring)' {
    BeforeEach {
        Remove-Item Env:CARGOTOOLS_DISK_GUARD, Env:CARGOTOOLS_DISK_GUARD_MIN_FREE_GB, Env:CARGOTOOLS_TARGET_OVERFLOW_DIRS, Env:CARGOTOOLS_DISK_GUARD_TRIM -ErrorAction SilentlyContinue
    }

    It 'sets CARGO_TARGET_DIR for this process only when it reroutes' {
        $env:CARGO_TARGET_DIR = 'T:\RustCache\cargo-target'
        $env:CARGOTOOLS_TARGET_OVERFLOW_DIRS = 'K:\DevCache\cargotools-overflow\cargo-target'
        $probe = { param($p) if ($p -like 'T:*') { [int64]0.1GB } elseif ($p -like 'K:*') { [int64]500GB } else { $null } }
        $r = & $script:module { param($p) Invoke-CargoToolsDiskGuard -GetFreeBytes $p -WarningAction SilentlyContinue } $probe
        $r.Action | Should -Be 'Reroute'
        $env:CARGO_TARGET_DIR | Should -Be 'K:\DevCache\cargotools-overflow\cargo-target'
        [Environment]::GetEnvironmentVariable('CARGO_TARGET_DIR', 'User') | Should -Not -Be 'K:\DevCache\cargotools-overflow\cargo-target'
    }

    It 'leaves CARGO_TARGET_DIR unchanged when space is ample (positive control)' {
        $env:CARGO_TARGET_DIR = 'T:\RustCache\cargo-target'
        $env:CARGOTOOLS_TARGET_OVERFLOW_DIRS = 'K:\DevCache\cargotools-overflow\cargo-target'
        $probe = { param($p) [int64]500GB }
        $r = & $script:module { param($p) Invoke-CargoToolsDiskGuard -GetFreeBytes $p } $probe
        $r.Action | Should -Be 'Ok'
        $env:CARGO_TARGET_DIR | Should -Be 'T:\RustCache\cargo-target'
    }

    It 'does nothing when CARGOTOOLS_DISK_GUARD=0' {
        $env:CARGO_TARGET_DIR = 'T:\RustCache\cargo-target'
        $env:CARGOTOOLS_DISK_GUARD = '0'
        $probe = { param($p) [int64]0.1GB }
        $r = & $script:module { param($p) Invoke-CargoToolsDiskGuard -GetFreeBytes $p } $probe
        $r.Action | Should -Be 'Disabled'
        $env:CARGO_TARGET_DIR | Should -Be 'T:\RustCache\cargo-target'
    }
}

Describe 'Initialize-CargoEnv runs the guard' {
    BeforeEach {
        # Initialize-CargoEnv runs for real; machine lookups and every directory creation are replaced, so no
        # drive is touched and no sccache server is contacted. Same pattern as the wrapper-spelling tests.
        $script:SavedForInit = @{}
        Get-ChildItem Env: | ForEach-Object { $script:SavedForInit[$_.Name] = $_.Value }
        $env:CARGOTOOLS_DISABLE_GLOBAL_RUSTFMT_SYNC = '1'
        $env:CARGO_HOME = Join-Path $TestDrive 'cargo'
        $env:RUSTUP_HOME = Join-Path $TestDrive 'rustup'
        $env:SCCACHE_DISABLE = '1'
        Remove-Item Env:CARGOTOOLS_DISK_GUARD, Env:CARGOTOOLS_DISK_GUARD_TRIM -ErrorAction SilentlyContinue
        $env:CARGO_TARGET_DIR = 'T:\RustCache\cargo-target'
        $env:CARGOTOOLS_TARGET_OVERFLOW_DIRS = 'K:\DevCache\cargotools-overflow\cargo-target'
        Mock Ensure-MsvcEnv -ModuleName CargoTools {}
        Mock Ensure-Directory -ModuleName CargoTools {}
        Mock Resolve-CacheRoot -ModuleName CargoTools { $TestDrive }
        Mock Get-MachineConfig -ModuleName CargoTools { @{ CacheRoot = $TestDrive } }
        Mock Resolve-FreeSccachePort -ModuleName CargoTools { param($DesiredPort) $DesiredPort }
    }
    AfterEach {
        foreach ($item in @(Get-ChildItem Env:)) {
            if (-not $script:SavedForInit.ContainsKey($item.Name)) { [Environment]::SetEnvironmentVariable($item.Name, $null) }
        }
        foreach ($item in $script:SavedForInit.GetEnumerator()) { [Environment]::SetEnvironmentVariable($item.Key, $item.Value) }
    }

    It 'points CARGO_TARGET_DIR at the overflow dir before the directory is created when the drive is full' {
        Mock Get-CargoToolsFreeBytes -ModuleName CargoTools { param($Path) if ($Path -like 'T:*') { [int64]0.05GB } else { [int64]500GB } }
        Initialize-CargoEnv -CacheRoot $TestDrive 3>$null
        $env:CARGO_TARGET_DIR | Should -Be 'K:\DevCache\cargotools-overflow\cargo-target'
        Should -Invoke Ensure-Directory -ModuleName CargoTools -ParameterFilter { $Path -eq 'K:\DevCache\cargotools-overflow\cargo-target' }
        Should -Not -Invoke Ensure-Directory -ModuleName CargoTools -ParameterFilter { $Path -eq 'T:\RustCache\cargo-target' }
    }

    It 'keeps CARGO_TARGET_DIR when the drive has room (positive control)' {
        Mock Get-CargoToolsFreeBytes -ModuleName CargoTools { [int64]500GB }
        Initialize-CargoEnv -CacheRoot $TestDrive 3>$null
        $env:CARGO_TARGET_DIR | Should -Be 'T:\RustCache\cargo-target'
    }
}
