#Requires -Modules Pester
<#
.SYNOPSIS
Pester tests for BuildOutput.ps1 functions.
.DESCRIPTION
Tests for Copy-SingleFile, Copy-ProfileDirectory, Copy-BuildOutputToLocal,
and related build output copy functionality.
#>

BeforeAll {
    $modulePath = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $modulePath 'CargoTools.psd1') -Force

    $module = Get-Module CargoTools
    $script:CopySingleFile = & $module { ${function:Copy-SingleFile} }
    $script:CopyProfileDirectory = & $module { ${function:Copy-ProfileDirectory} }
    $script:CopyBuildOutputToLocal = & $module { ${function:Copy-BuildOutputToLocal} }
    $script:NewOutputNames = & $module { ${function:New-ProjectOutputNames} }
    $script:TestIsBuildCommand = & $module { ${function:Test-IsBuildCommand} }
    $script:GetBuildProfile = & $module { ${function:Get-BuildProfile} }
    $script:GetPackageNames = & $module { ${function:Get-PackageNames} }
    $script:TestAutoCopyEnabled = & $module { ${function:Test-AutoCopyEnabled} }
    $script:GetExplicitTargetDir = & $module { ${function:Get-ExplicitTargetDir} }

    # Save env state
    $script:SavedEnv = @{}
    foreach ($name in @('CARGO_TARGET_DIR', 'CARGO_AUTO_COPY', 'CARGO_AUTO_COPY_EXAMPLES', 'CARGO_PROFILE')) {
        if (Test-Path "Env:$name") {
            $script:SavedEnv[$name] = (Get-Item "Env:$name").Value
        }
    }

    # Create temp directory structure for tests
    $script:TestRoot = Join-Path ([System.IO.Path]::GetTempPath()) "CargoTools_BuildOutput_Tests_$(Get-Random)"
    New-Item -ItemType Directory -Path $script:TestRoot -Force | Out-Null
}

