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
Every address here is an RFC 5737 documentation address. Job tests run only on Windows. They need no elevation:
tests that reopen a job give it an access list that adds the calling account (the store's own list admits only
SYSTEM and Administrators). The existing-owner test is the exception: it needs a token whose default owner is
not the user (elevated) and skips otherwise.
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
    # The ACL tests leave this account with read-only access; give it full control back so TestDrive cleanup
    # can delete the files (the account owns the folders, so it may rewrite their DACL).
    function script:Grant-TestOwnerAccess([string]$Path) {
        $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        & icacls.exe $Path /grant "*${me}:(OI)(CI)F" /T /C /L /Q | Out-Null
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

Describe 'Installer service definition' {
    It 'makes the store depend on Tcpip only, never on Tailscale' {
        # 2026-12-11: with a Tailscale dependency, a Tailscale MSI upgrade on the store host stopped the store for
        # LAN clients too. Pinned from the script's AST: every "Invoke-Sc config ... depend=" call must name
        # Tcpip alone. Positive control: the walk finds at least one such call, so the check cannot pass vacuously.
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:Tools 'Install-SccacheRemoteStore.ps1'), [ref]$null, [ref]$null)
        $calls = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Invoke-Sc' -and (@($n.CommandElements | ForEach-Object { $_.Extent.Text }) -contains 'depend=') }, $true))
        $calls.Count | Should -BeGreaterThan 0
        foreach ($c in $calls) {
            $texts = @($c.CommandElements | ForEach-Object { $_.Extent.Text })
            $texts[[array]::IndexOf($texts, 'depend=') + 1] | Should -Be 'Tcpip'
        }
    }
    It 'accepts -Port with -Uninstall, since the firewall rule name carries the port' {
        # Review finding (PR #34): -Port was Install-only, so -Uninstall could not remove a non-default port's rule.
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:Tools 'Install-SccacheRemoteStore.ps1'), [ref]$null, [ref]$null)
        $sets = { param($name) @(($ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq $name }).Attributes |
            ForEach-Object { $_.NamedArguments } | Where-Object ArgumentName -eq 'ParameterSetName' | ForEach-Object { $_.Argument.SafeGetValue() }) }
        & $sets 'RemoveData' | Should -Be @('Uninstall')   # positive control: the walk reads parameter sets
        & $sets 'Port' | Should -Contain 'Uninstall'
        & $sets 'Port' | Should -Contain 'Install'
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
    It 'adds optional ::1 loopback and IPv6 addresses when -IncludeIPv6 is set' {
        $v6Conf = Get-SccacheStoreConfText -Port 6390 -Addresses '192.0.2.10', '2001:db8::10' `
            -OpsDir 'R:\store\ops' -StoreDir 'R:\store\data' -MaxMemory '16gb' -SaveSeconds 21600 -IncludeIPv6
        $v6Conf | Should -Match '(?m)^bind 127\.0\.0\.1 -::1 -192\.0\.2\.10 -2001:db8::10$'
    }
    It 'supports multiple key prefixes and an optional shared fleet user without enabling dangerous commands' {
        $sharedAcl = Get-SccacheStoreAclText -RwHash ('a' * 64) -RoHash ('b' * 64) -KeyPrefixes @('cargotools', 'sccache') `
            -SharedUser 'sccache' -SharedHash ('c' * 64)
        $sharedAcl | Should -Match '(?m)^user sccache on #c{64} ~cargotools\* ~sccache\* '
        $sharedAcl | Should -Match '(?m)^user sccache-ro on #b{64} ~cargotools\* ~sccache\* '
        $sharedAcl | Should -Not -Match '\+flushall(\s|$)'
        { Get-SccacheStoreAclText -RwHash ('a' * 64) -RoHash ('b' * 64) -SharedUser 'sccache-ro' -SharedHash ('c' * 64) } | Should -Throw
        { Get-SccacheStoreAclText -RwHash ('a' * 64) -RoHash ('b' * 64) -SharedUser 'sccache' -SharedHash 'not-hex' } | Should -Throw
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
        try {
            Set-SccacheStoreDirectoryAcl -Path $dir -ServiceSid $me -ServiceRights 'ReadAndExecute' -OwnerSid $me

            $acl = Get-Acl -LiteralPath $dir
            $acl.AreAccessRulesProtected | Should -BeTrue
            @(& $sidsOf $dir | Sort-Object -Unique) | Should -Be @(@('S-1-5-18', 'S-1-5-32-544', $me) | Sort-Object)
            & $sidsOf $file | Should -Not -Contain 'S-1-1-0'
            @((Get-Acl -LiteralPath $file).Access | Where-Object { -not $_.IsInherited }).Count | Should -Be 0
            $mine = @($acl.Access | Where-Object { $_.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value -eq $me })
            $mine[0].FileSystemRights.HasFlag([System.Security.AccessControl.FileSystemRights]::Write) | Should -BeFalse
        } finally { Grant-TestOwnerAccess $dir }
    }

    It 'does not enter a <Kind> below the folder to reset another path' -ForEach @(@{ Kind = 'Junction' }, @{ Kind = 'SymbolicLink' }) {
        # Review finding (PR #34): the service can write its data folder, so it could plant a link there; an
        # elevated reset that followed it would rewrite the ACL of whatever it points at. icacls /reset /T
        # reset the files behind a junction even with /L, and the target folder of a symbolic link without it.
        $dir = Join-Path $TestDrive "store-$Kind"
        $outside = Join-Path $TestDrive "outside-$Kind"
        $outsideFile = Join-Path $outside 'f.txt'
        New-Item -ItemType Directory -Path $dir, $outside -Force | Out-Null
        Set-Content -LiteralPath $outsideFile -Value 'x'
        $everyone = [System.Security.Principal.SecurityIdentifier]::new('S-1-1-0')
        foreach ($p in $outside, $outsideFile) {
            $acl = Get-Acl -LiteralPath $p
            $acl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new($everyone, 'Modify', 'Allow'))
            Set-Acl -LiteralPath $p -AclObject $acl
        }
        try { New-Item -ItemType $Kind -Path (Join-Path $dir 'link') -Target $outside -ErrorAction Stop | Out-Null }
        catch { Set-ItResult -Skipped -Because "this account cannot create a $Kind ($($_.Exception.Message))"; return }
        $everyoneOn = { param($p) @((Get-Acl -LiteralPath $p).Access | Where-Object { -not $_.IsInherited -and $_.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value -eq 'S-1-1-0' }).Count }
        & $everyoneOn $outside | Should -Be 1       # positive controls
        & $everyoneOn $outsideFile | Should -Be 1
        $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        try {
            Set-SccacheStoreDirectoryAcl -Path $dir -ServiceSid $me -ServiceRights 'Modify' -OwnerSid $me
            & $everyoneOn $outside | Should -Be 1
            & $everyoneOn $outsideFile | Should -Be 1
        } finally { Grant-TestOwnerAccess $dir }
    }

    It 'with -NoRecurse sets the folder and leaves what is below it alone' {
        # The installer restricts the data root this way, so the live data folder never loses Modify mid-install.
        $dir = Join-Path $TestDrive 'store-norecurse'
        $sub = Join-Path $dir 'data'
        New-Item -ItemType Directory -Path $sub -Force | Out-Null
        $everyone = [System.Security.Principal.SecurityIdentifier]::new('S-1-1-0')
        $acl = Get-Acl -LiteralPath $sub
        $acl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new($everyone, 'Modify', 'Allow'))
        Set-Acl -LiteralPath $sub -AclObject $acl
        $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        try {
            Set-SccacheStoreDirectoryAcl -Path $dir -ServiceSid $me -ServiceRights 'ReadAndExecute' -OwnerSid $me -NoRecurse
            (Get-Acl -LiteralPath $dir).AreAccessRulesProtected | Should -BeTrue
            @((Get-Acl -LiteralPath $sub).Access | Where-Object { -not $_.IsInherited }).Count | Should -BeGreaterThan 0
            # Positive control: without -NoRecurse the explicit entry below is reset away.
            Set-SccacheStoreDirectoryAcl -Path $dir -ServiceSid $me -ServiceRights 'ReadAndExecute' -OwnerSid $me
            @((Get-Acl -LiteralPath $sub).Access | Where-Object { -not $_.IsInherited }).Count | Should -Be 0
        } finally { Grant-TestOwnerAccess $dir }
    }

    It 'makes Administrators the owner by default' {
        # An owner can always rewrite the DACL, so a folder left owned by another account is not restricted.
        $fn = (Get-Item function:Set-SccacheStoreDirectoryAcl).ScriptBlock.Ast
        $p = $fn.Body.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'OwnerSid' }
        $p.DefaultValue.SafeGetValue() | Should -Be 'S-1-5-32-544'
    }

    It 'changes the owner when the caller may (elevated)' -Skip:(-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        # Review finding (PR #34): the files below keep their owner otherwise, and an owner keeps WRITE_DAC; the
        # installer overwrites ops files in place, so an old owner of the SYSTEM-run script would survive.
        $dir = Join-Path $TestDrive 'store-owner'
        New-Item -ItemType Directory -Path (Join-Path $dir 'sub') -Force | Out-Null
        $file = Join-Path $dir 'sub\Test-SccacheRemoteStoreBind.ps1'
        Set-Content -LiteralPath $file -Value 'x'
        $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $ownerOf = { param($p) (Get-Acl -LiteralPath $p).GetOwner([System.Security.Principal.SecurityIdentifier]).Value }
        try {
            # Positive control: the owner can be moved to this account, so the next check sees a real change.
            Set-SccacheStoreDirectoryAcl -Path $dir -ServiceSid $me -ServiceRights 'ReadAndExecute' -OwnerSid $me
            & $ownerOf $dir | Should -Be $me
            & $ownerOf $file | Should -Be $me
            Set-SccacheStoreDirectoryAcl -Path $dir -ServiceSid $me -ServiceRights 'ReadAndExecute'
            & $ownerOf $dir | Should -Be 'S-1-5-32-544'
            & $ownerOf (Join-Path $dir 'sub') | Should -Be 'S-1-5-32-544'
            & $ownerOf $file | Should -Be 'S-1-5-32-544'
        } finally { Grant-TestOwnerAccess $dir }
    }
}

