#Requires -Version 5.1
<#
.SYNOPSIS
    Free-space guard for the drive that holds CARGO_TARGET_DIR.
.DESCRIPTION
    A full target drive does not fail a build cleanly: rustc and the linker die partway with os error 112
    (disk full) or LNK1318/LNK1140, usually after minutes of work. On 2026-12-14 T: reached 0.0 GB free and
    every Rust build on DTM-P1GEN9 failed that way. Initialize-CargoEnv now calls Invoke-CargoToolsDiskGuard
    before the target directory is created, which checks the free space and then:

      Ok       free space is at or above the warning level; nothing changes.
      Warn     free space is below the warning level (twice the minimum) but still at or above the minimum.
      Reroute  free space is below the minimum and the target is in the RustCache layout CargoTools creates
               (<drive>:\RustCache or below): CARGO_TARGET_DIR is pointed, for this process only, at the first
               overflow directory whose drive is present and has at least the warning level free.
      Blocked  free space is below the minimum and nothing could take the build (or the caller chose a
               target outside the RustCache layout, which is never moved). The build still runs; the warning
               names the cause, so an os error 112 later is not a mystery.
      Skip     no target set, or the free space cannot be read (UNC path, drive not mounted).

    An overflow drive is optional by design: a USB disk can be unplugged or asleep, so a candidate whose
    drive does not answer, or has too little room, is skipped without an error. The decision function is
    pure (the free-space probe is injected) so tests never fill a drive.

    Nothing is deleted unless the caller sets CARGOTOOLS_DISK_GUARD_TRIM=1, and then only incremental
    compilation session directories older than two days (Invoke-CargoToolsIncrementalTrim). Those hold no
    result that cannot be rebuilt from source, and unlike deps/ and build/ they are never linked into a
    finished artifact. Last-access time is not used to judge age: Windows updates it lazily, and a measured
    sample of 40,000 files in the shared target showed no access time later than its write time.

    Settings, all read from the process environment:
      CARGOTOOLS_DISK_GUARD=0                 turns the guard off
      CARGOTOOLS_DISK_GUARD_MIN_FREE_GB       minimum free space in GB (default 10); warn at twice this
      CARGOTOOLS_TARGET_OVERFLOW_DIRS         ';'-separated candidate target dirs, most preferred first
                                              (default: %LOCALAPPDATA%\RustCache\cargo-target)
      CARGOTOOLS_DISK_GUARD_TRIM=1            trim old incremental session dirs before deciding
#>

function Get-CargoToolsFreeBytes {
    <#
    .SYNOPSIS
    Free bytes on the drive that holds -Path, or $null when that cannot be known.
    .DESCRIPTION
    $null (not 0, not an exception) for a UNC path, an unmounted drive letter, or a drive that is not ready,
    so a caller can tell "unknown" from "full".
    #>
    [CmdletBinding()]
    [OutputType([object])]
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    try {
        $root = [System.IO.Path]::GetPathRoot($Path)
        if ([string]::IsNullOrEmpty($root) -or $root.StartsWith('\\')) { return $null }
        $info = New-Object System.IO.DriveInfo($root)
        if (-not $info.IsReady) { return $null }
        return [int64]$info.AvailableFreeSpace
    } catch {
        return $null
    }
}

