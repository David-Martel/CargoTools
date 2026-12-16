#Requires -Modules Pester
<#
.SYNOPSIS
Pester tests for Common.ps1 utility functions.
.DESCRIPTION
Unit tests for Convert-ArgsToShell, Strip-ArgsAfterDoubleDash, Normalize-ArgsList,
Get-PrimaryCommand, Classify-Target, Test-Truthy, and argument validation helpers.
#>

BeforeAll {
    $modulePath = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $modulePath 'CargoTools.psd1') -Force

    # Access private functions via module scope
    $module = Get-Module CargoTools
    $script:ConvertArgsToShell = & $module { ${function:Convert-ArgsToShell} }
    $script:StripArgsAfterDoubleDash = & $module { ${function:Strip-ArgsAfterDoubleDash} }
    $script:GetClippyFixArgs = & $module { ${function:Get-ClippyFixArgs} }
    $script:SplitCargoArgsAtDoubleDash = & $module { ${function:Split-CargoArgsAtDoubleDash} }
    $script:NormalizeArgsList = & $module { ${function:Normalize-ArgsList} }
    $script:GetPrimaryCommand = & $module { ${function:Get-PrimaryCommand} }
    $script:ClassifyTarget = & $module { ${function:Classify-Target} }
    $script:TestTruthy = & $module { ${function:Test-Truthy} }
    $script:AssertAllowedValue = & $module { ${function:Assert-AllowedValue} }
    $script:AssertNotBoth = & $module { ${function:Assert-NotBoth} }
    $script:EnsureRunArgSeparator = & $module { ${function:Ensure-RunArgSeparator} }
    $script:EnsureCargoDriverArgSeparator = & $module { ${function:Ensure-CargoDriverArgSeparator} }
    $script:GetTargetFromArgs = & $module { ${function:Get-TargetFromArgs} }
    $script:EnsureMessageFormatShort = & $module { ${function:Ensure-MessageFormatShort} }
    $script:TestSccacheInfrastructureFailureText = & $module { ${function:Test-SccacheInfrastructureFailureText} }
    $script:TestSccacheInfrastructureFailureFromLog = & $module { ${function:Test-SccacheInfrastructureFailureFromLog} }
    $script:AddNoSccacheCargoConfigArgs = & $module { ${function:Add-NoSccacheCargoConfigArgs} }
    $script:TestSccacheRustcWrapper = & $module { ${function:Test-SccacheRustcWrapper} }
}

Describe 'Get-ClippyFixArgs' {
    It 'retains package scope while removing a test filter and harness arguments' {
        $result = & $script:GetClippyFixArgs @(
            'test', '-p', 'agent-bus-mcp', 'mcp::tests::known_tool', '--', '--exact'
        )
        $result | Should -Be @('-p', 'agent-bus-mcp')
    }

    It 'retains Clippy-compatible workspace, feature, target, and target-selection options' {
        $result = & $script:GetClippyFixArgs @(
            '+stable', 'test', '--workspace', '--exclude=slow-crate',
            '--features', 'http,cli', '--target', 'x86_64-pc-windows-msvc',
            '--test', 'integration', '--no-run'
        )
        $result | Should -Be @(
            '--workspace', '--exclude=slow-crate', '--features', 'http,cli',
            '--target', 'x86_64-pc-windows-msvc', '--test', 'integration'
        )
    }

    It 'drops positional run arguments and unsupported cargo-test switches' {
        $result = & $script:GetClippyFixArgs @('run', '--bin', 'worker', 'input.json', '--no-fail-fast')
        $result | Should -Be @('--bin', 'worker')
    }

    It 'retains short manifest and release options' {
        $result = & $script:GetClippyFixArgs @('test', '-m', 'C:\repo\Cargo.toml', '-r', '--workspace')
        $result | Should -Be @('-m', 'C:\repo\Cargo.toml', '-r', '--workspace')
    }

    It 'retains compact short manifest, package, feature, and jobs options' {
        $result = & $script:GetClippyFixArgs @('check', '-mC:\repo\Cargo.toml', '-pworker', '-Fhttp', '-j4')
        $result | Should -Be @('-mC:\repo\Cargo.toml', '-pworker', '-Fhttp', '-j4')
    }
}