Describe 'Stop-SccacheStoreService and Restart-SccacheStoreService' {
    # The Redis wrapper's stop is reported as failed although the service ends Stopped (store host, PR #34);
    # a bare Restart-Service under ErrorAction Stop aborted. These pin the tolerant path and its limit.
    BeforeAll {
        # A disposable stand-in for ServiceController, so the tests can see that its SCM handle is released
        # (review finding, PR #34: an open handle turns the uninstaller's sc.exe delete into "marked for deletion").
        Add-Type -TypeDefinition @'
public sealed class CargoToolsFixtureService : System.IDisposable {
    public string Status = "Running";
    public int Waited, Disposed;
    public bool WaitThrows;
    public void WaitForStatus(string status, System.TimeSpan timeout) {
        Waited++;
        if (WaitThrows) throw new System.TimeoutException("fixture: never stopped");
        Status = status;
    }
    public void Dispose() { Disposed++; }
}
'@
    }
    BeforeEach {
        $script:Svc = [CargoToolsFixtureService]::new()
        Mock Get-Service { $script:Svc }
        Mock Stop-Service { throw 'fixture: Service ''x'' cannot be stopped' }
        Mock Start-Service { }
    }
    It 'waits for Stopped and starts again when the stop is reported as failed' {
        { Restart-SccacheStoreService -Name 'fixture-svc' } | Should -Not -Throw
        $script:Svc.Waited | Should -Be 1
        $script:Svc.Disposed | Should -Be 1
        Should -Invoke Start-Service -Times 1 -Exactly
    }
    It 'throws and does not start when the service never stops' {
        $script:Svc.WaitThrows = $true
        { Restart-SccacheStoreService -Name 'fixture-svc' -StopTimeoutSeconds 1 } | Should -Throw
        $script:Svc.Disposed | Should -Be 1
        Should -Invoke Start-Service -Times 0 -Exactly
    }
    It 'does not stop a service that is already stopped' {
        $script:Svc.Status = 'Stopped'
        Stop-SccacheStoreService -Name 'fixture-svc'
        Should -Invoke Stop-Service -Times 0 -Exactly
        $script:Svc.Waited | Should -Be 0
        $script:Svc.Disposed | Should -Be 1
    }
}

