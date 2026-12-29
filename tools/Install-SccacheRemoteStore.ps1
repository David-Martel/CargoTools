#Requires -Version 7.0
<#
.SYNOPSIS
    Installs (or removes) the fleet's shared sccache store: a dedicated Redis instance run as its own
    Windows service, reachable from fleet hosts over the LAN and the tailnet.
.DESCRIPTION
    sccache clients use this store as the remote level of a multi-level cache (local disk first, this
    store second). See docs/remote-sccache.md for the design, the measurements behind it and rollback.

    What the script sets up, all idempotently:
      * <RedisHome>\<ServiceName>.conf  generated Redis config. The Redis for Windows service wrapper starts
                        redis-server.exe from the config file's folder, so it must sit next to the binaries.
                        It holds no secret.
      * <DataDir>\ops   users.acl (digests only), bind.json and the bind-check script. SYSTEM and
                        Administrators have full control; the service account can only read.
      * <DataDir>\data  RDB snapshots and the Redis log. Only this folder is writable by the service.
      * Windows service <ServiceName> running the existing Redis for Windows service wrapper under its own
        virtual account (NT SERVICE\<ServiceName>), delayed auto-start, restart on failure. No window and no
        logged-in user are needed.
      * Inbound firewall rule for <Port>, scoped to the Redis binary and to the resolved addresses of the
        fleet hosts given in -AllowedRemoteHost (plus any literal -AllowedRemoteAddress).
      * Scheduled task <ServiceName>-bind-check (SYSTEM, at startup and every 15 minutes). Redis binds only
        addresses that exist when it starts, and Tailscale can come up after the service, so the task
        re-renders the bind line from the current interface addresses and restarts only this service when
        they changed. It also keeps the store bounded (next item).
      * A job object (Global\CargoTools-<ServiceName>) around the service's redis-server process: a commit limit
        for the process and its save fork together (-JobMemoryLimitGB, default 36) and a priority class
        (-PriorityClass, default BelowNormal), so a runaway store cannot starve the host's other work. A
        service cannot set its own job, so this script applies it after start and the task re-applies it
        after any restart (at most 15 minutes later when the service restarted itself after a failure).

    Sizing: -MaxMemory (default 16gb) caps cached data; -SaveSeconds (default 21600) sets the snapshot
    interval. A snapshot forks and copies the dataset, so the job limit must be at least 2 x maxmemory + 2 GB;
    the script refuses a tighter pair. The Redis for Windows service wrapper cannot save on stop, so a stop or
    reboot loses what was written since the last snapshot (docs/remote-sccache.md, "Persistence").

    Passwords never reach this host. -AclHashFile names a JSON file with the SHA-256 hex digests of the
    read-write and read-only tokens ({"rw":"<hex>","ro":"<hex>"}); users.acl stores only those digests.
    The default user is disabled. The read-only user has no write command, so read-only is enforced by the
    server, not by a client setting that a build could unset.

    The data directory must not be on the system drive unless -AllowSystemDrive is given: the first host
    this was written for had a failing system SSD.
