# Requires Pester 5+, the real argument parsers and mock build backends.
# Protects Intel defaults and explicitly selected Apple Silicon builds on macOS.
# Detects implicit ARM targets and accidental routing to a non-Mac host.
# See Public/Invoke-CargoMacos.ps1, Public/Invoke-CargoRoute.ps1 and Private/AppleTarget.ps1.
BeforeAll {
    Import-Module (Join-Path (Split-Path $PSScriptRoot) 'CargoTools.psd1') -Force
}

Describe 'Apple target selection' {
    BeforeEach {
        Mock Invoke-CargoDocker -ModuleName CargoTools { return ($ArgumentList -join '|') }
        Mock Invoke-CargoWrapper -ModuleName CargoTools { throw 'unexpected native build' }
        Mock Invoke-CargoWsl -ModuleName CargoTools { throw 'unexpected WSL build' }
    }

    It 'defaults to Intel and retains cargo flags' {
        Invoke-CargoMacos -ArgumentList @('build','--release') |
            Should -Match '--target\|x86_64-apple-darwin\|--release$'
    }

    It 'accepts an explicit Intel target with equals syntax exactly once' {
        $plan = Invoke-CargoMacos -ArgumentList @('build','--target=x86_64-apple-darwin')
        $plan | Should -Match '--target\|x86_64-apple-darwin$'
        ([regex]::Matches($plan, '--target')).Count | Should -Be 1
    }

    It 'rejects implicit or explicit Apple Silicon on non-Mac hosts' {
        Mock Test-CargoMacHost -ModuleName CargoTools { $false }
        { Invoke-CargoMacos --arm64 build -ErrorAction Stop } | Should -Throw '*requires macOS*'
        { Invoke-CargoMacos -ArgumentList @('--target=aarch64-apple-darwin','build') -ErrorAction Stop } |
            Should -Throw '*requires macOS*'
        { Invoke-CargoRoute -ArgumentList @('build','--target','aarch64-apple-darwin') -ErrorAction Stop } |
            Should -Throw '*requires macOS*'
        Should -Invoke Invoke-CargoDocker -ModuleName CargoTools -Times 0 -Exactly
    }

    It 'keeps Apple Silicon selectable on macOS' {
        Mock Test-CargoMacHost -ModuleName CargoTools { $true }
        Invoke-CargoMacos -ArgumentList @('--arm64','build','--locked') |
            Should -Match '--target\|aarch64-apple-darwin\|--locked$'
    }

    It 'distinguishes repeated Cargo targets from arguments to the built program' {
        Mock Test-CargoMacHost -ModuleName CargoTools { $false }
        $triple = 'aarch64-apple-darwin'
        { Invoke-CargoRoute -ArgumentList @('build','--target=x86_64-apple-darwin','--target',$triple) -ErrorAction Stop } |
            Should -Throw '*requires macOS*'
        Invoke-CargoMacos -ArgumentList @('build','--','--target',$triple) |
            Should -Match '--target\|x86_64-apple-darwin\|--\|--target\|aarch64-apple-darwin$'
    }

    It 'honors explicit Intel builds ahead of an inherited ARM default' {
        Mock Test-CargoMacHost -ModuleName CargoTools { $false }
        $previous = $env:CARGO_BUILD_TARGET
        try {
            $env:CARGO_BUILD_TARGET = 'aarch64-apple-darwin'
            { Invoke-CargoRoute -ArgumentList @('build') -ErrorAction Stop } | Should -Throw '*requires macOS*'
            Invoke-CargoRoute -ArgumentList @('--route','docker','build','--target=x86_64-apple-darwin') |
                Should -Match '--target=x86_64-apple-darwin$'
        } finally {
            $env:CARGO_BUILD_TARGET = $previous
        }
    }

    It 'keeps version and project creation local with an inherited ARM target' {
        Mock Test-CargoMacHost -ModuleName CargoTools { $false }
        Mock Invoke-CargoWrapper -ModuleName CargoTools { return ($ArgumentList -join '|') }
        $previous = $env:CARGO_BUILD_TARGET
        try {
            $env:CARGO_BUILD_TARGET = 'aarch64-apple-darwin'
            Invoke-CargoRoute -ArgumentList @('--no-route','--version') -ErrorAction Stop | Should -Be '--version'
            Invoke-CargoRoute -ArgumentList @('--route','auto','new','build') -ErrorAction Stop | Should -Be 'new|build'
            { Invoke-CargoRoute -ArgumentList @('+stable','--color','always','build') -ErrorAction Stop } |
                Should -Throw '*requires macOS*'
        } finally {
            $env:CARGO_BUILD_TARGET = $previous
        }
    }
}
