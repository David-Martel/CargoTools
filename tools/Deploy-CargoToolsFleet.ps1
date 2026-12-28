<#
.SYNOPSIS
Deploys or repairs a CargoTools checkout on this Windows host without OneDrive shadowing.

.DESCRIPTION
1. Optionally fast-forwards the canonical git checkout (default C:\codedev\CargoTools).
2. Ensures $env:LOCALAPPDATA\PowerShell\Modules\CargoTools is a Junction to the canonical checkout
   (backing up any duplicate directory clone first to ~\.machine\backups\ps-modules\).
3. Never creates junctions or links into OneDrive-synced module folders.
4. With -CleanOneDriveDebris, checks that OneDrive\Documents\PowerShell\Modules\CargoTools is NOT
   a link and has NO named module entry point (.psd1/.psm1/etc.), backs it up to
   ~\.machine\backups\ps-modules\, and removes the dead cloud debris directory.
5. Runs tools/Install-Wrappers.ps1 -Force and validates with tools/Test-CargoToolsInstall.ps1.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$RepoPath = 'C:\codedev\CargoTools',
    [switch]$SkipPull,
    [switch]$CleanOneDriveDebris,
    [switch]$SkipWrappers,
    [switch]$NoFetch
)

$ErrorActionPreference = 'Stop'

function Test-HasNamedEntryPoint([string]$Folder) {
    foreach ($ext in '.psd1', '.psm1', '.cdxml', '.xaml', '.ni.dll', '.dll', '.exe') {
        if (Test-Path -LiteralPath (Join-Path $Folder "CargoTools$ext") -PathType Leaf) { return $true }
    }
    foreach ($sub in Get-ChildItem -LiteralPath $Folder -Directory -Force -ErrorAction SilentlyContinue) {
        if (($sub.Name -as [version]) -and (Test-Path -LiteralPath (Join-Path $sub.FullName 'CargoTools.psd1') -PathType Leaf)) {
            return $true
        }
    }
    return $false
}

