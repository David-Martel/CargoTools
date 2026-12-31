<#
.SYNOPSIS
The Visual Studio environment is loaded once and then kept in a file.

Why: the Visual Studio script takes about 5 s, and each session of an agent starts anew. A kept environment that is wrong would
be worse than a slow one: it would compile with a compiler that is gone, or not with the one that was just installed. So most
cases here are about when the file must not be used. A stand-in script counts its own runs; no Visual Studio is needed.
#>
BeforeAll {
    . (Join-Path $PSScriptRoot 'Support/TestEnvironment.ps1')
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'CargoTools.psd1') -Force
    $script:CargoModule = Get-Module CargoTools
    $script:Names = 'PATH', 'INCLUDE', 'LIB', 'LIBPATH', 'VSCMD_VER', 'VCINSTALLDIR', 'VCToolsInstallDir', '__VSCMD_PREINIT_PATH', 'LOCALAPPDATA', 'CARGOTOOLS_MSVC_ENV_INITIALIZED', 'CARGOTOOLS_FORCE_MSVC_ENV', 'MY_TOKEN'
    $script:Had = @{}; foreach ($n in $script:Names) { $script:Had[$n] = [Environment]::GetEnvironmentVariable($n) }
}

AfterAll { foreach ($n in $script:Names) { Set-TestEnvVariable -Name $n -Value $script:Had[$n] } }

