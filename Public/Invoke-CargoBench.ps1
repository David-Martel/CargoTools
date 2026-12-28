function Invoke-CargoBench {
<#
.SYNOPSIS
Runs `winrust-bench` when available in a repo (or falls back to `cargo bench`) with CargoTools env.
.DESCRIPTION
Dispatches structured benchmarking, profiling, and telemetry runs across WinRust and other Rust
repositories. When `tools/winrust-bench/Cargo.toml` exists under -RepoRoot (or -HarnessExe is
provided), it builds/invokes `winrust-bench` with the requested controls. Otherwise it falls back
to `cargo bench --locked`. Use -DryRun to inspect the resolved invocation without executing.
.PARAMETER Compare
Compare two result files in order, baseline first and candidate second.
#>
    [CmdletBinding()]
    param(
        [string]$RepoRoot = (Get-Location).Path,
        [string]$HarnessExe,
        [switch]$Doctor,
        [string]$Case,
        [string]$Tier,
        [string]$Lane,
        [int]$Iterations = 0,
        [int]$Warmup = -1,
        [string]$Profile,
        [string]$ProfileDir,
        [switch]$ProfileKeepTarget,
        [string]$Template,
        [string]$Format,
        [string]$OutFile,
        [string]$UpdateBaseline,
        [ValidateCount(2, 2)]
        [ValidateNotNullOrEmpty()]
        [string[]]$Compare,
        [switch]$RedactPaths,
        [string[]]$AdditionalArgs,
        [switch]$DryRun
    )

    $root = Get-CargoToolsNormalizedPath -Path $RepoRoot
    $harnessManifest = Join-Path $root 'tools\winrust-bench\Cargo.toml'
    $resolvedExe = if ($HarnessExe) { $HarnessExe } else { $null }
    $hasHarness = ($null -ne $resolvedExe) -or (Test-Path -LiteralPath $harnessManifest -PathType Leaf)
    $benchArgs = New-Object System.Collections.Generic.List[string]
    $mode = 'cargo-bench-fallback'
    $command = 'cargo'

    if (-not $hasHarness) {
        $harnessOnly = New-Object System.Collections.Generic.List[string]
        if ($Doctor) { $harnessOnly.Add('-Doctor') }
        if ($Compare) { $harnessOnly.Add('-Compare') }
        if ($Case) { $harnessOnly.Add('-Case') }
        if ($Tier) { $harnessOnly.Add('-Tier') }
        if ($Lane) { $harnessOnly.Add('-Lane') }
        if ($Iterations -gt 0) { $harnessOnly.Add('-Iterations') }
        if ($Warmup -ge 0) { $harnessOnly.Add('-Warmup') }
        if ($Profile) { $harnessOnly.Add('-Profile') }
        if ($ProfileDir) { $harnessOnly.Add('-ProfileDir') }
        if ($ProfileKeepTarget) { $harnessOnly.Add('-ProfileKeepTarget') }
        if ($Template) { $harnessOnly.Add('-Template') }
        if ($Format) { $harnessOnly.Add('-Format') }
        if ($OutFile) { $harnessOnly.Add('-OutFile') }
        if ($UpdateBaseline) { $harnessOnly.Add('-UpdateBaseline') }
        if ($RedactPaths) { $harnessOnly.Add('-RedactPaths') }
        if ($harnessOnly.Count -gt 0) {
            throw "Invoke-CargoBench: no winrust-bench harness found at '$harnessManifest' (and no -HarnessExe provided); cannot honor harness-only parameter(s): $($harnessOnly -join ', ')."
        }
    }

    if ($hasHarness) {
        $mode = if ($resolvedExe) { 'winrust-bench-exe' } else { 'winrust-bench-cargo' }
        if ($resolvedExe) {
            $command = $resolvedExe
        } else {
            $benchArgs.Add('run')
            $benchArgs.Add('--locked')
            $benchArgs.Add('-p')
            $benchArgs.Add('winrust-bench')
            $benchArgs.Add('--')
        }

        if ($Doctor) {
            $benchArgs.Add('doctor')
        } elseif ($Compare) {
            $benchArgs.Add('compare')
            $benchArgs.Add($Compare[0])
            $benchArgs.Add($Compare[1])
        } else {
            $benchArgs.Add('run')
            if ($Case) { $benchArgs.Add('--case'); $benchArgs.Add($Case) }
            if ($Tier) { $benchArgs.Add('--tier'); $benchArgs.Add($Tier) }
            if ($Lane) { $benchArgs.Add('--lane'); $benchArgs.Add($Lane) }
            if ($Iterations -gt 0) { $benchArgs.Add('--iterations'); $benchArgs.Add([string]$Iterations) }
            if ($Warmup -ge 0) { $benchArgs.Add('--warmup'); $benchArgs.Add([string]$Warmup) }
            if ($Profile) { $benchArgs.Add('--profile'); $benchArgs.Add($Profile) }
            if ($ProfileDir) { $benchArgs.Add('--profile-dir'); $benchArgs.Add($ProfileDir) }
            if ($ProfileKeepTarget) { $benchArgs.Add('--profile-keep-target') }
            if ($Template) { $benchArgs.Add('--template'); $benchArgs.Add($Template) }
            if ($OutFile) { $benchArgs.Add('--out'); $benchArgs.Add($OutFile) }
            if ($UpdateBaseline) { $benchArgs.Add('--update-baseline'); $benchArgs.Add($UpdateBaseline) }
        }
        if ($Format) { $benchArgs.Add('--format'); $benchArgs.Add($Format) }
        if ($RedactPaths) { $benchArgs.Add('--redact-paths') }
        if ($AdditionalArgs) {
            foreach ($a in $AdditionalArgs) { $benchArgs.Add($a) }
        }
    } else {
        $benchArgs.Add('bench')
        $benchArgs.Add('--locked')
        if ($AdditionalArgs) {
            foreach ($a in $AdditionalArgs) { $benchArgs.Add($a) }
        }
    }

    if ($DryRun) {
        return [pscustomobject]@{
            Mode     = $mode
            RepoRoot = $root
            Command  = $command
            Args     = @($benchArgs)
        }
    }

    Initialize-CargoEnv | Out-Null
    $exitCode = 0
    Push-Location -LiteralPath $root -ErrorAction Stop
    try {
        $global:LASTEXITCODE = 0
        & $command @benchArgs
        $exitCode = $LASTEXITCODE
    } finally {
        Pop-Location
    }
    if ($exitCode -ne 0) {
        $global:LASTEXITCODE = $exitCode
        $err = [System.Management.Automation.ErrorRecord]::new(
            [System.InvalidOperationException]::new("Invoke-CargoBench failed with exit code $exitCode ($command)."),
            'CargoBenchNonZeroExit',
            [System.Management.Automation.ErrorCategory]::InvalidResult,
            $exitCode
        )
        $PSCmdlet.WriteError($err)
    }
}