$repoResolved = try { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($RepoPath) } catch { $RepoPath }
$repoFull = [System.IO.Path]::GetFullPath($repoResolved).TrimEnd('\', '/')
$odRoots = @($env:OneDrive, $env:OneDriveCommercial, $env:OneDriveConsumer) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { [System.IO.Path]::GetFullPath($_).TrimEnd('\', '/') }
$inOneDrive = ($repoFull -match '(^|[\\/])OneDrive([\\/]|$)') -or (@($odRoots | Where-Object { $repoFull.StartsWith("$_\", [StringComparison]::OrdinalIgnoreCase) -or [string]::Equals($repoFull, $_, [StringComparison]::OrdinalIgnoreCase) }).Count -gt 0)
if ($inOneDrive) {
    throw "Refusing to use OneDrive-synced path '$repoFull' as canonical CargoTools RepoPath."
}
if (-not (Test-Path -LiteralPath (Join-Path $repoFull 'CargoTools.psd1') -PathType Leaf)) {
    throw "CargoTools checkout missing at '$repoFull'"
}

if (-not $SkipPull -and $PSCmdlet.ShouldProcess($repoFull, 'git pull --ff-only origin main')) {
    $headBefore = (& git -C $repoFull rev-parse HEAD 2>$null | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) { throw "git rev-parse HEAD failed in $repoFull" }
    git -C $repoFull fetch --quiet origin main
    if ($LASTEXITCODE -ne 0) { throw "git fetch origin main failed in $repoFull" }
    git -C $repoFull pull --ff-only origin main
    if ($LASTEXITCODE -ne 0) { throw "git pull --ff-only failed in $repoFull" }
    $headAfter = (& git -C $repoFull rev-parse HEAD 2>$null | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) { throw "git rev-parse HEAD failed after pull in $repoFull" }
    if ($headBefore -and $headAfter -and $headBefore -ne $headAfter) {
        Write-Output "[RELOAD] CargoTools updated ($($headBefore.Substring(0, [Math]::Min(7, $headBefore.Length))) -> $($headAfter.Substring(0, [Math]::Min(7, $headAfter.Length)))); re-running updated Deploy-CargoToolsFleet.ps1"
        $reloadParams = @{
            RepoPath             = $repoFull
            SkipPull             = $true
            CleanOneDriveDebris  = [bool]$CleanOneDriveDebris
            SkipWrappers         = [bool]$SkipWrappers
            NoFetch              = [bool]$NoFetch
        }
        & (Join-Path $repoFull 'tools\Deploy-CargoToolsFleet.ps1') @reloadParams
        exit $LASTEXITCODE
    }
}

$backupRoot = Join-Path $env:USERPROFILE '.machine\backups\ps-modules'
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'

$localModules = Join-Path $env:LOCALAPPDATA 'PowerShell\Modules'
$localLink = Join-Path $localModules 'CargoTools'
$localLinkFull = [System.IO.Path]::GetFullPath($localLink).TrimEnd('\', '/')
if (-not (Test-Path -LiteralPath $localModules)) {
    New-Item -ItemType Directory -Path $localModules -Force | Out-Null
}

$needJunction = $true
if ([string]::Equals($localLinkFull, $repoFull, [StringComparison]::OrdinalIgnoreCase)) {
    $needJunction = $false
    Write-Output "[OK] Canonical checkout already lives at $repoFull"
} else {
    $existing = Get-Item -LiteralPath $localLink -Force -ErrorAction SilentlyContinue
    if ($existing) {
        $isLink = ($existing.LinkType -eq 'Junction' -or $existing.LinkType -eq 'SymbolicLink')
        $rawTarget = if ($isLink -and $existing.Target) { (@($existing.Target)[0]) -replace '^\\\\\?\\', '' } else { '' }
        $target = if ($rawTarget) { [System.IO.Path]::GetFullPath($rawTarget).TrimEnd('\', '/') } else { '' }
        if ($isLink -and [string]::Equals($target, $repoFull, [StringComparison]::OrdinalIgnoreCase)) {
            $needJunction = $false
            Write-Output "[OK] Junction already points to $repoFull"
        } elseif ($PSCmdlet.ShouldProcess($localLink, 'Backup and replace with Junction to canonical checkout')) {
            New-Item -ItemType Directory -Path $backupRoot -Force | Out-Null
            $bak = Join-Path $backupRoot "CargoTools-local-$stamp"
            Move-Item -LiteralPath $localLink -Destination $bak
            Write-Output "[BACKUP] Moved previous local CargoTools copy to $bak"
        }
    }
}

if ($needJunction -and $PSCmdlet.ShouldProcess($localLink, "Create Junction -> $repoFull")) {
    New-Item -ItemType Junction -Path $localLink -Target $repoFull | Out-Null
    Write-Output "[OK] Created Junction $localLink -> $repoFull"
}

if ($CleanOneDriveDebris) {
    $odCandidates = @(
        (Join-Path $env:USERPROFILE 'OneDrive\Documents\PowerShell\Modules\CargoTools'),
        (Join-Path $env:USERPROFILE 'OneDrive\Documents\WindowsPowerShell\Modules\CargoTools')
    )
    foreach ($od in $odCandidates) {
        if (-not (Test-Path -LiteralPath $od)) { continue }
        $odItem = Get-Item -LiteralPath $od -Force
        $isReparse = [bool]($odItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint)
        if ($odItem.LinkType -eq 'Junction' -or $odItem.LinkType -eq 'SymbolicLink' -or $isReparse) {
            Write-Warning "[SKIP] Refusing to remove reparse/linked path '$od' (LinkType=$($odItem.LinkType), ReparsePoint=$isReparse)."
            continue
        }
        if (Test-HasNamedEntryPoint $od) {
            Write-Warning "[SKIP] '$od' contains a named module entry point; inspect manually before removing."
            continue
        }
        if ($PSCmdlet.ShouldProcess($od, 'Backup and remove incomplete OneDrive CargoTools debris')) {
            New-Item -ItemType Directory -Path $backupRoot -Force | Out-Null
            $bak = Join-Path $backupRoot "CargoTools-onedrive-debris-$stamp"
            Move-Item -LiteralPath $od -Destination $bak
            Write-Output "[CLEAN] Moved incomplete OneDrive debris '$od' -> '$bak'"
        }
    }
}

if (-not $SkipWrappers -and $PSCmdlet.ShouldProcess($env:USERPROFILE, 'Install CargoTools wrappers')) {
    & (Join-Path $repoFull 'tools\Install-Wrappers.ps1') -Force
}

if (-not $WhatIfPreference) {
    $checkParams = @{}
    if ($NoFetch) { $checkParams['NoFetch'] = $true }
    & (Join-Path $repoFull 'tools\Test-CargoToolsInstall.ps1') @checkParams
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}