Describe 'The kept Visual Studio environment' -Skip:(-not $IsWindows) {
    BeforeEach {
        $script:Root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); $script:Tools = Join-Path $script:Root 'tools'
        $null = New-Item -ItemType Directory -Path $script:Tools -Force; Set-Content -LiteralPath (Join-Path $script:Tools 'cl.exe') -Value 'x'
        $script:Runs = Join-Path $script:Root 'runs'
        $script:Script = Join-Path $script:Root 'msvc-env.ps1'
        Set-Content -LiteralPath $script:Script -Value @"
param(`$Arch, `$HostArch, `$VSVersion, [switch]`$NoChocoRefresh)
Add-Content -LiteralPath '$script:Runs' -Value run
`$env:__VSCMD_PREINIT_PATH = `$env:PATH; `$env:INCLUDE = 'inc'; `$env:LIB = 'lib'; `$env:VSCMD_VER = '18'; `$env:VCINSTALLDIR = 'vc'; `$env:VCToolsInstallDir = '$script:Tools'
`$env:PATH = '$script:Tools;C:\second;' + `$env:PATH + ';C:\last'
"@
        # A new session: nothing of the compiler is set, and PATH is the caller's.
        $script:NewSession = { param($Path)
            foreach ($n in 'INCLUDE', 'LIB', 'LIBPATH', 'VSCMD_VER', 'VCINSTALLDIR', 'VCToolsInstallDir', '__VSCMD_PREINIT_PATH', 'CARGOTOOLS_MSVC_ENV_INITIALIZED', 'CARGOTOOLS_FORCE_MSVC_ENV') { Set-TestEnvVariable -Name $n -Value $null }
            $env:PATH = $Path }
        $script:Load = { & $script:CargoModule { Ensure-MsvcEnv } }
        $script:Count = { @(Get-Content -LiteralPath $script:Runs -ErrorAction SilentlyContinue).Count }
        $env:LOCALAPPDATA = $script:Root; $env:MY_TOKEN = 'not-for-a-file'
        $env:B_SCRIPT = $script:Script; Mock Resolve-UserScript -ModuleName CargoTools { $env:B_SCRIPT }
        Mock Get-MsvcInfo -ModuleName CargoTools { $null }
        Mock Get-VsInstallStamp -ModuleName CargoTools { $env:B_STAMP }
        $env:B_STAMP = 'vs1'
        $script:System = "$env:SystemRoot\System32"
        & $script:NewSession $script:System; & $script:Load
    }
    AfterEach { foreach ($n in "B_STAMP", "B_SCRIPT") { Set-TestEnvVariable -Name $n -Value $null }; foreach ($n in $script:Names) { Set-TestEnvVariable -Name $n -Value $script:Had[$n] } }

    It 'gives the next session the same without a run of the script, around the PATH of that session' {
        & $script:NewSession "C:\mine;$script:System"; & $script:Load
        & $script:Count | Should -Be 1
        $env:PATH | Should -BeExactly "$script:Tools;C:\second;C:\mine;$script:System;C:\last"
        "$env:INCLUDE $env:LIB $env:VSCMD_VER $env:VCINSTALLDIR $env:CARGOTOOLS_MSVC_ENV_INITIALIZED" | Should -BeExactly 'inc lib 18 vc 1'
        $env:__VSCMD_PREINIT_PATH | Should -BeExactly "C:\mine;$script:System"
    }

    It 'keeps only what the script changed: no PATH of the session and no variable of the user' {
        $text = Get-Content -Path (Join-Path $script:Root 'CargoTools\msvc-env-*.json') -Raw
        $text | Should -Match 'cargotools-msvc-env/v1'
        $text | Should -Not -Match 'MY_TOKEN|not-for-a-file|System32'
    }

    It 'runs the script again when <Case>' -TestCases @(
        @{ Case = 'an installation of Visual Studio or a Windows SDK has changed'; Do = { $env:B_STAMP = 'vs2' } }
        @{ Case = 'the compiler of the file is gone'; Do = { Remove-Item -LiteralPath $script:Tools -Recurse } }
        @{ Case = 'only the compiler itself is gone, not its folder'; Do = { Remove-Item -LiteralPath (Join-Path $script:Tools 'cl.exe') } }
        @{ Case = 'the file is damaged'; Do = { Get-ChildItem (Join-Path $script:Root 'CargoTools\msvc-env-*.json') | Set-Content -Value '{ "schema": ' } }
        @{ Case = 'the script itself has changed'; Do = { Add-Content -LiteralPath $script:Script -Value '# newer' } }
        @{ Case = 'the caller asks for it'; Do = { $env:CARGOTOOLS_FORCE_MSVC_ENV = '1' } }
        @{ Case = 'the session has a compiler setting of its own'; Do = { $env:INCLUDE = 'own' } }
        @{ Case = 'nobody can say what is installed'; Do = { $env:B_STAMP = '' } }
    ) {
        param($Case, $Do)
        & $script:NewSession $script:System
        . $Do
        & $script:Load
        & $script:Count | Should -Be 2
        $env:LIB | Should -BeExactly 'lib'
    }

    It 'never keeps a setting of the caller' {
        # Control for the case above: after a session with its own INCLUDE the kept file still holds the script's.
        & $script:NewSession $script:System; $env:INCLUDE = 'own'; & $script:Load
        & $script:NewSession $script:System; & $script:Load
        & $script:Count | Should -Be 2
        $env:INCLUDE | Should -BeExactly 'inc'
    }
}

Describe 'The kept environment and Windows PowerShell 5.1' -Skip:(-not $IsWindows) {
    It 'loads the compiler environment there, in every session' {
        # Detects: a call that 5.1 does not have, thrown before the Visual Studio script runs. The wrapper then went on with a
        # warning and without any compiler environment. 5.1 may go the long way each time.
        $ps5 = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
        if (-not (Test-Path $ps5)) { Set-ItResult -Skipped -Because 'there is no Windows PowerShell'; return }
        $home5 = Join-Path $TestDrive 'home5'; $null = New-Item -ItemType Directory -Path "$home5\bin" -Force
        Set-Content -LiteralPath "$home5\bin\msvc-env.ps1" -Value @'
param($Arch, $HostArch, $VSVersion, [switch]$NoChocoRefresh)
$env:INCLUDE = 'inc'; $env:LIB = 'lib'; $env:PATH = 'C:\new;' + $env:PATH
'@
        $text = @'
$env:PSModulePath = [Environment]::GetEnvironmentVariable('PSModulePath', 'Machine')
'INCLUDE', 'LIB', 'LIBPATH', 'VSCMD_VER', 'CARGOTOOLS_MSVC_ENV_INITIALIZED' | ForEach-Object { Remove-Item "Env:$_" -ErrorAction SilentlyContinue }
$env:USERPROFILE = $env:LOCALAPPDATA = 'HOME5'
Import-Module 'MODULE'
& (Get-Module CargoTools) { Ensure-MsvcEnv }
"include=$env:INCLUDE lib=$env:LIB"
'@.Replace('HOME5', $home5).Replace('MODULE', (Join-Path (Split-Path -Parent $PSScriptRoot) 'CargoTools.psd1'))
        foreach ($session in 1, 2) { "$(& $ps5 -NoProfile -ExecutionPolicy Bypass -EncodedCommand ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($text))) 2>&1)" | Should -Match 'include=inc lib=lib' }
    }
}

Describe 'The stamp of the installations' -Skip:(-not $IsWindows) {
    It 'changes when an installation is updated or added, and is empty when there is none' {
        $data = Join-Path $TestDrive 'data'; $one = Join-Path $data 'Microsoft\VisualStudio\Packages\_Instances\aaaa'
        $had = $env:ProgramData
        try {
            $env:ProgramData = $data
            & $script:CargoModule { Get-VsInstallStamp } | Should -BeNullOrEmpty
            $null = New-Item -ItemType Directory -Path $one -Force; $state = Join-Path $one 'state.json'; Set-Content $state '{}'
            $first = & $script:CargoModule { Get-VsInstallStamp }
            & $script:CargoModule { Get-VsInstallStamp } | Should -BeExactly $first
            (Get-Item $state).LastWriteTimeUtc = [datetime]::UtcNow.AddHours(1)
            $second = & $script:CargoModule { Get-VsInstallStamp }
            $second | Should -Not -BeExactly $first
            $null = New-Item -ItemType Directory -Path "$one-b" -Force; Set-Content "$one-b\state.json" '{}'
            & $script:CargoModule { Get-VsInstallStamp } | Should -Not -BeExactly $second
        } finally { $env:ProgramData = $had }
    }
}
