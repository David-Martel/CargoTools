#Requires -Version 5.1
<#
.SYNOPSIS
Contract tests for the on-disk cache of CargoTools' C# helper assembly (Private/Common.ps1).

.DESCRIPTION
Why these tests exist: every cargo wrapper call imports the module in a fresh process, and the import
used to compile the C# helpers with Add-Type each time (about 0.6 to 0.9 s of CPU, a quarter of the
import). The compiled assembly is now cached on disk. A cache is only safe if (1) a warm import really
skips the compiler, (2) every way the cache can be missing, unwritable or damaged still ends with
working helpers, and (3) the cached assembly behaves exactly like the in-memory one. A timing assertion
would be flaky on a loaded host, so these tests assert the observable cause instead: which path the
loader took (`$script:CargoToolsNativeLoad`) and how many times the module called Add-Type, counted by
a pass-through function the child defines before the import. (Counting loaded Microsoft.CodeAnalysis
assemblies does not work: PowerShell 7 loads them at startup on some hosts, a GitHub runner among them.)

Each case runs the module in a child PowerShell process, because the helper types live in the process
and a loaded type cannot be removed. The cold-cache case is the positive control: it must call
Add-Type, otherwise "the warm import called Add-Type zero times" would hold vacuously.

Related: Private/Common.ps1 (Import-CargoToolsNativeHelpers), docs/native-helper-cache.md (measurements).
#>
BeforeDiscovery {
    $script:HasWindowsPowerShell = [bool](Get-Command powershell.exe -ErrorAction SilentlyContinue)
    $script:HasPwsh = [bool](Get-Command pwsh -ErrorAction SilentlyContinue)
}

BeforeAll {
    $script:ModuleManifest = Join-Path (Split-Path -Parent $PSScriptRoot) 'CargoTools.psd1'

    # Runs the module import in a child process and returns what the child observed as a parsed object.
    function Invoke-ImportChild {
        param(
            [Parameter(Mandatory)][ValidateSet('pwsh', 'powershell')][string]$Host_,
            [Parameter(Mandatory)][string]$Cache
        )
        $exe = (Get-Command "$Host_$(if ($Host_ -eq 'powershell') { '.exe' })" -ErrorAction Stop).Source
        $probe = @"
`$ErrorActionPreference = 'Stop'
`$global:AddTypeCalls = 0
function global:Add-Type { `$global:AddTypeCalls++; Microsoft.PowerShell.Utility\Add-Type @args }
Import-Module '$($script:ModuleManifest)' -Force
`$module = Get-Module CargoTools
`$how = & `$module { `$script:CargoToolsNativeLoad }
`$diskHow = & `$module { `$script:CargoToolsDiskSpaceLoad }
`$copyDir = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory(`$copyDir)
`$src = Join-Path `$copyDir 'a.txt'; [IO.File]::WriteAllText(`$src, 'payload')
`$copy = [CargoTools.FileCopy]::CopyWithRetry(`$src, (Join-Path `$copyDir 'b.txt'), 1, 10)
Remove-Item -LiteralPath `$copyDir -Recurse -Force
[pscustomobject]@{
    How = `$how
    DiskSpaceHow = `$diskHow
    DiskFreeOk = ([CargoTools.DiskSpace]::FreeBytes((Get-Location).Path) -gt 0)
    AddTypeCalls = `$global:AddTypeCalls
    Quote = [CargoTools.ShellEscape]::QuoteArg("it's a b")
    Join = [CargoTools.ShellEscape]::JoinArgs([string[]]@('x', 'y z', ''))
    CopyOk = `$copy.Success
    CopyAttempts = `$copy.Attempts
} | ConvertTo-Json -Compress
"@
        $saved = $env:CARGOTOOLS_NATIVE_CACHE
        try {
            $env:CARGOTOOLS_NATIVE_CACHE = $Cache
            $out = & $exe -NoLogo -NoProfile -NonInteractive -Command $probe
            if ($LASTEXITCODE -ne 0) { throw "child $Host_ exited $LASTEXITCODE`: $out" }
            return ($out | Select-Object -Last 1) | ConvertFrom-Json
        }
        finally { $env:CARGOTOOLS_NATIVE_CACHE = $saved }
    }
}