Describe 'Set-SccacheStoreProcessBound' -Skip:(-not $IsWindows) {
    BeforeAll {
        # The default access list admits only SYSTEM and elevated Administrators, so an unelevated run could not
        # reopen the job. Tests that reopen it pass this list, which adds the caller (review finding, PR #34).
        $script:Me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $script:MineSddl = "D:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;GA;;;$($script:Me))"
    }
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

            $r = Set-SccacheStoreProcessBound -ProcessId $child.Process.Id -JobName $script:JobName -JobMemoryLimitBytes 2GB -PriorityClass BelowNormal -JobSddl $script:MineSddl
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
            $first = Set-SccacheStoreProcessBound -ProcessId $child.Process.Id -JobName $script:JobName -JobMemoryLimitBytes 2GB -PriorityClass BelowNormal -JobSddl $script:MineSddl
            $first.AssignedNow | Should -BeTrue
            $first.OpenedExisting | Should -BeFalse
            $second = Set-SccacheStoreProcessBound -ProcessId $child.Process.Id -JobName $script:JobName -JobMemoryLimitBytes 3GB -PriorityClass BelowNormal -JobSddl $script:MineSddl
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

    It 'leaves the bounded process a query-only handle to its job' {
        # Review finding (PR #34): the handle that keeps the job's name alive was duplicated with the creator's
        # full access, so the store process could clear its own memory limit (JOB_OBJECT_SET_ATTRIBUTES, 0x10).
        $child = Start-GatedChild -Body 'Start-Sleep -Seconds 1'
        try {
            $null = Set-SccacheStoreProcessBound -ProcessId $child.Process.Id -JobName $script:JobName -JobMemoryLimitBytes 2GB -JobSddl $script:MineSddl
            $masks = @(Get-SccacheStoreJobHandleAccess -ProcessId $child.Process.Id -JobName $script:JobName)
            # Positive control: the handle snapshot finds the one handle the bound left in the process.
            $masks.Count | Should -Be 1
            $masks[0] | Should -Be 0x4
            ($masks[0] -band 0x10) | Should -Be 0
        } finally { Stop-Process -Id $child.Process.Id -ErrorAction SilentlyContinue }
    }

    It 'creates the job with an access list of SYSTEM and Administrators only' {
        # Review finding (PR #34): the default DACL named only the creating account, so a job made by the
        # SYSTEM watchdog could refuse the elevated installer, and the other way round.
        Get-SccacheStoreJobSddl -JobName $script:JobName | Should -BeNullOrEmpty   # positive control: no job yet
        $child = Start-GatedChild -Body 'Start-Sleep -Seconds 1'
        try {
            $null = Set-SccacheStoreProcessBound -ProcessId $child.Process.Id -JobName $script:JobName -JobMemoryLimitBytes 2GB
            # Read as the job's owner (implicit READ_CONTROL), so this needs no elevation either.
            $sddl = Get-SccacheStoreJobSddl -JobName $script:JobName
            # Exactly two allow entries, full job access, SYSTEM and Administrators; nothing else may follow.
            $sddl | Should -Match '^D:P(\(A;;(GA|0x1f00[13]f);;;(SY|BA)\)){2}$'
            $trustees = @([regex]::Matches($sddl, '\(A;[^;]*;[^;]*;;;([^)]+)\)') | ForEach-Object { $_.Groups[1].Value } | Sort-Object)
            $trustees | Should -Be @('BA', 'SY')
        } finally { Stop-Process -Id $child.Process.Id -ErrorAction SilentlyContinue }
    }

    It 'reports a job it may not open as an error, not as absent' {
        # Review finding (PR #34): any failed open read as "no job", so access denied looked like a missing job
        # and the watchdog would bind the store again. A SYSTEM-only job is refused even to an elevated caller.
        $child = Start-GatedChild -Body 'Start-Sleep -Seconds 1'
        try {
            $null = Set-SccacheStoreProcessBound -ProcessId $child.Process.Id -JobName $script:JobName -JobSddl 'D:P(A;;GA;;;SY)'
            $err = $null
            try { $null = Test-SccacheStoreProcessInJob -ProcessId $child.Process.Id -JobName $script:JobName } catch { $err = $_.Exception }
            $err | Should -Not -BeNullOrEmpty
            while ($err -and $err -isnot [System.ComponentModel.Win32Exception]) { $err = $err.InnerException }
            $err.NativeErrorCode | Should -Be 5
            # Positive control: a name that does not exist is still "absent", not an error.
            Test-SccacheStoreProcessInJob -ProcessId $child.Process.Id -JobName ($script:JobName + '-none') | Should -BeFalse
            Get-SccacheStoreJobSddl -JobName ($script:JobName + '-none') | Should -BeNullOrEmpty
        } finally { Stop-Process -Id $child.Process.Id -ErrorAction SilentlyContinue }
    }

    It 'refuses an existing job whose access list admits someone the requested one does not' {
        # Review finding (PR #34): the service account may create global objects, so it could create the job
        # name first with a wide DACL; opening that job would leave the store able to lift its own limits.
        $holder = Start-GatedChild -Body 'Start-Sleep -Seconds 1'
        $target = Start-GatedChild -Body 'Start-Sleep -Seconds 1'
        try {
            $wide = $script:MineSddl + '(A;;GA;;;WD)'
            $null = Set-SccacheStoreProcessBound -ProcessId $holder.Process.Id -JobName $script:JobName -JobSddl $wide
            { Set-SccacheStoreProcessBound -ProcessId $target.Process.Id -JobName $script:JobName -JobSddl $script:MineSddl } |
                Should -Throw -ExpectedMessage '*admits S-1-1-0*'
            Test-SccacheStoreProcessInJob -ProcessId $target.Process.Id -JobName $script:JobName | Should -BeFalse
            # Positive control: an existing job whose list is within the requested one is used.
            $r = Set-SccacheStoreProcessBound -ProcessId $target.Process.Id -JobName $script:JobName -JobSddl $wide
            $r.OpenedExisting | Should -BeTrue
            $r.AssignedNow | Should -BeTrue
        } finally {
            Stop-Process -Id $holder.Process.Id -ErrorAction SilentlyContinue
            Stop-Process -Id $target.Process.Id -ErrorAction SilentlyContinue
        }
    }

    It 'refuses an existing job whose owner the requested access list does not allow' {
        # Review finding (PR #34): an owner keeps WRITE_DAC, so a job the service account created with exactly
        # the expected DACL could still be widened by it. A new job is owned by the token's default owner; an
        # elevated token's is Administrators, so a list without Administrators keeps the DACL within it while
        # leaving the owner outside. An unelevated token owns objects as the user itself and cannot build this.
        $tokenOwner = [System.Security.Principal.WindowsIdentity]::GetCurrent().Owner.Value
        if ($tokenOwner -eq $script:Me) { Set-ItResult -Skipped -Because 'this token owns new objects as the user itself (unelevated)'; return }
        $holder = Start-GatedChild -Body 'Start-Sleep -Seconds 1'
        $target = Start-GatedChild -Body 'Start-Sleep -Seconds 1'
        try {
            $withoutOwner = "D:P(A;;GA;;;SY)(A;;GA;;;$($script:Me))"
            $withOwner = $withoutOwner + "(A;;GA;;;$tokenOwner)"
            $null = Set-SccacheStoreProcessBound -ProcessId $holder.Process.Id -JobName $script:JobName -JobSddl $withoutOwner
            { Set-SccacheStoreProcessBound -ProcessId $target.Process.Id -JobName $script:JobName -JobSddl $withoutOwner } |
                Should -Throw -ExpectedMessage "*owner $tokenOwner*"
            # Positive control: the same job, DACL unchanged, is used once its owner is in the requested list.
            $r = Set-SccacheStoreProcessBound -ProcessId $target.Process.Id -JobName $script:JobName -JobSddl $withOwner
            $r.OpenedExisting | Should -BeTrue
            $r.AssignedNow | Should -BeTrue
        } finally {
            Stop-Process -Id $holder.Process.Id -ErrorAction SilentlyContinue
            Stop-Process -Id $target.Process.Id -ErrorAction SilentlyContinue
        }
    }
}

