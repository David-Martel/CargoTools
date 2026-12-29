#Requires -Version 5.1
<#
.SYNOPSIS
    Free-space guard for the drive that holds CARGO_TARGET_DIR.
.DESCRIPTION
    A full target drive does not fail a build cleanly: rustc and the linker die partway with os error 112
    (disk full) or LNK1318/LNK1140, usually after minutes of work. On 2026-12-14 T: reached 0.0 GB free and
    every Rust build on DTM-P1GEN9 failed that way. Initialize-CargoEnv now calls Invoke-CargoToolsDiskGuard
    before the target directory is created, which measures the free space of the volume that holds the target
    and then decides:

      Ok         free space is at or above the warning level; nothing changes.
      Warn       free space is below the warning level (twice the minimum) but at or above the minimum.
      Stay       (only while rerouted) the original is below the warning level, but the overflow directory is still
                 measurable with at least the minimum free: the process stays on it (hysteresis, see below).
      Reroute    free space is below the minimum and the target is one CargoTools manages (under the resolved
                 cache root, or equal to the machine's CargoTargetDir): CARGO_TARGET_DIR is pointed, for this
                 process only, at the first overflow directory whose volume is present, is a different volume
                 and has at least the warning level free and is writable (created if missing, a probe file written and deleted).
      Blocked    free space is below the minimum and nothing could take the build, or the caller chose a target
                 CargoTools does not manage (never moved). The build still runs; the warning names the cause.
      Unmeasured the free space of the target could not be read. Never silent: verbose for every skip, and a
                 warning when a configured target cannot be measured.
      Skip       no target is set (the project's own target directory is not guarded; see the docs).

    The reroute is sticky for the process (and its children) and is re-decided on every call: the original target is
    kept in the environment, and every call made during a reroute warns. Hysteresis: the process returns to the original
    ONLY when it is at or above the warning level (Ok). While it is below that (Warn, Blocked, Unmeasured), the process
    stays on the overflow directory as long as that is measurable with at least the minimum free, so a target hovering
    around the minimum, an unplugged T: or an overflow that shrank below the warning level does not flip the build
    between volumes or send it back to a full drive.

    Measurement: free space comes from GetDiskFreeSpaceEx on the nearest existing ancestor of the path, which
    follows junctions and volume mount points (System.IO.DriveInfo does not). Volumes are compared by their
    volume identity (GetVolumePathName, then the volume GUID name), so a second path onto the same full volume
    is never chosen as an overflow. The probe is injected so tests never fill a drive.

    An overflow drive is optional by design: a USB disk can be unplugged or asleep, so a candidate that cannot
    be measured, or has too little room, is skipped without an error.

    Nothing is deleted unless the caller sets CARGOTOOLS_DISK_GUARD_TRIM=1, and then only incremental
    compilation session directories older than two days (Invoke-CargoToolsIncrementalTrim). Last-access time
    is not used to judge age: Windows updates it lazily, and a measured sample of 40,000 files in the shared
    target showed no access time later than its write time.

    Settings, all read from the process environment:
      CARGOTOOLS_DISK_GUARD=0                 turns the guard off
      CARGOTOOLS_DISK_GUARD_MIN_FREE_GB       minimum free space in GB (default 10); warn at twice this
      CARGOTOOLS_TARGET_OVERFLOW_DIRS         ';'-separated candidate target dirs, most preferred first
                                              (default: %LOCALAPPDATA%\RustCache\cargo-target)
      CARGOTOOLS_DISK_GUARD_TRIM=1            trim old incremental session dirs before deciding

    Not covered (see docs/disk-space-guard.md): a project-local target directory (CARGO_TARGET_DIR unset),
    CARGO_HOME and SCCACHE_DIR.
#>

# While a reroute is active the original CARGO_TARGET_DIR is kept in two PROCESS environment variables, not in a
# module variable: Import-Module -Force resets module state, and a child process inherits the rerouted
# CARGO_TARGET_DIR, so only the environment survives both. The pair is trusted only while CARGO_TARGET_DIR still
# equals the rerouted value, so a caller who sets another target drops it.
$script:DiskGuardOriginalVar = 'CARGOTOOLS_DISK_GUARD_ORIGINAL_TARGET'
$script:DiskGuardReroutedVar = 'CARGOTOOLS_DISK_GUARD_REROUTED_TARGET'

# Set once per process when the native probe type is missing, so the fallback warns once and not on every call.
$script:DiskSpaceMissingWarned = $false

function Clear-CargoToolsDiskGuardState {
    foreach ($name in $script:DiskGuardOriginalVar, $script:DiskGuardReroutedVar) {
        [Environment]::SetEnvironmentVariable($name, [NullString]::Value, 'Process')
    }
}

function Get-CargoToolsNormalizedPath {
    <#
    .SYNOPSIS
    Absolute path with forward slashes, '.', '..' and a trailing separator removed; the input when it cannot be parsed.
    .DESCRIPTION
    A relative path is resolved against PowerShell's current location, not the process working directory:
    [System.IO.Path]::GetFullPath uses the folder the process started in, which Set-Location does not change (after
    Set-Location T:\RustCache the relative 'cargo-target' was measured on C:). cargo itself runs in PowerShell's
    location, so that is the folder a relative CARGO_TARGET_DIR means. A path on a drive PowerShell does not know
    (an unplugged disk) cannot be resolved that way and falls back to GetFullPath, which is exact for an absolute path.
    #>
    [CmdletBinding()]
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) { return $Path }
    try {
        $resolved = $Path
        try {
            $resolved = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
        } catch [System.Management.Automation.RuntimeException] {
            # Unknown drive or provider (for example an unmounted K:): an absolute path needs no session state.
            Write-Verbose "[disk-guard] '$Path' is not resolvable in this session ($($_.Exception.GetType().Name)); using the path as written"
        }
        $full = [System.IO.Path]::GetFullPath($resolved)
        $root = [System.IO.Path]::GetPathRoot($full)
        if ($full.Length -gt $root.Length) { $full = $full.TrimEnd('\', '/') }
        return $full
    } catch [System.ArgumentException], [System.NotSupportedException], [System.IO.PathTooLongException], [System.Security.SecurityException] {
        Write-Verbose "[disk-guard] path '$Path' could not be normalized: $($_.Exception.Message)"
        return $Path
    }
}

function Test-CargoToolsPathUnder {
    <#
    .SYNOPSIS
    $true when -Path is -Root or lies below it, comparing normalized absolute paths without case.
    #>
    [CmdletBinding()]
    param([string]$Path, [string]$Root)

    if ([string]::IsNullOrWhiteSpace($Path) -or [string]::IsNullOrWhiteSpace($Root)) { return $false }
    $p = Get-CargoToolsNormalizedPath -Path $Path
    $r = Get-CargoToolsNormalizedPath -Path $Root
    if ([string]::Equals($p, $r, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    $prefix = if ($r.EndsWith('\')) { $r } else { $r + '\' }
    return $p.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)
}

function Test-CargoToolsDiskSpaceAvailable {
    # True when the native probe type is loaded (see Import-CargoToolsNativeHelpers in Private/Common.ps1). A function so
    # a test can simulate its absence.
    [CmdletBinding()]
    [OutputType([bool])]
    param()
    return [bool]([System.Management.Automation.PSTypeName]'CargoTools.DiskSpace').Type
}

function Get-CargoToolsVolumeInfo {
    <#
    .SYNOPSIS
    Volume identity and free bytes for the volume that holds -Path, or $null when it cannot be measured.
    .DESCRIPTION
    Measures the nearest existing ancestor of -Path, so a target directory that does not exist yet is measured
    on the volume it would be created on. GetDiskFreeSpaceEx follows junctions and volume mount points. When the
    native helper type is not loaded (an older assembly in the same session), falls back to System.IO.DriveInfo,
    which does not follow them, and says so in the verbose stream.
    #>
    [CmdletBinding()]
    [OutputType([object])]
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    $full = Get-CargoToolsNormalizedPath -Path $Path
    $existing = $full
    while ($existing -and -not (Test-Path -LiteralPath $existing -PathType Container)) {
        $parent = Split-Path -Path $existing -Parent
        if (-not $parent -or $parent -eq $existing) { $existing = $null; break }
        $existing = $parent
    }
    if (-not $existing) {
        Write-Verbose "[disk-guard] no existing ancestor of '$Path'; the drive is not present or not ready"
        return $null
    }

    if (Test-CargoToolsDiskSpaceAvailable) {
        $freeErr = 0
        $volErr = 0
        $free = [CargoTools.DiskSpace]::FreeBytes($existing, [ref]$freeErr)
        $volume = [CargoTools.DiskSpace]::VolumeId($existing, [ref]$volErr)
        if ($free -lt 0 -or -not $volume) {
            $win32Err = if ($free -lt 0) { $freeErr } else { $volErr }
            $failedCall = if ($free -lt 0) { 'GetDiskFreeSpaceEx' } else { 'VolumeId' }
            Write-Verbose "[disk-guard] $failedCall failed for '$existing' (win32 error $win32Err)"
            return $null
        }
        return [pscustomobject]@{ Volume = $volume; FreeBytes = [int64]$free; Path = $existing }
    }

    if (-not $script:DiskSpaceMissingWarned) {
        $script:DiskSpaceMissingWarned = $true
        Write-Warning '[disk-guard] CargoTools.DiskSpace could not be loaded (no C# compiler, or a damaged native cache); measuring with DriveInfo, which does not follow junctions or volume mount points, so a target reached through a link may be measured on the wrong volume.'
    }
    try {
        $root = [System.IO.Path]::GetPathRoot($existing)
        $info = New-Object System.IO.DriveInfo($root)
        if (-not $info.IsReady) { return $null }
        return [pscustomobject]@{ Volume = $root.ToUpperInvariant(); FreeBytes = [int64]$info.AvailableFreeSpace; Path = $existing }
    } catch [System.ArgumentException], [System.IO.IOException], [System.UnauthorizedAccessException] {
        Write-Verbose "[disk-guard] DriveInfo failed for '$existing': $($_.Exception.Message)"
        return $null
    }
}

function Remove-CargoToolsProbeFile {
    <#
    .SYNOPSIS
    Deletes a write-probe file, retrying briefly, and returns whether it is gone.
    .DESCRIPTION
    A virus scanner or indexer can hold a freshly written file for a moment, and a delete that throws after the write
    succeeded would leave a .tmp file in the overflow directory for good. The delete is tried again after a short
    pause (retry count and pause are parameters so tests stay fast); every failure is reported in the verbose stream.
    Never throws: the caller decides what an undeletable probe means.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [int]$Retries = 2,
        [int]$PauseMilliseconds = 100
    )

    for ($attempt = 0; $attempt -le $Retries; $attempt++) {
        try {
            [System.IO.File]::Delete($Path)
            return $true
        } catch [System.UnauthorizedAccessException], [System.IO.IOException] {
            Write-Verbose "[disk-guard] delete of probe file '$Path' failed (attempt $($attempt + 1) of $($Retries + 1)): $($_.Exception.GetType().Name): $($_.Exception.Message)"
            if ($attempt -lt $Retries) { Start-Sleep -Milliseconds $PauseMilliseconds }
        }
    }
    return -not [System.IO.File]::Exists($Path)
}
function Test-CargoToolsDirectoryWritable {
    <#
    .SYNOPSIS
    $true when the directory exists or can be created and a file can be written and deleted in it.
    .DESCRIPTION
    A drive can report plenty of free space and still refuse the build: a read-only USB disk, a folder the user has no
    write access to, a path whose parent is a file. Choosing such an overflow would trade "disk full" for "access
    denied" after CARGO_TARGET_DIR had already been changed. The directory is created if missing (Initialize-CargoEnv
    creates it next anyway), a probe file is written and deleted, and any failure is reported in the verbose stream.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    try {
        $full = Get-CargoToolsNormalizedPath -Path $Path
        [void][System.IO.Directory]::CreateDirectory($full)
        $probe = Join-Path $full (".cargotools-write-probe-$PID-$([guid]::NewGuid().ToString('N')).tmp")
        [System.IO.File]::WriteAllText($probe, 'x')
        if (-not (Remove-CargoToolsProbeFile -Path $probe)) {
            Write-Verbose "[disk-guard] '$Path' accepted a write but the probe file '$probe' could not be deleted; treating it as not usable."
            return $false
        }
        return $true
    } catch [System.UnauthorizedAccessException], [System.IO.IOException], [System.NotSupportedException], [System.ArgumentException], [System.Security.SecurityException] {
        Write-Verbose "[disk-guard] '$Path' is not writable: $($_.Exception.GetType().Name): $($_.Exception.Message)"
        return $false
    }
}

function Format-CargoToolsGB {
    param([int64]$Bytes)
    return ([string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:0.0}', ($Bytes / 1GB))) + ' GB'
}

function Resolve-CargoToolsDiskGuard {
    <#
    .SYNOPSIS
    Pure decision for the target-drive guard. Returns Action, TargetDir, NewTargetDir, FreeBytes, Reason, Skipped.
    .PARAMETER MovableRoots
    Directories CargoTools manages: a target equal to or below one of them may be moved. Normally the resolved
    cache root and the machine's CargoTargetDir.
    .PARAMETER GetVolumeInfo
    Returns an object with Volume and FreeBytes for a path, or $null when it cannot be measured.
    #>
    [CmdletBinding()]
    param(
        [string]$TargetDir,
        [Parameter(Mandatory)][int64]$MinFreeBytes,
        [Parameter(Mandatory)][int64]$WarnFreeBytes,
        [string[]]$OverflowDirs = @(),
        [string[]]$MovableRoots = @(),
        [scriptblock]$GetVolumeInfo = { param($path) Get-CargoToolsVolumeInfo -Path $path },
        # Called with a candidate path; $false rejects the candidate (read-only drive, no write access).
        [scriptblock]$TestWritable = { param($path) Test-CargoToolsDirectoryWritable -Path $path }
    )

    $skipped = New-Object System.Collections.Generic.List[string]
    $result = {
        param($action, $new, $free, $reason)
        [pscustomobject]@{ Action = $action; TargetDir = $TargetDir; NewTargetDir = $new; FreeBytes = $free; Reason = $reason; Skipped = $skipped.ToArray() }
    }

    if ([string]::IsNullOrWhiteSpace($TargetDir)) { return (& $result 'Skip' $null $null 'no target directory is set') }
    $targetInfo = & $GetVolumeInfo $TargetDir
    if ($null -eq $targetInfo) {
        return (& $result 'Unmeasured' $null $null "free space of '$TargetDir' cannot be measured (the drive is absent, not ready or refused the query)")
    }
    $free = [int64]$targetInfo.FreeBytes

    if ($free -ge $WarnFreeBytes) { return (& $result 'Ok' $null $free 'enough free space') }
    if ($free -ge $MinFreeBytes) {
        return (& $result 'Warn' $null $free ("only $(Format-CargoToolsGB $free) free on the target volume for '$TargetDir' (warning below $(Format-CargoToolsGB $WarnFreeBytes))"))
    }

    $lowReason = "only $(Format-CargoToolsGB $free) free on the target volume for '$TargetDir' (minimum $(Format-CargoToolsGB $MinFreeBytes)); a build would fail with os error 112 or LNK1318"

    # Only a target CargoTools manages is moved; a path the caller chose elsewhere stays put.
    $movable = $false
    foreach ($root in $MovableRoots) { if (Test-CargoToolsPathUnder -Path $TargetDir -Root $root) { $movable = $true; break } }
    if (-not $movable) {
        return (& $result 'Blocked' $null $free "$lowReason; the target is not under the cache root or the configured CargoTargetDir, so it was not moved")
    }

    foreach ($candidate in $OverflowDirs) {
        if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
        $info = & $GetVolumeInfo $candidate
        if ($null -eq $info) { $skipped.Add("'$candidate': cannot be measured (drive absent or asleep)"); continue }
        if ([string]::Equals([string]$info.Volume, [string]$targetInfo.Volume, [System.StringComparison]::OrdinalIgnoreCase)) {
            $skipped.Add("'$candidate': same volume as the full target"); continue
        }
        if ([int64]$info.FreeBytes -lt $WarnFreeBytes) {
            $skipped.Add("'$candidate': only $(Format-CargoToolsGB ([int64]$info.FreeBytes)) free"); continue
        }
        if (-not (& $TestWritable $candidate)) {
            $skipped.Add("'$candidate': not writable (read-only drive or no write access)"); continue
        }
        return (& $result 'Reroute' $candidate $free "$lowReason; using '$candidate' ($(Format-CargoToolsGB ([int64]$info.FreeBytes)) free) for this process")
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
                } catch [System.IO.IOException], [System.UnauthorizedAccessException], [System.Management.Automation.ItemNotFoundException] {
                    Write-Verbose "[disk-guard] could not remove '$($session.FullName)': $($_.Exception.Message)"
                }
            }
        }
    }
    return $removed
}

function Write-CargoToolsDiskGuardStatus {
    # One line to the --llm NDJSON stream when LLM output mode is on; the console warning is separate.
    param([string]$Type, [string]$Message)
    if ($script:LlmOutputMode -and (Get-Command Write-CargoStatus -ErrorAction SilentlyContinue)) {
        Write-CargoStatus -Phase 'DiskGuard' -Message $Message -Type $Type -MinVerbosity 0
    }
}

function Write-CargoToolsDiskGuardEvent {
    # Structured DiskGuard decision record in the --llm NDJSON stream so tools reading NDJSON see
    # Action, TargetDir, NewTargetDir, FreeBytes and Reason without scraping prose warnings.
    param([Parameter(Mandatory)][object]$Decision)
    if ($script:LlmOutputMode -and (Get-Command Write-LlmJson -ErrorAction SilentlyContinue)) {
        Write-LlmJson ([ordered]@{
            phase          = 'DiskGuard'
            event          = 'decision'
            action         = [string]$Decision.Action
            target_dir     = $Decision.TargetDir
            new_target_dir = $Decision.NewTargetDir
            free_bytes     = $Decision.FreeBytes
            reason         = $Decision.Reason
        })
    }
}

function Invoke-CargoToolsDiskGuard {
    <#
    .SYNOPSIS
    Applies the free-space guard to the process's CARGO_TARGET_DIR and returns the decision object.
    .DESCRIPTION
    Process scope only: the user and machine environment are not written. Re-decided on every call; see the
    file header for the sticky reroute.
    .PARAMETER CacheRoot
    The resolved cache root (Initialize-CargoEnv passes its own). A target under it may be rerouted.
    .PARAMETER ManagedTargetDir
    The machine configuration's CargoTargetDir, when it has one. A target equal to or under it may be rerouted.
    #>
    [CmdletBinding()]
    param(
        [string]$CacheRoot,
        [string]$ManagedTargetDir,
        [scriptblock]$GetVolumeInfo = { param($path) Get-CargoToolsVolumeInfo -Path $path },
        [scriptblock]$TestWritable = { param($path) Test-CargoToolsDirectoryWritable -Path $path }
    )

    if ($env:CARGOTOOLS_DISK_GUARD -and -not (Test-Truthy $env:CARGOTOOLS_DISK_GUARD)) {
        Write-Verbose '[disk-guard] off (CARGOTOOLS_DISK_GUARD)'
        return [pscustomobject]@{ Action = 'Disabled'; TargetDir = $env:CARGO_TARGET_DIR; NewTargetDir = $null; FreeBytes = $null; Reason = 'CARGOTOOLS_DISK_GUARD is off'; Skipped = @() }
    }

    try {
        $minGB = 10.0
        if ($env:CARGOTOOLS_DISK_GUARD_MIN_FREE_GB) {
            $parsed = 0.0
            if ([double]::TryParse($env:CARGOTOOLS_DISK_GUARD_MIN_FREE_GB, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsed) -and $parsed -gt 0) {
                $minGB = $parsed
            } else {
                Write-Warning "[disk-guard] CARGOTOOLS_DISK_GUARD_MIN_FREE_GB='$($env:CARGOTOOLS_DISK_GUARD_MIN_FREE_GB)' is not a positive number; using the default of 10 GB."
            }
        }
        $min = [int64]($minGB * 1GB)
        $warn = [int64](2 * $minGB * 1GB)

        $overflow = @()
        if ($env:CARGOTOOLS_TARGET_OVERFLOW_DIRS) {
            $overflow = @($env:CARGOTOOLS_TARGET_OVERFLOW_DIRS -split ';' | Where-Object { $_.Trim() } | ForEach-Object { $_.Trim() })
        } elseif ($env:LOCALAPPDATA) {
            $overflow = @(Join-Path $env:LOCALAPPDATA 'RustCache\cargo-target')
        }
        $roots = @($CacheRoot, $ManagedTargetDir | Where-Object { $_ })

        # While rerouted, judge the ORIGINAL target again; a caller who changed CARGO_TARGET_DIR since drops the state.
        $current = $env:CARGO_TARGET_DIR
        $savedOriginal = [Environment]::GetEnvironmentVariable($script:DiskGuardOriginalVar, 'Process')
        $savedRerouted = [Environment]::GetEnvironmentVariable($script:DiskGuardReroutedVar, 'Process')
        $state = $null
        if ($savedOriginal -and $savedRerouted -and $current -and [string]::Equals($current, $savedRerouted, [System.StringComparison]::OrdinalIgnoreCase)) {
            $state = @{ Original = $savedOriginal; Rerouted = $savedRerouted }
            $target = $savedOriginal
        } else {
            if ($savedOriginal -or $savedRerouted) { Clear-CargoToolsDiskGuardState }
            $target = $current
        }

        $probe = $GetVolumeInfo
        $decide = {
            Resolve-CargoToolsDiskGuard -TargetDir $target -MinFreeBytes $min -WarnFreeBytes $warn -OverflowDirs $overflow -MovableRoots $roots -GetVolumeInfo $probe -TestWritable $TestWritable
        }
        $decision = & $decide

        if ($decision.Action -in 'Warn', 'Blocked', 'Reroute' -and (Test-Truthy $env:CARGOTOOLS_DISK_GUARD_TRIM)) {
            $trimmed = @(Invoke-CargoToolsIncrementalTrim -TargetDir $target -OlderThanDays 2)
            if ($trimmed.Count -gt 0) {
                $sum = ($trimmed | Measure-Object -Property Bytes -Sum).Sum
                Write-Warning "[disk-guard] removed $($trimmed.Count) stale incremental session dir(s), $(Format-CargoToolsGB ([int64]$sum)), from '$target'."
                $decision = & $decide
            }
        }

        # Hysteresis: while rerouted, go back to the original ONLY when it is at or above the warning level (Ok).
        # Anything else (Warn, Blocked, Unmeasured, or a different overflow chosen) keeps the process on the overflow
        # directory while that is measurable and has at least the minimum free, so a target hovering around the
        # minimum, an unplugged T:, or an overflow that has shrunk below the warning level does not flip the build
        # between volumes (each flip is a cold target directory) or send it back to the full drive.
        if ($state -and $decision.Action -ne 'Ok') {
            $overflowInfo = & $GetVolumeInfo $state.Rerouted
            if ($overflowInfo -and [int64]$overflowInfo.FreeBytes -ge $min) {
                $originalNow = if ($null -ne $decision.FreeBytes) { "$(Format-CargoToolsGB ([int64]$decision.FreeBytes)) free" } else { 'cannot be measured' }
                $stayReason = "original target '$target' is still below the warning level ($originalNow); staying on '$($state.Rerouted)' ($(Format-CargoToolsGB ([int64]$overflowInfo.FreeBytes)) free)"
                $decision = [pscustomobject]@{ Action = 'Stay'; TargetDir = $target; NewTargetDir = $state.Rerouted; FreeBytes = $decision.FreeBytes; Reason = $stayReason; Skipped = $decision.Skipped }
            }
        }

        foreach ($skip in $decision.Skipped) { Write-Verbose "[disk-guard] overflow candidate skipped: $skip" }

        switch ($decision.Action) {
            'Reroute' {
                $env:CARGO_TARGET_DIR = $decision.NewTargetDir
                [Environment]::SetEnvironmentVariable($script:DiskGuardOriginalVar, $target, 'Process')
                [Environment]::SetEnvironmentVariable($script:DiskGuardReroutedVar, $decision.NewTargetDir, 'Process')
                $msg = "$($decision.Reason). A cold target directory rebuilds from sccache where it can."
                Write-Warning "[disk-guard] $msg"
                Write-CargoToolsDiskGuardStatus -Type 'Warning' -Message $msg
                Write-CargoToolsDiskGuardEvent -Decision $decision
            }
            'Stay' {
                # The reroute is still in force: the state is kept and warned about on every call.
                Write-Warning "[disk-guard] $($decision.Reason)."
                Write-CargoToolsDiskGuardStatus -Type 'Warning' -Message $decision.Reason
                Write-CargoToolsDiskGuardEvent -Decision $decision
            }
            'Warn' {
                if ($state) { $env:CARGO_TARGET_DIR = $target; Clear-CargoToolsDiskGuardState }
                Write-Warning "[disk-guard] $($decision.Reason)."
                Write-CargoToolsDiskGuardStatus -Type 'Warning' -Message $decision.Reason
                Write-CargoToolsDiskGuardEvent -Decision $decision
            }
            'Blocked' {
                if ($state) { $env:CARGO_TARGET_DIR = $target; Clear-CargoToolsDiskGuardState }
                Write-Warning "[disk-guard] $($decision.Reason)."
                Write-CargoToolsDiskGuardStatus -Type 'Warning' -Message $decision.Reason
                Write-CargoToolsDiskGuardEvent -Decision $decision
            }
            'Unmeasured' {
                if ($state) { $env:CARGO_TARGET_DIR = $target; Clear-CargoToolsDiskGuardState }
                # A configured target that cannot be measured is worth a warning; the build is not stopped.
                Write-Warning "[disk-guard] $($decision.Reason); not guarded."
                Write-CargoToolsDiskGuardStatus -Type 'Warning' -Message $decision.Reason
                Write-CargoToolsDiskGuardEvent -Decision $decision
            }
            'Skip' { Write-Verbose "[disk-guard] skipped: $($decision.Reason)" }
            default {
                if ($state) {
                    Write-Verbose "[disk-guard] original target '$target' has room again; leaving the overflow directory"
                    $env:CARGO_TARGET_DIR = $target
                    Clear-CargoToolsDiskGuardState
                }
                Write-CargoToolsDiskGuardEvent -Decision $decision
            }
        }
        return $decision
    } catch {
        # Anything unexpected must not fail the build, but it is never swallowed: the type and line are in the warning.
        Write-Warning "[disk-guard] check skipped after an unexpected $($_.Exception.GetType().Name): $($_.Exception.Message) at $($_.InvocationInfo.ScriptLineNumber)"
        return [pscustomobject]@{ Action = 'Skip'; TargetDir = $env:CARGO_TARGET_DIR; NewTargetDir = $null; FreeBytes = $null; Reason = $_.Exception.Message; Skipped = @() }
    }
}
