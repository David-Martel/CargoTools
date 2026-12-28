#Requires -Modules Pester
BeforeAll {
    $script:RepoRoot = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:RepoRoot 'CargoTools.psd1') -Force
}

Describe 'Profiling tool catalog and Invoke-CargoBench' -Tag 'Unit' {
    # Protects: the Profiling profile contains the expected Rust profiling/benchmark binaries without Deep extras.
    # Detects: dropped profiling tools or accidental expansion to unrelated CLI tools.
    # Needs: none. Breadcrumb: Private/ToolCatalog.ps1.
    It 'returns the curated Profiling stack including cargo-llvm-lines and samply' {
        $prof = @(Get-CargoAccelerationToolCatalog -Profile Profiling)
        $names = @($prof | ForEach-Object { $_.Name })
        foreach ($req in 'cargo-binstall', 'cargo-nextest', 'sccache', 'hyperfine', 'samply', 'cargo-llvm-lines', 'cargo-bloat', 'cargo-llvm-cov', 'flamegraph', 'cargo-show-asm') {
            $names | Should -Contain $req
        }
        $names | Should -Not -Contain 'zoxide'
        $names | Should -Not -Contain 'zig'
    }

    # Protects: Invoke-CargoBench -DryRun resolves winrust-bench when present and falls back to cargo bench otherwise.
    # Detects: broken argument forwarding or ignoring an explicit -HarnessExe override.
    # Needs: TestDrive temp dirs. Breadcrumb: Public/Invoke-CargoBench.ps1.
    It 'resolves winrust-bench harness and cargo bench fallback in DryRun mode' {
        $winrustDir = Join-Path $TestDrive 'fake-winrust'
        $benchDir = Join-Path $winrustDir 'tools\winrust-bench'
        New-Item -ItemType Directory -Path $benchDir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $benchDir 'Cargo.toml') -Value '[package]'

        $plan = Invoke-CargoBench -RepoRoot $winrustDir -Case 'self-probe' -Iterations 3 -Warmup 1 -Profile 'hyperfine' -Template 'compact-llm' -RedactPaths -DryRun
        $plan.Mode | Should -Be 'winrust-bench-cargo'
        $plan.Command | Should -Be 'cargo'
        ($plan.Args -join ' ') | Should -Match 'winrust-bench'
        ($plan.Args -join ' ') | Should -Match '--case self-probe'
        ($plan.Args -join ' ') | Should -Match '--profile hyperfine'
        ($plan.Args -join ' ') | Should -Match '--template compact-llm'
        ($plan.Args -join ' ') | Should -Match '--redact-paths'

        $exePlan = Invoke-CargoBench -RepoRoot $winrustDir -HarnessExe 'C:\bin\winrust-bench.exe' -Doctor -Format 'json' -DryRun
        $exePlan.Mode | Should -Be 'winrust-bench-exe'
        $exePlan.Command | Should -Be 'C:\bin\winrust-bench.exe'
        ($exePlan.Args -join ' ') | Should -Be 'doctor --format json'

        $plainDir = Join-Path $TestDrive 'plain-rust'
        New-Item -ItemType Directory -Path $plainDir -Force | Out-Null
        $fbPlan = Invoke-CargoBench -RepoRoot $plainDir -DryRun
        $fbPlan.Mode | Should -Be 'cargo-bench-fallback'
        ($fbPlan.Args -join ' ') | Should -Be 'bench --locked'
    }

    # Protects comparison mode from silently launching a benchmark on malformed input.
    # A dry run with an explicit harness exercises Public/Invoke-CargoBench.ps1 without a binary.
    It 'requires exactly two nonempty comparison paths and preserves their order' {
        $options = @{ RepoRoot = $TestDrive; HarnessExe = 'winrust-bench.exe'; DryRun = $true }
        $plan = Invoke-CargoBench @options -Compare 'old result.json', 'new result.json'
        $plan.Args | Should -Be @('compare', 'old result.json', 'new result.json')
        $bindingError = [System.Management.Automation.ParameterBindingException]
        { Invoke-CargoBench @options -Compare @() } | Should -Throw -ExceptionType $bindingError
        { Invoke-CargoBench @options -Compare 'a' } | Should -Throw -ExceptionType $bindingError
        { Invoke-CargoBench @options -Compare 'a', 'b', 'c' } | Should -Throw -ExceptionType $bindingError
        { Invoke-CargoBench @options -Compare 'a', '' } | Should -Throw -ExceptionType $bindingError
    }

    # Protects: Invoke-CargoBench propagates non-zero native exit codes through WriteError.
    # Detects: silent benchmark failures when the harness or cargo bench exits non-zero.
    # Needs: pwsh. Breadcrumb: Public/Invoke-CargoBench.ps1.
    It 'propagates non-zero harness exit codes via WriteError' {
        $repo = Join-Path $TestDrive 'fail-repo'
        New-Item -ItemType Directory -Path $repo -Force | Out-Null
        $failCmd = Join-Path $TestDrive 'fail-bench.cmd'
        Set-Content -LiteralPath $failCmd -Value "@echo off`r`nexit /b 3"
        { Invoke-CargoBench -RepoRoot $repo -HarnessExe $failCmd -ErrorAction Stop } | Should -Throw '*exit code 3*'
    }

    # Protects: Invoke-CargoBench resolves relative -RepoRoot against PowerShell's current location, not process cwd.
    # Detects: calling [System.IO.Path]::GetFullPath directly and targeting the wrong checkout after Set-Location.
    # Needs: TestDrive temp dirs. Breadcrumb: Public/Invoke-CargoBench.ps1.
    It 'resolves relative -RepoRoot against PowerShell current location' {
        $other = Join-Path $TestDrive 'rel-location-winrust'
        $benchDir = Join-Path $other 'tools\winrust-bench'
        New-Item -ItemType Directory -Path $benchDir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $benchDir 'Cargo.toml') -Value '[package]'

        Push-Location -LiteralPath $other
        try {
            $plan = Invoke-CargoBench -RepoRoot '.' -DryRun
        } finally {
            Pop-Location
        }
        $plan.Mode | Should -Be 'winrust-bench-cargo'
        $plan.RepoRoot | Should -Be ([System.IO.Path]::GetFullPath($other).TrimEnd('\', '/'))
    }

    # Protects: Invoke-CargoBench stops before running or popping the location stack when -RepoRoot does not exist.
    # Detects: non-terminating Push-Location running cargo bench in the caller directory and popping an unrelated entry.
    # Needs: TestDrive temp dirs. Breadcrumb: Public/Invoke-CargoBench.ps1.
    It 'throws and preserves location stack when -RepoRoot is missing under Continue preference' {
        $missing = Join-Path $TestDrive 'does-not-exist-winrust'
        $marker = Join-Path $TestDrive 'should-not-run.txt'
        $fakeExe = Join-Path $TestDrive 'touch-marker.cmd'
        Set-Content -LiteralPath $fakeExe -Value "@echo off`r`necho ran > `"$marker`""
        $sentinelDir = Join-Path $TestDrive 'sentinel-dir'
        New-Item -ItemType Directory -Path $sentinelDir -Force | Out-Null
        Push-Location -LiteralPath $sentinelDir
        $stackBefore = (Get-Location -Stack).Count
        $oldPref = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            { Invoke-CargoBench -RepoRoot $missing -HarnessExe $fakeExe } | Should -Throw
        } finally {
            $ErrorActionPreference = $oldPref
            $stackAfter = (Get-Location -Stack).Count
            $locAfter = (Get-Location).Path
            Pop-Location
        }
        $stackAfter | Should -Be $stackBefore
        $locAfter | Should -Be ([System.IO.Path]::GetFullPath($sentinelDir).TrimEnd('\', '/'))
        Test-Path -LiteralPath $marker | Should -BeFalse
    }

    # Protects: Invoke-CargoBench does not let a global winrust-bench hijack unrelated repos or silently drop harness-only flags.
    # Detects: calling winrust-bench from PATH without a repo manifest, or passing -Doctor/-Compare/-Profile to cargo bench.
    # Needs: TestDrive temp dirs. Breadcrumb: Public/Invoke-CargoBench.ps1.
    It 'does not hijack unrelated repos with PATH winrust-bench and rejects harness-only switches' {
        $plain = Join-Path $TestDrive 'unrelated-rust'
        New-Item -ItemType Directory -Path $plain -Force | Out-Null
        $fakeBin = Join-Path $TestDrive 'fake-path'
        New-Item -ItemType Directory -Path $fakeBin -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $fakeBin 'winrust-bench.exe') -Value 'stub'
        $oldPath = $env:PATH
        try {
            $env:PATH = "$fakeBin;$oldPath"
            $plan = Invoke-CargoBench -RepoRoot $plain -DryRun
            $plan.Mode | Should -Be 'cargo-bench-fallback'
            { Invoke-CargoBench -RepoRoot $plain -Doctor -DryRun } | Should -Throw '*harness-only*'
            { Invoke-CargoBench -RepoRoot $plain -Profile 'hyperfine' -DryRun } | Should -Throw '*harness-only*'
            { Invoke-CargoBench -RepoRoot $plain -Compare @('a.json', 'b.json') -DryRun } | Should -Throw '*harness-only*'
        } finally {
            $env:PATH = $oldPath
        }
    }

    # Protects: Deploy-CargoToolsFleet preserves RepoPath when it equals LOCALAPPDATA module dir, rejects OneDrive roots, guards ReparsePoint, and splats -NoFetch.
    # Detects: moving canonical checkout into backup, removing OneDrive ReparsePoint dirs, or positional-splat failure for -NoFetch.
    # Needs: TestDrive temp dirs. Breadcrumb: tools/Deploy-CargoToolsFleet.ps1.
    It 'preserves canonical RepoPath, rejects OneDrive roots, guards ReparsePoint, and checks rustup components' {
        $deploy = Join-Path $script:RepoRoot 'tools\Deploy-CargoToolsFleet.ps1'
        $text = Get-Content -LiteralPath $deploy -Raw
        $text | Should -Match 'GetUnresolvedProviderPathFromPSPath\(\$RepoPath\)'
        $text | Should -Match '\[string\]::Equals\(\$localLinkFull,\s*\$repoFull'
        $text | Should -Match 'FileAttributes\]::ReparsePoint'
        $text | Should -Match 'Refusing to use OneDrive-synced path'
        $text | Should -Match '\$checkParams\[''NoFetch''\]\s*=\s*\$true'
        $text | Should -Match '@checkParams'

        $installer = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'Public\Install-CargoAccelerationToolset.ps1') -Raw
        $installer | Should -Match 'component list --installed'
        $installer | Should -Match 'Test-CargoRustupComponentInstalled'

        $depCheck = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'Public\Test-CargoMachineDependencies.ps1') -Raw
        $depCheck | Should -Match 'component list --installed'
        $depCheck | Should -Match "Test-CargoRustupComponentInstalled"
    }

    # Protects: Deploy-CargoToolsFleet parses existing Junction Target values without hitting the 2-arg GetFullPath overload.
    # Detects: PowerShell parsing `-replace '^\\\\\?\\', ''` inside GetFullPath(...) as GetFullPath(path, basePath).
    # Needs: TestDrive temp dirs. Breadcrumb: tools/Deploy-CargoToolsFleet.ps1.
    It 'normalizes an existing Junction target without invoking GetFullPath(path, basePath)' {
        $realDir = Join-Path $TestDrive 'real-ct'
        $juncDir = Join-Path $TestDrive 'junc-ct'
        New-Item -ItemType Directory -Path $realDir -Force | Out-Null
        New-Item -ItemType Junction -Path $juncDir -Target $realDir | Out-Null
        $item = Get-Item -LiteralPath $juncDir -Force
        $rawTarget = (@($item.Target)[0]) -replace '^\\\\\?\\', ''
        $norm = [System.IO.Path]::GetFullPath($rawTarget).TrimEnd('\', '/')
        $norm | Should -Be ([System.IO.Path]::GetFullPath($realDir).TrimEnd('\', '/'))
        $deployText = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'tools\Deploy-CargoToolsFleet.ps1') -Raw
        $deployText | Should -Match '\$rawTarget\s*='
        $deployText | Should -Match '\[System\.IO\.Path\]::GetFullPath\(\$rawTarget\)'
    }

    # Protects: Test-CargoRustupComponentInstalled normalizes -preview aliases for rustup component output.
    # Detects: missing llvm-tools-x86_64-pc-windows-msvc when catalog specifies llvm-tools-preview.
    # Needs: none. Breadcrumb: Private/ToolCatalog.ps1.
    It 'matches rustup component names with and without -preview suffix' {
        InModuleScope CargoTools {
            Test-CargoRustupComponentInstalled -PackageName 'llvm-tools-preview' -InstalledComponents @('llvm-tools-x86_64-pc-windows-msvc') | Should -BeTrue
            Test-CargoRustupComponentInstalled -PackageName 'llvm-tools-preview' -InstalledComponents @('llvm-tools-preview-x86_64-pc-windows-msvc') | Should -BeTrue
            Test-CargoRustupComponentInstalled -PackageName 'llvm-tools-preview' -InstalledComponents @('llvm-tools-aarch64-pc-windows-msvc') | Should -BeTrue
            Test-CargoRustupComponentInstalled -PackageName 'llvm-tools-preview' -InstalledComponents @('clippy-x86_64-pc-windows-msvc') | Should -BeFalse
            Test-CargoRustupComponentInstalled -PackageName 'llvm-tools-preview' -InstalledComponents @('llvm-tools-extra-x86_64-pc-windows-msvc') | Should -BeFalse
        }
    }
}
