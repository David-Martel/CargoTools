#Requires -Version 7.0
<#
.SYNOPSIS
Measures what wrapper builds get from the compiler cache: in a second folder, and on a second host.

.DESCRIPTION
sccache finds an earlier compile only when the compiler, its flags, the CARGO_* environment and the paths give the same
key. Whether two folders or two hosts share is therefore a question for a measurement, not for a reading of their
settings. This script builds one small generated crate with a few dependencies through Invoke-CargoWrapper:

  first-folder    new folder, new build output. Hits can come only from the store, because the disk cache starts empty.
  second-folder   another new folder and build output on the same host.
  same-output     one folder and one build output for all runs of this -Name: shows how much cargo compiles again after
                  a change of the module or of a setting.

For each build it reports the exit code, the hits of the disk level and of the store, the misses, how many crates cargo
compiled or found fresh, the linker that rustc was given, and the processor seconds. Those are the user and kernel time of
everything that the build started, the compilers under the sccache server included, so they say what a hit saves also on a
busy host. On Windows only; elsewhere the column is empty.

It leaves the host as it was. The module is loaded by its path. The sccache server, its port, its disk cache and its
settings belong to the run, and the server is stopped at the end. Entries in the store carry the prefix
<keyPrefix>/measure-<Name>-<Label>, and the store drops them with its other old entries. The login file that the host
config may name is read by the module as in every build; the settings generated from it are deleted at the end.

To compare two versions of the module: two runs with one -Name and another -Module and -Label.
To compare two hosts: run it on the first host, copy <Root>\<Name>.lock to the second one, and run it there with the
same -Name and -Label and with -LockFile. Hits of the store in first-folder are then compiles of the first host.
The seconds on the clock are printed too, but prove little on a busy host.

.PARAMETER Module
Folder of the CargoTools checkout to measure. Default: the checkout that holds this script.

.PARAMETER Name
One word for one comparison.

.PARAMETER Label
What is special about this run, for example before or after. Runs share entries in the store only with the same label.

.PARAMETER LockFile
Cargo.lock of the first host, so that both compile the same versions.

.PARAMETER ClearVariable
Environment variables to hide from the builds, as if the host did not have them.

.PARAMETER Offline
Do not let cargo download anything.

.PARAMETER Root
Folder for the runs. Only the generated cache settings, and the folder of a run that was refused before its first build,
are deleted below it.

.PARAMETER Port
Port of the run's own sccache server. The script refuses when a cargo config of the host forces another one.

.EXAMPLE
./tools/Measure-SharedCache.ps1 -Name try1 -Label before -Module $installed; ./tools/Measure-SharedCache.ps1 -Name try1 -Label after

.NOTES
Exit codes: 0 measured, 1 a build failed, 2 refused or no valid measurement. The result is also in
<Root>\<Name>-<Label>\result.json. Tests: Tests/MeasureSharedCache.Tests.ps1. Guide: docs/remote-sccache.md.
#>
[CmdletBinding()]
param(
    [string]$Module = (Split-Path -Parent $PSScriptRoot),
    [Parameter(Mandatory)][ValidatePattern('^[a-z0-9]{3,20}$')][string]$Name,
    [ValidatePattern('^[a-z0-9]{1,20}$')][string]$Label = 'run',
    [string]$LockFile,
    [string[]]$ClearVariable = @(),
    [switch]$Offline,
    [string]$Root = (Join-Path ([IO.Path]::GetTempPath()) 'cargotools-measure'),
    [ValidateRange(1024, 65535)][int]$Port = 4899
)
$ErrorActionPreference = 'Stop'

