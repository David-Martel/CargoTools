function Install-CargoAccelerationToolset {
<#
.SYNOPSIS
Installs CargoTools' curated Rust acceleration and diagnostics toolset.
.DESCRIPTION
Installs missing tools from the CargoTools catalog using cargo-binstall, winget,
rustup, or cargo install as appropriate. Existing commands are skipped unless
-Force is supplied.
#>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [ValidateSet('Core', 'Profiling', 'Deep', 'All')]
        [string]$Profile = 'Deep',

        [switch]$Force,

        [switch]$PassThru
    )

    $tools = @(Get-CargoAccelerationToolCatalog -Profile $Profile)
    $results = New-Object System.Collections.Generic.List[object]
    # cargo-binstall's --disable-telemetry uses clap's bool value_parser (accepts only
    # "true"/"false" via its env binding); '1' fails with "invalid value '1' for
    # '--disable-telemetry' [possible values: true, false].
    $env:BINSTALL_DISABLE_TELEMETRY = 'true'

    $cargoBinstall = Find-CargoCommandPath -Name 'cargo-binstall'
    $cargo = Find-CargoCommandPath -Name 'cargo'
    $rustup = Find-CargoCommandPath -Name 'rustup'
    $winget = Find-CargoCommandPath -Name 'winget'

    $installedComponents = @()
    if ($rustup) {
        $installedComponents = @(& $rustup component list --installed 2>$null | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    }

    function Test-RustupComponentPresent([string]$PackageName, [string[]]$Installed) {
        $pattern = '^' + [regex]::Escape($PackageName) + '(-|\s|$)'
        return (@($Installed | Where-Object { $_ -match $pattern }).Count -gt 0)
    }

    foreach ($tool in $tools) {
        $existingPath = if ($tool.Manager -eq 'RustupComponent') {
            if (Test-RustupComponentPresent -PackageName $tool.Package -Installed $installedComponents) { "rustup-component:$($tool.Package)" } else { $null }
        } else {
            Find-CargoCommandPath -Name $tool.Command -BypassCache
        }
        if ($existingPath -and -not $Force) {
            $results.Add([pscustomobject]@{
                Name = $tool.Name
                Command = $tool.Command
                Manager = $tool.Manager
                Status = 'present'
                Path = $existingPath
                ExitCode = 0
            })
            continue
        }

        $status = 'skipped'
        $exitCode = $null
        $path = $existingPath

        if ($PSCmdlet.ShouldProcess($tool.Name, "Install via $($tool.Manager)")) {
            switch ($tool.Manager) {
                'Binstall' {
                    if (-not $cargoBinstall) {
                        $status = 'missing cargo-binstall'
                        $exitCode = 127
                        break
                    }
                    & $cargoBinstall --no-confirm --locked $tool.Package
                    $exitCode = $LASTEXITCODE
                    $status = if ($exitCode -eq 0) { 'installed' } else { 'failed' }
                }
                'CargoInstall' {
                    if (-not $cargo) {
                        $status = 'missing cargo'
                        $exitCode = 127
                        break
                    }
                    & $cargo install $tool.Package --locked
                    $exitCode = $LASTEXITCODE
                    $status = if ($exitCode -eq 0) { 'installed' } else { 'failed' }
                }
                'Winget' {
                    if (-not $winget) {
                        $status = 'missing winget'
                        $exitCode = 127
                        break
                    }
                    & $winget install --id $tool.Package --exact --source winget --accept-source-agreements --accept-package-agreements --disable-interactivity
                    $exitCode = $LASTEXITCODE
                    $status = if ($exitCode -eq 0) { 'installed' } else { 'failed' }
                }
                'RustupComponent' {
                    if (-not $rustup) {
                        $status = 'missing rustup'
                        $exitCode = 127
                        break
                    }
                    & $rustup component add $tool.Package
                    $exitCode = $LASTEXITCODE
                    $status = if ($exitCode -eq 0) { 'installed' } else { 'failed' }
                }
            }

            $path = if ($tool.Manager -eq 'RustupComponent') {
                $installedComponents = if ($rustup) { @(& $rustup component list --installed 2>$null | ForEach-Object { "$_".Trim() } | Where-Object { $_ }) } else { @() }
                if (Test-RustupComponentPresent -PackageName $tool.Package -Installed $installedComponents) { "rustup-component:$($tool.Package)" } else { $null }
            } else {
                Find-CargoCommandPath -Name $tool.Command -BypassCache
            }
        }

        $results.Add([pscustomobject]@{
            Name = $tool.Name
            Command = $tool.Command
            Manager = $tool.Manager
            Status = $status
            Path = $path
            ExitCode = $exitCode
        })
    }

    if ($PassThru) {
        return $results
    }

    $failed = @($results | Where-Object { $_.Status -eq 'failed' -or $_.Status -like 'missing *' })
    if ($failed.Count -gt 0) {
        Write-Warning "Cargo acceleration toolset completed with $($failed.Count) failed or skipped installer prerequisites."
    }
}
