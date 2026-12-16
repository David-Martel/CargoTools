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
    foreach ($name in @('CARGO_TARGET_DIR', 'CARGO_AUTO_COPY', 'CARGO_AUTO_COPY_EXAMPLES', 'CARGO_AUTO_COPY_EXTRA', 'CARGO_PROFILE')) {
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
    foreach ($name in @('CARGO_TARGET_DIR', 'CARGO_AUTO_COPY', 'CARGO_AUTO_COPY_EXAMPLES', 'CARGO_AUTO_COPY_EXTRA', 'CARGO_PROFILE')) {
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
        # The unwanted files carry the project's own target names, so only their extensions exclude them.
        Set-Content -Path (Join-Path $script:srcProfile 'myapp.exe') -Value 'exe'
        Set-Content -Path (Join-Path $script:srcProfile 'myapp.d') -Value 'dep info'
        Set-Content -Path (Join-Path $script:srcProfile 'mylib.o') -Value 'object'

        $result = & $script:CopyProfileDirectory -SourceDir $script:srcProfile -DestDir $script:dstProfile -OutputNames $script:ownNames
        $result | Should -Be 1
        Test-Path (Join-Path $script:dstProfile 'myapp.exe') | Should -BeTrue
        Test-Path (Join-Path $script:dstProfile 'myapp.d') | Should -BeFalse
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

    Context 'the workspace of the manifest, whatever the command line selected' {
        # Protects: AutoCopy leaves in .\target what a private target directory would hold, which is every output of
        # this workspace (stale ones from earlier builds included) and nothing from other projects.
        # Detects: narrowing the set by package, bin, example, exclude or default-member flags, which dropped files
        # cargo had just built (default members of a workspace with a root package, -p with a full package id, an
        # example-only build that still needs its bin), and reading a manifest from the arguments of the program that
        # `cargo run` starts.
        BeforeAll {
            # A root package ("root-app") and two members; the workspace default-members name only "member-tool".
            $script:WorkspaceMeta = {
                param([string]$Root)
                $pkg = {
                    param($name, $dir, $target)
                    @{
                        id            = "path+file:///w#$name@0.1.0"
                        name          = $name
                        manifest_path = (Join-Path $Root "$dir\Cargo.toml")
                        targets       = @($target)
                    }
                }
                $bin = { param($n, $extra) $h = @{ name = $n; kind = @('bin'); crate_types = @('bin') }; if ($extra) { $h += $extra }; $h }
                @{
                    packages                  = @(
                        (& $pkg 'root-app' '.' (& $bin 'root-app' $null)),
                        (& $pkg 'member-tool' 'crates\member' (& $bin 'member-tool' @{ 'required-features' = @('extra') })),
                        (& $pkg 'sibling' 'crates\sibling' @{ name = 'demo'; kind = @('example'); crate_types = @('bin') })
                    )
                    workspace_default_members = @('path+file:///w#member-tool@0.1.0')
                } | ConvertTo-Json -Depth 8 -Compress
            }
            $script:RootFiles = @('root-app.exe', 'root_app.pdb')
            $script:MemberFiles = @('member-tool.exe', 'member_tool.pdb')
        }

        It 'stages a stale sibling member''s output on purpose, with nothing from other projects' {
            # A private target directory keeps every output of its workspace, so a sibling's file belongs there too.
            $proj = & $script:NewProject "[workspace]`nmembers = [`"crates/*`"]`n[package]`nname = `"root-app`"`nversion = `"0.1.0`"`n"
            $shared = & $script:NewSharedProfile ($script:RootFiles + $script:MemberFiles)
            & $script:UseMetadata (& $script:WorkspaceMeta $proj)

            $null = & $script:CopyBuildOutputToLocal -Profile 'release' -ProjectRoot $proj -SharedTarget $shared -ArgsList @('build') -Quiet

            (& $script:Staged $proj) | Should -Be (& $script:Sorted ($script:RootFiles + $script:MemberFiles))
        }

        It 'stages the build''s outputs for cargo arguments <Label>' -ForEach @(
            @{ Label = 'default (workspace default-members without the root package)'; CargoArgs = @('build') }
            @{ Label = '-p with a full package id'; CargoArgs = @('build', '-p', 'path+file:///w#member-tool@0.1.0') }
            @{ Label = '--package with a glob'; CargoArgs = @('build', '--package', 'member-*') }
            @{ Label = '--workspace --exclude root-app'; CargoArgs = @('build', '--workspace', '--exclude', 'root-app') }
            @{ Label = '--bin member-tool'; CargoArgs = @('build', '--bin', 'member-tool') }
            @{ Label = '--example demo (the bin is still the project''s)'; CargoArgs = @('build', '--example', 'demo') }
            @{ Label = 'run with program arguments'; CargoArgs = @('run', '--', '--package', 'other', '--bin', 'x') }
        ) {
            $proj = & $script:NewProject "[workspace]`nmembers = [`"crates/*`"]`n[package]`nname = `"root-app`"`nversion = `"0.1.0`"`n"
            $shared = & $script:NewSharedProfile ($script:RootFiles + $script:MemberFiles + @('other-project.exe', 'other_project.pdb'))
            & $script:UseMetadata (& $script:WorkspaceMeta $proj)

            $null = & $script:CopyBuildOutputToLocal -Profile 'release' -ProjectRoot $proj -SharedTarget $shared -ArgsList $CargoArgs -Quiet

            (& $script:Staged $proj) | Should -Be (& $script:Sorted ($script:RootFiles + $script:MemberFiles))
        }

        It 'reads the manifest named by <Form>' -ForEach @(
            @{ Form = '--manifest-path <path>'; Build = { param($m) @('build', '--manifest-path', $m) } }
            @{ Form = '--manifest-path=<path>'; Build = { param($m) @('build', "--manifest-path=$m") } }
            @{ Form = '-m <path>'; Build = { param($m) @('build', '-m', $m) } }
            @{ Form = '-m<path>'; Build = { param($m) @('build', "-m$m") } }
        ) {
            # The checkout has no manifest of its own: cargo was pointed at another one.
            $proj = Join-Path $script:TestRoot "bare_$(Get-Random)"
            New-Item -ItemType Directory -Path $proj -Force | Out-Null
            $elsewhere = & $script:NewProject "[workspace]`nmembers = [`"crates/*`"]`n" @{ 'crates/member/Cargo.toml' = '[package]' }
            $manifest = Join-Path $elsewhere 'crates\member\Cargo.toml'
            $shared = & $script:NewSharedProfile ($script:RootFiles + $script:MemberFiles)
            & $script:UseMetadata (& $script:WorkspaceMeta $elsewhere)

            $result = & $script:CopyBuildOutputToLocal -Profile 'release' -ProjectRoot $proj -SharedTarget $shared -ArgsList (& $Build $manifest) -Quiet

            $result | Should -BeTrue
            Should -Invoke Get-CargoMetadataJson -ModuleName CargoTools -ParameterFilter { $ManifestPath -like '*crates*member*Cargo.toml' }
        }

        It 'ignores a manifest named in the program arguments after a bare --' {
            $proj = & $script:NewProject "[package]`nname = `"root-app`"`nversion = `"0.1.0`"`n"
            $elsewhere = Join-Path $script:TestRoot "elsewhere_$(Get-Random)"
            New-Item -ItemType Directory -Path $elsewhere -Force | Out-Null
            Set-Content -Path (Join-Path $elsewhere 'Cargo.toml') -Value '[package]'
            $shared = & $script:NewSharedProfile $script:RootFiles
            & $script:UseMetadata (& $script:WorkspaceMeta $proj)

            $null = & $script:CopyBuildOutputToLocal -Profile 'release' -ProjectRoot $proj -SharedTarget $shared `
                -ArgsList @('run', '--', '--manifest-path', (Join-Path $elsewhere 'Cargo.toml'), '-m', 'x') -Quiet

            Should -Invoke Get-CargoMetadataJson -ModuleName CargoTools -ParameterFilter { $ManifestPath -like '*proj_*Cargo.toml' }
            Should -Not -Invoke Get-CargoMetadataJson -ModuleName CargoTools -ParameterFilter { $ManifestPath -like '*elsewhere_*' }
        }

        It 'does not read the profile or target of a program started by cargo run' {
            Remove-Item Env:CARGO_PROFILE -ErrorAction SilentlyContinue
            & $script:GetBuildProfile @('run', '--', '--release') | Should -Be 'debug'
            & $script:GetBuildProfile @('run', '--release', '--', '--profile', 'x') | Should -Be 'release'
        }
    }

    Context 'which spellings belong to which target' {
        # Protects: an executable keeps its exact name and a library only the files its crate types produce.
        # Detects: dash/underscore folding for executables (bin my-app also claiming another project's my_app.exe),
        # and a lib-only project claiming a foreign dynamic or import library of the same name.
        It 'matches an executable by its exact name, not its underscore form' {
            $json = '{"packages":[{"name":"my-app","targets":[{"name":"my-app","kind":["bin"],"crate_types":["bin"]}]}]}'
            $proj = & $script:NewProject "[package]`nname = `"my-app`"`nversion = `"0.1.0`"`n"
            $shared = & $script:NewSharedProfile @('my-app.exe', 'my_app.pdb', 'my_app.exe', 'MY-APP.EXE.bak')
            & $script:UseMetadata $json

            $null = & $script:CopyBuildOutputToLocal -Profile 'release' -ProjectRoot $proj -SharedTarget $shared -Quiet

            (& $script:Staged $proj) | Should -Be (& $script:Sorted @('my-app.exe', 'my_app.pdb'))
        }

        It 'gives an rlib-only library no dynamic, import or static library' {
            $json = '{"packages":[{"name":"codec","targets":[{"name":"codec","kind":["lib"],"crate_types":["lib"]}]}]}'
            $proj = & $script:NewProject "[package]`nname = `"codec`"`nversion = `"0.1.0`"`n"
            $shared = & $script:NewSharedProfile @('libcodec.rlib', 'codec.dll', 'codec.dll.lib', 'codec.lib', 'codec.pdb', 'libcodec.a')
            & $script:UseMetadata $json

            $null = & $script:CopyBuildOutputToLocal -Profile 'release' -ProjectRoot $proj -SharedTarget $shared -Quiet

            (& $script:Staged $proj) | Should -Be (& $script:Sorted @('libcodec.rlib'))
        }

        It 'gives a staticlib its .lib and .a files' {
            $json = '{"packages":[{"name":"codec","targets":[{"name":"codec","kind":["staticlib"],"crate_types":["staticlib"]}]}]}'
            $proj = & $script:NewProject "[package]`nname = `"codec`"`nversion = `"0.1.0`"`n"
            $shared = & $script:NewSharedProfile @('codec.lib', 'libcodec.a', 'codec.dll', 'libcodec.rlib')
            & $script:UseMetadata $json

            $null = & $script:CopyBuildOutputToLocal -Profile 'release' -ProjectRoot $proj -SharedTarget $shared -Quiet

            (& $script:Staged $proj) | Should -Be (& $script:Sorted @('codec.lib', 'libcodec.a'))
        }

        It 'matches examples only against example targets' {
            # A bin and an unrelated file under examples\ share a name; only the example target authorizes examples\.
            $json = '{"packages":[{"name":"my-app","targets":[' +
                '{"name":"my-app","kind":["bin"],"crate_types":["bin"]},' +
                '{"name":"demo","kind":["example"],"crate_types":["bin"]}]}]}'
            $proj = & $script:NewProject "[package]`nname = `"my-app`"`nversion = `"0.1.0`"`n"
            $shared = & $script:NewSharedProfile @('my-app.exe')
            Set-Content -Path (Join-Path $shared 'release\examples\my-app.exe') -Value 'foreign file with the bin name'
            Set-Content -Path (Join-Path $shared 'release\examples\demo.exe') -Value 'own example'
            & $script:UseMetadata $json

            $null = & $script:CopyBuildOutputToLocal -Profile 'release' -ProjectRoot $proj -SharedTarget $shared -IncludeExamples -Quiet

            (& $script:Staged $proj) | Should -Be (& $script:Sorted @('examples\demo.exe', 'my-app.exe'))
        }
    }

    Context 'metadata and staging problems never fail the build' {
        It 'reads metadata whose keys differ only in case' {
            # package.metadata is free-form TOML, and ConvertFrom-Json without -AsHashtable rejects such keys.
            $json = '{"packages":[{"name":"my-app","metadata":{"a":1,"A":2},"targets":[' +
                '{"name":"only-in-metadata","kind":["bin"],"crate_types":["bin"]}]}]}'
            $proj = & $script:NewProject "[package]`nname = `"my-app`"`nversion = `"0.1.0`"`n"
            $shared = & $script:NewSharedProfile @('only-in-metadata.exe', 'my-app.exe')
            & $script:UseMetadata $json

            $null = & $script:CopyBuildOutputToLocal -Profile 'release' -ProjectRoot $proj -SharedTarget $shared -Quiet

            # The manifest fallback would have staged my-app.exe instead.
            (& $script:Staged $proj) | Should -Be (& $script:Sorted @('only-in-metadata.exe'))
        }

        It 'skips an invalid CARGO_AUTO_COPY_EXTRA wildcard and still stages the rest' {
            $json = '{"packages":[{"name":"my-app","targets":[{"name":"my-app","kind":["bin"],"crate_types":["bin"]}]}]}'
            $proj = & $script:NewProject "[package]`nname = `"my-app`"`nversion = `"0.1.0`"`n"
            $shared = & $script:NewSharedProfile @('my-app.exe', 'native.dll')
            & $script:UseMetadata $json
            $env:CARGO_AUTO_COPY_EXTRA = '[;native.dll'
            # A caller that turns warnings into errors must not turn a staging warning into a failed build.
            $savedPreference = $global:WarningPreference
            $global:WarningPreference = 'Stop'
            try {
                { $null = & $script:CopyBuildOutputToLocal -Profile 'release' -ProjectRoot $proj -SharedTarget $shared -Quiet } | Should -Not -Throw
            } finally {
                $global:WarningPreference = $savedPreference
                Remove-Item Env:CARGO_AUTO_COPY_EXTRA -ErrorAction SilentlyContinue
            }

            (& $script:Staged $proj) | Should -Be (& $script:Sorted @('my-app.exe', 'native.dll'))
        }

        It 'returns false with a warning instead of throwing when selection fails' {
            $proj = & $script:NewProject "[package]`nname = `"my-app`"`nversion = `"0.1.0`"`n"
            $shared = & $script:NewSharedProfile @('my-app.exe')
            Mock Get-ProjectOutputNames -ModuleName CargoTools -MockWith { throw 'selection exploded' }

            $result = $null
            $savedPreference = $global:WarningPreference
            $global:WarningPreference = 'Stop'
            try {
                { $result = & $script:CopyBuildOutputToLocal -Profile 'release' -ProjectRoot $proj -SharedTarget $shared } | Should -Not -Throw
            } finally { $global:WarningPreference = $savedPreference }
            $result | Should -BeFalse
        }
    }

    Context 'metadata subprocess and profile names' {
        It 'asks cargo for metadata with the requested toolchain and without CargoTools-private switches' {
            $stub = Join-Path $script:TestRoot "rustup-stub-$(Get-Random).ps1"
            $log = Join-Path $script:TestRoot "stub-$(Get-Random).log"
            Set-Content -LiteralPath $stub -Value @'
"ARGS=$($args -join ' ')" | Add-Content -LiteralPath $env:CT_STUB_LOG
"EXTRA=$([Environment]::GetEnvironmentVariable('CARGO_AUTO_COPY_EXTRA'))" | Add-Content -LiteralPath $env:CT_STUB_LOG
'{"packages":[]}'
$global:LASTEXITCODE = 0
'@
            Mock Get-RustupPath -ModuleName CargoTools -MockWith ([scriptblock]::Create("'" + $stub.Replace("'", "''") + "'"))
            $env:CT_STUB_LOG = $log
            $env:CARGO_AUTO_COPY_EXTRA = 'private-switch-value'
            try {
                $json = & (Get-Module CargoTools) { Get-CargoMetadataJson -ManifestPath 'C:\x\Cargo.toml' -Toolchain 'nightly' }
            } finally {
                Remove-Item Env:CARGO_AUTO_COPY_EXTRA, Env:CT_STUB_LOG -ErrorAction SilentlyContinue
            }

            $json | Should -Be '{"packages":[]}'
            $seen = Get-Content -LiteralPath $log
            $seen | Should -Contain 'EXTRA='
            ($seen -join "`n") | Should -Match 'ARGS=run nightly cargo metadata --no-deps --format-version 1 --manifest-path C:\\x\\Cargo.toml'
        }

        It 'maps --profile dev to the debug folder' {
            & $script:GetBuildProfile @('build', '--profile', 'dev') | Should -Be 'debug'
            & $script:GetBuildProfile @('build', '--profile=dev') | Should -Be 'debug'
        }

        It 'stages a staticlib .a file (the documented extension list includes it)' {
            $json = '{"packages":[{"name":"codec","targets":[{"name":"codec","kind":["staticlib"],"crate_types":["staticlib"]}]}]}'
            $proj = & $script:NewProject "[package]`nname = `"codec`"`nversion = `"0.1.0`"`n"
            $shared = & $script:NewSharedProfile @('libcodec.a')
            & $script:UseMetadata $json

            $null = & $script:CopyBuildOutputToLocal -Profile 'release' -ProjectRoot $proj -SharedTarget $shared -Quiet

            Test-Path (Join-Path $proj 'target\release\libcodec.a') | Should -BeTrue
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
