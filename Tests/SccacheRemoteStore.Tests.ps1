#Requires -Modules Pester
<#
.SYNOPSIS
Tests for the fleet sccache store helpers (tools/SccacheRemoteStoreLib.ps1) and the installer's sizing defaults
(tools/Install-SccacheRemoteStore.ps1). docs/remote-sccache.md describes the store.
.DESCRIPTION
Why these tests exist:
- The store's size and snapshot interval were set by a team-lead decision (2026-12-11: maxmemory 16 GB, one
  save every 6 hours, job limit about 36 GB, BelowNormal). The defaults and the generated config are pinned so
  a later edit cannot drift from that decision silently.
- A snapshot forks and copies the dataset, so the store host needs a commit bound that covers the fork too. A
  Windows service cannot set its own job object, so the watchdog does it; these tests prove the job holds the
  process and its later children, sets their priority, survives the caller closing its handle (the name loss
  that nested a second job in the first draft), and actually refuses an allocation over the limit.
- The ACL text is the store's security boundary (the firewall is not, see the doc): the read-only user must
  have no write command, and no user may fork a save, flush or reconfigure the server.
Every address here is an RFC 5737 documentation address. Job tests run only on Windows; they need no elevation.
#>

BeforeAll {
    $script:Tools = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools'
    . (Join-Path $script:Tools 'SccacheRemoteStoreLib.ps1')
    $script:Pwsh = (Get-Process -Id $PID).Path

    function script:Get-InstallerDefault([string]$Name) {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:Tools 'Install-SccacheRemoteStore.ps1'), [ref]$null, [ref]$null)
        $param = $ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq $Name }
        if (-not $param) { return $null }
        $param.DefaultValue.SafeGetValue()
    }

    # Starts a pwsh child that writes 'ready', waits for a go file, then runs $Body. Returns the process.
    function script:Start-GatedChild([string]$Body) {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $dir | Out-Null
        $script = Join-Path $dir 'child.ps1'
        @"
`$dir = '$dir'
[IO.File]::WriteAllText((Join-Path `$dir 'ready'), '')
`$sw = [Diagnostics.Stopwatch]::StartNew()
while (-not (Test-Path (Join-Path `$dir 'go')) -and `$sw.Elapsed.TotalSeconds -lt 60) { Start-Sleep -Milliseconds 100 }
$Body
"@ | Set-Content -LiteralPath $script
        $p = Start-Process -FilePath $script:Pwsh -ArgumentList '-NoProfile', '-NonInteractive', '-File', $script -PassThru -WindowStyle Hidden
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while (-not (Test-Path (Join-Path $dir 'ready')) -and $sw.Elapsed.TotalSeconds -lt 60) { Start-Sleep -Milliseconds 100 }
        [pscustomobject]@{ Process = $p; Dir = $dir }
    }
    function script:Send-Go($Child) { [IO.File]::WriteAllText((Join-Path $Child.Dir 'go'), '') }
    function script:Wait-Child($Child) {
        if (-not $Child.Process.WaitForExit(60000)) { $Child.Process.Kill(); throw 'child did not exit' }
        $Child.Process.ExitCode
    }
    # Allocates and touches $Mb megabytes; exit 0 on success, 3 when the allocation is refused.
    function script:Get-AllocBody([int]$Mb) {
        "try { `$a = [byte[]]::new($Mb * 1MB); for (`$i = 0; `$i -lt `$a.Length; `$i += 4096) { `$a[`$i] = 1 }; exit 0 } catch { exit 3 }"
    }
}

