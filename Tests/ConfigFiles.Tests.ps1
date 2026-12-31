#Requires -Modules Pester
<#
.SYNOPSIS
Tests for TOML config infrastructure and Initialize-RustDefaults.
.DESCRIPTION
Tests Read-TomlSections, ConvertTo-TomlString, Merge-TomlConfig, Write-ConfigFile,
default config generators, and the Initialize-RustDefaults public function.
#>

BeforeAll {
    $modulePath = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $modulePath 'CargoTools.psd1') -Force

    $module = Get-Module CargoTools
    $script:ReadToml = & $module { ${function:Read-TomlSections} }
    $script:ToToml = & $module { ${function:ConvertTo-TomlString} }
    $script:MergeToml = & $module { ${function:Merge-TomlConfig} }
    $script:WriteConfig = & $module { ${function:Write-ConfigFile} }
    $script:GetDefaultCargo = & $module { ${function:Get-DefaultCargoConfig} }
    $script:GetDefaultRustfmt = & $module { ${function:Get-DefaultRustfmtConfig} }
    $script:GetDefaultClippy = & $module { ${function:Get-DefaultClippyConfig} }
    $script:GetDefaultRA = & $module { ${function:Get-DefaultRustAnalyzerConfig} }
    $script:FormatTomlValue = & $module { ${function:Format-TomlValue} }
    $script:ConvertFromTomlValue = & $module { ${function:ConvertFrom-TomlValue} }
    $script:NormalizeCargoEnvTables = & $module { ${function:Normalize-CargoConfigEnvTables} }
    $script:NormalizeCargoUnsupportedKeys = & $module { ${function:Normalize-CargoConfigUnsupportedKeys} }

    $script:TestDir = Join-Path $TestDrive 'ConfigTests'
    New-Item -ItemType Directory -Path $script:TestDir -Force | Out-Null
}

Describe 'ConvertFrom-TomlValue' {
    It 'Parses double-quoted strings' {
        & $script:ConvertFromTomlValue '"hello world"' | Should -Be 'hello world'
    }
    It 'Parses single-quoted strings' {
        & $script:ConvertFromTomlValue "'literal'" | Should -Be 'literal'
    }
    It 'Parses booleans' {
        & $script:ConvertFromTomlValue 'true' | Should -Be $true
        & $script:ConvertFromTomlValue 'false' | Should -Be $false
    }
    It 'Parses integers' {
        & $script:ConvertFromTomlValue '42' | Should -Be 42
    }
    It 'Strips inline comments from unquoted values' {
        & $script:ConvertFromTomlValue '42 # the answer' | Should -Be 42
    }
    It 'Preserves quoted strings with hash characters' {
        & $script:ConvertFromTomlValue '"has # inside"' | Should -Be 'has # inside'
    }
    # Protects: a comment after a quoted value. `split-debuginfo = "packed"  # Better for Windows` was read
    # as the literal text `"packed"  # Better for Windows` and written back as an escaped string, which
    # gave cargo the profile value `"packed"  # Better for Windows` on every host that ran
    # Initialize-RustDefaults over a hand-written config (found on dtm-p1gen7, 2026-12-12).
    It 'Strips a comment that follows a double-quoted value' {
        & $script:ConvertFromTomlValue '"packed"  # Better for Windows' | Should -Be 'packed'
    }
    It 'Strips a comment that follows a single-quoted value' {
        & $script:ConvertFromTomlValue "'thin' # Faster than full LTO" | Should -Be 'thin'
    }
    It 'Keeps a hash inside the quotes when a comment follows' {
        & $script:ConvertFromTomlValue '"a # b" # note' | Should -Be 'a # b'
    }
    It 'Keeps an escaped quote inside a double-quoted value when a comment follows' {
        & $script:ConvertFromTomlValue '"say \"hi\"" # note' | Should -Be 'say "hi"'
    }
    It 'Keeps an escaped backslash right before the closing quote when a comment follows' {
        & $script:ConvertFromTomlValue '"a\\" # c' | Should -Be 'a\'
    }
}

