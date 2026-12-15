#Requires -Modules Pester
<#
.SYNOPSIS
Suite-wide guard: no test file may leave the process environment dirty for the files after it.
.DESCRIPTION
Why this file exists: on PowerShell 7.6, [Environment]::SetEnvironmentVariable(name, $null) leaves the variable set
to an empty string instead of deleting it. On 2026-12-15 a new test file did that to 26 variables (CARGO_BUILD_JOBS
among them), and Invoke-CargoWrapper.ExitStatus.Tests.ps1, which runs later in the same process, failed in CI. The
bug had been latent in five older files, and SccacheCacheKey.Tests.ps1 also restored CARGOTOOLS_SCCACHE_REMOTE_*
values that its isolation had just removed. Nothing noticed, because each file passed when run alone.

Two checks, both of which can fail:
 1. Static: no test file calls [Environment]::SetEnvironmentVariable with a $null value or a bare restore of a
    possibly-null saved value pattern. Use Set-TestEnvVariable (Tests/Support/TestEnvironment.ps1). A positive control
    feeds the scanner a line with the bad pattern and requires it to be flagged, so the scan cannot pass vacuously.
 2. Runtime: when this file runs, every test file that sorts before it has run in the same process (Pester runs files
    in name order, and the "ZZ." prefix sorts this one last). No variable of any name may be
    set to an empty string unless it was already empty when Tests/AA.EnvironmentBaseline.Tests.ps1 ran first (GIT_ASKPASS is on some hosts), and none may point into a test isolation directory (cargotools-scremote-*). Run on its
    own, this check passes trivially; it only has force in a full run, which is how CI invokes the suite.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot 'Support/TestEnvironment.ps1')
    $script:TestsRoot = $PSScriptRoot

    # A raw SetEnvironmentVariable whose value argument is a $null literal. Restores of a variable that may hold $null
    # are caught by the runtime check below, because the static pattern cannot know what a variable holds.
    $script:BadNullPattern = '\[Environment\]::SetEnvironmentVariable\([^)]*,\s*\$null\b'

    # Names of variables that are empty now and were not empty in the baseline AA.EnvironmentBaseline.Tests.ps1 recorded.
    function script:Find-NewEmptyEnvNames {
        param([string[]]$CurrentEmpty, [string]$Baseline)
        foreach ($n in $CurrentEmpty) { if (-not $Baseline.Contains(";$n;")) { $n } }
    }

    function script:Find-NullEnvCalls {
        param([string[]]$Lines)
        for ($i = 0; $i -lt $Lines.Count; $i++) {
            if ($Lines[$i] -match $script:BadNullPattern -and $Lines[$i] -notmatch '^\s*#') { $i + 1 }
        }
    }
}

Describe 'test environment hygiene (suite-wide)' {
    It 'the static scan flags the bad pattern (positive control)' {
        $bad = @('[Environment]::SetEnvironmentVariable($name, $null)', "[Environment]::SetEnvironmentVariable('X', `$null, 'Process')")
        @(Find-NullEnvCalls -Lines $bad).Count | Should -Be 2
        @(Find-NullEnvCalls -Lines @('[Environment]::SetEnvironmentVariable($n, [NullString]::Value)', 'Set-TestEnvVariable -Name $n -Value $null')).Count | Should -Be 0
    }

    It 'no test file sets an environment variable to $null with the raw .NET call' {
        $offenders = foreach ($file in Get-ChildItem -LiteralPath $script:TestsRoot -Filter '*.Tests.ps1' -File | Where-Object { $_.Name -ne 'ZZ.EnvironmentHygiene.Tests.ps1' }) {
            $hits = @(Find-NullEnvCalls -Lines (Get-Content -LiteralPath $file.FullName))
            foreach ($line in $hits) { "$($file.Name):$line" }
        }
        # This file is skipped: its positive control contains the bad pattern on purpose.
        @($offenders) | Should -BeNullOrEmpty -Because 'use Set-TestEnvVariable (Tests/Support/TestEnvironment.ps1): $null leaves "" on PowerShell 7.6'
    }

    It 'the empty-variable check flags a new empty variable of any name and ignores one that was already empty (positive control)' {
        Find-NewEmptyEnvNames -CurrentEmpty @('CC', 'CMAKE_GENERATOR', 'GIT_ASKPASS') -Baseline ';GIT_ASKPASS;' | Should -Be @('CC', 'CMAKE_GENERATOR')
        @(Find-NewEmptyEnvNames -CurrentEmpty @('GIT_ASKPASS') -Baseline ';GIT_ASKPASS;').Count | Should -Be 0
        @(Find-NewEmptyEnvNames -CurrentEmpty @() -Baseline ';;').Count | Should -Be 0
    }

    It 'no variable, of any name, was left set to an empty string by an earlier test file' {
        $baselineVar = 'CARGOTOOLS_TEST_BASELINE_EMPTY_ENV'
        $baseline = [Environment]::GetEnvironmentVariable($baselineVar, 'Process')
        $current = @(Get-ChildItem Env: | Where-Object { $_.Value -eq '' } | ForEach-Object Name)
        # Run on its own (no AA baseline) nothing has run before this file, so what is empty now is the baseline.
        if (-not $baseline) { $baseline = ';' + ($current -join ';') + ';' }
        $new = @(Find-NewEmptyEnvNames -CurrentEmpty $current -Baseline $baseline)
        # Remove the record so the suite leaves the environment as it found it.
        Set-TestEnvVariable -Name $baselineVar -Value $null
        $new | Should -BeNullOrEmpty -Because 'an earlier test file unset a variable with $null; see Tests/Support/TestEnvironment.ps1'
    }
    It 'no variable still points into a test isolation directory' {
        $leaked = @(Get-ChildItem Env: | Where-Object { $_.Value -match 'cargotools-scremote-' } | ForEach-Object Name)
        $leaked | Should -BeNullOrEmpty -Because 'an earlier test file did not restore what Enter-SccacheRemoteTestIsolation changed'
    }

    It 'the runtime check can fail (positive control)' {
        # Leaves nothing behind: the variable is removed in finally.
        $name = 'CARGOTOOLS_HYGIENE_CONTROL'
        try {
            [Environment]::SetEnvironmentVariable($name, 'C:\x\cargotools-scremote-abc\state', 'Process')
            @(Get-ChildItem Env: | Where-Object { $_.Value -match 'cargotools-scremote-' }).Count | Should -BeGreaterThan 0
        } finally {
            Set-TestEnvVariable -Name $name -Value $null
        }
        Test-Path "Env:$name" | Should -BeFalse
    }
}
