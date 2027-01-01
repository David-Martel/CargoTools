function New-PreflightState {
    return [ordered]@{
        Enabled = $false
        Mode = $null
        Strict = $false
        RA = $false
        Blocking = $null
        IdeGuard = $true
        Force = $false
        JsonOutput = $false
        ExplicitDisable = $false
    }
}

function Split-PreflightArgs {
    [CmdletBinding()]
    param([string[]]$InputArgs)
    $InputArgs = Normalize-ArgsList $InputArgs
    $state = New-PreflightState
    $remaining = New-Object System.Collections.Generic.List[string]

    for ($i = 0; $i -lt $InputArgs.Count; $i++) {
        $arg = $InputArgs[$i]
        if ($arg -eq '--') {
            # Cargo's separator transfers all later tokens to the child.
            for (; $i -lt $InputArgs.Count; $i++) { $remaining.Add($InputArgs[$i]) }
            break
        }
        switch ($arg) {
            '--preflight' { $state.Enabled = $true; continue }
            '--preflight-mode' {
                $i++
                if ($i -ge $InputArgs.Count) { Write-Error 'Missing value for --preflight-mode'; return $null }
                $state.Mode = $InputArgs[$i]
                $state.Enabled = $true
                continue
            }
            '--preflight-ra' { $state.RA = $true; continue }
            '--preflight-strict' { $state.Strict = $true; $state.Enabled = $true; continue }
            '--preflight-blocking' { $state.Blocking = $true; $state.Enabled = $true; continue }
            '--preflight-nonblocking' { $state.Blocking = $false; $state.Enabled = $true; continue }
            '--preflight-force' { $state.Force = $true; $state.Enabled = $true; continue }
            '--llm-output' { $state.JsonOutput = $true; continue }
            '--no-preflight' { $state.Enabled = $false; $state.ExplicitDisable = $true; continue }
            default { $remaining.Add($arg); continue }
        }
    }

    return [pscustomobject]@{
        Remaining = $remaining.ToArray()
        State = $state
    }
}

function Test-ReleaseBuild {
    <#
    .SYNOPSIS
    True when these cargo arguments build with a profile that is meant to be shipped.
    .DESCRIPTION
    --release, -r, also with other letters as in -rj1, and every --profile except dev, test and names that end in -dev: an unknown profile counts as a release,
    so that a mistake costs time and not a check.
    #>
    param([string[]]$ArgsList)
    [string[]]$list = Normalize-ArgsList (Strip-ArgsAfterDoubleDash $ArgsList)
    for ($i = 0; $i -lt $list.Count; $i++) {
        if ($list[$i] -ceq '--release' -or $list[$i] -cmatch '^-[qv]*r') { return $true }
        $name = if ($list[$i] -ceq '--profile') { if ($i + 1 -lt $list.Count) { $list[$i + 1] } else { '' } }
        elseif ($list[$i] -clike '--profile=*') { $list[$i].Substring(10) }
        else { continue }
        if ($name -cnotmatch '^(dev|test|.+-dev)$') { return $true }
    }
    return $false
}

function Get-BuildProject {
    <#
    .SYNOPSIS
    The workspace and the repository of a build, and what its Cargo.toml says about the gates.
    .DESCRIPTION
    A repository can say it in a Cargo.toml, which cargo itself leaves alone:

        [workspace.metadata.cargotools]     # or [package.metadata.cargotools]
        gates = true                        # or false, where a script or a hook of its own runs clippy and the tests

    Read are the manifest of the build and those in the folders above it, up to the root of the git repository. The nearest
    word counts, and any value but false is a yes.
    .OUTPUTS
    @{ Setting = $true, $false or nothing; File = the manifest that says it; Workspace, Root = folders, or nothing }
    #>
    param([string[]]$ArgsList)
    $folder = (Get-Location -PSProvider FileSystem).ProviderPath
    [string[]]$list = Normalize-ArgsList (Strip-ArgsAfterDoubleDash $ArgsList)
    for ($i = 0; $i -lt $list.Count; $i++) {
        $manifest = if ($list[$i] -ceq '--manifest-path' -and $i + 1 -lt $list.Count) { $list[$i + 1] }
        elseif ($list[$i] -clike '--manifest-path=*') { $list[$i].Substring(16) }
        if ($manifest) { $folder = [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath([IO.Path]::Combine($folder, $manifest))) }
    }
    $project = @{ Setting = $null; File = $null; Workspace = $null; Root = $null }; $crate = $null; $closed = $false
    for (; $folder; $folder = [IO.Path]::GetDirectoryName($folder)) {
        $file = [IO.Path]::Combine($folder, 'Cargo.toml')
        if ([IO.File]::Exists($file)) {
            $text = [IO.File]::ReadAllText($file)
            $table = [regex]::Match($text, '(?ms)^[ \t]*\[(?:workspace|package)\.metadata\.cargotools\][^\n]*\n(.*?)(?=^[ \t]*\[|\z)')
            $value = [regex]::Match($table.Groups[1].Value, '(?m)^[ \t]*gates[ \t]*=[ \t]*([^\s#]+)')
            if ($value.Success -and $null -eq $project.Setting) { $project.Setting = $value.Groups[1].Value -cne 'false'; $project.File = $file }
            if (-not $crate) { $crate = $folder }
            if (-not $closed -and $text -match '(?m)^\s*\[workspace\]') {
                $closed = $true
                # A crate that the workspace may leave out is not known to be a part of it.
                if ($crate -eq $folder -or $text -notmatch '(?m)^\s*exclude\s*=') { $project.Workspace = $folder }
            }
        }
        $git = [IO.Path]::Combine($folder, '.git')
        if ([IO.Directory]::Exists($git) -or [IO.File]::Exists($git)) { $project.Root = $folder; break }
    }
    if (-not $closed) { $project.Workspace = $crate }
    return $project
}