Describe 'Test-SccacheRustcWrapper' {
    It 'Recognizes the command name' {
        & $script:TestSccacheRustcWrapper 'sccache' | Should -BeTrue
    }

    It 'Recognizes a canonical absolute executable path' {
        & $script:TestSccacheRustcWrapper 'C:\Users\david\bin\sccache.exe' | Should -BeTrue
    }

    It 'Rejects unrelated wrapper commands and empty values' {
        & $script:TestSccacheRustcWrapper 'rustc-wrapper.exe' | Should -BeFalse
        & $script:TestSccacheRustcWrapper $null | Should -BeFalse
    }
}

Describe 'Test-Truthy' {
    It 'Returns $true for "1"' {
        & $script:TestTruthy '1' | Should -Be $true
    }
    It 'Returns $true for "true"' {
        & $script:TestTruthy 'true' | Should -Be $true
    }
    It 'Returns $true for "yes"' {
        & $script:TestTruthy 'yes' | Should -Be $true
    }
    It 'Returns $true for "on"' {
        & $script:TestTruthy 'on' | Should -Be $true
    }
    It 'Returns $false for "0"' {
        & $script:TestTruthy '0' | Should -Be $false
    }
    It 'Returns $false for "false"' {
        & $script:TestTruthy 'false' | Should -Be $false
    }
    It 'Returns $false for "no"' {
        & $script:TestTruthy 'no' | Should -Be $false
    }
    It 'Returns $false for "off"' {
        & $script:TestTruthy 'off' | Should -Be $false
    }
    It 'Returns $false for empty string' {
        & $script:TestTruthy '' | Should -Be $false
    }
    It 'Returns $false for whitespace' {
        & $script:TestTruthy '   ' | Should -Be $false
    }
    It 'Returns $false for $null' {
        & $script:TestTruthy $null | Should -Be $false
    }
    It 'Is case insensitive' {
        & $script:TestTruthy 'FALSE' | Should -Be $false
        & $script:TestTruthy 'True' | Should -Be $true
    }
}

Describe 'Normalize-ArgsList' {
    It 'Returns empty array for $null' {
        $result = & $script:NormalizeArgsList $null
        $result | Should -HaveCount 0
    }
    It 'Returns array unchanged' {
        $result = & $script:NormalizeArgsList @('a', 'b', 'c')
        $result | Should -HaveCount 3
        $result[0] | Should -Be 'a'
    }
    It 'Wraps single value in array' {
        $result = & $script:NormalizeArgsList 'single'
        $result | Should -HaveCount 1
        $result[0] | Should -Be 'single'
    }
}