function New-MeasuredCrate([string]$Folder) {
    # The wrapper takes the nearest folder with a .git entry for the checkout root.
    $null = New-Item -ItemType Directory -Force (Join-Path $Folder 'src'), (Join-Path $Folder '.git')
    $crates = 'itoa = "1"', 'memchr = "2"', 'ryu = "1"', 'fnv = "1"', 'cfg-if = "1"', 'bitflags = "2"'
    $manifest = @('[package]', 'name = "cache_measure"', 'version = "0.1.0"', 'edition = "2021"', '[dependencies]') + $crates
    [IO.File]::WriteAllText((Join-Path $Folder 'Cargo.toml'), ($manifest -join "`n") + "`n")
    [IO.File]::WriteAllText((Join-Path $Folder 'src/main.rs'), "fn main() {`n    println!(`"$Name {}`", itoa::Buffer::new().format(1));`n}`n")
}

function Get-ForcedServerPort([string]$Folder) {
    # cargo gives rustc, and so the sccache client, a forced [env] entry whatever this script sets. It reads its config in
    # CARGO_HOME, which the module can choose or replace, in the folder of the build and in every folder above that.
    . (Join-Path $PSScriptRoot '../Private/ConfigFiles.ps1')
    . (Join-Path $PSScriptRoot '../Private/SccachePort.ps1')
    # With sccache on, the module would ask the server on a forced port for its state.
    $command = "`$env:SCCACHE_DISABLE = '1'; Import-Module '$($manifest.Replace("'", "''"))' -Force; Initialize-CargoEnv *> `$null; `"cargo home: `$env:CARGO_HOME`""
    $answer = @(& pwsh -NoLogo -NoProfile -Command $command 2>&1) -match '^cargo home: .'
    if (-not $answer) { throw "the module in $Module did not say which CARGO_HOME it uses" }
    $places = @("$($answer[-1])".Substring(12)) + @(for ($above = $Folder; $above; $above = [IO.Path]::GetDirectoryName($above)) { Join-Path $above '.cargo' })
    foreach ($place in $places) {
        $forced = Get-CargoConfigForcedSccachePort -CargoHome $place
        if ($forced -and $forced.Port -ne "$Port") { return $forced }
    }
}

