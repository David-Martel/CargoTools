#Requires -Modules Pester
<#
.SYNOPSIS
Records which environment variables are already empty before any other test file runs.
.DESCRIPTION
Why this file exists: Tests/ZZ.EnvironmentHygiene.Tests.ps1 fails when a test leaves ANY variable set to an empty string
(the 2026-12-15 leak emptied CARGO_*, CC, CXX and CMAKE_* alike, so a prefix list is not enough). Some hosts legitimately
have empty variables (GIT_ASKPASS on dtm-p1gen9), so the hygiene check needs the names that were empty BEFORE the suite
touched anything. Pester runs files in name order and "AA." sorts first, so this file records them in a process variable
that the ZZ file reads and removes. The value always starts with ';', so it is never itself an empty variable.
#>

BeforeAll {
    $script:BaselineEnvVar = 'CARGOTOOLS_TEST_BASELINE_EMPTY_ENV'
}

Describe 'environment baseline' {
    It 'records the variables that are already empty (positive control: the record is non-empty and readable)' {
        $names = @(Get-ChildItem Env: | Where-Object { $_.Value -eq '' -and $_.Name -ne $script:BaselineEnvVar } | ForEach-Object Name)
        [Environment]::SetEnvironmentVariable($script:BaselineEnvVar, ';' + ($names -join ';') + ';', 'Process')
        $stored = [Environment]::GetEnvironmentVariable($script:BaselineEnvVar, 'Process')
        $stored | Should -Not -BeNullOrEmpty
        $stored | Should -Match '^;'
        foreach ($n in $names) { $stored | Should -Match ([regex]::Escape(";$n;")) }
    }
}
