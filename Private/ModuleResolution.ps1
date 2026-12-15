# Which CargoTools copy will PowerShell load, and could another one win?
#
# PowerShell puts [MyDocuments]\PowerShell\Modules (and, for Windows PowerShell 5.1, \WindowsPowerShell\Modules) on
# PSModulePath ahead of $env:LOCALAPPDATA\PowerShell\Modules. On these hosts Documents is redirected to OneDrive, so
# a CargoTools folder there is synced to every host and, once its manifest is restored, shadows the maintained copy
# without any warning. tools/Test-CargoToolsInstall.ps1 checks this from outside; this file lets the module check
# itself (Test-BuildEnvironment). docs/troubleshooting.md, "Module resolution", describes the findings.

$script:ModuleVersionPattern = 'ModuleVersion\s*=\s*[''"]([^''"]+)[''"]'

function Get-CargoToolsSyncedRoot {
    <#
    .SYNOPSIS
    Folders a cloud-sync client may replace or restore: the Documents folder and the OneDrive roots.
    #>
    [CmdletBinding()]
    param()
    $roots = [System.Collections.Generic.List[string]]::new()
    $docs = $null
    try { $docs = [Environment]::GetFolderPath('MyDocuments') } catch { $docs = $null }
    foreach ($r in @($docs, $env:OneDrive, $env:OneDriveCommercial, $env:OneDriveConsumer)) {
        if ($r -and -not $roots.Contains($r)) { $roots.Add($r) }
    }
    return , $roots.ToArray()
}