Describe 'CargoTools native helper cache' -Tag 'Unit', 'NativeCache' -Skip:([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    BeforeEach {
        $script:Cache = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    }

    Context 'PowerShell 7 (Core)' -Skip:(-not $script:HasPwsh) {
        It 'compiles once on a cold cache, which is the positive control that Add-Type is called' {
            $cold = Invoke-ImportChild -Host_ pwsh -Cache $script:Cache
            $cold.How | Should -Be 'compiled-cache'
            $cold.AddTypeCalls | Should -BeGreaterThan 0 -Because 'a cold import must compile, or the warm assertion below proves nothing'
            # Two sources, two cache files: the shell helpers and the DiskSpace probes (see docs/native-helper-cache.md).
            @(Get-ChildItem -LiteralPath $script:Cache -Filter 'CargoTools.Native-*-core.dll').Count | Should -Be 2
            $cold.DiskSpaceHow | Should -Be 'compiled-cache'
            $cold.DiskFreeOk | Should -BeTrue
        }

        It 'loads the cached assembly without calling Add-Type on a warm import' {
            [void](Invoke-ImportChild -Host_ pwsh -Cache $script:Cache)
            $warm = Invoke-ImportChild -Host_ pwsh -Cache $script:Cache
            $warm.How | Should -Be 'cache'
            $warm.DiskSpaceHow | Should -Be 'cache'
            $warm.AddTypeCalls | Should -Be 0
            $warm.Quote | Should -Be "'it'`"'`"'s a b'"
        }

        It 'behaves identically from the cache and from the in-memory fallback' {
            [void](Invoke-ImportChild -Host_ pwsh -Cache $script:Cache)
            $cached = Invoke-ImportChild -Host_ pwsh -Cache $script:Cache
            # A cache path that is a FILE cannot be created as a directory, which forces the fallback.
            $blocker = Join-Path $TestDrive 'not-a-directory'
            [IO.File]::WriteAllText($blocker, 'x')
            $inline = Invoke-ImportChild -Host_ pwsh -Cache $blocker
            $cached.How | Should -Be 'cache'
            $inline.How | Should -Be 'inline'
            $inline.Quote | Should -Be $cached.Quote
            $inline.Join | Should -Be $cached.Join
            $inline.CopyOk | Should -BeTrue
            $inline.CopyOk | Should -Be $cached.CopyOk
            $inline.CopyAttempts | Should -Be $cached.CopyAttempts
        }

        It 'recovers when the cached assembly is damaged' {
            [void](Invoke-ImportChild -Host_ pwsh -Cache $script:Cache)
            # Damage every cached assembly: each source is cached on its own and must recover on its own.
            $dlls = @(Get-ChildItem -LiteralPath $script:Cache -Filter 'CargoTools.Native-*-core.dll')
            $dlls.Count | Should -Be 2
            foreach ($dll in $dlls) { [IO.File]::WriteAllBytes($dll.FullName, [byte[]](1..64)) }
            $damaged = Invoke-ImportChild -Host_ pwsh -Cache $script:Cache
            $damaged.How | Should -Be 'inline'
            $damaged.DiskSpaceHow | Should -Be 'inline'
            $damaged.DiskFreeOk | Should -BeTrue
            $damaged.AddTypeCalls | Should -BeGreaterThan 0
            $damaged.CopyOk | Should -BeTrue
            $damaged.Quote | Should -Be "'it'`"'`"'s a b'"
        }

        It 'does not leave temporary files behind' {
            [void](Invoke-ImportChild -Host_ pwsh -Cache $script:Cache)
            @(Get-ChildItem -LiteralPath $script:Cache -Filter '*.tmp').Count | Should -Be 0
        }
    }

    Context 'Windows PowerShell 5.1 (Desktop)' -Skip:(-not $script:HasWindowsPowerShell) {
        It 'caches and reuses a Desktop assembly, separate from the Core one' {
            $cold = Invoke-ImportChild -Host_ powershell -Cache $script:Cache
            $cold.How | Should -Be 'compiled-cache'
            $warm = Invoke-ImportChild -Host_ powershell -Cache $script:Cache
            $warm.How | Should -Be 'cache'
            $warm.DiskSpaceHow | Should -Be 'cache'
            $warm.AddTypeCalls | Should -Be 0
            $warm.CopyOk | Should -BeTrue
            @(Get-ChildItem -LiteralPath $script:Cache -Filter 'CargoTools.Native-*-desktop.dll').Count | Should -Be 2
        }

        It 'does not reuse a cache that PowerShell 7 wrote into the same directory' -Skip:(-not $script:HasPwsh) {
            [void](Invoke-ImportChild -Host_ pwsh -Cache $script:Cache)
            $desktop = Invoke-ImportChild -Host_ powershell -Cache $script:Cache
            $desktop.How | Should -Be 'compiled-cache' -Because 'a Core-built assembly does not load in 5.1, so Desktop must not reuse it'
            $desktop.Quote | Should -Be "'it'`"'`"'s a b'"
        }
    }
}
