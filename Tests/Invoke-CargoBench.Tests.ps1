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
}