Describe 'Installer sizing defaults' {
    It 'starts at maxmemory 16gb, a six-hour save, a 36 GB job and BelowNormal (team-lead decision)' {
        Get-InstallerDefault 'MaxMemory' | Should -Be '16gb'
        Get-InstallerDefault 'SaveSeconds' | Should -Be 21600
        Get-InstallerDefault 'JobMemoryLimitGB' | Should -Be 36
        Get-InstallerDefault 'PriorityClass' | Should -Be 'BelowNormal'
    }
    It 'keeps the default job limit above twice the default maxmemory plus 2 GB' {
        $limit = [int64](Get-InstallerDefault 'JobMemoryLimitGB') * 1GB
        $limit | Should -BeGreaterOrEqual (2 * (ConvertTo-RedisMemoryBytes (Get-InstallerDefault 'MaxMemory')) + 2GB)
    }
}

Describe 'Get-SccacheStoreConfText' {
    BeforeAll {
        $script:Conf = Get-SccacheStoreConfText -Port 6390 -Addresses '192.0.2.10', '198.51.100.20' `
            -OpsDir 'R:\store\ops' -StoreDir 'R:\store\data' -MaxMemory '16gb' -SaveSeconds 21600
    }
    It 'writes maxmemory and one save point from the parameters' {
        $script:Conf | Should -Match '(?m)^maxmemory 16gb$'
        $script:Conf | Should -Match '(?m)^save 21600 1$'
        @([regex]::Matches($script:Conf, '(?m)^save ')).Count | Should -Be 1
        Get-SccacheStoreConfText -Port 6390 -Addresses @() -OpsDir 'R:\o' -StoreDir 'R:\d' -MaxMemory '512mb' -SaveSeconds 7200 |
            Should -Match '(?m)^save 7200 1$'
    }
    It 'evicts least-recently-used entries and never stops writes on a failed save' {
        $script:Conf | Should -Match '(?m)^maxmemory-policy allkeys-lru$'
        $script:Conf | Should -Match '(?m)^stop-writes-on-bgsave-error no$'
        $script:Conf | Should -Match '(?m)^appendonly no$'
    }
    It 'binds loopback and marks each interface address optional' {
        $script:Conf | Should -Match '(?m)^bind 127\.0\.0\.1 -192\.0\.2\.10 -198\.51\.100\.20$'
    }
    It 'uses LF line ends whatever the checkout uses' {
        # A CRLF checkout (the Windows CI runner) put CR before every line end, and the anchored checks above
        # failed there while passing on an LF checkout (PR #34, head 38a5ab2).
        $script:Conf | Should -Not -Match "`r"
        Get-SccacheStoreAclText -RwHash ('a' * 64) -RoHash ('b' * 64) | Should -Not -Match "`r"
        # Positive control: the check sees a CR when one is there.
        "a`r`nb" | Should -Match "`r"
    }
    It 'gives Redis /cygdrive paths, the only form this MSYS2 build resolves' {
        $script:Conf | Should -Match '(?m)^dir "/cygdrive/r/store/data"$'
        $script:Conf | Should -Match '(?m)^aclfile "/cygdrive/r/store/ops/users\.acl"$'
    }
}

Describe 'Get-SccacheStoreAclText' {
    BeforeAll {
        $script:Acl = Get-SccacheStoreAclText -RwHash ('a' * 64) -RoHash ('b' * 64)
        $script:Rw = ($script:Acl -split "`n" | Where-Object { $_ -like 'user sccache-rw *' })
        $script:Ro = ($script:Acl -split "`n" | Where-Object { $_ -like 'user sccache-ro *' })
    }
    It 'disables the default user' {
        $script:Acl | Should -Match '(?m)^user default off\s*$'
    }
    It 'lets the read-write user write and the read-only user only read' {
        $script:Rw | Should -Match '\+set\b'
        foreach ($write in '+set', '+setex', '+psetex', '+expire', '+pexpire', '+del') {
            $script:Ro | Should -Not -Match ([regex]::Escape($write) + '(\s|$)')
        }
        $script:Ro | Should -Match '\+get\b'
    }
    It 'grants no user a fork, flush, reconfigure or shutdown command' {
        foreach ($cmd in '+bgsave', '+save', '+flushall', '+flushdb', '+config', '+shutdown', '+debug', '+keys', '+@all', '+@admin', '+@dangerous') {
            $script:Acl | Should -Not -Match ([regex]::Escape($cmd) + '(\s|$)')
        }
    }
}