function Start-ProcessorCount {
    # A job object adds up the time of all its processes, ended ones included. This session joins it, so everything that it
    # starts from here on belongs to it: rustc is a child of the sccache server, not of cargo.
    if (-not $IsWindows) { return }
    if (-not ('CargoTools.MeasureJob' -as [type])) {
        Add-Type -TypeDefinition @'
using System; using System.ComponentModel; using System.Runtime.InteropServices;
namespace CargoTools { public static class MeasureJob {
  [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr CreateJobObjectW(IntPtr security, string name);
  [DllImport("kernel32.dll", SetLastError = true)] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
  [DllImport("kernel32.dll", SetLastError = true)] static extern bool QueryInformationJobObject(IntPtr job, int what, long[] into, int size, IntPtr returned);
  [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
  static IntPtr job;
  public static void Join() {
    if (job != IntPtr.Zero) return;
    IntPtr made = CreateJobObjectW(IntPtr.Zero, null);
    if (made == IntPtr.Zero || !AssignProcessToJobObject(made, GetCurrentProcess())) throw new Win32Exception();
    job = made; }
  public static double Seconds() {
    // JOBOBJECT_BASIC_ACCOUNTING_INFORMATION: user and kernel time of all processes in 100 ns come first, 48 bytes in all.
    long[] accounting = new long[6];
    if (!QueryInformationJobObject(job, 1, accounting, 48, IntPtr.Zero)) throw new Win32Exception();
    return (accounting[0] + accounting[1]) / 1e7; } } }
'@
    }
    [CargoTools.MeasureJob]::Join()
}

function Get-ProcessorSeconds { if ($IsWindows) { [CargoTools.MeasureJob]::Seconds() } }

function Get-CacheCount {
    $report = & sccache --show-stats --stats-format json | ConvertFrom-Json
    $sum = { param($Counter) [int]($Counter.counts.PSObject.Properties.Value | Measure-Object -Sum).Sum }
    $levels = @($report.stats.multi_level | Where-Object { $_ })
    $hits = & $sum $report.stats.cache_hits
    $store = [int]($levels | Select-Object -Skip 1 | Measure-Object -Property hits -Sum).Sum
    @{ Disk = $hits - $store; Store = $store; Misses = & $sum $report.stats.cache_misses; Levels = [math]::Max(1, $levels.Count) }
}

function Invoke-MeasuredBuild([string]$Build, [string]$Folder, [string]$Output) {
    $env:CARGO_TARGET_DIR = $Output
    $log = Join-Path $run "$Build.log"
    # The manifest itself: Import-Module with a folder of another name fails, and PowerShell then loads the installed
    # module for Invoke-CargoWrapper without a word.
    $command = "`$ErrorActionPreference = 'Stop'; Import-Module '$($manifest.Replace("'", "''"))' -Force; " +
        "'measured module: ' + (Get-Command Invoke-CargoWrapper).Module.ModuleBase; `$ErrorActionPreference = 'Continue'; " +
        "Invoke-CargoWrapper $wrapperArguments; exit `$LASTEXITCODE"
    $processor = Get-ProcessorSeconds
    $clock = [Diagnostics.Stopwatch]::StartNew()
    Push-Location -LiteralPath $Folder
    try { & pwsh -NoLogo -NoProfile -Command $command *> $log; $exit = $LASTEXITCODE } finally { Pop-Location }
    $seconds = [math]::Round($clock.Elapsed.TotalSeconds, 1)
    $processor = if ($null -ne $processor) { [math]::Round((Get-ProcessorSeconds) - $processor, 1) }
    $text = [IO.File]::ReadAllText($log)
    if (-not $text.Contains("measured module: $(Split-Path -Parent $manifest)")) { throw "$Build did not run the module in $Module, see $log" }
    $now = Get-CacheCount
    if ($store -and $now.Levels -lt 2) { throw "the host config names a store, but the server runs without it, see $log" }
    if (@('Disk', 'Store', 'Misses').Where({ $now[$_] -lt $script:counted[$_] })) { throw "the cache server restarted during $Build, so its counts are lost" }
    # cargo quotes a path with a space for the shell it was started from: "..." or '...'.
    $linkers = [regex]::Matches($text, '-C (?:(["''])linker=(.+?)\1|linker=(\S+))') | ForEach-Object { $_.Groups[2].Value + $_.Groups[3].Value } | Sort-Object -Unique
    [pscustomobject][ordered]@{
        build = $Build; exit = $exit; seconds = $seconds; processor_seconds = $processor
        store_hits = $now.Store - $script:counted.Store; disk_hits = $now.Disk - $script:counted.Disk; misses = $now.Misses - $script:counted.Misses
        compiled = [regex]::Matches($text, '(?m)^\s*Running `').Count; fresh = [regex]::Matches($text, '(?m)^\s*Fresh ').Count
        linker = $linkers -join ' | '
    }
    $script:counted = $now
}

$saved = @{}; Get-ChildItem Env: | ForEach-Object { $saved[$_.Name] = $_.Value }
$process = Get-Process -Id $PID; $priority = $process.PriorityClass
$state = $null; $serverUsed = $false; $exitCode = 2
try {
    # The builds run in other folders, where a relative path would mean another place.
    $Root = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($Root)
    $manifest = (Resolve-Path -LiteralPath (Join-Path $Module 'CargoTools.psd1')).ProviderPath
    if (-not (Get-Command sccache -ErrorAction SilentlyContinue)) { throw 'sccache is not on PATH' }
    if (Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue) { throw "port $Port is in use, choose another -Port" }
    $run = Join-Path $Root "$Name-$Label"
    if (Test-Path -LiteralPath $run) { throw "$run exists: a second run would find its own entries, take another -Name" }
    $state = Join-Path $run 'state'
    $null = New-Item -ItemType Directory -Force (Join-Path $run 'disk'), $state

    # The host's own store settings under another prefix.
    $hostConfig = if ($env:CARGOTOOLS_SCCACHE_REMOTE_CONFIG) { $env:CARGOTOOLS_SCCACHE_REMOTE_CONFIG }
    else { Join-Path ([Environment]::GetFolderPath('UserProfile')) '.config/cargotools/sccache-remote.json' }
    $store = $false
    $ownConfig = Join-Path $state 'sccache-remote.json'
    if (Test-Path -LiteralPath $hostConfig) {
        $settings = Get-Content -LiteralPath $hostConfig -Raw | ConvertFrom-Json -AsHashtable
        $store = $settings['enabled'] -ne $false
        $settings['keyPrefix'] = "$($settings['keyPrefix'] ?? 'sccache')/measure-$Name-$Label"
        $settings | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $ownConfig
    }

    # Everything else that the host sets stays, because it can be the reason for a miss.
    foreach ($variable in @('SCCACHE_CONF', 'SCCACHE_BASEDIRS') + $ClearVariable) { Remove-Item "Env:$variable" -ErrorAction SilentlyContinue }
    $env:SCCACHE_SERVER_PORT = "$Port"
    $env:SCCACHE_DIR = Join-Path $run 'disk'
    $env:SCCACHE_IDLE_TIMEOUT = '1800'
    $env:CARGOTOOLS_SCCACHE_REMOTE_CONFIG = $ownConfig
    $env:CARGOTOOLS_SCCACHE_REMOTE_STATE_DIR = $state
    $env:CARGOTOOLS_RUN_TESTS_AFTER_BUILD = '0'
    $env:CARGOTOOLS_RUN_DOCTESTS_AFTER_BUILD = '0'
    $env:CARGOTOOLS_DISABLE_GLOBAL_RUSTFMT_SYNC = '1'
    $env:CARGO_TERM_VERBOSE = 'true' # The rustc command lines; the wrapper keeps -v for itself.
    $process.PriorityClass = 'BelowNormal'
    Start-ProcessorCount

    $forced = Get-ForcedServerPort $run
    if ($forced) {
        throw "$($forced.Path) forces SCCACHE_SERVER_PORT=$($forced.Port) on every cargo build, so the builds would use that server and not the run's own on port $Port. Take the entry out for the measurement"
    }

    $lock = Join-Path $Root "$Name.lock"
    if ($LockFile) { Copy-Item -LiteralPath $LockFile $lock }
    $same = Join-Path $Root "$Name-same"
    $wrapperArguments = "build --no-preflight --no-auto-copy$(if ($Offline) { ' --offline' })"
    $script:counted = @{ Disk = 0; Store = 0; Misses = 0 }
    $rows = @(foreach ($step in @(
                @('first-folder', (Join-Path $run 'one'), (Join-Path $run 'target-one')),
                @('second-folder', (Join-Path $run 'two'), (Join-Path $run 'target-two')),
                @('same-output', $same, (Join-Path $Root "$Name-same-target")))) {
            $build, $folder, $output = $step
            if (-not (Test-Path -LiteralPath $folder)) { New-MeasuredCrate $folder }
            if (Test-Path -LiteralPath $lock) { Copy-Item -LiteralPath $lock (Join-Path $folder 'Cargo.lock') }
            $serverUsed = $true
            $row = Invoke-MeasuredBuild $build $folder $output
            $row
            if ($row.exit) { break }
            if (-not (Test-Path -LiteralPath $lock)) { Copy-Item -LiteralPath (Join-Path $folder 'Cargo.lock') $lock }
        })
    # Asked where the builds ran: another folder can pin another toolchain.
    Push-Location -LiteralPath (Join-Path $run 'one')
    try { $rustc = "$(& rustc --version)" } finally { Pop-Location }
    $result = [ordered]@{
        schema = 'cargotools-shared-cache-measure/v1'; name = $Name; label = $Label; module = $manifest; store = $store
        cleared = $ClearVariable; rustc = $rustc; sccache = "$(& sccache --version)"; builds = $rows
    }
    ConvertTo-Json $result -Depth 4 | Set-Content -LiteralPath (Join-Path $run 'result.json')
    Write-Output "module $($result.module), store: $(if ($store) { 'yes' } else { 'none, this disk only' }), $($result.rustc), $($result.sccache)"
    Write-Output ($rows | Format-Table -AutoSize | Out-String -Width 240).Trim()
    Write-Output "lock file for a second host: $lock"
    $failed = @($rows | Where-Object exit)
    if ($failed) { Write-Output "FAILED: $($failed[0].build), see $(Join-Path $run "$($failed[0].build).log")" }
    $exitCode = if ($failed) { 1 } else { 0 }
} catch {
    Write-Output "NOT MEASURED: $($_.Exception.Message)"
} finally {
    if ($serverUsed) { & sccache --stop-server *> $null }
    # The module writes the store's login into the settings that it generates. A run that built nothing leaves no folder,
    # so that the same -Name can be used once the reason for the refusal is gone.
    $left = if ($serverUsed) { $state } elseif ($state) { $run }
    if ($left -and (Test-Path -LiteralPath $left)) { Remove-Item -LiteralPath $left -Recurse -Force }
    foreach ($entry in Get-ChildItem Env:) { if (-not $saved.ContainsKey($entry.Name)) { Remove-Item "Env:$($entry.Name)" } }
    foreach ($key in $saved.Keys) { if ([Environment]::GetEnvironmentVariable($key) -cne $saved[$key]) { Set-Item "Env:$key" $saved[$key] } }
    $process.PriorityClass = $priority
}
exit $exitCode
