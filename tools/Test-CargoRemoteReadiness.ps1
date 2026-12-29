#Requires -Version 5.1
<#
.SYNOPSIS
    CLI entry point for Test-CargoRemoteReadiness.
.EXAMPLE
    pwsh -NoProfile -File tools/Test-CargoRemoteReadiness.ps1 -Json
    pwsh -NoProfile -File tools/Test-CargoRemoteReadiness.ps1 -OffloadHost dtm-work,dtm-p1gen7 -Strict
#>
[CmdletBinding()]
param(
    [string]$ConfigPath,
    [ValidateRange(100, 15000)][int]$TimeoutMs = 1500,
    [string[]]$OffloadHost = @(),
    [switch]$Json,
    [switch]$Strict,
    [switch]$CheckNative
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repoRoot 'CargoTools.psd1') -Force

$splat = @{ TimeoutMs = $TimeoutMs; CheckNative = $CheckNative }
if ($ConfigPath) { $splat['ConfigPath'] = $ConfigPath }
if ($OffloadHost.Count -gt 0) { $splat['OffloadHost'] = $OffloadHost }
$report = Test-CargoRemoteReadiness @splat
if ($Json) {
    $report | ConvertTo-Json -Depth 6
} else {
    Write-Output "OverallStatus: $($report.OverallStatus) (ExitCode=$($report.ExitCode))"
    Write-Output "ActivePort: $($report.PortAudit.ActivePort)  RunningLevels: $($report.LocalServer.RunningServerLevels)/$($report.LocalServer.ExpectedLevels)  UserEnvConfMatches: $($report.LocalServer.UserEnvConfMatches)"
    if ($CheckNative) {
        foreach ($row in $report.NativeTools.Launchers) {
            Write-Output "CMake $($row.Scope) port=$($row.Port) C=$($row.C) CXX=$($row.CXX) CUDA=$($row.CUDA)"
        }
        foreach ($tool in $report.NativeTools.Tools) {
            Write-Output "$($tool.Name) $($tool.Status) $($tool.Path) alternatives=$($tool.Alternatives -join ', ')"
        }
    }
    foreach ($ep in $report.Endpoints) {
        $pSummary = ($ep.Probes | ForEach-Object { "$($_.AddressFamily):$($_.Address) tcp=$($_.TcpOpen) auth=$($_.AuthOk) ping=$($_.PingOk) keys=$($_.KeyCount) $($_.LatencyMs)ms" }) -join '; '
        Write-Output "  Endpoint $($ep.Endpoint) healthy=$($ep.Healthy) v4=$($ep.HasIPv4) v6=$($ep.HasIPv6) [$pSummary]"
    }
    foreach ($oh in $report.OffloadTargets) {
        Write-Output "  Offload $($oh.Host) reachable=$($oh.Reachable) ram=$($oh.FreeRamGB)GB C=$($oh.FreeC_GB)GB T=$($oh.FreeT_GB)GB q=$($oh.QueueDepth) rec=$($oh.Recommended)"
    }
    foreach ($r in $report.Remediation) {
        Write-Output "  REMEDIATE: $r"
    }
}
if ($Strict -and $report.ExitCode -ne 0) { exit $report.ExitCode }
exit $report.ExitCode