function Resolve-QualityGate {
    <#
    .SYNOPSIS
    Whether the gates (check, clippy, fmt, and the tests after a build) run for this command, and why.
    .DESCRIPTION
    The first that says something decides: --gates, CARGOTOOLS_ENFORCE_QUALITY, a command other than build (yes, as before), a
    release build (yes), the repository's own setting, and last its workflows: a plain build leaves the gates out only where
    a workflow is known to run clippy and the tests on every pull request. In doubt they run.
    .OUTPUTS
    @{ Run; Why = the reason in words; Files = the files it rests on, below the repository's root }
    #>
    param([string[]]$ArgsList, [bool]$Requested)
    if ($Requested) { return @{ Run = $true; Why = '--gates was given'; Files = @() } }
    if ($env:CARGOTOOLS_ENFORCE_QUALITY) {
        return @{ Run = [bool](Test-Truthy $env:CARGOTOOLS_ENFORCE_QUALITY); Why = "CARGOTOOLS_ENFORCE_QUALITY is $env:CARGOTOOLS_ENFORCE_QUALITY"; Files = @() }
    }
    if ((Get-PrimaryCommand $ArgsList) -cne 'build') { return @{ Run = $true; Why = 'the command always has them'; Files = @() } }
    if (Test-ReleaseBuild $ArgsList) { return @{ Run = $true; Why = 'this is a release build'; Files = @() } }
    $project = Get-BuildProject $ArgsList
    if ($null -ne $project.Setting) {
        $file = $project.File
        if ($project.Root) { $file = $file.Substring($project.Root.Length).TrimStart('\', '/') -replace '\\', '/' }
        return @{ Run = $project.Setting; Why = "$file says gates = $("$($project.Setting)".ToLowerInvariant())"; Files = @($file) }
    }
    if (-not $project.Root -or -not $project.Workspace) { return @{ Run = $true; Why = 'the repository or the workspace of this build is not known'; Files = @() } }
    $found = Find-RepositoryGate -Workspace $project.Workspace -Root $project.Root
    return @{ Run = -not $found.Files.Count; Why = $found.Why; Files = $found.Files }
}

function Apply-PreflightEnvDefaults {
    # EnforceQuality: the answer of Resolve-QualityGate. Without it the variable decides alone, and the default is yes.
    param([hashtable]$State, [Nullable[bool]]$EnforceQuality)

    if (-not $State.Enabled -and -not $State['ExplicitDisable'] -and $env:CARGO_PREFLIGHT -and $env:CARGO_PREFLIGHT -ne '0') {
        $State.Enabled = $true
    }
    if (-not $State.Mode -and $env:CARGO_PREFLIGHT_MODE) {
        $State.Mode = $env:CARGO_PREFLIGHT_MODE
    }
    if (-not $State.Strict -and $env:CARGO_PREFLIGHT_STRICT) {
        $State.Strict = Test-Truthy $env:CARGO_PREFLIGHT_STRICT
    }
    if (-not $State.RA -and $env:CARGO_RA_PREFLIGHT) {
        $State.RA = Test-Truthy $env:CARGO_RA_PREFLIGHT
    }
    if ($env:CARGO_PREFLIGHT_IDE_GUARD) {
        $State.IdeGuard = Test-Truthy $env:CARGO_PREFLIGHT_IDE_GUARD
    }
    if ($env:CARGO_PREFLIGHT_FORCE) {
        $State.Force = Test-Truthy $env:CARGO_PREFLIGHT_FORCE
    }
    if ($null -eq $State.Blocking) {
        if ($env:CARGO_PREFLIGHT_BLOCKING) { $State.Blocking = Test-Truthy $env:CARGO_PREFLIGHT_BLOCKING }
        else { $State.Blocking = $false }
    }
    if (-not $State.Mode) { $State.Mode = 'check' }

    # Quality-gate defaults.
    # This enforces read-only check, lint, and formatting checks before compilation.
    # Explicit --no-preflight must win over machine defaults and later enable flags.
    # Source changes require a separate --fix or CARGOTOOLS_AUTO_FIX opt-in.
    if ($null -eq $EnforceQuality) {
        $EnforceQuality = if ($env:CARGOTOOLS_ENFORCE_QUALITY) { Test-Truthy $env:CARGOTOOLS_ENFORCE_QUALITY } else { $true }
    }
    if ($EnforceQuality -and -not $State['ExplicitDisable']) {
        $State.Enabled = $true
        if ($env:CARGOTOOLS_PREFLIGHT_MODE) {
            $State.Mode = $env:CARGOTOOLS_PREFLIGHT_MODE
        } else {
            $State.Mode = 'all'
        }
        $State.Strict = $true
        $State.Blocking = $true
        $State.IdeGuard = $false
        $State.Force = $true
        if ($env:CARGOTOOLS_RA_PREFLIGHT) {
            $State.RA = Test-Truthy $env:CARGOTOOLS_RA_PREFLIGHT
        } else {
            $State.RA = $false
        }
    }

    # --no-preflight is a hard opt-out, including RA diagnostics and later flags.
    if ($State['ExplicitDisable']) {
        $State.Enabled = $false
        $State.RA = $false
    }

    return $State
}

function Apply-PreflightIdeGuard {
    param([hashtable]$State)

    if (-not $State.Enabled -and -not $State.RA) { return $State }
    if (-not $State.IdeGuard -or $State.Force) { return $State }

    $ideVars = @(
        'VSCODE_PID',
        'VSCODE_IPC_HOOK_CLI',
        'TERM_PROGRAM',
        'JETBRAINS_IDE',
        'IDEA_INITIAL_DIRECTORY',
        'RUST_ANALYZER_INTERNAL'
    )
    foreach ($ideVar in $ideVars) {
        $val = Get-EnvValue $ideVar
        if ($val) {
            if ($ideVar -eq 'TERM_PROGRAM' -and $val -ne 'vscode') { continue }
            Write-Host "Preflight suppressed in IDE context ($ideVar)." -ForegroundColor DarkYellow
            $State.Enabled = $false
            $State.RA = $false
            break
        }
    }

    return $State
}

function Invoke-PreflightLocal {
    param(
        [string]$RustupPath,
        [string]$Toolchain,
        [string[]]$PassThroughArgs,
        [hashtable]$State,
        [AllowEmptyCollection()][System.Collections.Generic.List[object]]$OutputBuffer
    )

    # Status is the only success-stream return. Internal callers that need
    # native output provide a separate buffer and replay its records once.

    if (-not $State.Enabled) { return 0 }
    if (-not $Toolchain) { $Toolchain = Resolve-CargoToolchain -RustupPath $RustupPath }

    $preflightArgs = Normalize-ArgsList (Strip-ArgsAfterDoubleDash $PassThroughArgs)
    $primary = Get-PrimaryCommand $preflightArgs
    if (-not $primary -or @('build','test','bench','run','check') -notcontains $primary) { return 0 }
    if ($primary -in @('test','run')) { return 0 }

    # fmt and deny get none of the build's other arguments, but without this one they look for a Cargo.toml here.
    $named = Get-CargoManifestArg $preflightArgs
    $manifest = @(if ($named) { '--manifest-path', $named })

    $preArgs = Normalize-ArgsList $preflightArgs
    if ($preArgs -isnot [System.Array]) { $preArgs = @($preArgs) }
    for ($j = 0; $j -lt $preArgs.Count; $j++) {
        if (-not $preArgs[$j].StartsWith('-') -and -not $preArgs[$j].StartsWith('+')) {
            $preArgs[$j] = $State.Mode
            break
        }
    }

    switch ($State.Mode) {
        'check' {
            $preArgs = Ensure-MessageFormatShort $preArgs
            Invoke-RustupCargo -RustupPath $RustupPath -Toolchain $Toolchain -CargoArgs $preArgs |
                ForEach-Object { if ($null -ne $OutputBuffer) { [void]$OutputBuffer.Add($_) } }
            if ($LASTEXITCODE -ne 0) {
                if ($State.Blocking) { return $LASTEXITCODE }
                Write-Warning 'Preflight check failed (non-blocking).'
            }
        }
        'clippy' {
            $preArgs = Ensure-MessageFormatShort $preArgs
            if ($State.Strict) { $preArgs += @('--', '-D', 'warnings') }
            Invoke-RustupCargo -RustupPath $RustupPath -Toolchain $Toolchain -CargoArgs $preArgs |
                ForEach-Object { if ($null -ne $OutputBuffer) { [void]$OutputBuffer.Add($_) } }
            if ($LASTEXITCODE -ne 0) {
                if ($State.Blocking) { return $LASTEXITCODE }
                Write-Warning 'Preflight clippy failed (non-blocking).'
            }
        }
        'fmt' {
            & $RustupPath run $Toolchain cargo fmt --all @manifest -- --check |
                ForEach-Object { if ($null -ne $OutputBuffer) { [void]$OutputBuffer.Add($_) } }
            if ($LASTEXITCODE -ne 0) {
                if ($State.Blocking) { return $LASTEXITCODE }
                Write-Warning 'Preflight fmt failed (non-blocking).'
            }
        }
        'deny' {
            if (-not (Test-CargoCommand -Name 'cargo-deny')) {
                Write-Warning 'cargo-deny not found; skipping. Install: cargo install cargo-deny'
                return 0
            }
            & $RustupPath run $Toolchain cargo deny @manifest check 2>&1 |
                ForEach-Object { if ($null -ne $OutputBuffer) { [void]$OutputBuffer.Add($_) } }
            if ($LASTEXITCODE -ne 0) {
                if ($State.Blocking) { return $LASTEXITCODE }
                Write-Warning 'Preflight deny check failed (non-blocking).'
            }
        }
        'all' {
            $checkArgs = Normalize-ArgsList $preflightArgs
            if ($checkArgs -isnot [System.Array]) { $checkArgs = @($checkArgs) }
            for ($k = 0; $k -lt $checkArgs.Count; $k++) {
                if (-not $checkArgs[$k].StartsWith('-') -and -not $checkArgs[$k].StartsWith('+')) {
                    $checkArgs[$k] = 'check'
                    break
                }
            }
            $checkArgs = Ensure-MessageFormatShort $checkArgs
            Invoke-RustupCargo -RustupPath $RustupPath -Toolchain $Toolchain -CargoArgs $checkArgs |
                ForEach-Object { if ($null -ne $OutputBuffer) { [void]$OutputBuffer.Add($_) } }
            if ($LASTEXITCODE -ne 0) {
                if ($State.Blocking) { return $LASTEXITCODE }
                Write-Warning 'Preflight check failed (non-blocking).'
            }

            $clippyArgs = Normalize-ArgsList $preflightArgs
            if ($clippyArgs -isnot [System.Array]) { $clippyArgs = @($clippyArgs) }
            for ($k = 0; $k -lt $clippyArgs.Count; $k++) {
                if (-not $clippyArgs[$k].StartsWith('-') -and -not $clippyArgs[$k].StartsWith('+')) {
                    $clippyArgs[$k] = 'clippy'
                    break
                }
            }
            $clippyArgs = Ensure-MessageFormatShort $clippyArgs
            if ($State.Strict) { $clippyArgs += @('--', '-D', 'warnings') }
            Invoke-RustupCargo -RustupPath $RustupPath -Toolchain $Toolchain -CargoArgs $clippyArgs |
                ForEach-Object { if ($null -ne $OutputBuffer) { [void]$OutputBuffer.Add($_) } }
            if ($LASTEXITCODE -ne 0) {
                if ($State.Blocking) { return $LASTEXITCODE }
                Write-Warning 'Preflight clippy failed (non-blocking).'
            }

            & $RustupPath run $Toolchain cargo fmt --all @manifest -- --check |
                ForEach-Object { if ($null -ne $OutputBuffer) { [void]$OutputBuffer.Add($_) } }
            if ($LASTEXITCODE -ne 0) {
                if ($State.Blocking) { return $LASTEXITCODE }
                Write-Warning 'Preflight fmt failed (non-blocking).'
            }

            # Optional deny check in 'all' mode (off by default).
            if ($env:CARGOTOOLS_ENABLE_DENY -and (Test-Truthy $env:CARGOTOOLS_ENABLE_DENY)) {
                if (Test-CargoCommand -Name 'cargo-deny') {
                    & $RustupPath run $Toolchain cargo deny @manifest check 2>&1 |
                        ForEach-Object { if ($null -ne $OutputBuffer) { [void]$OutputBuffer.Add($_) } }
                    if ($LASTEXITCODE -ne 0) {
                        if ($State.Blocking) { return $LASTEXITCODE }
                        Write-Warning 'Preflight deny check failed (non-blocking).'
                    }
                }
            }
        }
        default {
            Write-Warning "Unknown preflight mode '$($State.Mode)'. Skipping preflight."
        }
    }

    return 0
}

function Invoke-RaDiagnosticsLocal {
    param(
        [hashtable]$State,
        [string[]]$PassThroughArgs,
        [AllowEmptyCollection()][System.Collections.Generic.List[object]]$OutputBuffer
    )

    if (-not $State.RA) { return 0 }

    $raArgs = Strip-ArgsAfterDoubleDash $PassThroughArgs
    $primary = Get-PrimaryCommand $raArgs
    if (-not $primary -or @('build','test','bench','check') -notcontains $primary) { return 0 }

    $raPath = Resolve-RustAnalyzerPath
    if (-not $raPath) {
        Write-Warning 'rust-analyzer not found; skipping RA diagnostics preflight.'
        return 0
    }

    $raFlags = @()
    if ($env:RA_DIAGNOSTICS_FLAGS) {
        $raFlags = $env:RA_DIAGNOSTICS_FLAGS -split '\s+' | Where-Object { $_ }
    }

    if ($State.JsonOutput) {
        $cacheDir = Join-Path "." ".cache"
        if (-not (Test-Path $cacheDir)) { New-Item -ItemType Directory $cacheDir -ErrorAction SilentlyContinue | Out-Null }
        $outputPath = Join-Path $cacheDir "ra-diagnostics.json"
        
        Write-CargoStatus -Phase 'Preflight' -Message "Exporting RA diagnostics to $outputPath..." -Type 'Info'
        # Run RA and filter out the noisy internal logs
        & $raPath diagnostics '.' @raFlags 2>&1 |
            Where-Object { $_ -notmatch 'ERROR inference diagnostic in desugared expr' } |
            Out-File -FilePath $outputPath -Encoding utf8
    } else {
        & $raPath diagnostics '.' @raFlags 2>&1 |
            Where-Object { $_ -notmatch 'ERROR inference diagnostic in desugared expr' } |
            ForEach-Object { if ($null -ne $OutputBuffer) { [void]$OutputBuffer.Add($_) } }
    }
    if ($LASTEXITCODE -ne 0) {
        if ($State.Blocking) { return $LASTEXITCODE }
        Write-Warning 'Preflight rust-analyzer diagnostics failed (non-blocking).'
    }

    return 0
}

function Build-PreflightShellCommand {
    param(
        [string[]]$Args,
        [hashtable]$State,
        [switch]$UseShellEscaping
    )

    if (-not $State.Enabled) { return '' }

    $preflightArgs = Strip-ArgsAfterDoubleDash $Args
    $primary = Get-PrimaryCommand $preflightArgs
    if (-not $primary -or @('build','test','bench','run','check') -notcontains $primary) { return '' }
    if ($primary -eq 'run') { return '' }

    $named = Get-CargoManifestArg $preflightArgs
    $manifest = if ($named) { ' ' + (Convert-ArgsToShell @('--manifest-path', $named)) } else { '' }
    $fmtCheck = "cargo fmt --all$manifest -- --check"; $denyCheck = "cargo deny$manifest check"

    $preArgs = $preflightArgs
    for ($j = 0; $j -lt $preArgs.Count; $j++) {
        if (-not $preArgs[$j].StartsWith('-') -and -not $preArgs[$j].StartsWith('+')) {
            $preArgs[$j] = $State.Mode
            break
        }
    }

    $fmtArgs = $null
    switch ($State.Mode) {
        'check' { $preArgs = Ensure-MessageFormatShort $preArgs }
        'clippy' {
            $preArgs = Ensure-MessageFormatShort $preArgs
            if ($State.Strict) { $preArgs += @('--', '-D', 'warnings') }
        }
        'fmt' { $fmtArgs = $true }
        'deny' {
            if ($UseShellEscaping) {
                if ($State.Blocking) {
                    return "command -v cargo-deny >/dev/null 2>&1 && $denyCheck && "
                }
                return "command -v cargo-deny >/dev/null 2>&1 && { $denyCheck || echo 'Preflight deny check failed (non-blocking).'; }; "
            }
            if ($State.Blocking) {
                return "$denyCheck && "
            }
            return "if ! $denyCheck; then echo 'Preflight deny check failed (non-blocking).'; fi; "
        }
        'all' {
            $checkArgs = $preflightArgs
            for ($k = 0; $k -lt $checkArgs.Count; $k++) {
                if (-not $checkArgs[$k].StartsWith('-') -and -not $checkArgs[$k].StartsWith('+')) {
                    $checkArgs[$k] = 'check'
                    break
                }
            }
            $checkArgs = Ensure-MessageFormatShort $checkArgs

            $clippyArgs = $preflightArgs
            for ($k = 0; $k -lt $clippyArgs.Count; $k++) {
                if (-not $clippyArgs[$k].StartsWith('-') -and -not $clippyArgs[$k].StartsWith('+')) {
                    $clippyArgs[$k] = 'clippy'
                    break
                }
            }
            $clippyArgs = Ensure-MessageFormatShort $clippyArgs
            if ($State.Strict) { $clippyArgs += @('--', '-D', 'warnings') }

            if ($UseShellEscaping) {
                if ($State.Blocking) {
                    return "cargo $(Convert-ArgsToShell $checkArgs) && cargo $(Convert-ArgsToShell $clippyArgs) && $fmtCheck && "
                }
                return "if ! cargo $(Convert-ArgsToShell $checkArgs); then echo 'Preflight check failed (non-blocking).'; fi; " +
                       "if ! cargo $(Convert-ArgsToShell $clippyArgs); then echo 'Preflight clippy failed (non-blocking).'; fi; " +
                       "if ! $fmtCheck; then echo 'Preflight fmt failed (non-blocking).'; fi; "
            }

            if ($State.Blocking) {
                return "cargo $($checkArgs -join ' ') && cargo $($clippyArgs -join ' ') && $fmtCheck && "
            }
            return "if ! cargo $($checkArgs -join ' '); then echo 'Preflight check failed (non-blocking).'; fi; " +
                   "if ! cargo $($clippyArgs -join ' '); then echo 'Preflight clippy failed (non-blocking).'; fi; " +
                   "if ! $fmtCheck; then echo 'Preflight fmt failed (non-blocking).'; fi; "
        }
        default { return '' }
    }

    if ($fmtArgs) {
        if ($State.Blocking) { return "$fmtCheck && " }
        return "if ! $fmtCheck; then echo 'Preflight fmt failed (non-blocking).'; fi; "
    }

    if ($UseShellEscaping) {
        if ($State.Blocking) {
            return "cargo $(Convert-ArgsToShell $preArgs) && "
        }
        $label = if ($State.Mode -eq 'clippy') { 'clippy' } else { 'check' }
        return "if ! cargo $(Convert-ArgsToShell $preArgs); then echo 'Preflight $label failed (non-blocking).'; fi; "
    }

    if ($State.Blocking) {
        return "cargo $($preArgs -join ' ') && "
    }
    $label = if ($State.Mode -eq 'clippy') { 'clippy' } else { 'check' }
    return "if ! cargo $($preArgs -join ' '); then echo 'Preflight $label failed (non-blocking).'; fi; "
}

function Build-RaDiagnosticsShellCommand {
    param(
        [string]$WorkDir,
        [string[]]$Args,
        [hashtable]$State
    )

    if (-not $State.RA) { return '' }

    $preflightArgs = Strip-ArgsAfterDoubleDash $Args
    $primary = Get-PrimaryCommand $preflightArgs
    if (-not $primary -or @('build','test','bench','check') -notcontains $primary) { return '' }

    $raFlags = $env:RA_DIAGNOSTICS_FLAGS
    if ([string]::IsNullOrWhiteSpace($raFlags)) { $raFlags = '' }

    if ($State.Blocking) {
        return "command -v rust-analyzer >/dev/null 2>&1 && rust-analyzer diagnostics '$WorkDir' $raFlags && "
    }
    return "command -v rust-analyzer >/dev/null 2>&1 && rust-analyzer diagnostics '$WorkDir' $raFlags || echo 'Preflight rust-analyzer diagnostics failed (non-blocking).'; "
}