Describe 'ConvertTo-RedisMemoryBytes' {
    It 'reads mb and gb sizes and rejects anything else' {
        ConvertTo-RedisMemoryBytes '16gb' | Should -Be 16GB
        ConvertTo-RedisMemoryBytes '512mb' | Should -Be 512MB
        { ConvertTo-RedisMemoryBytes '16g' } | Should -Throw
    }
}

Describe 'Set-SccacheStoreDirectoryAcl' -Skip:(-not $IsWindows) {
    # Review finding (PR #34): icacls /inheritance:r /grant:r kept other explicit entries on the ops folder,
    # which holds a script SYSTEM runs. The folder must end with exactly three grants and its files must
    # inherit only those.
    It 'replaces every explicit entry on the folder and resets its children' {
        $dir = Join-Path $TestDrive 'store-acl'
        New-Item -ItemType Directory -Path (Join-Path $dir 'sub') -Force | Out-Null
        $file = Join-Path $dir 'sub\script.ps1'
        Set-Content -LiteralPath $file -Value 'x'
        $everyone = [System.Security.Principal.SecurityIdentifier]::new('S-1-1-0')
        foreach ($p in $dir, $file) {
            $acl = Get-Acl -LiteralPath $p
            $acl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new($everyone, 'Modify', 'Allow'))
            Set-Acl -LiteralPath $p -AclObject $acl
        }
        $sidsOf = { param($p) @((Get-Acl -LiteralPath $p).Access | ForEach-Object { $_.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value }) }
        # Positive control: the stray entry is on both before the call.
        & $sidsOf $dir | Should -Contain 'S-1-1-0'
        & $sidsOf $file | Should -Contain 'S-1-1-0'

        $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        Set-SccacheStoreDirectoryAcl -Path $dir -ServiceSid $me -ServiceRights 'ReadAndExecute'

        $acl = Get-Acl -LiteralPath $dir
        $acl.AreAccessRulesProtected | Should -BeTrue
        @(& $sidsOf $dir | Sort-Object -Unique) | Should -Be @(@('S-1-5-18', 'S-1-5-32-544', $me) | Sort-Object)
        & $sidsOf $file | Should -Not -Contain 'S-1-1-0'
        @((Get-Acl -LiteralPath $file).Access | Where-Object { -not $_.IsInherited }).Count | Should -Be 0
        $mine = @($acl.Access | Where-Object { $_.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value -eq $me })
        $mine[0].FileSystemRights.HasFlag([System.Security.AccessControl.FileSystemRights]::Write) | Should -BeFalse
    }
}