.EXAMPLE
    # Elevated, on the store host. Values below are documentation examples.
    .\Install-SccacheRemoteStore.ps1 -DataDir 'R:\cache-space\sccache-redis' -AclHashFile .\hashes.json `
        -BindInterfaceAlias 'Ethernet 5','Tailscale' -AllowedRemoteHost 'build-a.example.invalid','build-b.example.invalid'
.EXAMPLE
    .\Install-SccacheRemoteStore.ps1 -Uninstall            # service, firewall rule and task; data is kept
    .\Install-SccacheRemoteStore.ps1 -Uninstall -DataDir 'R:\cache-space\sccache-redis' -RemoveData
#>
[CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Install')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Install')]
    [Parameter(ParameterSetName = 'Uninstall')]
    [string]$DataDir,

    [Parameter(Mandatory, ParameterSetName = 'Install')]
    [string]$AclHashFile,

    [Parameter(Mandatory, ParameterSetName = 'Install')]
    [string[]]$BindInterfaceAlias,

    [Parameter(ParameterSetName = 'Install')]
    [string[]]$AllowedRemoteHost = @(),

    [Parameter(ParameterSetName = 'Install')]
    [string[]]$AllowedRemoteAddress = @(),

    [Parameter(ParameterSetName = 'Install')]
    [switch]$IncludeIPv6,

    [Parameter(ParameterSetName = 'Install')]
    [string[]]$KeyPrefixes = @('sccache'),

    [Parameter(ParameterSetName = 'Install')]
    [string]$SharedUser,

    [Parameter(ParameterSetName = 'Install')]
    [string]$SharedHash,

    # Also an -Uninstall parameter: the firewall rule's name carries the port (review finding, PR #34).
    [Parameter(ParameterSetName = 'Install')]
    [Parameter(ParameterSetName = 'Uninstall')]
    [ValidateRange(1024, 65535)]
    [int]$Port = 6390,

    # Redis's own cap on cached data. A save forks and the fork copies the dataset, so peak commit is about
    # twice this; keep it under half of -JobMemoryLimitGB.
    [Parameter(ParameterSetName = 'Install')]
    [ValidatePattern('^\d+(mb|gb)$')]
    [string]$MaxMemory = '16gb',

    # Snapshot interval when anything changed. Each snapshot forks (peak commit about 2x the data).
    [Parameter(ParameterSetName = 'Install')]
    [ValidateRange(300, 604800)]
    [int]$SaveSeconds = 21600,

    # Commit limit for the store process and its save fork together (Windows job object). 0 turns it off.
    [Parameter(ParameterSetName = 'Install')]
    [ValidateRange(0, 1024)]
    [int]$JobMemoryLimitGB = 36,

    [Parameter(ParameterSetName = 'Install')]
    [ValidateSet('Normal', 'BelowNormal', 'Idle')]
    [string]$PriorityClass = 'BelowNormal',

    [string]$RedisHome = 'C:\Program Files\Redis',

    [Parameter(ParameterSetName = 'Install')]
    [switch]$AllowSystemDrive,

    # Goes into paths, sc.exe arguments, a WMI filter and the job name, so it is kept to a plain identifier.
    [ValidatePattern('^[A-Za-z0-9_-]+$')]
    [string]$ServiceName = 'sccache-redis',

    [Parameter(Mandatory, ParameterSetName = 'Uninstall')]
    [switch]$Uninstall,

    [Parameter(ParameterSetName = 'Uninstall')]
    [switch]$RemoveData
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$firewallRuleName = "$ServiceName $Port fleet"
$taskName = "$ServiceName-bind-check"
$serviceAccount = "NT SERVICE\$ServiceName"
$jobName = "Global\CargoTools-$ServiceName"

function Assert-Elevated {
    $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Run this script from an elevated session.'
    }
}

# Config and ACL text, and the job-object bound, live in a helper the bind watchdog also loads.
. (Join-Path $PSScriptRoot 'SccacheRemoteStoreLib.ps1')

function Get-BindAddresses {
    param([string[]]$Alias, [switch]$IncludeIPv6)
    # Only Preferred addresses can be bound; a tentative or deprecated one would make the watchdog restart
    # the service on every run.
    $v4 = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.InterfaceAlias -in $Alias -and $_.IPAddress -notlike '169.254.*' -and "$($_.AddressState)" -eq 'Preferred' } |
        Sort-Object IPAddress | ForEach-Object { $_.IPAddress })
    if (-not $IncludeIPv6) { return $v4 }
    # Include stable global/ULA/Tailscale IPv6 addresses, excluding link-local, loopback, and random privacy temp addresses.
    $v6 = @(Get-NetIPAddress -AddressFamily IPv6 -ErrorAction SilentlyContinue |
        Where-Object {
            $_.InterfaceAlias -in $Alias -and
            "$($_.AddressState)" -eq 'Preferred' -and
            $_.IPAddress -ne '::1' -and
            $_.IPAddress -notlike 'fe80:*' -and
            "$($_.SuffixOrigin)" -ne 'Random'
        } |
        Sort-Object IPAddress | ForEach-Object { $_.IPAddress })
    return @($v4 + $v6)
}

function Set-RestrictedAcl {
    param([string]$Path, [System.Security.AccessControl.FileSystemRights]$ServiceRights, [switch]$NoRecurse)
    $serviceSid = ([System.Security.Principal.NTAccount]$serviceAccount).Translate([System.Security.Principal.SecurityIdentifier])
    Set-SccacheStoreDirectoryAcl -Path $Path -ServiceSid $serviceSid.Value -ServiceRights $ServiceRights -NoRecurse:$NoRecurse
}

function Invoke-Sc {
    & sc.exe @args | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "sc.exe $($args[0]) $ServiceName failed (exit $LASTEXITCODE)" }
}

if ($Uninstall) {
    Assert-Elevated
    if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
        if ($PSCmdlet.ShouldProcess($taskName, 'Unregister scheduled task')) { Unregister-ScheduledTask -TaskName $taskName -Confirm:$false }
    }
    if (Get-NetFirewallRule -DisplayName $firewallRuleName -ErrorAction SilentlyContinue) {
        if ($PSCmdlet.ShouldProcess($firewallRuleName, 'Remove firewall rule')) { Remove-NetFirewallRule -DisplayName $firewallRuleName }
    }
    $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    if ($svc) {
        $svc.Dispose()   # no SCM handle of ours may stay open across sc.exe delete
        if ($PSCmdlet.ShouldProcess($ServiceName, 'Stop and delete service')) {
            Stop-SccacheStoreService -Name $ServiceName
            Invoke-Sc delete $ServiceName
        }
    }
    $conf = Join-Path $RedisHome "$ServiceName.conf"
    if ((Test-Path -LiteralPath $conf) -and $PSCmdlet.ShouldProcess($conf, 'Remove generated config')) { Remove-Item -LiteralPath $conf }
    if ($RemoveData -and $DataDir -and (Test-Path -LiteralPath $DataDir)) {
        if ($PSCmdlet.ShouldProcess($DataDir, 'Remove data directory')) { Remove-Item -LiteralPath $DataDir -Recurse -Force }
    }
    return
}

Assert-Elevated
$redisServer = Join-Path $RedisHome 'redis-server.exe'
$redisService = Join-Path $RedisHome 'redis-service.exe'
foreach ($exe in $redisServer, $redisService) {
    if (-not (Test-Path -LiteralPath $exe)) { throw "Missing $exe; install Redis for Windows first." }
}
$DataDir = [IO.Path]::GetFullPath($DataDir)
if (-not $AllowSystemDrive -and $DataDir.StartsWith($env:SystemDrive, [StringComparison]::OrdinalIgnoreCase)) {
    throw "DataDir $DataDir is on the system drive; pick a data volume or pass -AllowSystemDrive."
}
$hashes = Get-Content -LiteralPath $AclHashFile -Raw | ConvertFrom-Json
foreach ($name in 'rw', 'ro') {
    if ($hashes.$name -cnotmatch '^[0-9a-f]{64}$') { throw "AclHashFile field '$name' must be a lowercase SHA-256 hex digest." }
}
if ($hashes.rw -eq $hashes.ro) { throw 'The read-write and read-only tokens must differ.' }

# A save forks and the fork copies the dataset, so the job must hold about twice maxmemory plus Redis's own
# overhead. A tighter limit fails every save, and an allocation failure in the parent stops Redis.
$maxMemoryBytes = ConvertTo-RedisMemoryBytes $MaxMemory
if ($JobMemoryLimitGB -gt 0 -and ([int64]$JobMemoryLimitGB * 1GB) -lt (2 * $maxMemoryBytes + 2GB)) {
    throw "-JobMemoryLimitGB $JobMemoryLimitGB is below 2 x maxmemory ($MaxMemory) + 2 GB; raise it or lower -MaxMemory."
}

$opsDir = Join-Path $DataDir 'ops'
$storeDir = Join-Path $DataDir 'data'
# The Redis for Windows service wrapper starts redis-server.exe from the folder that holds the config file
# ("File not found: <conf dir>\redis-server.exe" otherwise), so the config must sit next to the binaries.
# It holds no secret: the ACL digests live in <DataDir>\ops\users.acl.
$confPath = Join-Path $RedisHome "$ServiceName.conf"
$addresses = @(Get-BindAddresses -Alias $BindInterfaceAlias -IncludeIPv6:$IncludeIPv6)
if ($addresses.Count -eq 0) { throw "No bindable address found on interfaces: $($BindInterfaceAlias -join ', ')" }

$remote = [System.Collections.Generic.List[string]]::new()
$families = if ($IncludeIPv6) { @('InterNetwork', 'InterNetworkV6') } else { @('InterNetwork') }
foreach ($h in $AllowedRemoteHost) {
    $resolved = @([System.Net.Dns]::GetHostAddresses($h) |
        Where-Object { "$($_.AddressFamily)" -in $families -and -not $_.IsIPv6LinkLocal } |
        ForEach-Object { $_.ToString() })
    if ($resolved.Count -eq 0) { throw "Allowed host $h did not resolve to a supported address." }
    $resolved | ForEach-Object { $remote.Add($_) }
}
$AllowedRemoteAddress | ForEach-Object { $remote.Add($_) }
$remoteList = @($remote | Sort-Object -Unique)
if ($remoteList.Count -eq 0) { throw 'Give at least one -AllowedRemoteHost or -AllowedRemoteAddress.' }

if ($PSCmdlet.ShouldProcess($DataDir, 'Create ops and data folders')) {
    foreach ($d in $DataDir, $opsDir, $storeDir) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
}

$svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
$binPath = "`"$redisService`" -c `"$confPath`""
if (-not $svc -and $PSCmdlet.ShouldProcess($ServiceName, 'Create service')) {
    Invoke-Sc create $ServiceName binPath= $binPath start= delayed-auto obj= $serviceAccount DisplayName= 'sccache remote store (Redis)'
}
# Every setting is applied on each run, so a service that exists already (an older install, or one edited by
# hand to run as LocalSystem) is brought back to this definition.
if ($PSCmdlet.ShouldProcess($ServiceName, 'Reconcile service definition')) {
    Invoke-Sc config $ServiceName binPath= $binPath start= delayed-auto obj= $serviceAccount
    Invoke-Sc description $ServiceName 'Shared sccache store for fleet Rust builds. Managed by CargoTools tools/Install-SccacheRemoteStore.ps1.'
    Invoke-Sc failure $ServiceName reset= 86400 actions= restart/5000/restart/30000/restart/120000
    Invoke-Sc sidtype $ServiceName unrestricted
    # Tcpip only. A Tailscale dependency made every Tailscale stop (an upgrade, a restart) stop the store for
    # LAN clients too: on 2026-12-11 a Tailscale MSI upgrade took it down until the watchdog started it again.
    # The bind watchdog adds the tailnet address once it exists, so the store never needs Tailscale to start.
    Invoke-Sc config $ServiceName depend= Tcpip
}