function ConvertTo-CargoToolsComparablePath {
    param([string]$Path)
    if (-not $Path) { return '' }
    try { $full = [System.IO.Path]::GetFullPath($Path) } catch { $full = $Path }
    return $full.TrimEnd('\', '/').ToLowerInvariant()
}

function Resolve-CargoToolsLinkTarget {
    # A junction or symbolic link is the folder it points at, so a link to the maintained checkout is not a second copy.
    param([string]$Path)
    $current = $Path
    for ($i = 0; $i -lt 8; $i++) {
        $item = Get-Item -LiteralPath $current -Force -ErrorAction SilentlyContinue
        if (-not $item -or -not $item.LinkType -or -not $item.Target) { break }
        $target = @($item.Target)[0]
        if (-not [System.IO.Path]::IsPathRooted($target)) { $target = Join-Path (Split-Path -Parent $current) $target }
        $current = $target
    }
    return $current
}

function Test-CargoToolsModulePathUnder {
    # Not Test-CargoToolsPathUnder: DiskSpaceGuard.ps1 owns that name, and a second definition here replaced it
    # (the module dot-sources Private/ in name order). Tests/ModuleStructure.Tests.ps1 guards against a repeat.
    param([string]$Path, [string[]]$Root)
    $p = ConvertTo-CargoToolsComparablePath $Path
    foreach ($r in $Root) {
        $c = ConvertTo-CargoToolsComparablePath $r
        if ($c -and ($p -eq $c -or $p.StartsWith($c + '\'))) { return $true }
    }
    return $false
}

function Get-CargoToolsModuleCandidate {
    <#
    .SYNOPSIS
    Every CargoTools folder directly under an entry of PSModulePath, in search order, with or without a manifest.
    #>
    [CmdletBinding()]
    param(
        [string]$ModulePath = $env:PSModulePath,
        [string[]]$SyncedRoot = (Get-CargoToolsSyncedRoot)
    )
    $order = 0
    $seen = @{}
    foreach ($entry in @($ModulePath -split ';' | Where-Object { $_ })) {
        $order++
        $folder = Join-Path $entry 'CargoTools'
        if (-not (Test-Path -LiteralPath $folder)) { continue }
        $resolved = Resolve-CargoToolsLinkTarget -Path $folder
        $manifest = Join-Path $resolved 'CargoTools.psd1'
        if (-not (Test-Path -LiteralPath $manifest)) {
            # A versioned layout: CargoTools\<version>\CargoTools.psd1
            $versioned = @(Get-ChildItem -LiteralPath $resolved -Directory -ErrorAction SilentlyContinue |
                Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'CargoTools.psd1') } | Select-Object -Last 1)
            if ($versioned.Count -gt 0) { $manifest = Join-Path $versioned[0].FullName 'CargoTools.psd1' }
        }
        $hasManifest = Test-Path -LiteralPath $manifest
        $version = ''
        if ($hasManifest) {
            # Read the text instead of importing the manifest: importing runs nothing here, and Import-PowerShellDataFile is
            # not available in every Windows PowerShell 5.1 session.
            try {
                $m = [regex]::Match([System.IO.File]::ReadAllText($manifest), $script:ModuleVersionPattern)
                if ($m.Success) { $version = $m.Groups[1].Value }
            } catch { $version = '' }
        }
        # A copy is counted once however many PSModulePath spellings reach it.
        $key = ConvertTo-CargoToolsComparablePath $resolved
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        [pscustomobject]@{
            Order       = $order
            PathEntry   = $entry
            Path        = $folder
            Resolved    = $resolved
            IsLink      = ((ConvertTo-CargoToolsComparablePath $folder) -ne $key)
            HasManifest = $hasManifest
            Version     = $version
            Synced      = (Test-CargoToolsModulePathUnder -Path $folder -Root $SyncedRoot)
        }
    }
}

function Test-CargoToolsModuleResolution {
    <#
    .SYNOPSIS
    Reports another CargoTools that is earlier on PSModulePath, or sits where a cloud-sync client controls it.
    .DESCRIPTION
    Each finding names both folders. Findings:
      Shadowed     a copy with a manifest comes earlier on PSModulePath than the loaded one, so a new session loads it.
      SyncedCopy   a copy sits under Documents or OneDrive. Without a manifest it is inert today; a sync that restores
                   the manifest makes it win on every host.
      LoadedSynced the loaded copy itself is under Documents or OneDrive; install to $env:LOCALAPPDATA\PowerShell\Modules.
    A link to the loaded copy is the same copy and is not reported. Nothing is deleted or changed.
    #>
    [CmdletBinding()]
    param(
        [string]$ModulePath = $env:PSModulePath,
        [string]$LoadedBase = (Split-Path -Parent $PSScriptRoot),
        [string[]]$SyncedRoot = (Get-CargoToolsSyncedRoot)
    )
    $loaded = ConvertTo-CargoToolsComparablePath (Resolve-CargoToolsLinkTarget -Path $LoadedBase)
    $candidates = @(Get-CargoToolsModuleCandidate -ModulePath $ModulePath -SyncedRoot $SyncedRoot)
    $self = $candidates | Where-Object { (ConvertTo-CargoToolsComparablePath $_.Resolved) -eq $loaded } | Select-Object -First 1
    $findings = [System.Collections.Generic.List[object]]::new()

    if (Test-CargoToolsModulePathUnder -Path $loaded -Root $SyncedRoot) {
        $findings.Add([pscustomobject]@{ Kind = 'LoadedSynced'; Message = "The loaded CargoTools ($LoadedBase) is under a synced folder (Documents or OneDrive). Install it under $env:LOCALAPPDATA\PowerShell\Modules instead." })
    }
    foreach ($c in $candidates) {
        if ((ConvertTo-CargoToolsComparablePath $c.Resolved) -eq $loaded) { continue }
        $earlier = (-not $self) -or ($c.Order -lt $self.Order)
        if ($c.HasManifest -and $earlier) {
            $findings.Add([pscustomobject]@{ Kind = 'Shadowed'; Message = "CargoTools $($c.Version) at $($c.Path) is earlier on PSModulePath than the loaded copy at $LoadedBase; a new session loads it." })
        } elseif ($c.Synced) {
            $state = if ($c.HasManifest) { "has a manifest (version $($c.Version))" } else { 'has no manifest' }
            $findings.Add([pscustomobject]@{ Kind = 'SyncedCopy'; Message = "CargoTools at $($c.Path) sits under a synced folder and $state; if a sync restores a manifest it comes before the loaded copy at $LoadedBase. Remove it by hand on one host; deletes there sync everywhere." })
        }
    }
    return [pscustomobject]@{
        LoadedBase = $LoadedBase
        Candidates = $candidates
        Findings   = @($findings)
        Ok         = ($findings.Count -eq 0)
    }
}
