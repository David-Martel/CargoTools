#Requires -Modules Pester
<#
.SYNOPSIS
Pester tests for the target-drive free-space guard.
.DESCRIPTION
Why this file exists: on 2026-12-14 the shared cache drive T: (T:\RustCache\cargo-target, 362 GB) reached 0.0 GB
free, and every Rust build on DTM-P1GEN9 then died mid-compile or mid-link with os error 112 (disk full) or
LNK1318/LNK1140. The guard in Private/DiskSpaceGuard.ps1 must therefore:
 1. say so BEFORE the build when free space is low (warn), and when it is too low route the process to a
    volume that has room instead of failing mid-link (reroute);
 2. judge volumes, not drive letters: a second path onto the same full volume (a junction, a mount point, a
    second letter) is never an overflow, and a target is moved only when CargoTools manages it (under the
    resolved cache root or the machine's CargoTargetDir, however the path is spelled);
 3. keep deciding: a reroute is sticky for the process but is re-judged on every call, warns on every call and
    returns to the original target as soon as it has room;
 4. treat an optional overflow drive (a USB disk that can be unplugged or asleep) as optional;
 5. never skip silently: an unmeasurable target is Unmeasured, with a warning when it is configured and a
    verbose line for every skipped candidate;
 6. never delete anything unless the caller opted in, and then only incremental-compilation session dirs.
Real drives are never filled. Volumes are simulated with an injected probe keyed by FULL PATH (longest prefix
wins), so a test can say "this path is on volume X with Y GB free". Each decision test has a positive control
(the same inputs with room must give 'Ok', or with the one missing fact must give 'Reroute'), so a guard that
always answers one thing cannot pass. The environment is restored with [NullString]::Value, because on
PowerShell 7.6 SetEnvironmentVariable(name, $null) leaves the variable set to an empty string, which broke
Invoke-CargoWrapper.ExitStatus.Tests.ps1 in CI (CARGO_BUILD_JOBS="").
#>

BeforeAll {
    $modulePath = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $modulePath 'CargoTools.psd1') -Force
    $script:module = Get-Module CargoTools
    $script:GB = [int64]1GB

    $script:EnvNames = 'CARGO_TARGET_DIR', 'CARGOTOOLS_DISK_GUARD', 'CARGOTOOLS_DISK_GUARD_MIN_FREE_GB',
        'CARGOTOOLS_TARGET_OVERFLOW_DIRS', 'CARGOTOOLS_DISK_GUARD_TRIM', 'LOCALAPPDATA',
        'CARGOTOOLS_DISK_GUARD_ORIGINAL_TARGET', 'CARGOTOOLS_DISK_GUARD_REROUTED_TARGET'
    $script:savedEnv = @{}
    foreach ($name in $script:EnvNames) { $script:savedEnv[$name] = [Environment]::GetEnvironmentVariable($name, 'Process') }

    function script:Restore-EnvFromSnapshot {
        # Puts the named variables back to the values in -Saved and REMOVES the ones that were not set.
        # [NullString]::Value removes a variable; $null leaves it set to "" on PowerShell 7.6, which broke
        # Invoke-CargoWrapper.ExitStatus.Tests.ps1 (CARGO_BUILD_JOBS="") in CI.
        param([hashtable]$Saved, [string[]]$Names)
        foreach ($name in $Names) {
            $value = $Saved[$name]
            [Environment]::SetEnvironmentVariable($name, $(if ($null -eq $value) { [NullString]::Value } else { $value }), 'Process')
        }
    }

    function script:Restore-TestEnv { Restore-EnvFromSnapshot -Saved $script:savedEnv -Names $script:EnvNames }

    function script:New-VolumeProbe {
        # A probe keyed by full path: each entry says "paths under Prefix are on volume Volume with FreeGB free".
        # The longest matching prefix wins; a path no entry covers is unmeasurable (drive absent), like the real probe.
        param([object[]]$Table)
        $entries = @($Table | ForEach-Object { [pscustomobject]@{ Prefix = ([System.IO.Path]::GetFullPath($_.Prefix)).TrimEnd('\'); Volume = $_.Volume; Free = [int64]($_.FreeGB * 1GB) } })
        return {
            param($path)
            $full = ([System.IO.Path]::GetFullPath($path)).TrimEnd('\')
            $best = $null
            foreach ($e in $entries) {
                $hit = $full.Equals($e.Prefix, [System.StringComparison]::OrdinalIgnoreCase) -or $full.StartsWith($e.Prefix + '\', [System.StringComparison]::OrdinalIgnoreCase)
                if ($hit -and (-not $best -or $e.Prefix.Length -gt $best.Prefix.Length)) { $best = $e }
            }
            if ($best) { [pscustomobject]@{ Volume = $best.Volume; FreeBytes = $best.Free; Path = $full } } else { $null }
        }.GetNewClosure()
    }

    function script:Invoke-Decision {
        param([string]$Target, [object[]]$Table, [string[]]$Overflow = @(), [string[]]$Roots = @('T:\RustCache'), [int]$MinGB = 10, [scriptblock]$Writable = { $true })
        $probe = New-VolumeProbe -Table $Table
        & $script:module {
            param($t, $o, $r, $m, $p, $w)
            Resolve-CargoToolsDiskGuard -TargetDir $t -MinFreeBytes ([int64]$m * 1GB) -WarnFreeBytes ([int64]$m * 2GB) `
                -OverflowDirs $o -MovableRoots $r -GetVolumeInfo $p -TestWritable $w
        } $Target $Overflow $Roots $MinGB $probe $Writable
    }
}

AfterAll { Restore-TestEnv }

Describe 'Resolve-CargoToolsDiskGuard' {
    It 'answers Ok when the target volume has ample space (positive control)' {
        $d = Invoke-Decision -Target 'T:\RustCache\cargo-target' -Table @(@{ Prefix = 'T:\'; Volume = 'VOL-T'; FreeGB = 200 })
        $d.Action | Should -Be 'Ok'
        $d.TargetDir | Should -Be 'T:\RustCache\cargo-target'
    }

    It 'warns when free space is between the minimum and the warning level' {
        $d = Invoke-Decision -Target 'T:\RustCache\cargo-target' -Table @(@{ Prefix = 'T:\'; Volume = 'VOL-T'; FreeGB = 15 })
        $d.Action | Should -Be 'Warn'
        $d.NewTargetDir | Should -BeNullOrEmpty
        $d.Reason | Should -Match '15\.0 GB'
    }

    It 'reroutes to the first overflow dir on another volume that has room' {
        $d = Invoke-Decision -Target 'T:\RustCache\cargo-target' `
            -Table @(@{ Prefix = 'T:\'; Volume = 'VOL-T'; FreeGB = 0.1 }, @{ Prefix = 'K:\'; Volume = 'VOL-K'; FreeGB = 500 }, @{ Prefix = 'C:\'; Volume = 'VOL-C'; FreeGB = 200 }) `
            -Overflow @('K:\DevCache\cargotools-overflow\cargo-target', 'C:\Users\x\RustCache\cargo-target')
        $d.Action | Should -Be 'Reroute'
        $d.NewTargetDir | Should -Be 'K:\DevCache\cargotools-overflow\cargo-target'
    }

    It 'skips an overflow drive that is absent and says why' {
        # K: is unplugged: no table entry covers it, so it cannot be measured.
        $d = Invoke-Decision -Target 'T:\RustCache\cargo-target' `
            -Table @(@{ Prefix = 'T:\'; Volume = 'VOL-T'; FreeGB = 0.1 }, @{ Prefix = 'C:\'; Volume = 'VOL-C'; FreeGB = 200 }) `
            -Overflow @('K:\DevCache\cargotools-overflow\cargo-target', 'C:\Users\x\RustCache\cargo-target')
        $d.Action | Should -Be 'Reroute'
        $d.NewTargetDir | Should -Be 'C:\Users\x\RustCache\cargo-target'
        ($d.Skipped -join '|') | Should -Match 'K:.*cannot be measured'
    }

    It 'skips an overflow drive that is itself low on space' {
        $d = Invoke-Decision -Target 'T:\RustCache\cargo-target' `
            -Table @(@{ Prefix = 'T:\'; Volume = 'VOL-T'; FreeGB = 0.1 }, @{ Prefix = 'K:\'; Volume = 'VOL-K'; FreeGB = 12 }) `
            -Overflow @('K:\DevCache\cargotools-overflow\cargo-target')
        $d.Action | Should -Be 'Blocked'
        ($d.Skipped -join '|') | Should -Match '12\.0 GB free'
    }

    It 'never reroutes onto the volume that is already full, even when a path onto it reports room' {
        # The alias entry claims 500 GB free (a stale or aliased reading), so only the volume comparison can reject it.
        $table = @(@{ Prefix = 'T:\'; Volume = 'VOL-T'; FreeGB = 0.1 }, @{ Prefix = 'T:\RustCache\overflow'; Volume = 'VOL-T'; FreeGB = 500 })
        $d = Invoke-Decision -Target 'T:\RustCache\cargo-target' -Table $table -Overflow @('T:\RustCache\overflow')
        $d.Action | Should -Be 'Blocked'
        ($d.Skipped -join '|') | Should -Match 'same volume'

        # Positive control: the same path on a different volume IS chosen, so the volume check is what rejected it.
        $control = @(@{ Prefix = 'T:\'; Volume = 'VOL-T'; FreeGB = 0.1 }, @{ Prefix = 'T:\RustCache\overflow'; Volume = 'VOL-OTHER'; FreeGB = 500 })
        (Invoke-Decision -Target 'T:\RustCache\cargo-target' -Table $control -Overflow @('T:\RustCache\overflow')).Action | Should -Be 'Reroute'
    }

    It 'rejects an overflow that is the full volume mounted under another drive letter or folder' {
        # T: is also mounted at C:\mnt\t, so a candidate on C: can still be the full volume.
        $table = @(@{ Prefix = 'T:\'; Volume = 'VOL-T'; FreeGB = 0.1 }, @{ Prefix = 'C:\'; Volume = 'VOL-C'; FreeGB = 200 }, @{ Prefix = 'C:\mnt\t'; Volume = 'VOL-T'; FreeGB = 0.1 })
        $d = Invoke-Decision -Target 'T:\RustCache\cargo-target' -Table $table -Overflow @('C:\mnt\t\x', 'C:\Users\x\RustCache\cargo-target')
        $d.Action | Should -Be 'Reroute'
        $d.NewTargetDir | Should -Be 'C:\Users\x\RustCache\cargo-target'
    }

    It 'falls through to the next overflow candidate when the first is not writable' {
        # A read-only USB disk or a folder without write access still reports plenty of free space.
        $table = @(@{ Prefix = 'T:\'; Volume = 'VOL-T'; FreeGB = 0.1 }, @{ Prefix = 'K:\'; Volume = 'VOL-K'; FreeGB = 500 }, @{ Prefix = 'C:\'; Volume = 'VOL-C'; FreeGB = 200 })
        $onlyC = { param($path) $path -like 'C:*' }
        $d = Invoke-Decision -Target 'T:\RustCache\cargo-target' -Table $table -Writable $onlyC `
            -Overflow @('K:\DevCache\cargotools-overflow\cargo-target', 'C:\Users\x\RustCache\cargo-target')
        $d.Action | Should -Be 'Reroute'
        $d.NewTargetDir | Should -Be 'C:\Users\x\RustCache\cargo-target'
        ($d.Skipped -join '|') | Should -Match 'K:.*not writable'
        # Positive control: with K: writable it is chosen, so the writability check is what rejected it.
        (Invoke-Decision -Target 'T:\RustCache\cargo-target' -Table $table `
            -Overflow @('K:\DevCache\cargotools-overflow\cargo-target', 'C:\Users\x\RustCache\cargo-target')).NewTargetDir | Should -Be 'K:\DevCache\cargotools-overflow\cargo-target'
    }

    It 'is Blocked when no overflow candidate is writable' {
        $table = @(@{ Prefix = 'T:\'; Volume = 'VOL-T'; FreeGB = 0.1 }, @{ Prefix = 'K:\'; Volume = 'VOL-K'; FreeGB = 500 })
        $d = Invoke-Decision -Target 'T:\RustCache\cargo-target' -Table $table -Writable { param($path) $false } -Overflow @('K:\o\t')
        $d.Action | Should -Be 'Blocked'
        $d.NewTargetDir | Should -BeNullOrEmpty
    }
    It 'is Blocked, not an error, when nothing can take the build' {
        $d = Invoke-Decision -Target 'T:\RustCache\cargo-target' -Table @(@{ Prefix = 'T:\'; Volume = 'VOL-T'; FreeGB = 0.1 })
        $d.Action | Should -Be 'Blocked'
        $d.Reason | Should -Match 'os error 112'
    }

    It 'leaves a target CargoTools does not manage alone (Blocked, never moved)' {
        $table = @(@{ Prefix = 'D:\'; Volume = 'VOL-D'; FreeGB = 0.1 }, @{ Prefix = 'K:\'; Volume = 'VOL-K'; FreeGB = 500 })
        $d = Invoke-Decision -Target 'D:\my-own-target' -Table $table -Overflow @('K:\o\t')
        $d.Action | Should -Be 'Blocked'
        $d.NewTargetDir | Should -BeNullOrEmpty
        # Positive control: the same target IS moved once it is the machine's configured CargoTargetDir.
        (Invoke-Decision -Target 'D:\my-own-target' -Table $table -Overflow @('K:\o\t') -Roots @('D:\my-own-target')).Action | Should -Be 'Reroute'
    }

    It 'manages a cache root that is not on T: (NUC and carbon-two use %LOCALAPPDATA%\RustCache)' {
        $root = 'C:\Users\david\AppData\Local\RustCache'
        $table = @(@{ Prefix = 'C:\'; Volume = 'VOL-C'; FreeGB = 0.1 }, @{ Prefix = 'K:\'; Volume = 'VOL-K'; FreeGB = 500 })
        $d = Invoke-Decision -Target "$root\cargo-target" -Table $table -Overflow @('K:\o\t') -Roots @($root)
        $d.Action | Should -Be 'Reroute'
    }

    It 'compares normalized paths: forward slashes, dot segments, case and a trailing separator' {
        $table = @(@{ Prefix = 'T:\'; Volume = 'VOL-T'; FreeGB = 0.1 }, @{ Prefix = 'K:\'; Volume = 'VOL-K'; FreeGB = 500 })
        foreach ($target in 'T:/RustCache/cargo-target', 't:\rustcache\.\x\..\cargo-target', 'T:\RustCache\cargo-target\') {
            (Invoke-Decision -Target $target -Table $table -Overflow @('K:\o\t')).Action | Should -Be 'Reroute' -Because $target
        }
    }

    It 'does not treat a sibling that merely shares the root name as managed' {
        $table = @(@{ Prefix = 'T:\'; Volume = 'VOL-T'; FreeGB = 0.1 }, @{ Prefix = 'K:\'; Volume = 'VOL-K'; FreeGB = 500 })
        (Invoke-Decision -Target 'T:\RustCacheOther\cargo-target' -Table $table -Overflow @('K:\o\t')).Action | Should -Be 'Blocked'
    }

    It 'reports Unmeasured, not Skip, when the target volume cannot be measured' {
        $d = Invoke-Decision -Target 'Z:\RustCache\cargo-target' -Table @()
        $d.Action | Should -Be 'Unmeasured'
        $d.Reason | Should -Match 'cannot be measured'
    }

    It 'skips when no target dir is set' {
        (Invoke-Decision -Target '' -Table @()).Action | Should -Be 'Skip'
    }

    It 'honours the minimum: 9 GB is fine with a 4 GB minimum and Blocked with a 10 GB minimum' {
        $table = @(@{ Prefix = 'T:\'; Volume = 'VOL-T'; FreeGB = 9 })
        (Invoke-Decision -Target 'T:\RustCache\t' -Table $table -MinGB 4).Action | Should -Be 'Ok'
        (Invoke-Decision -Target 'T:\RustCache\t' -Table $table -MinGB 10).Action | Should -Be 'Blocked'
    }
}

Describe 'Test-CargoToolsDirectoryWritable' {
    It 'creates a missing directory and leaves no probe file behind (positive control)' {
        $dir = Join-Path $TestDrive 'new\overflow\cargo-target'
        (& $script:module { param($p) Test-CargoToolsDirectoryWritable -Path $p } $dir) | Should -BeTrue
        Test-Path -LiteralPath $dir -PathType Container | Should -BeTrue
        @(Get-ChildItem -LiteralPath $dir -Force).Count | Should -Be 0
    }

    It 'is false for a path whose parent is a file, and says why in the verbose stream' {
        $blocker = Join-Path $TestDrive 'a-file'
        [System.IO.File]::WriteAllText($blocker, 'x')
        $out = & $script:module { param($p) Test-CargoToolsDirectoryWritable -Path $p -Verbose 4>&1 } (Join-Path $blocker 'cargo-target')
        @($out | Where-Object { $_ -is [bool] })[0] | Should -BeFalse
        ($out | Where-Object { $_ -is [System.Management.Automation.VerboseRecord] } | Out-String) | Should -Match 'not writable'
    }

    It 'is false for a directory the user cannot write to' {
        # A deny ACE on the current user's write rights, removed again in finally so TestDrive can be cleaned up.
        $dir = Join-Path $TestDrive 'locked'
        New-Item -ItemType Directory -Path $dir | Out-Null
        $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
        & icacls $dir /deny "${me}:(OI)(CI)(WD,AD,WA)" | Out-Null
        try {
            (& $script:module { param($p) Test-CargoToolsDirectoryWritable -Path $p } (Join-Path $dir 'cargo-target')) | Should -BeFalse
        } finally {
            & icacls $dir /remove:d $me | Out-Null
        }
        (& $script:module { param($p) Test-CargoToolsDirectoryWritable -Path $p } (Join-Path $dir 'cargo-target')) | Should -BeTrue -Because 'the same path is writable once the deny is removed'
    }
}
# Why: a probe delete that throws after a successful write (a virus scanner or indexer still holding the new file)
# used to leave a .cargotools-write-probe-*.tmp behind in the overflow directory with no trace. The delete is now a
# helper that retries briefly and reports every failure.
Describe 'Remove-CargoToolsProbeFile' {
    It 'removes an ordinary file and returns true' {
        $file = Join-Path $TestDrive 'plain.tmp'
        [System.IO.File]::WriteAllText($file, 'x')
        (& $script:module { param($p) Remove-CargoToolsProbeFile -Path $p } $file) | Should -BeTrue
        Test-Path -LiteralPath $file | Should -BeFalse
    }

    It 'returns true for a file that is already gone' {
        (& $script:module { param($p) Remove-CargoToolsProbeFile -Path $p } (Join-Path $TestDrive 'never-existed.tmp')) | Should -BeTrue
    }

    It 'succeeds on a retry once a transient lock is released, and fails without retries (positive control)' {
        $file = Join-Path $TestDrive 'held.tmp'
        [System.IO.File]::WriteAllText($file, 'x')
        $held = [System.IO.File]::Open($file, 'Open', 'ReadWrite', 'None')
        $job = $null
        try {
            # Positive control: with no retries the held file really blocks the delete, so the retry below is what succeeds.
            (& $script:module { param($p) Remove-CargoToolsProbeFile -Path $p -Retries 0 } $file) | Should -BeFalse
            $job = Start-ThreadJob { param($s) Start-Sleep -Milliseconds 300; $s.Dispose() } -ArgumentList $held
            (& $script:module { param($p) Remove-CargoToolsProbeFile -Path $p -Retries 40 -PauseMilliseconds 100 } $file) | Should -BeTrue
            Test-Path -LiteralPath $file | Should -BeFalse
        } finally {
            if ($job) { $job | Wait-Job -Timeout 10 | Remove-Job -Force }
            $held.Dispose()
            if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file -Force }
        }
    }

    It 'returns false without throwing for a file that stays locked, and reports each attempt in the verbose stream' {
        $file = Join-Path $TestDrive 'stuck.tmp'
        [System.IO.File]::WriteAllText($file, 'x')
        $held = [System.IO.File]::Open($file, 'Open', 'ReadWrite', 'None')
        try {
            $out = & $script:module { param($p) Remove-CargoToolsProbeFile -Path $p -Retries 2 -PauseMilliseconds 10 -Verbose 4>&1 } $file
            @($out | Where-Object { $_ -is [bool] })[0] | Should -BeFalse
            @($out | Where-Object { $_ -is [System.Management.Automation.VerboseRecord] }).Count | Should -Be 3
        } finally {
            $held.Dispose()
            Remove-Item -LiteralPath $file -Force
        }
    }
}

Describe 'Test-CargoToolsDirectoryWritable when the probe cannot be deleted' {
    It 'is false and names the leftover probe file in the verbose stream' {
        $dir = Join-Path $TestDrive 'cannot-delete'
        Mock Remove-CargoToolsProbeFile -ModuleName CargoTools { $false }
        try {
            $out = & $script:module { param($p) Test-CargoToolsDirectoryWritable -Path $p -Verbose 4>&1 } $dir
            @($out | Where-Object { $_ -is [bool] })[0] | Should -BeFalse
            ($out | Where-Object { $_ -is [System.Management.Automation.VerboseRecord] } | Out-String) | Should -Match 'cargotools-write-probe-.*could not be deleted'
        } finally {
            Get-ChildItem -LiteralPath $dir -Force -Filter '.cargotools-write-probe-*' | Remove-Item -Force
        }
    }
}
Describe 'Get-CargoToolsVolumeInfo' {
    BeforeDiscovery {
        # Root of a fixed local NTFS or ReFS volume other than the one that holds the temp folder, or $null when there is none.
        # The format filter keeps cloud-sync mounts (Google Drive, Dropbox), which also report 'Fixed', out of the test.
        $tempRoot = [System.IO.Path]::GetPathRoot([System.IO.Path]::GetTempPath())
        $script:OtherVolumeRoot = [System.IO.DriveInfo]::GetDrives() |
            Where-Object { $_.DriveType -eq 'Fixed' -and $_.IsReady -and $_.Name -ne $tempRoot -and $_.DriveFormat -in 'NTFS', 'ReFS' } |
            Select-Object -First 1 -ExpandProperty Name
    }
    BeforeAll {
        # BeforeDiscovery values do not reach the run phase, so the same lookup is repeated here.
        $tempRoot = [System.IO.Path]::GetPathRoot([System.IO.Path]::GetTempPath())
        $script:OtherVolumeRoot = [System.IO.DriveInfo]::GetDrives() |
            Where-Object { $_.DriveType -eq 'Fixed' -and $_.IsReady -and $_.Name -ne $tempRoot -and $_.DriveFormat -in 'NTFS', 'ReFS' } |
            Select-Object -First 1 -ExpandProperty Name
    }

    It 'reports a volume id and positive free bytes for a present drive (positive control)' {
        $info = & $script:module { param($p) Get-CargoToolsVolumeInfo -Path $p } $env:SystemDrive
        $info.FreeBytes | Should -BeGreaterThan 0
        $info.Volume | Should -Not -BeNullOrEmpty
    }

    It 'measures a target that does not exist yet on the volume it would be created on' {
        $missing = Join-Path $TestDrive 'a\b\c\cargo-target'
        $info = & $script:module { param($p) Get-CargoToolsVolumeInfo -Path $p } $missing
        $existing = & $script:module { param($p) Get-CargoToolsVolumeInfo -Path $p } $TestDrive
        $info.FreeBytes | Should -BeGreaterThan 0
        $info.Volume | Should -Be $existing.Volume
        $info.Path | Should -Be (Get-Item -LiteralPath $TestDrive).FullName.TrimEnd('\')
    }

    It 'gives paths on one volume the same id whatever the spelling' {
        $a = & $script:module { param($p) Get-CargoToolsVolumeInfo -Path $p } $env:SystemDrive
        $b = & $script:module { param($p) Get-CargoToolsVolumeInfo -Path $p } ((Join-Path $env:SystemRoot 'System32').Replace('\', '/'))
        $b.Volume | Should -Be $a.Volume
    }

    It 'matches a local volume id with a loopback UNC path onto the same volume and distinguishes remote hosts' {
        [CargoTools.DiskSpace]::HostAuthority('C:\RustCache\cargo-target') | Should -Be 'local'
        [CargoTools.DiskSpace]::HostAuthority('\\localhost\C$\RustCache\cargo-target') | Should -Be 'local'
        [CargoTools.DiskSpace]::HostAuthority('\\127.0.0.1\C$\RustCache\cargo-target') | Should -Be 'local'
        [CargoTools.DiskSpace]::HostAuthority("\\$($env:COMPUTERNAME)\C$\RustCache\cargo-target") | Should -Be 'local'
        [CargoTools.DiskSpace]::HostAuthority('\\?\UNC\127.0.0.1\C$\RustCache') | Should -Be 'local'
        [CargoTools.DiskSpace]::HostAuthority('\\remote-nas-host\RustCache\cargo-target') | Should -Be 'REMOTE-NAS-HOST'

        $driveLetter = $env:SystemDrive.TrimEnd(':')
        $uncWin = "\\127.0.0.1\${driveLetter}`$\Windows"
        if (Test-Path -LiteralPath $uncWin -PathType Container) {
            $localInfo = & $script:module { param($p) Get-CargoToolsVolumeInfo -Path $p } $env:SystemRoot
            $uncInfo = & $script:module { param($p) Get-CargoToolsVolumeInfo -Path $p } $uncWin
            $uncInfo | Should -Not -BeNullOrEmpty
            $uncInfo.Volume | Should -Be $localInfo.Volume
        }
    }

    It 'captures the exact Win32 error code inside C# instead of reading a clobbered PowerShell GetLastWin32Error' {
        $missing = Join-Path $TestDrive 'definitely-does-not-exist-for-win32-err\sub'
        $freeErr = 0
        $free = [CargoTools.DiskSpace]::FreeBytes($missing, [ref]$freeErr)
        $free | Should -Be -1
        # ERROR_PATH_NOT_FOUND (3) or ERROR_FILE_NOT_FOUND (2), captured atomically inside C#
        $freeErr | Should -BeIn @(2, 3)

        $absentLetter = (68..90 | ForEach-Object { [char]$_ } | Where-Object { -not (Test-Path -LiteralPath "${_}:\") } | Select-Object -Last 1)
        $volErr = 0
        $vol = [CargoTools.DiskSpace]::VolumeId("${absentLetter}:\missing-volume-path", [ref]$volErr)
        $vol | Should -BeNullOrEmpty
        $volErr | Should -BeGreaterThan 0
    }

    It 'returns $null for a drive letter nothing is mounted on instead of throwing' {
        $letter = (68..90 | ForEach-Object { [char]$_ } | Where-Object { -not (Test-Path -LiteralPath "${_}:\") } | Select-Object -Last 1)
        $info = & $script:module { param($p) Get-CargoToolsVolumeInfo -Path $p } "${letter}:\RustCache"
        $info | Should -BeNullOrEmpty
    }

    It 'resolves a relative path against PowerShell''s current location, not the process working directory' {
        # [IO.Path]::GetFullPath('cargo-target') uses the folder the process started in; Set-Location does not change it.
        # After Set-Location T:\RustCache the relative 'cargo-target' was measured on C:.
        $processDir = [System.IO.Directory]::GetCurrentDirectory()
        $here = (Get-Item -LiteralPath $TestDrive).FullName
        $here.TrimEnd('\') | Should -Not -Be $processDir.TrimEnd('\') -Because 'the test is vacuous if the process folder is already $TestDrive'
        Push-Location -LiteralPath $TestDrive
        try {
            $normalized = & $script:module { Get-CargoToolsNormalizedPath -Path 'cargo-target' }
            $info = & $script:module { Get-CargoToolsVolumeInfo -Path 'cargo-target' }
            $under = & $script:module { param($root) Test-CargoToolsPathUnder -Path 'cargo-target' -Root $root } $here
        } finally { Pop-Location }
        $normalized | Should -Be (Join-Path $here 'cargo-target')
        $info.Path | Should -Be $here.TrimEnd('\')
        $under | Should -BeTrue
    }

    It 'resolves a relative path differently from two different current locations (positive control)' {
        $a = Join-Path $TestDrive 'a'; $b = Join-Path $TestDrive 'b'
        New-Item -ItemType Directory -Path $a, $b -Force | Out-Null
        Push-Location -LiteralPath $a; try { $na = & $script:module { Get-CargoToolsNormalizedPath -Path 'cargo-target' } } finally { Pop-Location }
        Push-Location -LiteralPath $b; try { $nb = & $script:module { Get-CargoToolsNormalizedPath -Path 'cargo-target' } } finally { Pop-Location }
        $na | Should -Not -Be $nb
    }

    It 'follows a junction to a DIFFERENT volume and measures the volume that holds its target' -Skip:(-not $script:OtherVolumeRoot) {
        # The link lives on the TestDrive volume and points at the root of another fixed volume. DriveInfo, which only
        # looks at the drive letter of the path it is given, would report the link's own volume; GetDiskFreeSpaceEx and
        # GetVolumePathName follow the junction. Reverting to DriveInfo fails this test.
        $link = Join-Path $TestDrive 'link-to-other-volume'
        New-Item -ItemType Junction -Path $link -Target $script:OtherVolumeRoot | Out-Null
        try {
            $probe = { param($p) Get-CargoToolsVolumeInfo -Path $p }
            $own = & $script:module $probe $TestDrive
            $other = & $script:module $probe $script:OtherVolumeRoot
            $viaLink = & $script:module $probe (Join-Path $link 'cargo-target')
        } finally {
            # Remove the junction itself, non-recursively, BEFORE Pester deletes TestDrive: a recursive delete that
            # followed the link would walk the other volume.
            [System.IO.Directory]::Delete($link)
        }
        Test-Path -LiteralPath $script:OtherVolumeRoot | Should -BeTrue -Because 'removing the junction must not touch its target'
        $own.Volume | Should -Not -Be $other.Volume -Because 'the two volumes must differ for this test to mean anything'
        $viaLink.Volume | Should -Be $other.Volume
        $viaLink.Volume | Should -Not -Be $own.Volume
        $viaLink.FreeBytes | Should -BeGreaterThan 0
        # The free space is the other volume's, not the TestDrive volume's: they differ by far more than a build moves.
        [math]::Abs($viaLink.FreeBytes - $other.FreeBytes) | Should -BeLessThan ([math]::Abs($viaLink.FreeBytes - $own.FreeBytes) + 1GB)
    }

    It 'warns once, not on every call, when CargoTools.DiskSpace is unavailable and falls back to DriveInfo' {
        & $script:module { $script:DiskSpaceMissingWarned = $false }
        Mock Test-CargoToolsDiskSpaceAvailable -ModuleName CargoTools { $false }
        try {
            $out = & $script:module { $null = Get-CargoToolsVolumeInfo -Path $args[0]; $null = Get-CargoToolsVolumeInfo -Path $args[0] } $env:SystemDrive 3>&1
            $warnings = @($out | Where-Object { $_ -is [System.Management.Automation.WarningRecord] })
            $warnings.Count | Should -Be 1
            $warnings[0].Message | Should -Match 'CargoTools\.DiskSpace could not be loaded'
            # The fallback still measures the drive.
            (& $script:module { Get-CargoToolsVolumeInfo -Path $args[0] } $env:SystemDrive 3>$null).FreeBytes | Should -BeGreaterThan 0
        } finally { & $script:module { $script:DiskSpaceMissingWarned = $false } }
    }
}

Describe 'native helper loading when an older helper library is already loaded' {
    It 'still loads CargoTools.DiskSpace in a session that already holds CargoTools.ShellEscape' {
        # A long-lived session (an editor host, a service) can hold a CargoTools.ShellEscape from before DiskSpace
        # existed; a loaded type name cannot be redefined, so a loader that only checked ShellEscape would never load
        # DiskSpace and silently lose the junction-aware measurement. Run in a child so this session is untouched.
        $cache = Join-Path $TestDrive 'native-cache'
        $psd1 = Join-Path (Split-Path -Parent $PSScriptRoot) 'CargoTools.psd1'
        $script = @"
Add-Type -TypeDefinition 'namespace CargoTools { public static class ShellEscape { public static string Old() { return "old"; } } }'
Import-Module '$psd1' -Force
`$loaded = & (Get-Module CargoTools) { `$script:CargoToolsNativeLoad + '|' + `$script:CargoToolsDiskSpaceLoad }
`$free = [CargoTools.DiskSpace]::FreeBytes((Get-Location).Path)
"`$loaded|`$free"
"@
        $env:CARGOTOOLS_NATIVE_CACHE = $cache
        try { $out = & pwsh -NoProfile -Command $script 2>&1 } finally { [Environment]::SetEnvironmentVariable('CARGOTOOLS_NATIVE_CACHE', [NullString]::Value, 'Process') }
        $last = [string]($out | Select-Object -Last 1)
        $last | Should -Match '^present\|(cache|compiled-cache|inline)\|\d+$' -Because ($out | Out-String)
    }
}
Describe 'Invoke-CargoToolsIncrementalTrim' {
    BeforeEach {
        $script:root = Join-Path $TestDrive 'target'
        $script:oldInc = Join-Path $script:root 'debug\incremental\old-session'
        $script:newInc = Join-Path $script:root 'debug\incremental\new-session'
        $script:deps = Join-Path $script:root 'debug\deps'
        foreach ($d in $script:oldInc, $script:newInc, $script:deps) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
        Set-Content -LiteralPath (Join-Path $script:oldInc 'a.bin') -Value 'x'
        Set-Content -LiteralPath (Join-Path $script:newInc 'a.bin') -Value 'x'
        Set-Content -LiteralPath (Join-Path $script:deps 'libold.rlib') -Value 'x'
        (Get-Item -LiteralPath $script:oldInc).LastWriteTime = (Get-Date).AddDays(-10)
        (Get-Item -LiteralPath (Join-Path $script:oldInc 'a.bin')).LastWriteTime = (Get-Date).AddDays(-10)
        (Get-Item -LiteralPath (Join-Path $script:deps 'libold.rlib')).LastWriteTime = (Get-Date).AddDays(-30)
    }

    It 'removes only incremental session dirs older than the limit and leaves deps alone' {
        $r = & $script:module { param($t) Invoke-CargoToolsIncrementalTrim -TargetDir $t -OlderThanDays 2 } $script:root
        Test-Path -LiteralPath $script:oldInc | Should -BeFalse
        Test-Path -LiteralPath $script:newInc | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:deps 'libold.rlib') | Should -BeTrue
        @($r).Count | Should -Be 1
    }

    It 'removes nothing under -WhatIf' {
        & $script:module { param($t) Invoke-CargoToolsIncrementalTrim -TargetDir $t -OlderThanDays 2 -WhatIf } $script:root 6>$null | Out-Null
        Test-Path -LiteralPath $script:oldInc | Should -BeTrue
    }
}

Describe 'Invoke-CargoToolsDiskGuard' {
    BeforeEach {
        foreach ($name in 'CARGOTOOLS_DISK_GUARD', 'CARGOTOOLS_DISK_GUARD_MIN_FREE_GB', 'CARGOTOOLS_TARGET_OVERFLOW_DIRS', 'CARGOTOOLS_DISK_GUARD_TRIM') {
            [Environment]::SetEnvironmentVariable($name, [NullString]::Value, 'Process')
        }
        & $script:module { Clear-CargoToolsDiskGuardState; $script:LlmOutputMode = $false }
        $env:CARGO_TARGET_DIR = 'T:\RustCache\cargo-target'
        $env:CARGOTOOLS_TARGET_OVERFLOW_DIRS = 'K:\DevCache\cargotools-overflow\cargo-target'
        # A table the tests mutate between calls to simulate space being freed.
        $script:Free = @{ T = 0.1; K = 500 }
        $script:Probe = {
            param($path)
            # A $null entry in the table means the drive cannot be measured (unplugged, asleep).
            if ($path -like 'T:*') { if ($null -eq $script:Free.T) { $null } else { [pscustomobject]@{ Volume = 'VOL-T'; FreeBytes = [int64]($script:Free.T * 1GB); Path = $path } } }
            elseif ($path -like 'K:*') { if ($null -eq $script:Free.K) { $null } else { [pscustomobject]@{ Volume = 'VOL-K'; FreeBytes = [int64]($script:Free.K * 1GB); Path = $path } } }
            else { $null }
        }
    }
    AfterEach { Restore-TestEnv }

    function script:Invoke-Guard {
        & $script:module { param($p) Invoke-CargoToolsDiskGuard -CacheRoot 'T:\RustCache' -GetVolumeInfo $p -TestWritable { $true } } $script:Probe
    }

    It 'sets CARGO_TARGET_DIR for this process only when it reroutes' {
        $r = Invoke-Guard 3>$null
        $r.Action | Should -Be 'Reroute'
        $env:CARGO_TARGET_DIR | Should -Be 'K:\DevCache\cargotools-overflow\cargo-target'
        [Environment]::GetEnvironmentVariable('CARGO_TARGET_DIR', 'User') | Should -Not -Be 'K:\DevCache\cargotools-overflow\cargo-target'
    }

    It 'leaves CARGO_TARGET_DIR unchanged when space is ample (positive control)' {
        $script:Free.T = 500
        (Invoke-Guard).Action | Should -Be 'Ok'
        $env:CARGO_TARGET_DIR | Should -Be 'T:\RustCache\cargo-target'
    }

    It 'stays rerouted and warns on every call while the original target is still full' {
        $first = Invoke-Guard 3>&1
        $second = Invoke-Guard 3>&1
        $env:CARGO_TARGET_DIR | Should -Be 'K:\DevCache\cargotools-overflow\cargo-target'
        ($first | Where-Object { $_ -is [System.Management.Automation.WarningRecord] } | Out-String) | Should -Match 'overflow|K:'
        ($second | Where-Object { $_ -is [System.Management.Automation.WarningRecord] } | Out-String) | Should -Match 'overflow|K:'
        # The decision judged the ORIGINAL target on the second call, not the overflow dir the first call chose.
        (Invoke-Guard 3>$null).TargetDir | Should -Be 'T:\RustCache\cargo-target'
    }

    It 'returns to the original target as soon as it has room again' {
        $null = Invoke-Guard 3>$null
        $env:CARGO_TARGET_DIR | Should -Be 'K:\DevCache\cargotools-overflow\cargo-target'
        $script:Free.T = 500
        (Invoke-Guard).Action | Should -Be 'Ok'
        $env:CARGO_TARGET_DIR | Should -Be 'T:\RustCache\cargo-target'
        # And a later fill reroutes again, so the state was cleared and not stuck.
        $script:Free.T = 0.1
        (Invoke-Guard 3>$null).Action | Should -Be 'Reroute'
    }

    # Hysteresis: while rerouted, return to the original ONLY at or above the warning level (20 GB here).
    It 'stays on the overflow when the original is full and the overflow has shrunk to 15 GB (above the minimum, below the warning level)' {
        $null = Invoke-Guard 3>$null
        $overflow = 'K:\DevCache\cargotools-overflow\cargo-target'
        $env:CARGO_TARGET_DIR | Should -Be $overflow
        $script:Free.K = 15
        $r = Invoke-Guard 3>$null
        $r.Action | Should -Be 'Stay'
        $env:CARGO_TARGET_DIR | Should -Be $overflow -Because 'going back would put the build on the drive that is 0.1 GB from full'
        # Positive control: with the overflow below the minimum there is nowhere better to be than the original.
        $script:Free.K = 5
        $script:Free.T = 15
        $r2 = Invoke-Guard 3>$null
        $r2.Action | Should -Be 'Warn'
        $env:CARGO_TARGET_DIR | Should -Be 'T:\RustCache\cargo-target'
    }

    It 'stays on the overflow while the original drive is unplugged' {
        $null = Invoke-Guard 3>$null
        $overflow = 'K:\DevCache\cargotools-overflow\cargo-target'
        $script:Free.T = $null
        $r = Invoke-Guard 3>&1
        ($r | Where-Object { $_ -is [System.Management.Automation.WarningRecord] } | Out-String) | Should -Match 'cannot be measured'
        $env:CARGO_TARGET_DIR | Should -Be $overflow
        # And once T: is back with room, the build returns to it.
        $script:Free.T = 500
        (Invoke-Guard).Action | Should -Be 'Ok'
        $env:CARGO_TARGET_DIR | Should -Be 'T:\RustCache\cargo-target'
    }

    It 'does not flap when the original hovers around the minimum (9.9, 10.1, 9.9 GB)' {
        $overflow = 'K:\DevCache\cargotools-overflow\cargo-target'
        $script:Free.T = 9.9
        (Invoke-Guard 3>$null).Action | Should -Be 'Reroute'
        $env:CARGO_TARGET_DIR | Should -Be $overflow
        $script:Free.T = 10.1
        (Invoke-Guard 3>$null).Action | Should -Be 'Stay'
        $env:CARGO_TARGET_DIR | Should -Be $overflow -Because '10.1 GB is above the minimum but below the 20 GB warning level'
        $script:Free.T = 9.9
        (Invoke-Guard 3>$null).Action | Should -Be 'Stay'
        $env:CARGO_TARGET_DIR | Should -Be $overflow
        $script:Free.T = 20.5
        (Invoke-Guard).Action | Should -Be 'Ok'
        $env:CARGO_TARGET_DIR | Should -Be 'T:\RustCache\cargo-target'
    }

    It 'warns on every call while it stays' {
        $null = Invoke-Guard 3>$null
        $script:Free.T = 15
        foreach ($i in 1..2) {
            $w = Invoke-Guard 3>&1
            @($w | Where-Object { $_ -is [System.Management.Automation.WarningRecord] }).Count | Should -BeGreaterThan 0
        }
    }
    It 'drops the sticky state when the caller sets another CARGO_TARGET_DIR meanwhile' {
        $null = Invoke-Guard 3>$null
        $env:CARGO_TARGET_DIR = 'T:\RustCache\caller-choice'
        $script:Free.T = 500
        (Invoke-Guard).TargetDir | Should -Be 'T:\RustCache\caller-choice'
        $env:CARGO_TARGET_DIR | Should -Be 'T:\RustCache\caller-choice'
    }

    It 'warns about a configured target that cannot be measured instead of skipping silently' {
        $env:CARGO_TARGET_DIR = 'Z:\RustCache\cargo-target'
        $r = Invoke-Guard 3>&1
        ($r | Where-Object { $_ -is [System.Management.Automation.WarningRecord] } | Out-String) | Should -Match 'cannot be measured'
    }

    It 'names each skipped overflow candidate in the verbose stream' {
        $env:CARGOTOOLS_TARGET_OVERFLOW_DIRS = 'Q:\absent\t;K:\DevCache\cargotools-overflow\cargo-target'
        $out = & $script:module { param($p) Invoke-CargoToolsDiskGuard -CacheRoot 'T:\RustCache' -GetVolumeInfo $p -TestWritable { $true } -Verbose 4>&1 3>$null } $script:Probe
        ($out | Where-Object { $_ -is [System.Management.Automation.VerboseRecord] } | Out-String) | Should -Match "overflow candidate skipped: 'Q:"
    }

    It 'warns on an invalid CARGOTOOLS_DISK_GUARD_MIN_FREE_GB and uses the default' {
        $script:Free.T = 500
        $env:CARGOTOOLS_DISK_GUARD_MIN_FREE_GB = 'lots'
        $out = Invoke-Guard 3>&1
        ($out | Where-Object { $_ -is [System.Management.Automation.WarningRecord] } | Out-String) | Should -Match 'not a positive number'
        # Positive control: a valid value gives no such warning.
        $env:CARGOTOOLS_DISK_GUARD_MIN_FREE_GB = '5'
        (Invoke-Guard 3>&1 | Where-Object { $_ -is [System.Management.Automation.WarningRecord] }) | Should -BeNullOrEmpty
    }

    It 'does nothing when CARGOTOOLS_DISK_GUARD=0' {
        $env:CARGOTOOLS_DISK_GUARD = '0'
        (Invoke-Guard).Action | Should -Be 'Disabled'
        $env:CARGO_TARGET_DIR | Should -Be 'T:\RustCache\cargo-target'
    }

    It 'writes the decision to the --llm status stream when LLM output is on, and only then' {
        Mock Write-CargoStatus -ModuleName CargoTools {}
        Mock Write-LlmJson -ModuleName CargoTools {}
        & $script:module { $script:LlmOutputMode = $true }
        $null = Invoke-Guard 3>$null
        Should -Invoke Write-CargoStatus -ModuleName CargoTools -ParameterFilter { $Phase -eq 'DiskGuard' -and $Type -eq 'Warning' }
        Should -Invoke Write-LlmJson -ModuleName CargoTools -ParameterFilter { $Data['phase'] -eq 'DiskGuard' -and $Data['event'] -eq 'decision' -and $Data['action'] -eq 'Reroute' }
        & $script:module { $script:LlmOutputMode = $false; Clear-CargoToolsDiskGuardState }
        $env:CARGO_TARGET_DIR = 'T:\RustCache\cargo-target'
        $null = Invoke-Guard 3>$null
        Should -Invoke Write-CargoStatus -ModuleName CargoTools -Times 1 -Exactly -ParameterFilter { $Phase -eq 'DiskGuard' }
        Should -Invoke Write-LlmJson -ModuleName CargoTools -Times 1 -Exactly -ParameterFilter { $Data['phase'] -eq 'DiskGuard' }
    }

    It 'emits a valid structured DiskGuard NDJSON decision event for Ok, Reroute, Stay, Blocked and Unmeasured in --llm mode' {
        & $script:module { $script:LlmOutputMode = $true }

        # Reroute
        $rerouteOut = & $script:module { param($p) Invoke-CargoToolsDiskGuard -CacheRoot 'T:\RustCache' -GetVolumeInfo $p -TestWritable { $true } } $script:Probe 3>$null 6>&1
        $rerouteLines = @($rerouteOut | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { $_.MessageData.ToString() } | Where-Object { $_ -like '{*' })
        $rerouteDecision = @($rerouteLines | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.phase -eq 'DiskGuard' -and $_.event -eq 'decision' })[0]
        $rerouteDecision.action | Should -Be 'Reroute'
        $rerouteDecision.target_dir | Should -Be 'T:\RustCache\cargo-target'
        $rerouteDecision.new_target_dir | Should -Be 'K:\DevCache\cargotools-overflow\cargo-target'
        $rerouteDecision.free_bytes | Should -Be ([int64](0.1 * 1GB))
        $rerouteDecision.reason | Should -Match 'using .*K:'

        # Stay
        $stayOut = & $script:module { param($p) Invoke-CargoToolsDiskGuard -CacheRoot 'T:\RustCache' -GetVolumeInfo $p -TestWritable { $true } } $script:Probe 3>$null 6>&1
        $stayDecision = @($stayOut | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { $_.MessageData.ToString() } | Where-Object { $_ -like '{*' } | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.event -eq 'decision' })[0]
        $stayDecision.action | Should -Be 'Stay'
        $stayDecision.new_target_dir | Should -Be 'K:\DevCache\cargotools-overflow\cargo-target'

        # Ok
        $script:Free.T = 500
        $okOut = & $script:module { param($p) Invoke-CargoToolsDiskGuard -CacheRoot 'T:\RustCache' -GetVolumeInfo $p -TestWritable { $true } } $script:Probe 6>&1
        $okDecision = @($okOut | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { $_.MessageData.ToString() } | Where-Object { $_ -like '{*' } | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.event -eq 'decision' })[0]
        $okDecision.action | Should -Be 'Ok'
        $okDecision.target_dir | Should -Be 'T:\RustCache\cargo-target'
        $okDecision.new_target_dir | Should -BeNullOrEmpty
        $okDecision.free_bytes | Should -Be ([int64](500 * 1GB))

        # Blocked
        $script:Free.T = 0.1
        $script:Free.K = 5
        $blockedOut = & $script:module { param($p) Invoke-CargoToolsDiskGuard -CacheRoot 'T:\RustCache' -GetVolumeInfo $p -TestWritable { $true } } $script:Probe 3>$null 6>&1
        $blockedDecision = @($blockedOut | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { $_.MessageData.ToString() } | Where-Object { $_ -like '{*' } | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.event -eq 'decision' })[0]
        $blockedDecision.action | Should -Be 'Blocked'

        # Unmeasured
        $env:CARGO_TARGET_DIR = 'Z:\RustCache\cargo-target'
        $unmeasuredOut = & $script:module { param($p) Invoke-CargoToolsDiskGuard -CacheRoot 'T:\RustCache' -GetVolumeInfo $p -TestWritable { $true } } $script:Probe 3>$null 6>&1
        $unmeasuredDecision = @($unmeasuredOut | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { $_.MessageData.ToString() } | Where-Object { $_ -like '{*' } | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.event -eq 'decision' })[0]
        $unmeasuredDecision.action | Should -Be 'Unmeasured'
        $unmeasuredDecision.free_bytes | Should -BeNullOrEmpty
    }
}

Describe 'sticky reroute survives a module re-import and a child process' {
    BeforeEach {
        foreach ($name in 'CARGOTOOLS_DISK_GUARD', 'CARGOTOOLS_DISK_GUARD_MIN_FREE_GB', 'CARGOTOOLS_DISK_GUARD_TRIM') {
            [Environment]::SetEnvironmentVariable($name, [NullString]::Value, 'Process')
        }
        & $script:module { Clear-CargoToolsDiskGuardState }
        $env:CARGO_TARGET_DIR = 'T:\RustCache\cargo-target'
        $env:CARGOTOOLS_TARGET_OVERFLOW_DIRS = 'K:\DevCache\cargotools-overflow\cargo-target'
        $script:Free = @{ T = 0.1; K = 500 }
        $script:Probe = {
            param($path)
            if ($path -like 'T:*') { [pscustomobject]@{ Volume = 'VOL-T'; FreeBytes = [int64]($script:Free.T * 1GB); Path = $path } }
            elseif ($path -like 'K:*') { [pscustomobject]@{ Volume = 'VOL-K'; FreeBytes = [int64]($script:Free.K * 1GB); Path = $path } }
            else { $null }
        }
    }
    AfterEach { Restore-TestEnv }

    It 'still judges the original target after Import-Module -Force and returns to it when it has room' {
        $first = & (Get-Module CargoTools) { param($p) Invoke-CargoToolsDiskGuard -CacheRoot 'T:\RustCache' -GetVolumeInfo $p -TestWritable { $true } } $script:Probe 3>$null
        $first.Action | Should -Be 'Reroute'

        # The documented pattern: re-import in the same process. Module state is reset; the environment is not.
        Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'CargoTools.psd1') -Force
        $script:module = Get-Module CargoTools

        $again = & $script:module { param($p) Invoke-CargoToolsDiskGuard -CacheRoot 'T:\RustCache' -GetVolumeInfo $p -TestWritable { $true } } $script:Probe 3>&1
        ($again | Where-Object { $_ -is [System.Management.Automation.WarningRecord] } | Out-String) | Should -Match '0\.1 GB free'
        $env:CARGO_TARGET_DIR | Should -Be 'K:\DevCache\cargotools-overflow\cargo-target'

        $script:Free.T = 500
        $back = & $script:module { param($p) Invoke-CargoToolsDiskGuard -CacheRoot 'T:\RustCache' -GetVolumeInfo $p -TestWritable { $true } } $script:Probe
        $back.Action | Should -Be 'Ok'
        $env:CARGO_TARGET_DIR | Should -Be 'T:\RustCache\cargo-target'
        [Environment]::GetEnvironmentVariable('CARGOTOOLS_DISK_GUARD_ORIGINAL_TARGET', 'Process') | Should -BeNullOrEmpty
    }

    It 'hands the original target to a child process through the environment' {
        $null = & $script:module { param($p) Invoke-CargoToolsDiskGuard -CacheRoot 'T:\RustCache' -GetVolumeInfo $p -TestWritable { $true } } $script:Probe 3>$null
        $seen = pwsh -NoProfile -Command '$env:CARGOTOOLS_DISK_GUARD_ORIGINAL_TARGET; $env:CARGO_TARGET_DIR'
        $seen[0] | Should -Be 'T:\RustCache\cargo-target'
        $seen[1] | Should -Be 'K:\DevCache\cargotools-overflow\cargo-target'
    }
}

Describe 'Initialize-CargoEnv runs the guard' {
    BeforeEach {
        # Initialize-CargoEnv runs for real; machine lookups and every directory creation are replaced, so no
        # drive is touched and no sccache server is contacted. Same pattern as the wrapper-spelling tests.
        $script:SavedForInit = @{}
        Get-ChildItem Env: | ForEach-Object { $script:SavedForInit[$_.Name] = $_.Value }
        $env:CARGOTOOLS_DISABLE_GLOBAL_RUSTFMT_SYNC = '1'
        $env:CARGO_HOME = Join-Path $TestDrive 'cargo'
        $env:RUSTUP_HOME = Join-Path $TestDrive 'rustup'
        $env:SCCACHE_DISABLE = '1'
        foreach ($name in 'CARGOTOOLS_DISK_GUARD', 'CARGOTOOLS_DISK_GUARD_TRIM') { [Environment]::SetEnvironmentVariable($name, [NullString]::Value, 'Process') }
        $script:CacheRootForTest = Join-Path $TestDrive 'RustCache'
        $env:CARGO_TARGET_DIR = Join-Path $script:CacheRootForTest 'cargo-target'
        $env:CARGOTOOLS_TARGET_OVERFLOW_DIRS = 'K:\DevCache\cargotools-overflow\cargo-target'
        & $script:module { Clear-CargoToolsDiskGuardState }
        Mock Ensure-MsvcEnv -ModuleName CargoTools {}
        Mock Ensure-Directory -ModuleName CargoTools {}
        Mock Resolve-CacheRoot -ModuleName CargoTools { $TestDrive }
        Mock Get-MachineConfig -ModuleName CargoTools { @{ CacheRoot = (Join-Path $TestDrive 'RustCache') } }
        Mock Resolve-FreeSccachePort -ModuleName CargoTools { param($DesiredPort) $DesiredPort }
        # No drive is touched: the real probe would create the overflow folder on K:.
        Mock Test-CargoToolsDirectoryWritable -ModuleName CargoTools { $true }
    }
    AfterEach {
        Restore-EnvFromSnapshot -Saved $script:SavedForInit -Names @((Get-ChildItem Env:).Name + $script:SavedForInit.Keys | Sort-Object -Unique)
    }

    It 'points CARGO_TARGET_DIR at the overflow dir before the directory is created when the volume is full' {
        $full = $env:CARGO_TARGET_DIR
        Mock Get-CargoToolsVolumeInfo -ModuleName CargoTools { param($Path) if ($Path -like 'K:*') { [pscustomobject]@{ Volume = 'VOL-K'; FreeBytes = [int64]500GB; Path = $Path } } else { [pscustomobject]@{ Volume = 'VOL-OTHER'; FreeBytes = [int64]50MB; Path = $Path } } }
        Initialize-CargoEnv -CacheRoot $script:CacheRootForTest 3>$null
        $env:CARGO_TARGET_DIR | Should -Be 'K:\DevCache\cargotools-overflow\cargo-target'
        Should -Invoke Ensure-Directory -ModuleName CargoTools -ParameterFilter { $Path -eq 'K:\DevCache\cargotools-overflow\cargo-target' }
        Should -Not -Invoke Ensure-Directory -ModuleName CargoTools -ParameterFilter { $Path -eq $full }
    }

    It 'keeps CARGO_TARGET_DIR when the volume has room (positive control)' {
        $keep = $env:CARGO_TARGET_DIR
        Mock Get-CargoToolsVolumeInfo -ModuleName CargoTools { param($Path) [pscustomobject]@{ Volume = 'VOL-ANY'; FreeBytes = [int64]500GB; Path = $Path } }
        Initialize-CargoEnv -CacheRoot $script:CacheRootForTest 3>$null
        $env:CARGO_TARGET_DIR | Should -Be $keep
    }
}

Describe 'test environment hygiene' {
    It 'Restore-EnvFromSnapshot removes variables that were not set instead of leaving them empty' {
        # Regression guard for the CI failure: SetEnvironmentVariable(name, $null) leaves "" on PowerShell 7.6, and an
        # empty CARGO_BUILD_JOBS broke Invoke-CargoWrapper.ExitStatus.Tests.ps1. This test uses the same helper the
        # guard tests use for cleanup, so reverting it to $null makes this fail on 7.6.
        $names = 'CARGOTOOLS_HYGIENE_PROBE_A', 'CARGOTOOLS_HYGIENE_PROBE_B'
        foreach ($n in $names) { [Environment]::SetEnvironmentVariable($n, 'x', 'Process') }
        Restore-EnvFromSnapshot -Saved @{ CARGOTOOLS_HYGIENE_PROBE_B = 'kept' } -Names $names
        Test-Path 'Env:CARGOTOOLS_HYGIENE_PROBE_A' | Should -BeFalse -Because 'a variable that was unset must be removed, not left as ""'
        $env:CARGOTOOLS_HYGIENE_PROBE_B | Should -Be 'kept'
        Restore-EnvFromSnapshot -Saved @{} -Names $names
        Test-Path 'Env:CARGOTOOLS_HYGIENE_PROBE_B' | Should -BeFalse
    }

    It 'the guard tests add no variable (not even an empty one) to the process environment' {
        # Runs last in this file: every variable present now was present before the file ran, or is a Pester/session
        # variable that existed before. Empty strings are the signature of the 7.6 $null bug.
        $empty = @(Get-ChildItem Env: | Where-Object { $_.Value -eq '' -and $_.Name -like 'CARGO*' })
        $empty.Name | Should -BeNullOrEmpty
    }
}