if ($PSCmdlet.ShouldProcess($opsDir, 'Write configuration and restrict ACLs')) {
    # Restrict first, so the ACL digests and the SYSTEM-run scripts are never written under a wider ACL.
    # The root is not recursed: resetting below it would briefly take Modify away from the live data folder and
    # the protection off ops and data until the next two lines (review finding, PR #34).
    Set-RestrictedAcl -Path $DataDir -ServiceRights 'ReadAndExecute' -NoRecurse
    Set-RestrictedAcl -Path $opsDir -ServiceRights 'ReadAndExecute'
    Set-RestrictedAcl -Path $storeDir -ServiceRights 'Modify'
    $utf8 = New-Object System.Text.UTF8Encoding $false
    $confText = Get-SccacheStoreConfText -Port $Port -Addresses $addresses -OpsDir $opsDir -StoreDir $storeDir `
        -MaxMemory $MaxMemory -SaveSeconds $SaveSeconds -IncludeIPv6:$IncludeIPv6
    [IO.File]::WriteAllText($confPath, $confText, $utf8)
    [IO.File]::WriteAllText((Join-Path $opsDir 'users.acl'), (Get-SccacheStoreAclText -RwHash $hashes.rw -RoHash $hashes.ro -KeyPrefixes $KeyPrefixes -SharedUser $SharedUser -SharedHash $SharedHash), $utf8)
    # bind.json is the watchdog's local config: interfaces to bind, and the job bound to re-apply.
    $bindState = [ordered]@{
        InterfaceAlias = $BindInterfaceAlias; Port = $Port; ServiceName = $ServiceName; ConfPath = $confPath
        IncludeIPv6 = [bool]$IncludeIPv6
        JobName = $jobName; JobMemoryLimitGB = $JobMemoryLimitGB; PriorityClass = $PriorityClass
    }
    [IO.File]::WriteAllText((Join-Path $opsDir 'bind.json'), ($bindState | ConvertTo-Json), $utf8)
    foreach ($file in 'Test-SccacheRemoteStoreBind.ps1', 'SccacheRemoteStoreLib.ps1') {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot $file) -Destination $opsDir -Force
    }
    # Copy-Item can carry the source file's explicit entries; reset everything in ops to the folder's DACL.
    Reset-SccacheStoreChildAcl -Path $opsDir
}

if ($PSCmdlet.ShouldProcess($firewallRuleName, 'Create or update inbound rule')) {
    $existing = Get-NetFirewallRule -DisplayName $firewallRuleName -ErrorAction SilentlyContinue
    if ($existing) { Remove-NetFirewallRule -DisplayName $firewallRuleName }
    New-NetFirewallRule -DisplayName $firewallRuleName -Description "sccache store; fleet hosts only. Managed by CargoTools." `
        -Direction Inbound -Action Allow -Protocol TCP -LocalPort $Port -Program $redisServer `
        -RemoteAddress $remoteList -Profile Any | Out-Null
}

if ($PSCmdlet.ShouldProcess($taskName, 'Register bind-check task')) {
    $pwsh = (Get-Command pwsh -ErrorAction Stop).Source
    $script = Join-Path $opsDir 'Test-SccacheRemoteStoreBind.ps1'
    $action = New-ScheduledTaskAction -Execute $pwsh -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -File `"$script`" -OpsDir `"$opsDir`""
    $startup = New-ScheduledTaskTrigger -AtStartup
    $startup.Delay = 'PT3M'
    $repeat = New-ScheduledTaskTrigger -Once -At (Get-Date).Date -RepetitionInterval (New-TimeSpan -Minutes 15)
    $principal = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 5) -MultipleInstances IgnoreNew -StartWhenAvailable
    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $startup, $repeat -Principal $principal -Settings $settings -Force | Out-Null
}