Describe 'Set-SccacheStoreProcessBound' -Skip:(-not $IsWindows) {
    BeforeEach { $script:JobName = 'CargoTools-test-' + [guid]::NewGuid().ToString('N') }

    It 'puts the process in the job at BelowNormal, and a child it starts later inherits both' {
        $child = Start-GatedChild -Body @'
$g = Start-Process -FilePath ping.exe -ArgumentList '-n','20','127.0.0.1' -PassThru -WindowStyle Hidden
[IO.File]::WriteAllText((Join-Path $dir 'grandchild'), [string]$g.Id)
Start-Sleep -Seconds 20
'@
        try {
            # Positive control: before the call the process is outside the job and at normal priority. Set
            # Normal first: a child inherits its parent's class, and the CI runner's shell is BelowNormal.
            $p = Get-Process -Id $child.Process.Id
            $p.PriorityClass = 'Normal'
            Test-SccacheStoreProcessInJob -ProcessId $child.Process.Id -JobName $script:JobName | Should -BeFalse
            (Get-Process -Id $child.Process.Id).PriorityClass | Should -Be 'Normal'

            $r = Set-SccacheStoreProcessBound -ProcessId $child.Process.Id -JobName $script:JobName -JobMemoryLimitBytes 2GB -PriorityClass BelowNormal
            $r.AssignedNow | Should -BeTrue
            $r.JobMemoryLimit | Should -Be 2GB
            Test-SccacheStoreProcessInJob -ProcessId $child.Process.Id -JobName $script:JobName | Should -BeTrue
            (Get-Process -Id $child.Process.Id).PriorityClass | Should -Be 'BelowNormal'

            Send-Go $child
            $gcFile = Join-Path $child.Dir 'grandchild'
            # Wait for a whole PID: under load the child can take tens of seconds, and the file can exist
            # before its content is written (seen in a full local run on a busy host).
            $gc = 0
            $sw = [Diagnostics.Stopwatch]::StartNew()
            while ($sw.Elapsed.TotalSeconds -lt 90) {
                $text = if (Test-Path -LiteralPath $gcFile) { Get-Content -LiteralPath $gcFile -Raw -ErrorAction SilentlyContinue }
                if ($text -and [int]::TryParse($text.Trim(), [ref]$gc) -and $gc -gt 0) { break }
                Start-Sleep -Milliseconds 200
            }
            $gc | Should -BeGreaterThan 0 -Because 'the gated child writes its grandchild PID once released'
            try {
                Test-SccacheStoreProcessInJob -ProcessId $gc -JobName $script:JobName | Should -BeTrue
                (Get-Process -Id $gc).PriorityClass | Should -Be 'BelowNormal'
            } finally { Stop-Process -Id $gc -ErrorAction SilentlyContinue }
        } finally { Stop-Process -Id $child.Process.Id -ErrorAction SilentlyContinue }
    }

    It 'finds the same job on the next call after its handle closed, and does not nest the process again' {
        $child = Start-GatedChild -Body 'Start-Sleep -Seconds 1'
        try {
            $first = Set-SccacheStoreProcessBound -ProcessId $child.Process.Id -JobName $script:JobName -JobMemoryLimitBytes 2GB -PriorityClass BelowNormal
            $first.AssignedNow | Should -BeTrue
            $first.OpenedExisting | Should -BeFalse
            $second = Set-SccacheStoreProcessBound -ProcessId $child.Process.Id -JobName $script:JobName -JobMemoryLimitBytes 3GB -PriorityClass BelowNormal
            $second.OpenedExisting | Should -BeTrue
            $second.AssignedNow | Should -BeFalse
            $second.JobMemoryLimit | Should -Be 3GB
        } finally { Stop-Process -Id $child.Process.Id -ErrorAction SilentlyContinue }
    }

    It 'refuses an allocation over the job limit that succeeds outside the job' {
        # Positive control: the same allocation in an unbounded child succeeds.
        $free = Start-GatedChild -Body (Get-AllocBody 400)
        Send-Go $free
        Wait-Child $free | Should -Be 0

        $bounded = Start-GatedChild -Body (Get-AllocBody 400)
        try {
            $p = Get-Process -Id $bounded.Process.Id
            $limit = $p.PrivateMemorySize64 + 150MB
            $null = Set-SccacheStoreProcessBound -ProcessId $bounded.Process.Id -JobName $script:JobName -JobMemoryLimitBytes $limit
            Send-Go $bounded
            Wait-Child $bounded | Should -Not -Be 0
        } finally { Stop-Process -Id $bounded.Process.Id -ErrorAction SilentlyContinue }
    }
}

Describe 'Get-SccacheStoreServerProcessId' -Skip:(-not $IsWindows) {
    It 'returns nothing for a running service that has no redis-server child' {
        Get-SccacheStoreServerProcessId -ServiceName 'EventLog' | Should -BeNullOrEmpty
    }
    It 'refuses a service name that could change the WMI query' {
        { Get-SccacheStoreServerProcessId -ServiceName "x' OR Name LIKE '%" } | Should -Throw
    }
}