Describe 'Convert-ArgsToShell' {
    Context 'Simple arguments (no quoting needed)' {
        It 'Passes simple args unchanged' {
            $result = & $script:ConvertArgsToShell @('build', '--release')
            $result | Should -Be 'build --release'
        }
        It 'Handles paths with slashes' {
            $result = & $script:ConvertArgsToShell @('--target-dir=/tmp/build')
            $result | Should -Be '--target-dir=/tmp/build'
        }
        It 'Handles feature flags with commas' {
            $result = & $script:ConvertArgsToShell @('--features=foo,bar')
            $result | Should -Be '--features=foo,bar'
        }
        It 'Handles version specs with @' {
            $result = & $script:ConvertArgsToShell @('cargo-nextest@0.9')
            $result | Should -Be 'cargo-nextest@0.9'
        }
    }

    Context 'Arguments requiring quoting' {
        It 'Quotes arguments with spaces' {
            $result = & $script:ConvertArgsToShell @('hello world')
            $result | Should -Be "'hello world'"
        }
        It 'Quotes arguments with dollar signs' {
            $result = & $script:ConvertArgsToShell @('$HOME/project')
            $expected = "'" + '$HOME/project' + "'"
            $result | Should -Be $expected
        }
        It 'Quotes arguments with backticks' {
            $result = & $script:ConvertArgsToShell @('foo`bar')
            $result | Should -Be "'foo``bar'"
        }
        It 'Quotes arguments with parentheses' {
            $result = & $script:ConvertArgsToShell @('(test)')
            $result | Should -Be "'(test)'"
        }
        It 'Quotes arguments with ampersand' {
            $result = & $script:ConvertArgsToShell @('foo&bar')
            $result | Should -Be "'foo&bar'"
        }
        It 'Quotes arguments with pipe' {
            $result = & $script:ConvertArgsToShell @('foo|bar')
            $result | Should -Be "'foo|bar'"
        }
        It 'Quotes arguments with semicolons' {
            $result = & $script:ConvertArgsToShell @('foo;bar')
            $result | Should -Be "'foo;bar'"
        }
        It 'Quotes arguments with angle brackets' {
            $result = & $script:ConvertArgsToShell @('a<b>c')
            $result | Should -Be "'a<b>c'"
        }
        It 'Quotes arguments with wildcards' {
            $result = & $script:ConvertArgsToShell @('*.rs')
            $result | Should -Be "'*.rs'"
        }
        It 'Quotes arguments with tilde' {
            $result = & $script:ConvertArgsToShell @('~/project')
            $result | Should -Be "'~/project'"
        }
        It 'Handles single quotes inside arguments' {
            $result = & $script:ConvertArgsToShell @("it's")
            # Should produce: 'it'"'"'s'
            $result | Should -BeLike "*it*s*"
            $result | Should -Not -Be "it's"
        }
    }

    Context 'Edge cases' {
        It 'Returns empty string for empty array' {
            $result = & $script:ConvertArgsToShell @()
            $result | Should -Be ''
        }
        It 'Handles double-dash separator' {
            $result = & $script:ConvertArgsToShell @('build', '--', '--my-flag')
            $result | Should -Be 'build -- --my-flag'
        }
        It 'Handles mixed safe and unsafe args' {
            $result = & $script:ConvertArgsToShell @('build', '--release', 'path with space')
            $result | Should -Be "build --release 'path with space'"
        }
    }
}

Describe 'Strip-ArgsAfterDoubleDash' {
    It 'Returns full list when no double-dash' {
        $result = & $script:StripArgsAfterDoubleDash @('build', '--release')
        $result | Should -HaveCount 2
        $result[0] | Should -Be 'build'
    }
    It 'Strips args after double-dash' {
        $result = & $script:StripArgsAfterDoubleDash @('run', '--release', '--', '--my-flag')
        $result | Should -HaveCount 2
        $result[0] | Should -Be 'run'
        $result[1] | Should -Be '--release'
    }
    It 'Returns empty array when double-dash is first' {
        $result = & $script:StripArgsAfterDoubleDash @('--', 'something')
        $result | Should -HaveCount 0
    }
    It 'Handles empty input' {
        $result = & $script:StripArgsAfterDoubleDash @()
        $result | Should -HaveCount 0
    }
    It 'Handles $null input' {
        $result = & $script:StripArgsAfterDoubleDash $null
        $result | Should -HaveCount 0
    }
}

Describe 'Split-CargoArgsAtDoubleDash' {
    It 'Preserves cargo and clippy driver args separately' {
        $result = & $script:SplitCargoArgsAtDoubleDash @('clippy', '-p', 'intublade-vcam', '--all-targets', '--', '-D', 'warnings')
        $result.HasSeparator | Should -BeTrue
        $result.CargoArgs | Should -Be @('clippy', '-p', 'intublade-vcam', '--all-targets')
        $result.ToolArgs | Should -Be @('-D', 'warnings')
    }

    It 'Preserves test harness args separately' {
        $result = & $script:SplitCargoArgsAtDoubleDash @('test', '--workspace', '--', '--nocapture')
        $result.HasSeparator | Should -BeTrue
        $result.CargoArgs | Should -Be @('test', '--workspace')
        $result.ToolArgs | Should -Be @('--nocapture')
    }

    It 'Handles trailing separator without tool args' {
        $result = & $script:SplitCargoArgsAtDoubleDash @('clippy', '--')
        $result.HasSeparator | Should -BeTrue
        $result.CargoArgs | Should -Be @('clippy')
        $result.ToolArgs | Should -HaveCount 0
    }
}

