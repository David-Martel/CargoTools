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
        they changed.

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
    [ValidateRange(1024, 65535)]
    [int]$Port = 6390,

    [Parameter(ParameterSetName = 'Install')]
    [ValidatePattern('^\d+(mb|gb)$')]
    [string]$MaxMemory = '24gb',

    [string]$RedisHome = 'C:\Program Files\Redis',

    [Parameter(ParameterSetName = 'Install')]
    [switch]$AllowSystemDrive,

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

function Assert-Elevated {
    $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Run this script from an elevated session.'
    }
}

function ConvertTo-RedisPath([string]$Path) {
    # Redis for Windows is an MSYS2 build: it treats 'R:\x' and 'R:/x' as relative paths (measured: "can't
    # open config file '/Users/david/R:/...'"), and only the /cygdrive/<drive>/ form resolves.
    if ($Path -match '^(?<drive>[A-Za-z]):[\\/](?<rest>.*)$') {
        return '/cygdrive/' + $Matches['drive'].ToLowerInvariant() + '/' + $Matches['rest'].Replace('\', '/')
    }
    return $Path.Replace('\', '/')
}

function Get-BindAddresses {
    param([string[]]$Alias)
    @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.InterfaceAlias -in $Alias -and $_.IPAddress -notlike '169.254.*' } |
        Sort-Object IPAddress | ForEach-Object { $_.IPAddress })
}

function Set-RestrictedAcl {
    # Replaces the folder's ACL: inheritance off; SYSTEM and Administrators full; the service account gets
    # $ServiceRights. Uses SIDs so the result does not depend on the display language.
    param([string]$Path, [string]$ServiceRights)
    $grants = @('*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F', "${serviceAccount}:(OI)(CI)$ServiceRights")
    & icacls.exe $Path /inheritance:r /grant:r @grants /Q | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "icacls failed on $Path (exit $LASTEXITCODE)" }
}

function Get-ConfText {
    param([string[]]$Addresses, [string]$OpsDir, [string]$StoreDir)
    # '-' marks a bind address as optional so a missing interface does not stop the service; the bind-check
    # task restarts the service once that address exists.
    $bind = (@('127.0.0.1') + @($Addresses | ForEach-Object { "-$_" })) -join ' '
    @"
# Generated by CargoTools tools/Install-SccacheRemoteStore.ps1. Edit the script, not this file.
port $Port
bind $bind
protected-mode yes
dir "$(ConvertTo-RedisPath $StoreDir)"
dbfilename sccache.rdb
logfile "$(ConvertTo-RedisPath (Join-Path $StoreDir 'redis.log'))"
loglevel notice
aclfile "$(ConvertTo-RedisPath (Join-Path $OpsDir 'users.acl'))"
# sccache entries are already zstd-compressed; compressing the snapshot only costs CPU.
rdbcompression no
rdbchecksum yes
# One snapshot an hour when anything changed. A snapshot forks; on this build the fork copies the dataset,
# so peak memory is about twice maxmemory for the length of the save (48 s for 11 GB, measured).
save 3600 1
stop-writes-on-bgsave-error no
appendonly no
maxmemory $MaxMemory
maxmemory-policy allkeys-lru
maxmemory-samples 10
lazyfree-lazy-eviction yes
lazyfree-lazy-expire yes
timeout 300
tcp-keepalive 60
maxclients 512
"@
}

