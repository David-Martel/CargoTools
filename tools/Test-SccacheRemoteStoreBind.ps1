#Requires -Version 7.0
<#
.SYNOPSIS
    Keeps the sccache store's Redis bind line in step with the host's interface addresses.
.DESCRIPTION
    Installed by Install-SccacheRemoteStore.ps1 into <DataDir>\ops and run as SYSTEM at startup and every
    15 minutes. Redis binds only the addresses present when it starts, so an interface that comes up later
    (Tailscale after a reboot) or a changed DHCP lease would leave the store unreachable on that network.

    The script reads bind.json (interface aliases, port, service name, config path), computes the IPv4
    addresses those interfaces have now, and compares them with the addresses the service is listening on.
    When an address is missing it rewrites the bind line in the service's config and restarts only this
    service. It also starts the
    service if it is stopped. It never touches any other service. Each action is appended to bind-check.log
    in the data folder, which is trimmed to its last 500 lines.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$OpsDir)

$ErrorActionPreference = 'Stop'
$state = Get-Content -LiteralPath (Join-Path $OpsDir 'bind.json') -Raw | ConvertFrom-Json
$confPath = $state.ConfPath
$logPath = Join-Path (Join-Path (Split-Path -Parent $OpsDir) 'data') 'bind-check.log'

function Write-BindLog([string]$Message) {
    $line = '{0:o} {1}' -f (Get-Date), $Message
    Add-Content -LiteralPath $logPath -Value $line
    $all = @(Get-Content -LiteralPath $logPath)
    if ($all.Count -gt 500) { Set-Content -LiteralPath $logPath -Value ($all | Select-Object -Last 500) }
}

$want = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
    Where-Object { $_.InterfaceAlias -in @($state.InterfaceAlias) -and $_.IPAddress -notlike '169.254.*' } |
    Sort-Object IPAddress | ForEach-Object { $_.IPAddress })
$svc = Get-Service -Name $state.ServiceName -ErrorAction SilentlyContinue
if (-not $svc) { Write-BindLog "service $($state.ServiceName) not installed; nothing to do"; return }

$conf = Get-Content -LiteralPath $confPath
$bindLine = (@('127.0.0.1') + @($want | ForEach-Object { "-$_" })) -join ' '
$current = ($conf | Where-Object { $_ -match '^bind\s' } | Select-Object -First 1)
$listening = @(Get-NetTCPConnection -State Listen -LocalPort $state.Port -ErrorAction SilentlyContinue | ForEach-Object { $_.LocalAddress } | Sort-Object -Unique)
$missing = @($want | Where-Object { $_ -notin $listening })

if ($current -ne "bind $bindLine") {
    $conf = $conf | ForEach-Object { if ($_ -match '^bind\s') { "bind $bindLine" } else { $_ } }
    [IO.File]::WriteAllLines($confPath, [string[]]$conf, (New-Object System.Text.UTF8Encoding $false))
    Write-BindLog "bind line updated ($($want.Count) interface addresses)"
}

if ($svc.Status -ne 'Running') {
    Start-Service -Name $state.ServiceName
    Write-BindLog "service was $($svc.Status); started"
} elseif ($missing.Count -gt 0) {
    Restart-Service -Name $state.ServiceName -Force
    Write-BindLog "restarted: $($missing.Count) interface address(es) were not listening"
}