Describe 'Repair of values mangled by the earlier comment bug' {
    # Protects: configs already rewritten by the bug above hold `"\"packed\"  # Better for Windows"`.
    # Reading that file must give back `packed`, so the next Initialize-RustDefaults run repairs it. The repair
    # is limited to the profile keys found mangled on the fleet (split-debuginfo, lto) and to their fixed
    # words, because the same shape in any other key is real user data (review of PR #36).
    It 'Unwraps a mangled split-debuginfo or lto value in a profile section' {
        & $script:ConvertFromTomlValue '"\"packed\"  # Better for Windows"' -Section 'profile.dev' -Key 'split-debuginfo' | Should -Be 'packed'
        & $script:ConvertFromTomlValue '"\"thin\"  # Faster than full LTO"' -Section 'profile.release-dev' -Key 'lto' | Should -Be 'thin'
    }
    It 'Unwraps a mangled single-quoted value and one with no space before the comment' {
        & $script:ConvertFromTomlValue """'thin' # Faster than full LTO""" -Section 'profile.release' -Key 'lto' | Should -Be 'thin'
        & $script:ConvertFromTomlValue '"\"packed\"# note"' -Section 'profile.dev' -Key 'split-debuginfo' | Should -Be 'packed'
    }
    It 'Leaves an ordinary string that merely contains quotes and a hash alone' {
        # Positive control: only the exact mangled shape (a whole quoted token, then a comment) is unwrapped.
        & $script:ConvertFromTomlValue '"echo \"a\" and # b"' -Section 'profile.dev' -Key 'split-debuginfo' | Should -Be 'echo "a" and # b'
    }
    It 'Keeps the same shape in any other key, such as an [env] label' {
        # The counterexample from the review: a real value, not a mangled one. It must survive unchanged.
        & $script:ConvertFromTomlValue '"\"release\" #42"' -Section 'env' -Key 'BUILD_LABEL' | Should -Be '"release" #42'
        & $script:ConvertFromTomlValue '"\"release\" #42"' | Should -Be '"release" #42'
        $p = Join-Path $script:TestDir 'env-label.toml'
        Set-Content -LiteralPath $p -Value "[env]`nBUILD_LABEL = `"\`"release\`" #42`"`n"
        $parsed = & $script:ReadToml -Path $p
        $parsed['env']['BUILD_LABEL'] | Should -Be '"release" #42'
        (& $script:ToToml -Data $parsed) | Should -Match '(?m)^BUILD_LABEL = "\\"release\\" #42"\r?$'
    }
    It 'Keeps a word that is not a valid value for the key' {
        & $script:ConvertFromTomlValue '"\"fast\" # note"' -Section 'profile.dev' -Key 'lto' | Should -Be '"fast" # note'
        & $script:ConvertFromTomlValue '"\"packed\" # note"' -Section 'profile.dev.package.foo' -Key 'split-debuginfo' | Should -Be '"packed" # note'
    }
    It 'Repairs a mangled file through Read-TomlSections and writes the clean value back' {
        $p = Join-Path $script:TestDir 'mangled-profile.toml'
        Set-Content -LiteralPath $p -Value "[profile.dev]`nsplit-debuginfo = `"\`"packed\`"  # Better for Windows`"`n`n[profile.release-dev]`nlto = `"\`"thin\`"  # Faster than full LTO`"`n"
        $parsed = & $script:ReadToml -Path $p
        $parsed['profile.dev']['split-debuginfo'] | Should -Be 'packed'
        $parsed['profile.release-dev']['lto'] | Should -Be 'thin'
        $out = & $script:ToToml -Data $parsed
        $out | Should -Match '(?m)^split-debuginfo = "packed"\r?$'
        $out | Should -Match '(?m)^lto = "thin"\r?$'
    }
    It 'Round-trips a hand-written profile line through Read-TomlSections and ConvertTo-TomlString' {
        $p = Join-Path $script:TestDir 'comment-after-string.toml'
        Set-Content -LiteralPath $p -Value "[profile.dev]`nsplit-debuginfo = `"packed`"  # Better for Windows`n"
        $parsed = & $script:ReadToml -Path $p
        $parsed['profile.dev']['split-debuginfo'] | Should -Be 'packed'
        (& $script:ToToml -Data $parsed) | Should -Match '(?m)^split-debuginfo = "packed"\r?$'
    }
}

Describe 'Format-TomlValue' {
    It 'Formats booleans' {
        & $script:FormatTomlValue $true | Should -Be 'true'
        & $script:FormatTomlValue $false | Should -Be 'false'
    }
    It 'Formats integers' {
        & $script:FormatTomlValue 42 | Should -Be '42'
    }
    It 'Formats strings with double quotes' {
        & $script:FormatTomlValue 'hello' | Should -Be '"hello"'
    }
    It 'Escapes backslashes in paths' {
        $result = & $script:FormatTomlValue 'C:\Program Files\LLVM\bin\lld-link.exe'
        $result | Should -Be '"C:\\Program Files\\LLVM\\bin\\lld-link.exe"'
    }
}

Describe 'Read-TomlSections' {
    It 'Returns empty hashtable for non-existent file' {
        $result = & $script:ReadToml -Path (Join-Path $script:TestDir 'nonexistent.toml')
        $result.Count | Should -Be 0
    }

    It 'Parses simple sections' {
        $tomlPath = Join-Path $script:TestDir 'simple.toml'
        Set-Content -Path $tomlPath -Value @'
[build]
jobs = 4

[term]
color = "auto"
'@
        $result = & $script:ReadToml -Path $tomlPath
        $result['build']['jobs'] | Should -Be 4
        $result['term']['color'] | Should -Be 'auto'
    }

    It 'Parses dotted section names' {
        $tomlPath = Join-Path $script:TestDir 'dotted.toml'
        Set-Content -Path $tomlPath -Value @'
[registries.crates-io]
protocol = "sparse"

[target.x86_64-pc-windows-msvc]
linker = "lld-link"
'@
        $result = & $script:ReadToml -Path $tomlPath
        $result['registries.crates-io']['protocol'] | Should -Be 'sparse'
        $result['target.x86_64-pc-windows-msvc']['linker'] | Should -Be 'lld-link'
    }

    It 'Skips comments' {
        $tomlPath = Join-Path $script:TestDir 'comments.toml'
        Set-Content -Path $tomlPath -Value @'
# This is a comment
[build]
# Another comment
jobs = 4
'@
        $result = & $script:ReadToml -Path $tomlPath
        $result['build']['jobs'] | Should -Be 4
        $result['build'].Count | Should -Be 1
    }

    It 'Handles quoted strings with equals signs' {
        $tomlPath = Join-Path $script:TestDir 'equals.toml'
        Set-Content -Path $tomlPath -Value @'
[env]
key = "value=with=equals"
'@
        $result = & $script:ReadToml -Path $tomlPath
        $result['env']['key'] | Should -Be 'value=with=equals'
    }

    It 'Handles Windows backslash paths' {
        $tomlPath = Join-Path $script:TestDir 'paths.toml'
        Set-Content -Path $tomlPath -Value @'
[target.x86_64-pc-windows-msvc]
linker = "C:\\Program Files\\LLVM\\bin\\lld-link.exe"
'@
        $result = & $script:ReadToml -Path $tomlPath
        $result['target.x86_64-pc-windows-msvc']['linker'] | Should -Be 'C:\Program Files\LLVM\bin\lld-link.exe'
    }

    It 'Handles empty values' {
        $tomlPath = Join-Path $script:TestDir 'empty.toml'
        Set-Content -Path $tomlPath -Value @'
[section]
key = ""
'@
        $result = & $script:ReadToml -Path $tomlPath
        $result['section']['key'] | Should -Be ''
    }

    It 'Handles boolean values' {
        $tomlPath = Join-Path $script:TestDir 'bools.toml'
        Set-Content -Path $tomlPath -Value @'
[procMacro]
enable = true
debug = false
'@
        $result = & $script:ReadToml -Path $tomlPath
        $result['procMacro']['enable'] | Should -Be $true
        $result['procMacro']['debug'] | Should -Be $false
    }

    It 'Handles top-level keys before any section' {
        $tomlPath = Join-Path $script:TestDir 'toplevel.toml'
        Set-Content -Path $tomlPath -Value @'
edition = "2021"
max_width = 100

[section]
key = "value"
'@
        $result = & $script:ReadToml -Path $tomlPath
        $result['']['edition'] | Should -Be '2021'
        $result['']['max_width'] | Should -Be 100
        $result['section']['key'] | Should -Be 'value'
    }
}