function Format-CargoToolsGB {
    param([int64]$Bytes)
    return ([string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:0.0}', ($Bytes / 1GB))) + ' GB'
}

function Resolve-CargoToolsDiskGuard {
    <#
    .SYNOPSIS
    Pure decision for the target-drive guard. Returns Action, TargetDir, NewTargetDir, FreeBytes and Reason.
    #>
    [CmdletBinding()]
    param(
        [string]$TargetDir,
        [Parameter(Mandatory)][int64]$MinFreeBytes,
        [Parameter(Mandatory)][int64]$WarnFreeBytes,
        [string[]]$OverflowDirs = @(),
        [scriptblock]$GetFreeBytes = { param($path) Get-CargoToolsFreeBytes -Path $path }
    )

    $result = {
        param($action, $new, $free, $reason)
        [pscustomobject]@{ Action = $action; TargetDir = $TargetDir; NewTargetDir = $new; FreeBytes = $free; Reason = $reason }
    }

    if ([string]::IsNullOrWhiteSpace($TargetDir)) { return (& $result 'Skip' $null $null 'no target directory is set') }
    $free = & $GetFreeBytes $TargetDir
    if ($null -eq $free) { return (& $result 'Skip' $null $null "free space of '$TargetDir' cannot be read") }
    $free = [int64]$free

    if ($free -ge $WarnFreeBytes) { return (& $result 'Ok' $null $free 'enough free space') }
    if ($free -ge $MinFreeBytes) {
        return (& $result 'Warn' $null $free ("only $(Format-CargoToolsGB $free) free on the target drive for '$TargetDir' (warning below $(Format-CargoToolsGB $WarnFreeBytes))"))
    }

    $lowReason = "only $(Format-CargoToolsGB $free) free on the target drive for '$TargetDir' (minimum $(Format-CargoToolsGB $MinFreeBytes)); a build would fail with os error 112 or LNK1318"

    # Only a target in the RustCache layout CargoTools creates is moved; a path the caller chose stays put.
    if ($TargetDir -notmatch '^[A-Za-z]:\\RustCache(\\|$)') {
        return (& $result 'Blocked' $null $free "$lowReason; the target is outside the RustCache layout, so it was not moved")
    }

    $targetRoot = [System.IO.Path]::GetPathRoot($TargetDir)
    foreach ($candidate in $OverflowDirs) {
        if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
        $root = [System.IO.Path]::GetPathRoot($candidate)
        if ([string]::IsNullOrEmpty($root) -or [string]::Equals($root, $targetRoot, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        $candidateFree = & $GetFreeBytes $candidate
        # Unknown means the drive is absent or asleep: an optional overflow drive is skipped, never an error.
        if ($null -eq $candidateFree -or [int64]$candidateFree -lt $WarnFreeBytes) { continue }
        return (& $result 'Reroute' $candidate $free "$lowReason; using '$candidate' ($(Format-CargoToolsGB ([int64]$candidateFree)) free) for this process")
    }
    return (& $result 'Blocked' $null $free "$lowReason; no overflow directory is available (set CARGOTOOLS_TARGET_OVERFLOW_DIRS)")
}

function Invoke-CargoToolsIncrementalTrim {
    <#
    .SYNOPSIS
    Removes incremental-compilation session directories not written for -OlderThanDays days.
    .DESCRIPTION
    Looks at <target>\<profile>\incremental and <target>\<triple>\<profile>\incremental only. A session's age
    is the newest write time of any file in it. deps/, build/ and .fingerprint/ are never touched: an old
    rlib there can still be linked by a build running now.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$TargetDir,
        [int]$OlderThanDays = 2
    )

    if (-not (Test-Path -LiteralPath $TargetDir -PathType Container)) { return @() }
    $cutoff = (Get-Date).AddDays(-$OlderThanDays)
    $incrementalDirs = New-Object System.Collections.Generic.List[string]
    foreach ($first in @(Get-ChildItem -LiteralPath $TargetDir -Directory -Force -ErrorAction SilentlyContinue)) {
        $inc = Join-Path $first.FullName 'incremental'
        if (Test-Path -LiteralPath $inc -PathType Container) { $incrementalDirs.Add($inc) }
        foreach ($second in @(Get-ChildItem -LiteralPath $first.FullName -Directory -Force -ErrorAction SilentlyContinue)) {
            $inc2 = Join-Path $second.FullName 'incremental'
            if (Test-Path -LiteralPath $inc2 -PathType Container) { $incrementalDirs.Add($inc2) }
        }
    }

    $removed = @()
    foreach ($inc in $incrementalDirs) {
        foreach ($session in @(Get-ChildItem -LiteralPath $inc -Directory -Force -ErrorAction SilentlyContinue)) {
            $files = @(Get-ChildItem -LiteralPath $session.FullName -Recurse -File -Force -ErrorAction SilentlyContinue)
            $newest = $session.LastWriteTime
            $bytes = [int64]0
            foreach ($f in $files) {
                if ($f.LastWriteTime -gt $newest) { $newest = $f.LastWriteTime }
                $bytes += $f.Length
            }
            if ($newest -ge $cutoff) { continue }
            if ($PSCmdlet.ShouldProcess($session.FullName, 'Remove stale incremental session')) {
                try {
                    Remove-Item -LiteralPath $session.FullName -Recurse -Force -ErrorAction Stop
                    $removed += [pscustomobject]@{ Path = $session.FullName; Bytes = $bytes }
                } catch {
                    Write-Verbose "[disk-guard] could not remove '$($session.FullName)': $($_.Exception.Message)"
                }
            }
        }
    }
    return $removed
}

function Invoke-CargoToolsDiskGuard {
    <#
    .SYNOPSIS
    Applies the free-space guard to the process's CARGO_TARGET_DIR. Never throws and never fails a build.
    .DESCRIPTION
    Process scope only: the user and machine environment are not written. Returns the decision object.
    #>
    [CmdletBinding()]
    param([scriptblock]$GetFreeBytes = { param($path) Get-CargoToolsFreeBytes -Path $path })

    if ($env:CARGOTOOLS_DISK_GUARD -and -not (Test-Truthy $env:CARGOTOOLS_DISK_GUARD)) {
        return [pscustomobject]@{ Action = 'Disabled'; TargetDir = $env:CARGO_TARGET_DIR; NewTargetDir = $null; FreeBytes = $null; Reason = 'CARGOTOOLS_DISK_GUARD is off' }
    }

    try {
        $minGB = 10.0
        if ($env:CARGOTOOLS_DISK_GUARD_MIN_FREE_GB) {
            $parsed = 0.0
            if ([double]::TryParse($env:CARGOTOOLS_DISK_GUARD_MIN_FREE_GB, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsed) -and $parsed -gt 0) { $minGB = $parsed }
        }
        $min = [int64]($minGB * 1GB)
        $warn = [int64](2 * $minGB * 1GB)

        $overflow = @()
        if ($env:CARGOTOOLS_TARGET_OVERFLOW_DIRS) {
            $overflow = @($env:CARGOTOOLS_TARGET_OVERFLOW_DIRS -split ';' | Where-Object { $_.Trim() } | ForEach-Object { $_.Trim() })
        } elseif ($env:LOCALAPPDATA) {
            $overflow = @(Join-Path $env:LOCALAPPDATA 'RustCache\cargo-target')
        }

        $target = $env:CARGO_TARGET_DIR
        $decision = Resolve-CargoToolsDiskGuard -TargetDir $target -MinFreeBytes $min -WarnFreeBytes $warn -OverflowDirs $overflow -GetFreeBytes $GetFreeBytes

        if ($decision.Action -in 'Warn', 'Blocked', 'Reroute' -and (Test-Truthy $env:CARGOTOOLS_DISK_GUARD_TRIM)) {
            $trimmed = @(Invoke-CargoToolsIncrementalTrim -TargetDir $target -OlderThanDays 2)
            if ($trimmed.Count -gt 0) {
                $sum = ($trimmed | Measure-Object -Property Bytes -Sum).Sum
                Write-Warning "[disk-guard] removed $($trimmed.Count) stale incremental session dir(s), $(Format-CargoToolsGB ([int64]$sum)), from '$target'."
                $decision = Resolve-CargoToolsDiskGuard -TargetDir $target -MinFreeBytes $min -WarnFreeBytes $warn -OverflowDirs $overflow -GetFreeBytes $GetFreeBytes
            }
        }

        switch ($decision.Action) {
            'Warn' { Write-Warning "[disk-guard] $($decision.Reason)." }
            'Blocked' { Write-Warning "[disk-guard] $($decision.Reason)." }
            'Reroute' {
                $env:CARGO_TARGET_DIR = $decision.NewTargetDir
                Write-Warning "[disk-guard] $($decision.Reason). A cold target directory rebuilds from sccache where it can."
            }
        }
        return $decision
    } catch {
        Write-Warning "[disk-guard] check skipped: $($_.Exception.Message)"
        return [pscustomobject]@{ Action = 'Skip'; TargetDir = $env:CARGO_TARGET_DIR; NewTargetDir = $null; FreeBytes = $null; Reason = $_.Exception.Message }
    }
}