Describe 'Sccache infrastructure failure helpers' {
    It 'Detects sccache transport failures without matching Rust diagnostics' {
        & $script:TestSccacheInfrastructureFailureText 'sccache: error: failed to execute compile' | Should -BeTrue
        & $script:TestSccacheInfrastructureFailureText 'Failed to read response header' | Should -BeTrue
        & $script:TestSccacheInfrastructureFailureText 'error[E0308]: mismatched types' | Should -BeFalse
    }

    It 'Honors the current build window when reading sccache logs' {
        $path = Join-Path $TestDrive 'sccache-error.log'
        $now = (Get-Date).ToUniversalTime()
        $old = $now.AddMinutes(-30).ToString('yyyy-MM-ddTHH:mm:ssZ')
        $fresh = $now.ToString('yyyy-MM-ddTHH:mm:ssZ')
        Set-Content -LiteralPath $path -Value @(
            "[$old ERROR sccache::server] sccache: error: timed out",
            "[$fresh ERROR sccache::server] Failed to read response header"
        )

        & $script:TestSccacheInfrastructureFailureFromLog -LogPath $path -SinceUtc $now.AddMinutes(-1) | Should -BeTrue
        & $script:TestSccacheInfrastructureFailureFromLog -LogPath $path -SinceUtc $now.AddMinutes(1) | Should -BeFalse
    }

    It 'Prepends a cargo config override that disables rustc-wrapper for retry' {
        $result = & $script:AddNoSccacheCargoConfigArgs -ArgsList @('nextest', 'run', '--workspace')
        $result | Should -Be @('--config', 'build.rustc-wrapper=""', 'nextest', 'run', '--workspace')
    }
}

Describe 'Get-PrimaryCommand' {
    It 'Finds build command' {
        $result = & $script:GetPrimaryCommand @('build', '--release')
        $result | Should -Be 'build'
    }
    It 'Skips flags to find command' {
        $result = & $script:GetPrimaryCommand @('--release', 'build')
        $result | Should -Be 'build'
    }
    It 'Skips toolchain override' {
        $result = & $script:GetPrimaryCommand @('+nightly', 'build')
        $result | Should -Be 'build'
    }
    It 'Returns $null when no command' {
        $result = & $script:GetPrimaryCommand @('--release', '--verbose')
        $result | Should -BeNullOrEmpty
    }
    It 'Returns $null for empty input' {
        $result = & $script:GetPrimaryCommand @()
        $result | Should -BeNullOrEmpty
    }
}

Describe 'Classify-Target' {
    It 'Classifies Windows target' {
        & $script:ClassifyTarget 'x86_64-pc-windows-msvc' | Should -Be 'windows'
    }
    It 'Classifies Linux GNU target' {
        & $script:ClassifyTarget 'x86_64-unknown-linux-gnu' | Should -Be 'linux'
    }
    It 'Classifies Linux musl target' {
        & $script:ClassifyTarget 'x86_64-unknown-linux-musl' | Should -Be 'linux'
    }
    It 'Classifies WASM target' {
        & $script:ClassifyTarget 'wasm32-unknown-unknown' | Should -Be 'wasm'
    }
    It 'Classifies Apple target' {
        & $script:ClassifyTarget 'aarch64-apple-darwin' | Should -Be 'apple'
    }
    It 'Returns unknown for empty string' {
        & $script:ClassifyTarget '' | Should -Be 'unknown'
    }
    It 'Returns unknown for $null' {
        & $script:ClassifyTarget $null | Should -Be 'unknown'
    }
    It 'Returns other for unrecognized target' {
        & $script:ClassifyTarget 'riscv64gc-unknown-none-elf' | Should -Be 'other'
    }
}

Describe 'GetTargetFromArgs' {
    It 'Extracts --target with space separator' {
        $result = & $script:GetTargetFromArgs @('build', '--target', 'x86_64-pc-windows-msvc')
        $result | Should -Be 'x86_64-pc-windows-msvc'
    }
    It 'Extracts --target= form' {
        $result = & $script:GetTargetFromArgs @('build', '--target=wasm32-unknown-unknown')
        $result | Should -Be 'wasm32-unknown-unknown'
    }
    It 'Returns $null when no target' {
        $result = & $script:GetTargetFromArgs @('build', '--release')
        if (-not $env:CARGO_BUILD_TARGET) {
            $result | Should -BeNullOrEmpty
        }
    }
}