Describe 'ConvertTo-TomlString' {
    It 'Serializes simple sections' {
        $data = [ordered]@{
            'build' = [ordered]@{
                jobs = 4
            }
            'term' = [ordered]@{
                color = 'auto'
            }
        }
        $result = & $script:ToToml -Data $data
        $result | Should -Match '\[build\]'
        $result | Should -Match 'jobs = 4'
        $result | Should -Match '\[term\]'
        $result | Should -Match 'color = "auto"'
    }

    It 'Serializes dotted section names' {
        $data = [ordered]@{
            'registries.crates-io' = [ordered]@{
                protocol = 'sparse'
            }
        }
        $result = & $script:ToToml -Data $data
        $result | Should -Match '\[registries\.crates-io\]'
        $result | Should -Match 'protocol = "sparse"'
    }

    It 'Includes header comment' {
        $data = [ordered]@{
            'build' = [ordered]@{ jobs = 4 }
        }
        $result = & $script:ToToml -Data $data -Header 'Generated by CargoTools'
        $result | Should -Match '# Generated by CargoTools'
    }

    It 'Serializes top-level keys' {
        $data = [ordered]@{
            '' = [ordered]@{
                edition = '2021'
                max_width = 100
            }
        }
        $result = & $script:ToToml -Data $data
        $result | Should -Match 'edition = "2021"'
        $result | Should -Match 'max_width = 100'
        # Should NOT have a section header for top-level
        $result | Should -Not -Match '^\[\]'
    }
}

Describe 'Round-trip: ConvertTo-TomlString -> Read-TomlSections' {
    It 'Produces identical data after round-trip' {
        $original = [ordered]@{
            'registries.crates-io' = [ordered]@{
                protocol = 'sparse'
            }
            'build' = [ordered]@{
                jobs = 4
                'rustc-wrapper' = 'sccache'
            }
            'term' = [ordered]@{
                color = 'auto'
            }
        }
        $toml = & $script:ToToml -Data $original
        $tomlPath = Join-Path $script:TestDir 'roundtrip.toml'
        Set-Content -Path $tomlPath -Value $toml -NoNewline

        $parsed = & $script:ReadToml -Path $tomlPath

        $parsed['registries.crates-io']['protocol'] | Should -Be 'sparse'
        $parsed['build']['jobs'] | Should -Be 4
        $parsed['build']['rustc-wrapper'] | Should -Be 'sccache'
        $parsed['term']['color'] | Should -Be 'auto'
    }
}

Describe 'Merge-TomlConfig' {
    It 'Adds missing keys from defaults' {
        $existing = [ordered]@{
            'build' = [ordered]@{
                jobs = 8
            }
        }
        $defaults = [ordered]@{
            'build' = [ordered]@{
                jobs = 4
                'rustc-wrapper' = 'sccache'
            }
            'term' = [ordered]@{
                color = 'auto'
            }
        }
        $result = & $script:MergeToml -Existing $existing -Defaults $defaults
        # Existing value preserved
        $result.Config['build']['jobs'] | Should -Be 8
        # New key added
        $result.Config['build']['rustc-wrapper'] | Should -Be 'sccache'
        # New section added
        $result.Config['term']['color'] | Should -Be 'auto'
    }

    It 'Preserves existing values by default' {
        $existing = [ordered]@{
            'build' = [ordered]@{
                jobs = 8
            }
        }
        $defaults = [ordered]@{
            'build' = [ordered]@{
                jobs = 4
            }
        }
        $result = & $script:MergeToml -Existing $existing -Defaults $defaults
        $result.Config['build']['jobs'] | Should -Be 8
    }

    It 'Overwrites with -Force' {
        $existing = [ordered]@{
            'build' = [ordered]@{
                jobs = 8
            }
        }
        $defaults = [ordered]@{
            'build' = [ordered]@{
                jobs = 4
            }
        }
        $result = & $script:MergeToml -Existing $existing -Defaults $defaults -Force
        $result.Config['build']['jobs'] | Should -Be 4
    }

    It 'Reports additions' {
        $existing = [ordered]@{
            'build' = [ordered]@{
                jobs = 8
            }
        }
        $defaults = [ordered]@{
            'build' = [ordered]@{
                'rustc-wrapper' = 'sccache'
            }
            'term' = [ordered]@{
                color = 'auto'
            }
        }
        $result = & $script:MergeToml -Existing $existing -Defaults $defaults
        $result.Additions | Should -Not -BeNullOrEmpty
        ($result.Additions -join ' ') | Should -Match 'rustc-wrapper'
        ($result.Additions -join ' ') | Should -Match '\[term\]'
    }

    It 'Creates new sections from defaults' {
        $existing = [ordered]@{}
        $defaults = [ordered]@{
            'build' = [ordered]@{
                jobs = 4
            }
        }
        $result = & $script:MergeToml -Existing $existing -Defaults $defaults
        $result.Config['build']['jobs'] | Should -Be 4
    }
}