Describe 'Get-SccacheStoreServerProcessId' -Skip:(-not $IsWindows) {
    It 'returns nothing for a running service that has no redis-server child' {
        Get-SccacheStoreServerProcessId -ServiceName 'EventLog' | Should -BeNullOrEmpty
    }
    It 'returns nothing, without throwing, when the process exits before its owner is read' {
        # Review finding (PR #34): a restart between the process query and GetOwner aborted the watchdog.
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_Service' } { [pscustomobject]@{ ProcessId = 4242 } }
        # A client-only CIM instance: Invoke-CimMethod's -InputObject binds only a real CimInstance.
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_Process' } { New-CimInstance -ClassName Win32_Process -Property @{ ProcessId = [uint32]4343 } -ClientOnly }
        Mock Invoke-CimMethod { throw [Microsoft.Management.Infrastructure.CimException]::new('fixture: Not found') }
        { Get-SccacheStoreServerProcessId -ServiceName 'fixture-svc' } | Should -Not -Throw
        Get-SccacheStoreServerProcessId -ServiceName 'fixture-svc' | Should -BeNullOrEmpty
        Should -Invoke Invoke-CimMethod -Times 2 -Exactly
        # Positive control: with the right owner the same fixture returns the PID.
        Mock Invoke-CimMethod { [pscustomobject]@{ ReturnValue = 0; Domain = 'NT SERVICE'; User = 'fixture-svc' } }
        Get-SccacheStoreServerProcessId -ServiceName 'fixture-svc' | Should -Be 4343
    }
    It 'refuses a service name that could change the WMI query' {
        { Get-SccacheStoreServerProcessId -ServiceName "x' OR Name LIKE '%" } | Should -Throw
    }
}
