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
    service if it is stopped, and leaves it alone while nothing listens yet (Redis still loading its
    snapshot). It never touches any other service. Each action is appended to bind-check.log in the ops
    folder, which is trimmed to its last 500 lines.

    When bind.json names a job (installers from this version on), it then puts the service's redis-server
    process back in that job object (memory and priority bound, see SccacheRemoteStoreLib.ps1) and writes
    the job's peak commit to job-peak.json in the ops folder.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$OpsDir)

$ErrorActionPreference = 'Stop'
# The installer copies the lib next to this script.
. (Join-Path $PSScriptRoot 'SccacheRemoteStoreLib.ps1')
$state = Get-Content -LiteralPath (Join-Path $OpsDir 'bind.json') -Raw | ConvertFrom-Json
$confPath = $state.ConfPath
# The log and the peak file live in ops, which only SYSTEM and Administrators can write. The data folder is
# writable by the service account, and this script runs as SYSTEM (review finding, PR #34).
$logPath = Join-Path $OpsDir 'bind-check.log'

function Write-BindLog([string]$Message) {
    $line = '{0:o} {1}' -f (Get-Date), $Message
    Add-Content -LiteralPath $logPath -Value $line
    $all = @(Get-Content -LiteralPath $logPath -Tail 600)
    if ($all.Count -gt 500) { Set-Content -LiteralPath $logPath -Value ($all | Select-Object -Last 500) }
}

$includeV6 = [bool]($state.PSObject.Properties['IncludeIPv6'] -and $state.IncludeIPv6)
$wantV4 = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
    Where-Object { $_.InterfaceAlias -in @($state.InterfaceAlias) -and $_.IPAddress -notlike '169.254.*' -and "$($_.AddressState)" -eq 'Preferred' } |
    Sort-Object IPAddress | ForEach-Object { $_.IPAddress })
$wantV6 = @(if ($includeV6) {
    Get-NetIPAddress -AddressFamily IPv6 -ErrorAction SilentlyContinue |
        Where-Object {
            $_.InterfaceAlias -in @($state.InterfaceAlias) -and
            "$($_.AddressState)" -eq 'Preferred' -and
            $_.IPAddress -ne '::1' -and
            $_.IPAddress -notlike 'fe80:*' -and
            "$($_.SuffixOrigin)" -ne 'Random'
        } |
        Sort-Object IPAddress | ForEach-Object { $_.IPAddress }
})
$want = @(@($wantV4) + @($wantV6) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
$svc = Get-Service -Name $state.ServiceName -ErrorAction SilentlyContinue
if (-not $svc) { Write-BindLog "service $($state.ServiceName) not installed; nothing to do"; return }

$conf = @(Get-Content -LiteralPath $confPath)
$loopback = if ($includeV6) { @('127.0.0.1', '-::1') } else { @('127.0.0.1') }
$bindLine = (@($loopback) + @($want | ForEach-Object { "-$_" })) -join ' '
$current = ($conf | Where-Object { $_ -match '^bind\s' } | Select-Object -First 1)
if (-not $current) {
    # Without a bind line Redis would listen on every interface; never write or restart from such a file.
    Write-BindLog "no bind line in $confPath; rerun Install-SccacheRemoteStore.ps1"
    return
}
$listening = @(Get-NetTCPConnection -State Listen -LocalPort $state.Port -ErrorAction SilentlyContinue | ForEach-Object { $_.LocalAddress } | Sort-Object -Unique)
$missing = @($want | Where-Object { $_ -notin $listening })

if ($current -ne "bind $bindLine") {
    $conf = $conf | ForEach-Object { if ($_ -match '^bind\s') { "bind $bindLine" } else { $_ } }
    $tmp = "$confPath.tmp"
    try {
        [IO.File]::WriteAllText($tmp, (($conf -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding $false))
        [IO.File]::Move($tmp, $confPath, $true)
    } finally { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue } }
    Write-BindLog "bind line updated ($($want.Count) interface addresses)"
}

if ($svc.Status -eq 'Stopped') {
    Start-Service -Name $state.ServiceName
    Write-BindLog 'service was stopped; started'
} elseif ($svc.Status -ne 'Running') {
    # StartPending, StopPending and the like: service control is already acting; check again next run.
    Write-BindLog "service is $($svc.Status); left alone"
} elseif ($missing.Count -gt 0 -and '127.0.0.1' -notin $listening) {
    # Nothing listens yet, loopback included: Redis is still starting or loading its snapshot (about 35 s at
    # 16 GB). A restart now would only start the load again.
    Write-BindLog 'service is starting; not restarting'
} elseif ($missing.Count -gt 0) {
    Restart-SccacheStoreService -Name $state.ServiceName
    Write-BindLog "restarted: $($missing.Count) interface address(es) were not listening"
}

# Keep the store process in its job (memory and priority bound). A restart, ours above or the service's own
# after a failure, starts a new process outside the job; this puts it back. Older bind.json files have no
# job fields and skip this.
if ($state.PSObject.Properties['JobName'] -and $state.JobName) {
    $serverPid = $null
    $deadline = [Diagnostics.Stopwatch]::StartNew()
    while (-not ($serverPid = Get-SccacheStoreServerProcessId -ServiceName $state.ServiceName) -and $deadline.Elapsed.TotalSeconds -lt 60) {
        Start-Sleep -Seconds 2
    }
    if (-not $serverPid) {
        Write-BindLog 'job bound skipped: no redis-server process for the service'
    } else {
        try {
            $bound = Set-SccacheStoreProcessBound -ProcessId $serverPid -JobName $state.JobName `
                -JobMemoryLimitBytes ([int64]$state.JobMemoryLimitGB * 1GB) -PriorityClass $state.PriorityClass
            if ($bound.AssignedNow) {
                Write-BindLog ("job bound applied to pid {0}: limit {1:N1} GB, priority {2}" -f $serverPid, ($bound.JobMemoryLimit / 1GB), $state.PriorityClass)
            }
            # Peak commit of the store and its save forks since the job was made; it sizes maxmemory.
            $peakPath = Join-Path $OpsDir 'job-peak.json'
            $peak = [ordered]@{
                ProcessId = $serverPid; PeakJobMemoryUsedBytes = $bound.PeakJobMemoryUsed
                JobMemoryLimitBytes = $bound.JobMemoryLimit; CheckedAt = (Get-Date).ToString('o')
            }
            [IO.File]::WriteAllText($peakPath, ($peak | ConvertTo-Json), (New-Object System.Text.UTF8Encoding $false))
        } catch {
            Write-BindLog "job bound failed: $($_.Exception.Message)"
        }
    }
}