Describe 'Write-ConfigFile' {
    It 'Creates backup before overwriting' {
        $filePath = Join-Path $script:TestDir 'backup-test.toml'
        Set-Content -Path $filePath -Value 'original content'

        & $script:WriteConfig -Path $filePath -Content 'new content'

        Test-Path "$filePath.bak" | Should -Be $true
        Get-Content "$filePath.bak" -Raw | Should -Match 'original content'
        Get-Content $filePath -Raw | Should -Match 'new content'
    }

    It 'Creates parent directory if needed' {
        $filePath = Join-Path $script:TestDir 'subdir\deep\config.toml'
        & $script:WriteConfig -Path $filePath -Content 'test content'

        Test-Path $filePath | Should -Be $true
        Get-Content $filePath -Raw | Should -Match 'test content'
    }

    It 'Skips backup with -NoBackup' {
        $filePath = Join-Path $script:TestDir 'nobackup-test.toml'
        Set-Content -Path $filePath -Value 'original'

        & $script:WriteConfig -Path $filePath -Content 'updated' -NoBackup

        Test-Path "$filePath.bak" | Should -Be $false
        Get-Content $filePath -Raw | Should -Match 'updated'
    }

    It 'Supports -WhatIf' {
        $filePath = Join-Path $script:TestDir 'whatif-test.toml'
        Set-Content -Path $filePath -Value 'should not change'

        & $script:WriteConfig -Path $filePath -Content 'new value' -WhatIf

        Get-Content $filePath -Raw | Should -Match 'should not change'
    }
}

Describe 'Get-DefaultCargoConfig' {
    It 'Returns expected sections' {
        $config = & $script:GetDefaultCargo
        $config.Keys | Should -Contain 'registries.crates-io'
        $config.Keys | Should -Contain 'build'
        $config.Keys | Should -Contain 'target.x86_64-pc-windows-msvc'
        $config.Keys | Should -Contain 'env'
        $config.Keys | Should -Contain 'term'
    }
    It 'Has sparse registry protocol' {
        $config = & $script:GetDefaultCargo
        $config['registries.crates-io']['protocol'] | Should -Be 'sparse'
    }
    It 'Has sccache as rustc-wrapper' {
        $config = & $script:GetDefaultCargo
        if (Get-Command sccache -ErrorAction SilentlyContinue) {
            $config['build']['rustc-wrapper'] | Should -Be 'sccache'
        } else {
            $config['build'].Contains('rustc-wrapper') | Should -BeFalse
        }
    }
    It 'Names rust-lld as the linker, or an installed one without it' {
        Mock Resolve-BundledRustLld -ModuleName CargoTools { 'C:\toolchain\rust-lld.exe' }
        (& $script:GetDefaultCargo)['target.x86_64-pc-windows-msvc']['linker'] | Should -Be 'rust-lld'
        Mock Resolve-BundledRustLld -ModuleName CargoTools { $null }
        (& $script:GetDefaultCargo)['target.x86_64-pc-windows-msvc']['linker'] | Should -Not -Be 'rust-lld'
    }
    It 'Replaces a linker that CargoTools wrote, and no other (<Before>)' -TestCases @(
        @{ Before = 'lld-link'; After = 'rust-lld' }
        @{ Before = 'C:\Program Files\LLVM\bin\lld-link.exe'; After = 'rust-lld' }
        @{ Before = 'C:\Users\someone\.rustup\toolchains\stable-x86_64-pc-windows-msvc\lib\rustlib\x86_64-pc-windows-msvc\bin\rust-lld.exe'; After = 'rust-lld' }
        @{ Before = 'link.exe'; After = 'link.exe' }
        @{ Before = 'D:\mine\lld-link.exe'; After = 'D:\mine\lld-link.exe' }
        @{ Before = 'rust-lld'; After = 'rust-lld' }
    ) {
        param($Before, $After)
        Mock Resolve-BundledRustLld -ModuleName CargoTools { 'C:\toolchain\rust-lld.exe' }
        $config = [ordered]@{ 'target.x86_64-pc-windows-msvc' = [ordered]@{ linker = $Before; rustflags = @('-Dwarnings') } }
        $result = & (Get-Module CargoTools) { param($c) Update-CargoConfigManagedLinker -Config $c } $config
        $result.Config['target.x86_64-pc-windows-msvc']['linker'] | Should -Be $After
        $result.Config['target.x86_64-pc-windows-msvc']['rustflags'] | Should -Be @('-Dwarnings')
        @($result.Changes).Count | Should -Be ([int]($Before -ne $After))
    }
    It 'Writes managed Cargo env values as inline tables' {
        $config = & $script:GetDefaultCargo
        # Private/ConfigFiles.ps1 must leave client-side sccache available.
        $config['env'].Contains('SCCACHE_LOG') | Should -BeFalse
        $config['env']['SCCACHE_REQUEST_TIMEOUT'] | Should -Match '^\{ value = "180", force = true \}$'
        $config['env']['CARGO_INCREMENTAL'] | Should -Match '^\{ value = "0", force = true \}$'
    }
    It 'Normalizes legacy scalar Cargo env values to inline tables' {
        $existing = [ordered]@{
            env = [ordered]@{
                SCCACHE_REQUEST_TIMEOUT = '180'
                CARGO_INCREMENTAL = '0'
            }
        }

        $normalized = & $script:NormalizeCargoEnvTables -Config $existing
        $normalized.Config['env']['SCCACHE_REQUEST_TIMEOUT'] | Should -Be '{ value = "180", force = true }'
        $normalized.Config['env']['CARGO_INCREMENTAL'] | Should -Be '{ value = "0", force = true }'
        $normalized.Changes.Count | Should -Be 2
    }
    It 'Removes unsupported cargo-new.edition key' {
        $existing = [ordered]@{
            'cargo-new' = [ordered]@{
                vcs = 'git'
                edition = '2024'
            }
        }

        $normalized = & $script:NormalizeCargoUnsupportedKeys -Config $existing
        $normalized.Config['cargo-new'].Contains('vcs') | Should -BeTrue
        $normalized.Config['cargo-new'].Contains('edition') | Should -BeFalse
        $normalized.Changes | Should -Contain 'Removed unsupported cargo-new.edition key'
    }
    It 'Removes alias.fix because Cargo has a built-in fix command' {
        $existing = [ordered]@{
            alias = [ordered]@{
                fix = 'fmt --all'
                c = 'check'
            }
        }

        $normalized = & $script:NormalizeCargoUnsupportedKeys -Config $existing
        $normalized.Config['alias'].Contains('c') | Should -BeTrue
        $normalized.Config['alias'].Contains('fix') | Should -BeFalse
        $normalized.Changes | Should -Contain 'Removed alias.fix because it is shadowed by Cargo built-in command'
    }
}