function Get-AclText {
    param([string]$RwHash, [string]$RoHash)
    # Commands come from what sccache's Redis backend sends (observed with ACL LOG during rollout);
    # +@connection is avoided because it includes CLIENT KILL.
    $session = '+auth +hello +ping +echo +select +reset +quit +client|setinfo +client|setname +client|getname +client|id'
    $read = '+get +getrange +strlen +exists +ttl +pttl +type +info +dbsize'
    @"
user default off
user sccache-rw on #$RwHash ~sccache* resetchannels -@all $session $read +set +setex +psetex +expire +pexpire
user sccache-ro on #$RoHash ~sccache* resetchannels -@all $session $read
"@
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
        if ($PSCmdlet.ShouldProcess($ServiceName, 'Stop and delete service')) {
            if ($svc.Status -ne 'Stopped') { Stop-Service -Name $ServiceName -Force }
            & sc.exe delete $ServiceName | Out-Null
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
    if ($hashes.$name -notmatch '^[0-9a-f]{64}$') { throw "AclHashFile field '$name' must be a lowercase SHA-256 hex digest." }
}
if ($hashes.rw -eq $hashes.ro) { throw 'The read-write and read-only tokens must differ.' }

$opsDir = Join-Path $DataDir 'ops'
$storeDir = Join-Path $DataDir 'data'
# The Redis for Windows service wrapper starts redis-server.exe from the folder that holds the config file
# ("File not found: <conf dir>\redis-server.exe" otherwise), so the config must sit next to the binaries.
# It holds no secret: the ACL digests live in <DataDir>\ops\users.acl.
$confPath = Join-Path $RedisHome "$ServiceName.conf"
$addresses = @(Get-BindAddresses -Alias $BindInterfaceAlias)
if ($addresses.Count -eq 0) { throw "No IPv4 address found on interfaces: $($BindInterfaceAlias -join ', ')" }

$remote = [System.Collections.Generic.List[string]]::new()
foreach ($h in $AllowedRemoteHost) {
    $resolved = @([System.Net.Dns]::GetHostAddresses($h) | Where-Object AddressFamily -eq 'InterNetwork' | ForEach-Object { $_.ToString() })
    if ($resolved.Count -eq 0) { throw "Allowed host $h did not resolve to an IPv4 address." }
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
if ($svc -and $PSCmdlet.ShouldProcess($ServiceName, 'Reconcile service binary path')) {
    & sc.exe config $ServiceName binPath= $binPath | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "sc.exe config failed (exit $LASTEXITCODE)" }
}
if (-not $svc -and $PSCmdlet.ShouldProcess($ServiceName, 'Create service')) {
    & sc.exe create $ServiceName binPath= $binPath start= delayed-auto obj= $serviceAccount DisplayName= 'sccache remote store (Redis)' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "sc.exe create failed (exit $LASTEXITCODE)" }
    & sc.exe description $ServiceName 'Shared sccache store for fleet Rust builds. Managed by CargoTools tools/Install-SccacheRemoteStore.ps1.' | Out-Null
    & sc.exe failure $ServiceName reset= 86400 actions= restart/5000/restart/30000/restart/120000 | Out-Null
    & sc.exe sidtype $ServiceName unrestricted | Out-Null
    if (Get-Service -Name 'Tailscale' -ErrorAction SilentlyContinue) {
        & sc.exe config $ServiceName depend= Tcpip/Tailscale | Out-Null
    }
}

if ($PSCmdlet.ShouldProcess($opsDir, 'Write configuration and restrict ACLs')) {
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [IO.File]::WriteAllText($confPath, (Get-ConfText -Addresses $addresses -OpsDir $opsDir -StoreDir $storeDir), $utf8)
    [IO.File]::WriteAllText((Join-Path $opsDir 'users.acl'), (Get-AclText -RwHash $hashes.rw -RoHash $hashes.ro), $utf8)
    $bindState = [ordered]@{ InterfaceAlias = $BindInterfaceAlias; Port = $Port; ServiceName = $ServiceName; ConfPath = $confPath }
    [IO.File]::WriteAllText((Join-Path $opsDir 'bind.json'), ($bindState | ConvertTo-Json), $utf8)
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Test-SccacheRemoteStoreBind.ps1') -Destination $opsDir -Force
    Set-RestrictedAcl -Path $DataDir -ServiceRights 'RX'
    Set-RestrictedAcl -Path $opsDir -ServiceRights 'RX'
    Set-RestrictedAcl -Path $storeDir -ServiceRights 'M'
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
    $svc = Get-Service -Name $ServiceName
    if ($svc.Status -eq 'Running') { Restart-Service -Name $ServiceName -Force } else { Start-Service -Name $ServiceName }
    $deadline = [Diagnostics.Stopwatch]::StartNew()
    do {
        Start-Sleep -Milliseconds 500
        $listening = @(Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue)
    } while ($listening.Count -eq 0 -and $deadline.Elapsed.TotalSeconds -lt 300)
    if ($listening.Count -eq 0) { throw "$ServiceName is not listening on $Port; see $(Join-Path $storeDir 'redis.log')" }
    [pscustomobject]@{
        Service          = $ServiceName
        Status           = (Get-Service -Name $ServiceName).Status
        Port             = $Port
        ListeningCount   = (@($listening.LocalAddress | Sort-Object -Unique)).Count
        AllowedRemoteCount = $remoteList.Count
        DataDir          = $DataDir
    }
}
