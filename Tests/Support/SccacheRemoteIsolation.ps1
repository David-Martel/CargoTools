# Test isolation for the optional remote sccache level (Private/SccacheRemote.ps1).
#
# Why: Initialize-CargoEnv reads the host's remote-cache config and writes the generated sccache config,
# server stamp and probe verdict under %LOCALAPPDATA%\CargoTools. On a host that has been rolled out, a test
# that runs Initialize-CargoEnv for real would probe the fleet store, rewrite the live generated config with
# test paths (for example a TestDrive SCCACHE_DIR), and leak SCCACHE_CONF and SCCACHE_BASEDIRS into later
# tests. Every test file that can reach the real Initialize-CargoEnv dot-sources this file and calls
# Enter-SccacheRemoteTestIsolation in BeforeAll and Exit-SccacheRemoteTestIsolation in AfterAll.
# Tests/SccacheRemote.Tests.ps1 proves the redirect holds (its "isolation" context).

$script:SccacheRemoteIsolationNames = @(
    'CARGOTOOLS_SCCACHE_REMOTE_CONFIG', 'CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR', 'CARGOTOOLS_SCCACHE_REMOTE_RESTART',
    'SCCACHE_CONF', 'SCCACHE_BASEDIRS', 'SCCACHE_BASEDIRS_VERBATIM_ENV_DEPS', 'SCCACHE_IGNORE_SERVER_IO_ERROR'
)

function Enter-SccacheRemoteTestIsolation {
    param([string]$Root = (Join-Path ([System.IO.Path]::GetTempPath()) ('cargotools-scremote-' + [guid]::NewGuid().ToString('N'))))
    $script:SccacheRemoteIsolationSaved = @{}
    foreach ($name in $script:SccacheRemoteIsolationNames) {
        $script:SccacheRemoteIsolationSaved[$name] = [Environment]::GetEnvironmentVariable($name)
    }
    $script:SccacheRemoteIsolationRoot = $Root
    New-Item -ItemType Directory -Path (Join-Path $Root 'state') -Force | Out-Null
    # No config file at this path: the remote level is off unless a test writes one here.
    $env:CARGOTOOLS_SCCACHE_REMOTE_CONFIG = Join-Path $Root 'sccache-remote.json'
    $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR = Join-Path $Root 'state'
    foreach ($name in 'SCCACHE_CONF', 'SCCACHE_BASEDIRS', 'SCCACHE_BASEDIRS_VERBATIM_ENV_DEPS', 'CARGOTOOLS_SCCACHE_REMOTE_RESTART') {
        [Environment]::SetEnvironmentVariable($name, $null)
    }
    $module = Get-Module CargoTools
    if ($module) { & $module { $script:SccacheRemoteState = $null; $script:SccacheRemoteBasedirs = $null } }
}

function Exit-SccacheRemoteTestIsolation {
    if (-not (Get-Variable -Name SccacheRemoteIsolationSaved -Scope Script -ErrorAction SilentlyContinue)) { return }
    foreach ($entry in $script:SccacheRemoteIsolationSaved.GetEnumerator()) {
        [Environment]::SetEnvironmentVariable($entry.Key, $entry.Value)
    }
    $module = Get-Module CargoTools
    if ($module) { & $module { $script:SccacheRemoteState = $null; $script:SccacheRemoteBasedirs = $null } }
    if ($script:SccacheRemoteIsolationRoot -and (Test-Path -LiteralPath $script:SccacheRemoteIsolationRoot)) {
        Remove-Item -LiteralPath $script:SccacheRemoteIsolationRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