Describe 'Get-DefaultRustfmtConfig' {
    It 'Returns edition and max_width' {
        $config = & $script:GetDefaultRustfmt
        $config['']['edition'] | Should -Be '2021'
        $config['']['max_width'] | Should -Be 100
    }
    It 'Has reorder_imports enabled' {
        $config = & $script:GetDefaultRustfmt
        $config['']['reorder_imports'] | Should -Be $true
    }
}

Describe 'Get-DefaultClippyConfig' {
    # Protects package-specific rust-version declarations below HOME. Detects an injected
    # MSRV while checking both defaults. Needs Private/ConfigFiles.ps1 Get-DefaultClippyConfig.
    It 'leaves MSRV to the project and keeps the thresholds' {
        $config = & $script:GetDefaultClippy
        $config[''].Contains('msrv') | Should -BeFalse
        $config['']['too-many-arguments-threshold'] | Should -Be 8
        $config['']['type-complexity-threshold'] | Should -Be 500
    }

    # Protects an intentional user setting. Detects deletion or replacement on a defaults refresh.
    # Needs the real merge function in Private/ConfigFiles.ps1 and a synthetic user configuration.
    It 'preserves an explicit Clippy MSRV while adding missing defaults' {
        $existing = [ordered]@{ '' = [ordered]@{ msrv = '1.85.0' } }
        $merged = & $script:MergeToml -Existing $existing -Defaults (& $script:GetDefaultClippy)
        $merged.Config['']['msrv'] | Should -Be '1.85.0'
        $merged.Config['']['too-many-arguments-threshold'] | Should -Be 8
    }
}