Describe 'Ensure-RunArgSeparator' {
    It 'Inserts -- before positional args in cargo run' {
        $result = & $script:EnsureRunArgSeparator @('run', 'myarg')
        $result | Should -Contain '--'
    }
    It 'Does not modify non-run commands' {
        $result = & $script:EnsureRunArgSeparator @('build', '--release')
        $result | Should -Not -Contain '--'
        $result | Should -HaveCount 2
    }
    It 'Does not add -- if already present' {
        $result = & $script:EnsureRunArgSeparator @('run', '--', 'myarg')
        # Count number of -- entries
        $dashes = $result | Where-Object { $_ -eq '--' }
        $dashes | Should -HaveCount 1
    }
    It 'Handles empty input' {
        $result = & $script:EnsureRunArgSeparator @()
        $result | Should -HaveCount 0
    }
    It 'Preserves --release before --' {
        $result = & $script:EnsureRunArgSeparator @('run', '--release', 'myarg')
        $releaseIdx = [Array]::IndexOf($result, '--release')
        $dashIdx = [Array]::IndexOf($result, '--')
        $releaseIdx | Should -BeLessThan $dashIdx
    }

    # Protects cargo's own options: moving one behind `--` hands it to the program and changes what cargo builds.
    # Source: `cargo run --help` on 1.100.
    It 'Keeps <Name> with cargo' -ForEach @(
        @{ Name = '--manifest-path with a value'; Flag = @('--manifest-path', 'p/Cargo.toml') }
        @{ Name = '--manifest-path=value'; Flag = @('--manifest-path=p/Cargo.toml') }
        @{ Name = '-m with a value'; Flag = @('-m', 'p/Cargo.toml') }
        @{ Name = 'attached -m'; Flag = @('-mp/Cargo.toml') }
        @{ Name = '-j with a value'; Flag = @('-j', '2') }
        @{ Name = 'attached -j'; Flag = @('-j2') }
        @{ Name = '--jobs'; Flag = @('--jobs', '2') }
        @{ Name = '-F'; Flag = @('-F', 'full') }
        @{ Name = 'a short group'; Flag = @('-rj2') }
        @{ Name = '--bin=value'; Flag = @('--bin=app') }
        @{ Name = '--color'; Flag = @('--color', 'never') }
        @{ Name = '--config'; Flag = @('--config', 'net.offline=true') }
        @{ Name = '--message-format'; Flag = @('--message-format', 'short') }
        @{ Name = '-Z'; Flag = @('-Z', 'unstable-options') }
        @{ Name = '-r'; Flag = @('-r') }
        @{ Name = '--locked'; Flag = @('--locked') }
        @{ Name = '--offline'; Flag = @('--offline') }
        @{ Name = '--frozen'; Flag = @('--frozen') }
        @{ Name = '--keep-going'; Flag = @('--keep-going') }
        @{ Name = '--ignore-rust-version'; Flag = @('--ignore-rust-version') }
        @{ Name = '--timings'; Flag = @('--timings') }
        @{ Name = '--unit-graph'; Flag = @('--unit-graph') }
        @{ Name = '-vvv'; Flag = @('-vvv') }
        @{ Name = '--help'; Flag = @('--help') }
    ) {
        $result = & $script:EnsureRunArgSeparator (@('run') + $Flag + @('input.txt'))
        $result | Should -Be (@('run') + $Flag + @('--', 'input.txt'))
    }
    It 'Adds no separator when only cargo options are given' {
        $result = & $script:EnsureRunArgSeparator @('run', '--locked', '-m', 'p/Cargo.toml')
        $result | Should -Be @('run', '--locked', '-m', 'p/Cargo.toml')
    }
    It 'Leaves the same text to the program after its first argument' {
        $result = & $script:EnsureRunArgSeparator @('run', 'input.txt', '--manifest-path', 'x', '--locked')
        $result | Should -Be @('run', '--', 'input.txt', '--manifest-path', 'x', '--locked')
    }
    It 'Forwards <Option>, which only resembles a cargo option' -ForEach @(
        @{ Option = '-json' }
        @{ Option = '-port' }
        @{ Option = '-manifest' }
        @{ Option = '--port=8080' }
    ) {
        $result = & $script:EnsureRunArgSeparator @('run', '--locked', $Option, 'input.txt')
        $result | Should -Be @('run', '--locked', '--', $Option, 'input.txt')
    }
    It 'Still forwards an option cargo does not have' {
        $result = & $script:EnsureRunArgSeparator @('run', '--release', '--port', '8080')
        $result | Should -Be @('run', '--release', '--', '--port', '8080')
    }
}