AfterAll {
    # Restore saved env
    foreach ($entry in $script:SavedEnv.GetEnumerator()) {
        Set-Item -Path ("Env:" + $entry.Key) -Value $entry.Value
    }
    foreach ($name in @('CARGO_TARGET_DIR', 'CARGO_AUTO_COPY', 'CARGO_AUTO_COPY_EXAMPLES', 'CARGO_PROFILE')) {
        if (-not $script:SavedEnv.ContainsKey($name)) {
            Remove-Item "Env:$name" -ErrorAction SilentlyContinue
        }
    }

    # Clean up temp directory
    if ($script:TestRoot -and (Test-Path $script:TestRoot)) {
        Remove-Item -Path $script:TestRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Describe 'Test-IsBuildCommand' {
    It 'Recognizes build commands' {
        & $script:TestIsBuildCommand 'build' | Should -BeTrue
        & $script:TestIsBuildCommand 'b' | Should -BeTrue
        & $script:TestIsBuildCommand 'run' | Should -BeTrue
        & $script:TestIsBuildCommand 'r' | Should -BeTrue
        & $script:TestIsBuildCommand 'test' | Should -BeTrue
        & $script:TestIsBuildCommand 't' | Should -BeTrue
        & $script:TestIsBuildCommand 'bench' | Should -BeTrue
        & $script:TestIsBuildCommand 'install' | Should -BeTrue
    }
    It 'Rejects non-build commands' {
        & $script:TestIsBuildCommand 'check' | Should -BeFalse
        & $script:TestIsBuildCommand 'clippy' | Should -BeFalse
        & $script:TestIsBuildCommand 'fmt' | Should -BeFalse
        & $script:TestIsBuildCommand 'clean' | Should -BeFalse
    }
}

Describe 'Get-BuildProfile' {
    BeforeEach {
        Remove-Item Env:CARGO_PROFILE -ErrorAction SilentlyContinue
    }
    It 'Defaults to debug' {
        $result = & $script:GetBuildProfile @('build')
        $result | Should -Be 'debug'
    }
    It 'Detects --release flag' {
        $result = & $script:GetBuildProfile @('build', '--release')
        $result | Should -Be 'release'
    }
    It 'Detects -r flag' {
        $result = & $script:GetBuildProfile @('build', '-r')
        $result | Should -Be 'release'
    }
    It 'Detects --profile=custom' {
        $result = & $script:GetBuildProfile @('build', '--profile=bench')
        $result | Should -Be 'bench'
    }
    It 'Detects --profile custom' {
        $result = & $script:GetBuildProfile @('build', '--profile', 'bench')
        $result | Should -Be 'bench'
    }
    It 'Respects CARGO_PROFILE env var as fallback' {
        $env:CARGO_PROFILE = 'custom-profile'
        $result = & $script:GetBuildProfile @('build')
        $result | Should -Be 'custom-profile'
    }
}

Describe 'Copy-SingleFile' {
    BeforeEach {
        $script:srcDir = Join-Path $script:TestRoot "src_$(Get-Random)"
        $script:dstDir = Join-Path $script:TestRoot "dst_$(Get-Random)"
        New-Item -ItemType Directory -Path $script:srcDir -Force | Out-Null
        New-Item -ItemType Directory -Path $script:dstDir -Force | Out-Null
    }

    It 'Copies a file successfully' {
        $srcFile = Join-Path $script:srcDir 'test.exe'
        $dstFile = Join-Path $script:dstDir 'test.exe'
        Set-Content -Path $srcFile -Value 'test content'

        $result = & $script:CopySingleFile -Source $srcFile -Dest $dstFile
        $result | Should -BeTrue
        Test-Path $dstFile | Should -BeTrue
        Get-Content $dstFile | Should -Be 'test content'
    }

    It 'Overwrites existing file' {
        $srcFile = Join-Path $script:srcDir 'test.exe'
        $dstFile = Join-Path $script:dstDir 'test.exe'
        Set-Content -Path $srcFile -Value 'new content'
        Set-Content -Path $dstFile -Value 'old content'

        $result = & $script:CopySingleFile -Source $srcFile -Dest $dstFile
        $result | Should -BeTrue
        Get-Content $dstFile | Should -Be 'new content'
    }

    It 'Returns false for non-existent source' {
        $srcFile = Join-Path $script:srcDir 'nonexistent.exe'
        $dstFile = Join-Path $script:dstDir 'test.exe'

        $result = & $script:CopySingleFile -Source $srcFile -Dest $dstFile
        $result | Should -BeFalse
    }
}

Describe 'Copy-ProfileDirectory' {
    BeforeEach {
        $script:srcProfile = Join-Path $script:TestRoot "profile_src_$(Get-Random)"
        $script:dstProfile = Join-Path $script:TestRoot "profile_dst_$(Get-Random)"
        New-Item -ItemType Directory -Path $script:srcProfile -Force | Out-Null
        # The project owns the targets these tests stage; other tests below add foreign files.
        $script:ownNames = & $script:NewOutputNames -Bin 'myapp','app' -Lib 'mylib' -Example 'example1'
    }

    It 'Copies files with matching extensions' {
        Set-Content -Path (Join-Path $script:srcProfile 'myapp.exe') -Value 'exe content'
        Set-Content -Path (Join-Path $script:srcProfile 'myapp.pdb') -Value 'pdb content'
        Set-Content -Path (Join-Path $script:srcProfile 'mylib.dll') -Value 'dll content'

        $result = & $script:CopyProfileDirectory -SourceDir $script:srcProfile -DestDir $script:dstProfile -OutputNames $script:ownNames
        $result | Should -Be 3
        Test-Path (Join-Path $script:dstProfile 'myapp.exe') | Should -BeTrue
        Test-Path (Join-Path $script:dstProfile 'myapp.pdb') | Should -BeTrue
        Test-Path (Join-Path $script:dstProfile 'mylib.dll') | Should -BeTrue
    }

    It 'Skips files with non-matching extensions' {
        Set-Content -Path (Join-Path $script:srcProfile 'myapp.exe') -Value 'exe'
        Set-Content -Path (Join-Path $script:srcProfile 'build_script.d') -Value 'dep info'
        Set-Content -Path (Join-Path $script:srcProfile 'something.o') -Value 'object'

        $result = & $script:CopyProfileDirectory -SourceDir $script:srcProfile -DestDir $script:dstProfile -OutputNames $script:ownNames
        $result | Should -Be 1
        Test-Path (Join-Path $script:dstProfile 'myapp.exe') | Should -BeTrue
        Test-Path (Join-Path $script:dstProfile 'build_script.d') | Should -BeFalse
    }

    It 'Creates destination directory if it does not exist' {
        Set-Content -Path (Join-Path $script:srcProfile 'app.exe') -Value 'test'

        $newDst = Join-Path $script:TestRoot "new_dst_$(Get-Random)"
        $result = & $script:CopyProfileDirectory -SourceDir $script:srcProfile -DestDir $newDst -OutputNames $script:ownNames
        $result | Should -Be 1
        Test-Path $newDst | Should -BeTrue
    }

    It 'Skips up-to-date files' {
        Set-Content -Path (Join-Path $script:srcProfile 'app.exe') -Value 'source'
        New-Item -ItemType Directory -Path $script:dstProfile -Force | Out-Null

        $dstFile = Join-Path $script:dstProfile 'app.exe'
        Set-Content -Path $dstFile -Value 'dest'
        # Make dest newer than source
        (Get-Item $dstFile).LastWriteTime = (Get-Date).AddHours(1)

        $result = & $script:CopyProfileDirectory -SourceDir $script:srcProfile -DestDir $script:dstProfile -OutputNames $script:ownNames
        $result | Should -Be 0
        Get-Content $dstFile | Should -Be 'dest'
    }

    It 'Copies newer files over older ones' {
        Set-Content -Path (Join-Path $script:srcProfile 'app.exe') -Value 'newer'
        New-Item -ItemType Directory -Path $script:dstProfile -Force | Out-Null

        $dstFile = Join-Path $script:dstProfile 'app.exe'
        Set-Content -Path $dstFile -Value 'older'
        # Make dest older than source
        (Get-Item $dstFile).LastWriteTime = (Get-Date).AddHours(-1)

        $result = & $script:CopyProfileDirectory -SourceDir $script:srcProfile -DestDir $script:dstProfile -OutputNames $script:ownNames
        $result | Should -Be 1
        Get-Content $dstFile | Should -Be 'newer'
    }

    It 'Returns 0 for non-existent source directory' {
        $result = & $script:CopyProfileDirectory -SourceDir 'C:\nonexistent\path' -DestDir $script:dstProfile -OutputNames $script:ownNames
        $result | Should -Be 0
    }

    Context 'Examples subdirectory' {
        It 'Copies examples when IncludeExamples is set' {
            $examplesDir = Join-Path $script:srcProfile 'examples'
            New-Item -ItemType Directory -Path $examplesDir -Force | Out-Null
            Set-Content -Path (Join-Path $examplesDir 'example1.exe') -Value 'example'

            $result = & $script:CopyProfileDirectory -SourceDir $script:srcProfile -DestDir $script:dstProfile -OutputNames $script:ownNames -IncludeExamples
            $result | Should -Be 1
            Test-Path (Join-Path $script:dstProfile 'examples\example1.exe') | Should -BeTrue
        }
        It 'Does not copy examples by default' {
            $examplesDir = Join-Path $script:srcProfile 'examples'
            New-Item -ItemType Directory -Path $examplesDir -Force | Out-Null
            Set-Content -Path (Join-Path $examplesDir 'example1.exe') -Value 'example'

            $result = & $script:CopyProfileDirectory -SourceDir $script:srcProfile -DestDir $script:dstProfile -OutputNames $script:ownNames
            $result | Should -Be 0
        }
    }
}

Describe 'Copy-BuildOutputToLocal' {
    BeforeEach {
        $script:projectDir = Join-Path $script:TestRoot "project_$(Get-Random)"
        $script:sharedTarget = Join-Path $script:TestRoot "shared_$(Get-Random)"

        New-Item -ItemType Directory -Path $script:projectDir -Force | Out-Null
        New-Item -ItemType Directory -Path $script:sharedTarget -Force | Out-Null

        # Create a minimal Cargo.toml
        Set-Content -Path (Join-Path $script:projectDir 'Cargo.toml') -Value @'
[package]
name = "testpkg"
version = "0.1.0"
'@

        # Create shared profile directory with build outputs
        $releaseDir = Join-Path $script:sharedTarget 'release'
        New-Item -ItemType Directory -Path $releaseDir -Force | Out-Null
        Set-Content -Path (Join-Path $releaseDir 'testpkg.exe') -Value 'binary'
        Set-Content -Path (Join-Path $releaseDir 'testpkg.pdb') -Value 'symbols'
        Set-Content -Path (Join-Path $releaseDir 'other.dll') -Value 'library'

        Remove-Item Env:CARGO_AUTO_COPY_EXAMPLES -ErrorAction SilentlyContinue
    }

    It 'Copies build outputs from shared to local target' {
        $result = & $script:CopyBuildOutputToLocal -Profile 'release' -ProjectRoot $script:projectDir -SharedTarget $script:sharedTarget -Quiet
        $result | Should -BeTrue

        $localRelease = Join-Path $script:projectDir 'target\release'
        Test-Path (Join-Path $localRelease 'testpkg.exe') | Should -BeTrue
        Test-Path (Join-Path $localRelease 'testpkg.pdb') | Should -BeTrue
        # other.dll belongs to some other project that shares the cache: it is not this project's output.
        Test-Path (Join-Path $localRelease 'other.dll') | Should -BeFalse
    }

    It 'Returns false when no Cargo.toml exists' {
        $emptyDir = Join-Path $script:TestRoot "empty_$(Get-Random)"
        New-Item -ItemType Directory -Path $emptyDir -Force | Out-Null

        $result = & $script:CopyBuildOutputToLocal -Profile 'release' -ProjectRoot $emptyDir -SharedTarget $script:sharedTarget -Quiet
        $result | Should -BeFalse
    }

    It 'Returns false when shared profile dir does not exist' {
        $result = & $script:CopyBuildOutputToLocal -Profile 'nonexistent' -ProjectRoot $script:projectDir -SharedTarget $script:sharedTarget -Quiet
        $result | Should -BeFalse
    }

    It 'Does not copy an extension-matched file that belongs to another package' {
        # The old behaviour copied every .exe/.dll/.pdb/.lib/.rlib in the shared profile folder.
        $releaseDir = Join-Path $script:sharedTarget 'release'
        Set-Content -Path (Join-Path $releaseDir 'unknown_binary.exe') -Value 'unknown'

        $result = & $script:CopyBuildOutputToLocal -Profile 'release' -ProjectRoot $script:projectDir -SharedTarget $script:sharedTarget -Quiet
        $result | Should -BeTrue

        $localRelease = Join-Path $script:projectDir 'target\release'
        Test-Path (Join-Path $localRelease 'testpkg.exe') | Should -BeTrue
        Test-Path (Join-Path $localRelease 'unknown_binary.exe') | Should -BeFalse
    }
}
Describe 'Copy-BuildOutputToLocal with an explicit --target-dir' {
    # Protects: AutoCopy only copies a build that went to the shared target.
    # Detects: copying anyway when the caller built into its own --target-dir, which hardlinked the shared
    # copy over .\target\<profile> (an instrumented sort.exe overwrote the shared binary).
    BeforeEach {
        $script:projectDir = Join-Path $script:TestRoot "project_$(Get-Random)"
        $script:sharedTarget = Join-Path $script:TestRoot "shared_$(Get-Random)"
        New-Item -ItemType Directory -Path $script:projectDir -Force | Out-Null
        Set-Content -Path (Join-Path $script:projectDir 'Cargo.toml') -Value "[package]`nname = `"testpkg`"`nversion = `"0.1.0`"`n"
        $releaseDir = Join-Path $script:sharedTarget 'release'
        New-Item -ItemType Directory -Path $releaseDir -Force | Out-Null
        Set-Content -Path (Join-Path $releaseDir 'testpkg.exe') -Value 'shared binary'
    }

    It 'skips the copy for <Label>' -ForEach @(
        @{ Label = '--target-dir <path>'; Pass = { param($d) @('build', '--release', '--target-dir', $d) } }
        @{ Label = '--target-dir=<path>'; Pass = { param($d) @('build', '--release', "--target-dir=$d") } }
    ) {
        $private = Join-Path $script:TestRoot "private_$(Get-Random)"
        $result = & $script:CopyBuildOutputToLocal -Profile 'release' -ProjectRoot $script:projectDir -SharedTarget $script:sharedTarget -ArgsList (& $Pass $private) -Quiet
        $result | Should -BeFalse
        Test-Path (Join-Path $script:projectDir 'target\release\testpkg.exe') | Should -BeFalse
    }

    It 'still copies when no --target-dir was passed (positive control)' {
        $result = & $script:CopyBuildOutputToLocal -Profile 'release' -ProjectRoot $script:projectDir -SharedTarget $script:sharedTarget -ArgsList @('build', '--release') -Quiet
        $result | Should -BeTrue
        Test-Path (Join-Path $script:projectDir 'target\release\testpkg.exe') | Should -BeTrue
    }
}

Describe 'Get-ExplicitTargetDir' {
    It 'returns the value of --target-dir, in either spelling' {
        (& $script:GetExplicitTargetDir @('build', '--target-dir', 'D:\t')) | Should -Be 'D:\t'
        (& $script:GetExplicitTargetDir @('build', '--target-dir=D:\t')) | Should -Be 'D:\t'
    }

    It 'returns nothing when the flag is absent or has no value' {
        (& $script:GetExplicitTargetDir @('build', '-p', 'x')) | Should -BeNullOrEmpty
        (& $script:GetExplicitTargetDir @('build', '--target-dir')) | Should -BeNullOrEmpty
    }

    It 'ignores --target-dir after a bare -- (it belongs to the program being run)' {
        # Detects: AutoCopy skipping `run -- --target-dir child-output`, whose build still went to the shared target.
        (& $script:GetExplicitTargetDir @('run', '--', '--target-dir', 'child-output')) | Should -BeNullOrEmpty
        (& $script:GetExplicitTargetDir @('run', '--', '--target-dir=child-output')) | Should -BeNullOrEmpty
        (& $script:GetExplicitTargetDir @('run', '--target-dir', 'D:\t', '--', '--target-dir', 'x')) | Should -Be 'D:\t'
    }
}

Describe 'Test-AutoCopyEnabled' {
    BeforeEach {
        Remove-Item Env:CARGO_AUTO_COPY -ErrorAction SilentlyContinue
        Remove-Item Env:CARGO_TARGET_DIR -ErrorAction SilentlyContinue
    }
    It 'Returns false by default for local project targets' {
        & $script:TestAutoCopyEnabled | Should -BeFalse
    }
    It 'Returns false when CARGO_AUTO_COPY is 0' {
        $env:CARGO_AUTO_COPY = '0'
        & $script:TestAutoCopyEnabled | Should -BeFalse
    }
    It 'Returns false when CARGO_AUTO_COPY is false' {
        $env:CARGO_AUTO_COPY = 'false'
        & $script:TestAutoCopyEnabled | Should -BeFalse
    }
    It 'Returns true when CARGO_AUTO_COPY is 1' {
        $env:CARGO_AUTO_COPY = '1'
        & $script:TestAutoCopyEnabled | Should -BeTrue
    }
    It 'Returns true when CARGO_TARGET_DIR points outside the local project target root' {
        $projectDir = Join-Path $script:TestRoot "autocopy_project_$(Get-Random)"
        New-Item -ItemType Directory -Path $projectDir -Force | Out-Null
        Set-Content -Path (Join-Path $projectDir 'Cargo.toml') -Value @'
[package]
name = "auto-copy"
version = "0.1.0"
'@
        $env:CARGO_TARGET_DIR = 'C:\shared\target'
        & $script:TestAutoCopyEnabled -ProjectRoot $projectDir | Should -BeTrue
    }
}

Describe 'Get-PackageNames' {
    It 'Extracts package name from Cargo.toml' {
        $tomlPath = Join-Path $script:TestRoot "manifest_$(Get-Random).toml"
        Set-Content -Path $tomlPath -Value @'
[package]
name = "my-crate"
version = "1.0.0"
'@
        $result = & $script:GetPackageNames -ManifestPath $tomlPath
        $result | Should -Contain 'my-crate'
    }
    It 'Returns empty for non-existent file' {
        $result = & $script:GetPackageNames -ManifestPath 'C:\nonexistent\Cargo.toml'
        $result | Should -HaveCount 0
    }
}

Describe 'AutoCopy stages only the current project outputs' {
    # Protects: Copy-BuildOutputToLocal copies the build outputs of the project being built and nothing else.
    # Detects: the old extension-only copy, which took every top-level .exe/.dll/.pdb/.lib/.rlib of the shared
    # CARGO_TARGET_DIR profile folder, so one build left hundreds of files (gigabytes) that belong to other
    # projects in .\target\<profile>.
    BeforeDiscovery {
        # The real-metadata test runs `cargo metadata`; skip it on a host without rustup.
        $script:HasCargo = $false
        foreach ($candidate in @(
            $(if ($env:CARGO_HOME) { Join-Path $env:CARGO_HOME 'bin\rustup.exe' }),
            (Join-Path $env:USERPROFILE '.cargo\bin\rustup.exe'),
            'T:\RustCache\cargo-home\bin\rustup.exe')) {
            if ($candidate -and (Test-Path -LiteralPath $candidate)) { $script:HasCargo = $true; break }
        }
    }

    BeforeAll {
        # Files of other projects that share the cache. Names are generic stand-ins; the shapes are what rustc and
        # cargo write at the top of a profile folder on Windows (MSVC): bin .exe + .pdb, rlib, cdylib .dll + .dll.lib.
        $script:ForeignFiles = @(
            'zeta-tool.exe', 'zeta_tool.pdb', 'libzeta_tool.rlib',
            'other-app.exe', 'other_app.pdb', 'libother_app.rlib',
            'other_dyn.dll', 'other_dyn.dll.lib', 'other_dyn.pdb', 'other_static.lib',
            'libzeta_tool.so', 'zeta.wasm'
        )
        $script:NewSharedProfile = {
            param([string[]]$Own)
            $shared = Join-Path $script:TestRoot "shared_$(Get-Random)"
            $profileDir = Join-Path $shared 'release'
            New-Item -ItemType Directory -Path (Join-Path $profileDir 'examples') -Force | Out-Null
            foreach ($f in @($Own) + $script:ForeignFiles) { Set-Content -Path (Join-Path $profileDir $f) -Value $f }
            Set-Content -Path (Join-Path $profileDir 'examples\other-example.exe') -Value 'foreign example'
            return $shared
        }
        $script:NewProject = {
            param([string]$Manifest, [hashtable]$Files = @{})
            $proj = Join-Path $script:TestRoot "proj_$(Get-Random)"
            New-Item -ItemType Directory -Path $proj -Force | Out-Null
            Set-Content -Path (Join-Path $proj 'Cargo.toml') -Value $Manifest
            foreach ($rel in $Files.Keys) {
                $p = Join-Path $proj $rel
                New-Item -ItemType Directory -Path (Split-Path $p -Parent) -Force | Out-Null
                Set-Content -Path $p -Value $Files[$rel]
            }
            return $proj
        }
        $script:Sorted = { param([string[]]$Names) (@($Names | Sort-Object) -join '|') }
        $script:Staged = {
            param([string]$Project)
            $dir = Join-Path $Project 'target\release'
            if (-not (Test-Path $dir)) { return '' }
            (@(Get-ChildItem -LiteralPath $dir -File -Recurse | ForEach-Object { $_.FullName.Substring($dir.Length + 1) } | Sort-Object) -join '|')
        }
        $script:UseMetadata = {
            param([string]$Json)
            $body = [scriptblock]::Create("'" + $Json.Replace("'", "''") + "'")
            Mock Get-CargoMetadataJson -ModuleName CargoTools -MockWith $body
        }
    }

    BeforeEach {
        Remove-Item Env:CARGO_AUTO_COPY_EXAMPLES, Env:CARGO_AUTO_COPY_EXTRA -ErrorAction SilentlyContinue
    }

    Context 'when cargo metadata cannot be read (manifest fallback)' {
        # A package with no source files makes `cargo metadata` fail, as does a host without cargo.
        It 'copies the package binary, its symbols and its rlib, not the other projects files' {
            $proj = & $script:NewProject "[package]`nname = `"my-app`"`nversion = `"0.1.0`"`n"
            $shared = & $script:NewSharedProfile @('my-app.exe', 'my_app.pdb', 'libmy_app.rlib')

            $result = & $script:CopyBuildOutputToLocal -Profile 'release' -ProjectRoot $proj -SharedTarget $shared -Quiet

            $result | Should -BeTrue
            (& $script:Staged $proj) | Should -Be (& $script:Sorted @('libmy_app.rlib', 'my-app.exe', 'my_app.pdb'))
        }

        It 'copies nothing when no output name can be determined' {
            # A manifest with neither [package] nor workspace members: failing to copy beats copying everything.
            $proj = & $script:NewProject "[workspace]`nresolver = `"2`"`n"
            $shared = & $script:NewSharedProfile @()

            $result = & $script:CopyBuildOutputToLocal -Profile 'release' -ProjectRoot $proj -SharedTarget $shared -Quiet 3>$null

            $result | Should -BeFalse
            (& $script:Staged $proj) | Should -BeNullOrEmpty
        }
    }

    Context 'with cargo metadata (canned output)' {
        It 'follows renamed and auto-discovered bins, the lib, a cdylib and its import library' {
            $json = '{"packages":[{"name":"my-app","targets":[' +
                '{"name":"my-app","kind":["lib","cdylib"],"crate_types":["lib","cdylib"]},' +
                '{"name":"my-app","kind":["bin"],"crate_types":["bin"]},' +
                '{"name":"renamed-tool","kind":["bin"],"crate_types":["bin"]},' +
                '{"name":"auto-bin","kind":["bin"],"crate_types":["bin"]},' +
                '{"name":"my-app","kind":["test"],"crate_types":["bin"]}]}]}'
            $proj = & $script:NewProject "[package]`nname = `"my-app`"`nversion = `"0.1.0`"`n"
            $own = @('my-app.exe', 'my_app.pdb', 'libmy_app.rlib', 'my_app.dll', 'my_app.dll.lib',
                     'renamed-tool.exe', 'renamed_tool.pdb', 'auto-bin.exe', 'auto_bin.pdb')
            $shared = & $script:NewSharedProfile $own
            & $script:UseMetadata $json

            $null = & $script:CopyBuildOutputToLocal -Profile 'release' -ProjectRoot $proj -SharedTarget $shared -Quiet

            (& $script:Staged $proj) | Should -Be (& $script:Sorted $own)
        }

        It 'does not take a project whose name merely contains or extends the package name' {
            # Detects: prefix or substring matching on names, where package "foo" would also take libfoo.exe,
            # foo-extra.exe and foo2.exe.
            $json = '{"packages":[{"name":"foo","targets":[{"name":"foo","kind":["bin"],"crate_types":["bin"]}]}]}'
            $proj = & $script:NewProject "[package]`nname = `"foo`"`nversion = `"0.1.0`"`n"
            $shared = & $script:NewSharedProfile @('foo.exe', 'libfoo.exe', 'foo-extra.exe', 'foo_extra.pdb', 'foo2.exe')
            & $script:UseMetadata $json

            $null = & $script:CopyBuildOutputToLocal -Profile 'release' -ProjectRoot $proj -SharedTarget $shared -Quiet

            (& $script:Staged $proj) | Should -Be (& $script:Sorted @('foo.exe'))
        }

        It 'copies every workspace member and nothing from other projects' {
            $json = '{"packages":[' +
                '{"name":"alpha","targets":[{"name":"alpha","kind":["bin"],"crate_types":["bin"]}]},' +
                '{"name":"beta-core","targets":[{"name":"beta_core","kind":["lib"],"crate_types":["lib"]}]}]}'
            $proj = & $script:NewProject "[workspace]`nmembers = [`"crates/*`"]`n"
            $shared = & $script:NewSharedProfile @('alpha.exe', 'alpha.pdb', 'libbeta_core.rlib')
            & $script:UseMetadata $json

            $null = & $script:CopyBuildOutputToLocal -Profile 'release' -ProjectRoot $proj -SharedTarget $shared -Quiet

            (& $script:Staged $proj) | Should -Be (& $script:Sorted @('alpha.exe', 'alpha.pdb', 'libbeta_core.rlib'))
        }

        It 'copies only its own examples when examples are requested' {
            $json = '{"packages":[{"name":"my-app","targets":[' +
                '{"name":"my-app","kind":["bin"],"crate_types":["bin"]},' +
                '{"name":"demo","kind":["example"],"crate_types":["bin"]}]}]}'
            $proj = & $script:NewProject "[package]`nname = `"my-app`"`nversion = `"0.1.0`"`n"
            $shared = & $script:NewSharedProfile @('my-app.exe')
            Set-Content -Path (Join-Path $shared 'release\examples\demo.exe') -Value 'own example'
            & $script:UseMetadata $json

            $null = & $script:CopyBuildOutputToLocal -Profile 'release' -ProjectRoot $proj -SharedTarget $shared -IncludeExamples -Quiet

            (& $script:Staged $proj) | Should -Be (& $script:Sorted @('examples\demo.exe', 'my-app.exe'))
        }

        It 'leaves runtime DLLs of unknown origin behind unless CARGO_AUTO_COPY_EXTRA names them' {
            $json = '{"packages":[{"name":"my-app","targets":[{"name":"my-app","kind":["bin"],"crate_types":["bin"]}]}]}'
            $proj = & $script:NewProject "[package]`nname = `"my-app`"`nversion = `"0.1.0`"`n"
            $shared = & $script:NewSharedProfile @('my-app.exe', 'onnxruntime.dll', 'onnxruntime_providers.dll')
            & $script:UseMetadata $json

            $null = & $script:CopyBuildOutputToLocal -Profile 'release' -ProjectRoot $proj -SharedTarget $shared -Quiet
            (& $script:Staged $proj) | Should -Be (& $script:Sorted @('my-app.exe'))

            $env:CARGO_AUTO_COPY_EXTRA = 'onnxruntime*.dll'
            try {
                $null = & $script:CopyBuildOutputToLocal -Profile 'release' -ProjectRoot $proj -SharedTarget $shared -Quiet
            } finally { Remove-Item Env:CARGO_AUTO_COPY_EXTRA -ErrorAction SilentlyContinue }
            (& $script:Staged $proj) | Should -Be (& $script:Sorted @('my-app.exe', 'onnxruntime.dll', 'onnxruntime_providers.dll'))
        }
    }

    Context 'with a real cargo metadata' {
        It 'stages exactly the outputs of auto-discovered bins, a renamed bin and a glob workspace member' -Skip:(-not $script:HasCargo) {
            $manifest = "[workspace]`nmembers = [`"crates/*`"]`nresolver = `"2`"`n"
            $proj = & $script:NewProject $manifest @{
                'crates/alpha-one/Cargo.toml'           = "[package]`nname = `"alpha-one`"`nversion = `"0.1.0`"`nedition = `"2021`"`n"
                'crates/alpha-one/src/main.rs'          = 'fn main() {}'
                'crates/alpha-one/src/bin/side-tool.rs' = 'fn main() {}'
                'crates/beta/Cargo.toml'                = "[package]`nname = `"beta`"`nversion = `"0.1.0`"`nedition = `"2021`"`n[lib]`ncrate-type = [`"rlib`", `"cdylib`"]`n[[bin]]`nname = `"beta-renamed`"`npath = `"src/cli.rs`"`n"
                'crates/beta/src/lib.rs'                = ''
                'crates/beta/src/cli.rs'                = 'fn main() {}'
            }
            $own = @('alpha-one.exe', 'alpha_one.pdb', 'side-tool.exe', 'side_tool.pdb',
                     'beta-renamed.exe', 'beta_renamed.pdb', 'libbeta.rlib', 'beta.dll', 'beta.dll.lib', 'beta.pdb')
            $shared = & $script:NewSharedProfile $own

            $result = & $script:CopyBuildOutputToLocal -Profile 'release' -ProjectRoot $proj -SharedTarget $shared -Quiet

            $result | Should -BeTrue
            (& $script:Staged $proj) | Should -Be (& $script:Sorted $own)
        }
    }
}