Describe 'Initialize-RustDefaults' {
    BeforeAll {
        $script:FakeHome = Join-Path $TestDrive 'FakeHome'
        $script:FakeCargo = Join-Path $script:FakeHome '.cargo'
        New-Item -ItemType Directory -Path $script:FakeCargo -Force | Out-Null
        # Save original env vars
        $script:SavedCargoHome = $env:CARGO_HOME
        $script:SavedHomeDrive = $env:HOMEDRIVE
        $script:SavedHomePath = $env:HOMEPATH
        $script:SavedUserProfile = $env:USERPROFILE
    }

    BeforeEach {
        # Clean up test files
        Remove-Item (Join-Path $script:FakeCargo 'config.toml') -ErrorAction SilentlyContinue
        Remove-Item (Join-Path $script:FakeCargo 'config.toml.bak') -ErrorAction SilentlyContinue
        Remove-Item (Join-Path $script:FakeHome 'rustfmt.toml') -ErrorAction SilentlyContinue
        Remove-Item (Join-Path $script:FakeHome '.clippy.toml') -ErrorAction SilentlyContinue
        # Redirect HOME via CARGO_HOME (for cargo config) — Initialize-RustDefaults
        # uses $HOME for rustfmt/clippy paths and $CARGO_HOME for cargo config
        $env:CARGO_HOME = $script:FakeCargo
    }

    AfterAll {
        if ($script:SavedCargoHome) { $env:CARGO_HOME = $script:SavedCargoHome }
        else { Remove-Item Env:CARGO_HOME -ErrorAction SilentlyContinue }
    }

    It 'Creates cargo config when missing' {
        Initialize-RustDefaults -Scope Cargo
        Test-Path (Join-Path $script:FakeCargo 'config.toml') | Should -Be $true
    }

    # Protects: the rustfmt.toml and .clippy.toml of whoever runs these tests. They used to be rewritten and then put back,
    # which left the test's own copy in .clippy.toml.bak (2026-12-25).
    # Detects: a scope that writes into the real home folder, and one that writes nothing. $HOME is read-only, not constant,
    # so -Force can point it at the test's folder.
    It 'Creates <File> in HOME, and not in the real one' -TestCases @(
        @{ Scope = 'Rustfmt'; File = 'rustfmt.toml' }
        @{ Scope = 'Clippy'; File = '.clippy.toml' }
    ) {
        param($Scope, $File)
        $realHome = $HOME
        $before = @(Get-ChildItem -LiteralPath $realHome -Force -File -Filter "*$File*" | ForEach-Object { "$($_.Name) $($_.LastWriteTimeUtc.Ticks)" })
        Set-Variable -Name HOME -Value $script:FakeHome -Scope Global -Force
        try {
            $HOME | Should -Be $script:FakeHome
            Initialize-RustDefaults -Scope $Scope
        } finally {
            Set-Variable -Name HOME -Value $realHome -Scope Global -Force
        }
        Join-Path $script:FakeHome $File | Should -Exist
        @(Get-ChildItem -LiteralPath $realHome -Force -File -Filter "*$File*" | ForEach-Object { "$($_.Name) $($_.LastWriteTimeUtc.Ticks)" }) | Should -Be $before
    }

    It 'Preserves existing values on merge' {
        $configPath = Join-Path $script:FakeCargo 'config.toml'
        Set-Content -Path $configPath -Value @'
[build]
jobs = 977
'@
        Initialize-RustDefaults -Scope Cargo
        $content = Get-Content $configPath -Raw
        # 977 can never be a machine default, so keeping it proves the merge preserved the user's value.
        $content | Should -Match 'jobs = 977'
    }

    # Protects: the legacy dev-profile overrides ("*" opt-level 2 / debug off, syn/quote/proc-macro2 opt-level 3)
    # that dtm-p1gen7's managed configs carried. They made cold builds about 3x slower and recompiled every
    # proc-macro optimised on each warm build (measured on dtm-carbon-two; docs/remote-sccache.md).
    Context 'Legacy dev-profile overrides' {
        BeforeEach {
            Remove-Item (Join-Path $script:FakeCargo 'config.toml.legacy-dev-profile.toml') -ErrorAction SilentlyContinue
            $script:LegacyConfig = @'
[build]
jobs = 977

[profile.dev]
opt-level = 0

[profile.dev.package."*"]
opt-level = 2
debug = false

[profile.dev.package."syn"]
opt-level = 3

[profile.dev.package.quote]
opt-level = 3

[profile.dev.package."proc-macro2"]
opt-level = 3
'@
        }

        It 'Removes the exact legacy sections and keeps everything else' {
            $configPath = Join-Path $script:FakeCargo 'config.toml'
            Set-Content -Path $configPath -Value $script:LegacyConfig
            Initialize-RustDefaults -Scope Cargo 6>$null
            $content = Get-Content $configPath -Raw
            $content | Should -Not -Match 'profile\.dev\.package'
            $content | Should -Match 'jobs = 977'
            $content | Should -Match '(?ms)^\[profile\.dev\]\s*\r?\nopt-level = 0'
        }

        It 'Saves the removed sections once, in a file that restores them' {
            $configPath = Join-Path $script:FakeCargo 'config.toml'
            $restorePath = "$configPath.legacy-dev-profile.toml"
            Set-Content -Path $configPath -Value $script:LegacyConfig
            $r = Initialize-RustDefaults -Scope Cargo -PassThru 6>$null
            $r.CargoConfig.LegacyDevProfileRestorePath | Should -Be $restorePath
            $saved = & $script:ReadToml -Path $restorePath
            $saved['profile.dev.package."*"']['opt-level'] | Should -Be 2
            $saved['profile.dev.package."*"']['debug'] | Should -Be $false
            $saved['profile.dev.package.quote']['opt-level'] | Should -Be 3
            $saved.Keys.Count | Should -Be 4
            # A second run on the cleaned config must not replace the saved copy.
            $before = Get-Content $restorePath -Raw
            Initialize-RustDefaults -Scope Cargo 6>$null
            Get-Content $restorePath -Raw | Should -Be $before
        }

        It 'Leaves a customised override alone' {
            # Positive control: only the exact legacy shape is removed.
            $configPath = Join-Path $script:FakeCargo 'config.toml'
            Set-Content -Path $configPath -Value "[profile.dev.package.`"*`"]`nopt-level = 1`n`n[profile.dev.package.syn]`nopt-level = 3`ndebug = true`n"
            Initialize-RustDefaults -Scope Cargo 6>$null
            $content = Get-Content $configPath -Raw
            $content | Should -Match '(?ms)^\[profile\.dev\.package\."\*"\]\s*\r?\nopt-level = 1'
            $content | Should -Match '(?ms)^\[profile\.dev\.package\.syn\]\s*\r?\nopt-level = 3\s*\r?\ndebug = true'
            Test-Path "$configPath.legacy-dev-profile.toml" | Should -BeFalse
        }

        It 'Keeps the legacy sections with -KeepLegacyDevProfile' {
            $configPath = Join-Path $script:FakeCargo 'config.toml'
            Set-Content -Path $configPath -Value $script:LegacyConfig
            Initialize-RustDefaults -Scope Cargo -KeepLegacyDevProfile 6>$null
            $content = Get-Content $configPath -Raw
            $content | Should -Match 'profile\.dev\.package\."\*"'
            $content | Should -Match 'profile\.dev\.package\."syn"'
            Test-Path "$configPath.legacy-dev-profile.toml" | Should -BeFalse
        }

        It 'Changes nothing under -WhatIf' {
            $configPath = Join-Path $script:FakeCargo 'config.toml'
            Set-Content -Path $configPath -Value $script:LegacyConfig
            $before = Get-Content $configPath -Raw
            $r = Initialize-RustDefaults -Scope Cargo -WhatIf -PassThru 6>$null
            Get-Content $configPath -Raw | Should -Be $before
            Test-Path "$configPath.legacy-dev-profile.toml" | Should -BeFalse
            # No file was written, so none is reported.
            $r.CargoConfig.LegacyDevProfileRestorePath | Should -BeNullOrEmpty
        }

        It 'Keeps a legacy-shaped block in a profile named Dev, and still removes it from dev' {
            # Protects: Cargo treats a custom profile `Dev` as distinct from `dev` (review of PR #37), so matching
            # must be case-sensitive or a user's own `[profile.Dev.package."*"]` block is deleted. The same goes
            # for a package or key spelled in another case.
            $configPath = Join-Path $script:FakeCargo 'config.toml'
            Set-Content -Path $configPath -Value "[profile.Dev]`ninherits = `"dev`"`n`n[profile.Dev.package.`"*`"]`nopt-level = 2`ndebug = false`n`n[profile.dev.package.SYN]`nopt-level = 3`n`n[profile.dev.package.quote]`nOPT-LEVEL = 3`n"
            Initialize-RustDefaults -Scope Cargo 6>$null
            $content = Get-Content $configPath -Raw
            $content | Should -Match '(?ms)^\[profile\.Dev\.package\."\*"\]\s*\r?\nopt-level = 2\s*\r?\ndebug = false'
            $content | Should -Match '(?m)^\[profile\.dev\.package\.SYN\]'
            $content | Should -Match '(?ms)^\[profile\.dev\.package\.quote\]\s*\r?\nOPT-LEVEL = 3'
            Test-Path "$configPath.legacy-dev-profile.toml" | Should -BeFalse
            # Same values in the lowercase dev profile: removed.
            Set-Content -Path $configPath -Value "[profile.dev.package.`"*`"]`nopt-level = 2`ndebug = false`n"
            Initialize-RustDefaults -Scope Cargo 6>$null
            Get-Content $configPath -Raw | Should -Not -Match 'profile\.dev\.package'
        }

        It 'Stops before touching config.toml when the restore file cannot be written' {
            # Protects: a .NET write failure is only statement-terminating, so under the default
            # ErrorActionPreference the run used to continue, promote a stale temp file as the "restore file",
            # and then strip the block from config.toml (review of PR #37). A read-only stale temp file forces it.
            $configPath = Join-Path $script:FakeCargo 'config.toml'
            $restorePath = "$configPath.legacy-dev-profile.toml"
            $staleTmp = Join-Path $script:FakeCargo '.config.toml.legacy-dev-profile.toml.cargotools.tmp'
            Set-Content -Path $configPath -Value $script:LegacyConfig
            $before = Get-Content $configPath -Raw
            Set-Content -Path $staleTmp -Value '# stale'
            (Get-Item -LiteralPath $staleTmp).IsReadOnly = $true
            try {
                { $ErrorActionPreference = 'Continue'; Initialize-RustDefaults -Scope Cargo 6>$null 2>$null } | Should -Throw
                Get-Content $configPath -Raw | Should -Be $before
                Test-Path -LiteralPath $restorePath | Should -BeFalse
            } finally {
                if (Test-Path -LiteralPath $staleTmp) { (Get-Item -LiteralPath $staleTmp).IsReadOnly = $false; Remove-Item -LiteralPath $staleTmp -Force }
                if (Test-Path -LiteralPath $restorePath) { (Get-Item -LiteralPath $restorePath).IsReadOnly = $false }
            }
        }

        It 'Keeps a section whose values only coerce to the legacy ones' {
            # PowerShell's -eq treats "2" as 2 and 0 as $false; the type check must keep these user values.
            $configPath = Join-Path $script:FakeCargo 'config.toml'
            Set-Content -Path $configPath -Value "[profile.dev.package.`"*`"]`nopt-level = `"2`"`ndebug = false`n`n[profile.dev.package.syn]`nopt-level = `"3`"`n"
            Initialize-RustDefaults -Scope Cargo 6>$null
            $content = Get-Content $configPath -Raw
            $content | Should -Match '(?ms)^\[profile\.dev\.package\."\*"\]\s*\r?\nopt-level = "2"'
            $content | Should -Match '(?ms)^\[profile\.dev\.package\.syn\]\s*\r?\nopt-level = "3"'
            Set-Content -Path $configPath -Value "[profile.dev.package.`"*`"]`nopt-level = 2`ndebug = 0`n"
            Initialize-RustDefaults -Scope Cargo 6>$null
            Get-Content $configPath -Raw | Should -Match '(?ms)^\[profile\.dev\.package\."\*"\]\s*\r?\nopt-level = 2\s*\r?\ndebug = 0'
            Test-Path "$configPath.legacy-dev-profile.toml" | Should -BeFalse
        }

        It 'Leaves an existing restore file verbatim and does not claim to have saved into it' {
            $configPath = Join-Path $script:FakeCargo 'config.toml'
            $restorePath = "$configPath.legacy-dev-profile.toml"
            Set-Content -Path $configPath -Value $script:LegacyConfig
            Initialize-RustDefaults -Scope Cargo 6>$null
            $saved = [Convert]::ToBase64String([IO.File]::ReadAllBytes($restorePath))
            # The block comes back (for example pasted in again) and a later run removes it again.
            Set-Content -Path $configPath -Value "[profile.dev.package.syn]`nopt-level = 3`n"
            $w = Initialize-RustDefaults -Scope Cargo -WhatIf -PassThru 6>$null
            $w.CargoConfig.LegacyDevProfileRestorePath | Should -BeNullOrEmpty
            $msgs = @()
            $r = Initialize-RustDefaults -Scope Cargo -PassThru 6>&1 | ForEach-Object { if ($_ -is [System.Management.Automation.InformationRecord]) { $msgs += [string]$_.MessageData } else { $_ } }
            $r.CargoConfig.LegacyDevProfileRestorePath | Should -BeNullOrEmpty
            ($msgs -join "`n") | Should -Not -Match 'removed sections saved in'
            ($msgs -join "`n") | Should -Match 'already holds an earlier copy'
            [Convert]::ToBase64String([IO.File]::ReadAllBytes($restorePath)) | Should -Be $saved
            Get-Content $configPath -Raw | Should -Not -Match 'profile\.dev\.package'
            Get-Content "$configPath.bak" -Raw | Should -Match 'profile\.dev\.package\.syn'
        }
    }

    # Protects: one cache key on every host. dtm-p1gen7 carried these three and took 0 of 6 crates from the store; without
    # them it took 6 of 6. Each one alone was enough (2026-12-31, docs/remote-sccache.md, "What still split the keys").
    Context 'Legacy parts that split the cache key' {
        BeforeEach {
            $script:ConfigPath = Join-Path $script:FakeCargo 'config.toml'
            Remove-Item "$script:ConfigPath.legacy-dev-profile.toml" -ErrorAction SilentlyContinue
            $script:Splitting = @'
[profile.dev]
opt-level = 0
debug = 1
incremental = false
lto = false
codegen-units = 256
overflow-checks = true
panic = "unwind"
split-debuginfo = "packed"
rpath = false

[profile.test]
opt-level = 1
debug = 1
codegen-units = 256
incremental = false

[profile.release]
lto = "fat"

[target.x86_64-pc-windows-msvc]
linker = "rust-lld"
rustflags = ["-C", "link-arg=/DEBUG:FULL"]
runner = "mine"

[target.thumbv7em-none-eabihf]
rustflags = ["-C", "link-arg=-Tlink.x"]
'@
        }

        It 'Removes the exact dev and test profile and /DEBUG:FULL, saves them, and keeps everything else' {
            Set-Content -Path $script:ConfigPath -Value $script:Splitting
            Initialize-RustDefaults -Scope Cargo 6>$null
            $now = & $script:ReadToml -Path $script:ConfigPath
            $now.Keys | Should -Not -Contain 'profile.dev'
            $now.Keys | Should -Not -Contain 'profile.test'
            $now['target.x86_64-pc-windows-msvc'].Keys | Should -Be @('linker', 'runner')
            $now['profile.release']['lto'] | Should -Be 'fat' -Because 'it decides what a released program is, so it is not ours to remove'
            $now['target.thumbv7em-none-eabihf']['rustflags'] | Should -Match 'Tlink'
            $saved = & $script:ReadToml -Path "$script:ConfigPath.legacy-dev-profile.toml"
            $saved.Keys | Should -Be @('profile.dev', 'profile.test', 'target.x86_64-pc-windows-msvc')
            $saved['profile.dev']['split-debuginfo'] | Should -Be 'packed'
            $saved['target.x86_64-pc-windows-msvc'].Keys | Should -Be @('rustflags')
        }

        It 'Keeps a part that is not exactly the old one (<From> -> <To>)' -TestCases @(
            @{ From = 'split-debuginfo = "packed"'; To = 'split-debuginfo = "Packed"'; Kept = 'profile.dev' }
            @{ From = 'rpath = false'; To = "rpath = false`nstrip = true"; Kept = 'profile.dev' }
            @{ From = 'opt-level = 1'; To = 'opt-level = 2'; Kept = 'profile.test' }
            @{ From = '"link-arg=/DEBUG:FULL"]'; To = '"link-arg=/DEBUG:FULL", "-C", "target-cpu=native"]'; Kept = 'rustflags' }
        ) {
            param($From, $To, $Kept)
            $text = $script:Splitting.Replace($From, $To)
            $text | Should -Not -BeExactly $script:Splitting
            Set-Content -Path $script:ConfigPath -Value $text
            Initialize-RustDefaults -Scope Cargo 6>$null
            $now = & $script:ReadToml -Path $script:ConfigPath
            $names = @($now.Keys | Where-Object { $_ -in 'profile.dev', 'profile.test' }) + @($now['target.x86_64-pc-windows-msvc'].Keys | Where-Object { $_ -eq 'rustflags' })
            $names | Should -Be @($Kept) -Because 'the other two are the old ones and go'
        }

        It 'Saves what an older restore file does not hold in a file of its own, and leaves the older one' {
            # Detects: a host that an earlier version cleaned (it removed only the dependency overrides) losing these parts
            # for good: they were removed, not saved, and config.toml.bak holds them only until the next run.
            $first = "$script:ConfigPath.legacy-dev-profile.toml"; $second = "$script:ConfigPath.legacy-dev-profile.2.toml"
            Remove-Item $second -ErrorAction SilentlyContinue
            Set-Content -Path $first -Value "[profile.dev.package.syn]`nopt-level = 3`n"
            $before = Get-Content $first -Raw
            Set-Content -Path $script:ConfigPath -Value ($script:Splitting + "`n[profile.dev.package.syn]`nopt-level = 3`n")
            $r = Initialize-RustDefaults -Scope Cargo -PassThru 6>$null
            $r.CargoConfig.LegacyDevProfileRestorePath | Should -Be $second
            (& $script:ReadToml -Path $second).Keys | Should -Be @('profile.dev', 'profile.test', 'target.x86_64-pc-windows-msvc')
            Get-Content $first -Raw | Should -Be $before
            # The same parts again are saved already, so there is no third file.
            Set-Content -Path $script:ConfigPath -Value $script:Splitting
            Initialize-RustDefaults -Scope Cargo 6>$null
            Test-Path "$script:ConfigPath.legacy-dev-profile.3.toml" | Should -BeFalse
            Remove-Item $second
        }

        It 'Keeps all of them with -KeepLegacyDevProfile' {
            Set-Content -Path $script:ConfigPath -Value $script:Splitting
            Initialize-RustDefaults -Scope Cargo -KeepLegacyDevProfile 6>$null
            $now = & $script:ReadToml -Path $script:ConfigPath
            $now.Keys | Should -Contain 'profile.dev'
            $now['target.x86_64-pc-windows-msvc'].Keys | Should -Contain 'rustflags'
        }
    }

    It 'Overwrites values with -Force' {
        $configPath = Join-Path $script:FakeCargo 'config.toml'
        Set-Content -Path $configPath -Value @'
[build]
jobs = 977
'@
        Initialize-RustDefaults -Scope Cargo -Force
        $content = Get-Content $configPath -Raw
        # The default comes from the code's own source (machine BuildJobs, else 4), so the test holds on any host.
        # The planted 977 can never equal it, so a -Force that stops overwriting leaves 977 behind and fails here.
        $expectedJobs = & (Get-Module CargoTools) {
            $mc = Get-MachineConfig
            if ($mc['BuildJobs']) { [int]$mc['BuildJobs'] } else { 4 }
        }
        $content | Should -Match "jobs = $expectedJobs\b"
        $content | Should -Not -Match 'jobs = 977'
    }

    It 'Returns objects with -PassThru' {
        $result = Initialize-RustDefaults -Scope Cargo -PassThru
        $result | Should -Not -BeNull
        $result.PSObject.Properties.Name | Should -Contain 'CargoConfig'
    }

    It 'Supports -WhatIf without writing files' {
        $configPath = Join-Path $script:FakeCargo 'config.toml'
        Remove-Item $configPath -ErrorAction SilentlyContinue
        Initialize-RustDefaults -Scope Cargo -WhatIf
        # File should NOT have been created
        Test-Path $configPath | Should -Be $false
    }

    It 'Creates backup of existing config' {
        $configPath = Join-Path $script:FakeCargo 'config.toml'
        Set-Content -Path $configPath -Value '[build]'
        Initialize-RustDefaults -Scope Cargo
        Test-Path "$configPath.bak" | Should -Be $true
    }

    It 'Cargo config contains sparse registry protocol' {
        Initialize-RustDefaults -Scope Cargo
        $content = Get-Content (Join-Path $script:FakeCargo 'config.toml') -Raw
        $content | Should -Match 'protocol = "sparse"'
    }
}

Describe 'Get-DefaultRustAnalyzerConfig' {
    It 'Returns check command as clippy' {
        $config = & $script:GetDefaultRA
        $config['check']['command'] | Should -Be 'clippy'
    }
    It 'Has procMacro enabled' {
        $config = & $script:GetDefaultRA
        $config['procMacro']['enable'] | Should -Be $true
    }
    It 'Has cachePriming numThreads' {
        $config = & $script:GetDefaultRA
        $config['cachePriming']['numThreads'] | Should -Be 1
    }
}