Describe 'Ensure-CargoDriverArgSeparator' {
    It 'Inserts -- before clippy lint levels consumed by rustc' {
        $result = & $script:EnsureCargoDriverArgSeparator @('clippy', '--all-targets', '--all-features', '-D', 'warnings')
        $result | Should -Be @('clippy', '--all-targets', '--all-features', '--', '-D', 'warnings')
    }

    It 'Inserts -- before combined clippy lint flags' {
        $result = & $script:EnsureCargoDriverArgSeparator @('clippy', '-p', 'foo', '-Dwarnings')
        $result | Should -Be @('clippy', '-p', 'foo', '--', '-Dwarnings')
    }

    It 'Inserts -- before test harness flags' {
        $result = & $script:EnsureCargoDriverArgSeparator @('test', '--workspace', '--nocapture')
        $result | Should -Be @('test', '--workspace', '--', '--nocapture')
    }

    It 'Leaves already separated args unchanged' {
        $result = & $script:EnsureCargoDriverArgSeparator @('clippy', '--all-targets', '--', '-D', 'warnings')
        $result | Should -Be @('clippy', '--all-targets', '--', '-D', 'warnings')
    }

    It 'Returns a one-item array for scalar cargo commands' {
        $result = @(& $script:EnsureCargoDriverArgSeparator @('check'))
        $result | Should -HaveCount 1
        $result[0] | Should -Be 'check'
    }
}

Describe 'Assert-AllowedValue' {
    It 'Returns $true for allowed value' {
        & $script:AssertAllowedValue -Name 'mode' -Value 'native' -Allowed @('native', 'shared') | Should -Be $true
    }
    It 'Returns $false for disallowed value' {
        & $script:AssertAllowedValue -Name 'mode' -Value 'invalid' -Allowed @('native', 'shared') -ErrorAction SilentlyContinue | Should -Be $false
    }
    It 'Returns $true for empty/null value' {
        & $script:AssertAllowedValue -Name 'mode' -Value '' -Allowed @('native', 'shared') | Should -Be $true
        & $script:AssertAllowedValue -Name 'mode' -Value $null -Allowed @('native', 'shared') | Should -Be $true
    }
}

Describe 'Assert-NotBoth' {
    It 'Returns $true when neither set' {
        & $script:AssertNotBoth -Name 'test' -A $false -B $false | Should -Be $true
    }
    It 'Returns $true when only A set' {
        & $script:AssertNotBoth -Name 'test' -A $true -B $false | Should -Be $true
    }
    It 'Returns $true when only B set' {
        & $script:AssertNotBoth -Name 'test' -A $false -B $true | Should -Be $true
    }
    It 'Returns $false when both set' {
        & $script:AssertNotBoth -Name 'test' -A $true -B $true -ErrorAction SilentlyContinue | Should -Be $false
    }
}

Describe 'Ensure-MessageFormatShort' {
    It 'Adds --message-format=short when not present' {
        $result = & $script:EnsureMessageFormatShort @('check')
        $result | Should -Contain '--message-format=short'
    }
    It 'Does not add when --message-format already present' {
        $result = & $script:EnsureMessageFormatShort @('check', '--message-format=json')
        $shortCount = ($result | Where-Object { $_ -eq '--message-format=short' }).Count
        $shortCount | Should -Be 0
    }
}
