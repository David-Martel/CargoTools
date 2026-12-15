# Environment helpers for tests.
#
# Why: on PowerShell 7.6, [Environment]::SetEnvironmentVariable(name, $null) does not delete the variable. PowerShell
# converts $null to '' for the .NET string parameter, and the variable is left set to an empty string (measured
# 2026-12-11 and again 2026-12-15 in CI on windows-latest). A test that "unsets" or "restores" a variable that way leaks
# CARGO_BUILD_JOBS="" and similar into every later test file, and Invoke-CargoWrapper.ExitStatus.Tests.ps1 then failed.
# Windows PowerShell 5.1 and pwsh 7.4 delete the variable, so the bug only shows on 7.5 and later.
#
# Use Set-TestEnvVariable for every set, unset and restore of a process variable in a test. Restoring a saved value
# that may be $null is the case that bites: Set-TestEnvVariable -Name X -Value $saved.
# Tests/ZZ.EnvironmentHygiene.Tests.ps1 fails the suite if a test file goes back to the raw call with a $null value
# or leaves an empty variable behind.

function Set-TestEnvVariable {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [AllowNull()][AllowEmptyString()][string]$Value
    )
    # An empty string is treated as "unset": an empty SCCACHE_* or CARGO_* variable is still set for the tool reading it.
    if ([string]::IsNullOrEmpty($Value)) {
        [Environment]::SetEnvironmentVariable($Name, [NullString]::Value, 'Process')
    } else {
        [Environment]::SetEnvironmentVariable($Name, $Value, 'Process')
    }
}