if ($PSCmdlet.ShouldProcess($ServiceName, 'Start or restart service')) {
    # Writes since the last snapshot are lost here: the wrapper cannot save on stop (see docs/remote-sccache.md).
    Restart-SccacheStoreService -Name $ServiceName
    $deadline = [Diagnostics.Stopwatch]::StartNew()
    do {
        Start-Sleep -Milliseconds 500
        $listening = @(Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue)
    } while ($listening.Count -eq 0 -and $deadline.Elapsed.TotalSeconds -lt 300)
    if ($listening.Count -eq 0) { throw "$ServiceName is not listening on $Port; see $(Join-Path $storeDir 'redis.log')" }
    # Bound the new process now rather than at the watchdog's next run.
    $bound = $null
    $serverPid = $null
    if ($JobMemoryLimitGB -gt 0 -or $PriorityClass -ne 'Normal') {
        $serverPid = Get-SccacheStoreServerProcessId -ServiceName $ServiceName
        if (-not $serverPid) { throw "Could not find the redis-server process of $ServiceName to bound." }
        $bound = Set-SccacheStoreProcessBound -ProcessId $serverPid -JobName $jobName `
            -JobMemoryLimitBytes ([int64]$JobMemoryLimitGB * 1GB) -PriorityClass $PriorityClass
    }
    [pscustomobject]@{
        Service          = $ServiceName
        Status           = (Get-Service -Name $ServiceName).Status
        Port             = $Port
        ListeningCount   = (@($listening.LocalAddress | Sort-Object -Unique)).Count
        AllowedRemoteCount = $remoteList.Count
        DataDir          = $DataDir
        MaxMemory        = $MaxMemory
        SaveSeconds      = $SaveSeconds
        JobMemoryLimitGB = if ($bound) { [math]::Round($bound.JobMemoryLimit / 1GB, 1) } else { 0 }
        PriorityClass    = if ($serverPid) { (Get-Process -Id $serverPid).PriorityClass } else { $null }
    }
}
