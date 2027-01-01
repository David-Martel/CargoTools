#requires -Version 5.1
# Why: a plain build leaves out clippy and the tests where this reader finds a workflow that runs them on every pull request. A
# wrong "yes" takes a check away and nobody notices, so each way in which a named command may not run, or not fail, has a case.

BeforeAll {
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'CargoTools.psd1') -Force
    $script:module = Get-Module CargoTools
    $script:good = @'
name: CI
on:
  push:
    branches: [main]
  pull_request:
    branches: [main]
jobs:
  lint:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
      - name: clippy
        run: cargo clippy --workspace --all-targets -- -D warnings
  test:
    runs-on: [self-hosted, Linux, X64]
    needs: [lint]
    steps:
      - run: |
          cargo fmt --check
          cargo test --workspace --locked
'@ -replace "`r", ''
    function New-Repository([string]$Workflow, [string]$Manifest = "[workspace]`nmembers = [`"a`"]`n", [string]$Folder = '.') {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path "$root/.git", "$root/.github/workflows", (Join-Path $root $Folder)
        [IO.File]::WriteAllText((Join-Path (Join-Path $root $Folder) 'Cargo.toml'), $Manifest)
        if ($Workflow) { [IO.File]::WriteAllText("$root/.github/workflows/ci.yml", $Workflow) }
        [IO.Path]::GetFullPath($root)
    }
    function Find-Gate([string]$Root, [string]$Folder = '.') {
        $workspace = [IO.Path]::GetFullPath((Join-Path $Root $Folder)).TrimEnd('\', '/')
        & $script:module { param($w, $r) Find-RepositoryGate -Workspace $w -Root $r } $workspace $Root
    }
}

# Protects: only a check that runs, and that can fail, on every pull request counts.
# Detects: any change of the good workflow above that takes this away and is still taken for a yes.
# Needs: files under Pester's TestDrive; the question to GitHub is replaced.
# Breadcrumb: Private/RepositoryGates.ps1.
Describe 'Find-RepositoryGate' {
    BeforeEach { Mock Get-ActiveWorkflow -ModuleName CargoTools { @{ Active = @('.github/workflows/ci.yml', '.github/workflows/more.yaml') } } }

    It 'takes a workflow that runs both' {
        $found = Find-Gate (New-Repository $script:good)
        $found.Files | Should -Be '.github/workflows/ci.yml'
        $found.Why | Should -Be '.github/workflows/ci.yml runs clippy and the tests on every pull request'
    }

    It 'also takes it with <Case>' -ForEach @(
        @{ Case = 'the short trigger'; Old = "on:`n  push:`n    branches: [main]`n  pull_request:`n    branches: [main]"; New = 'on: [push, pull_request]' }
        @{ Case = 'a list of triggers'; Old = "on:`n  push:`n    branches: [main]`n  pull_request:`n    branches: [main]"; New = "on:`n- push`n- pull_request" }
        @{ Case = 'a trigger without a list of branches'; Old = "  pull_request:`n    branches: [main]"; New = '  pull_request:' }
        @{ Case = 'branches in lines'; Old = "  pull_request:`n    branches: [main]"; New = "  pull_request:`n    branches:`n      - main" }
        @{ Case = 'the condition that keeps out forks'; Old = "  lint:`n"; New = "  lint:`n    if: `${{ github.event_name != 'pull_request' || github.event.pull_request.head.repo.full_name == github.repository }}`n" }
        @{ Case = 'a toolchain and nextest'; Old = 'cargo test --workspace --locked'; New = 'cargo +1.101.0 nextest run --workspace --profile ci' }
        @{ Case = 'single lints allowed'; Old = '-- -D warnings'; New = '-- -D warnings -A clippy::unwrap_used' }
        @{ Case = 'errors that end the script'; Old = 'cargo fmt --check'; New = 'set -euo pipefail' }
        @{ Case = 'the head checked out by name'; Old = '      - uses: actions/checkout@v7'; New = "      - uses: actions/checkout@v7`n        with:`n          ref: `${{ github.event.pull_request.head.sha || github.sha }}`n          fetch-depth: 0" }
        @{ Case = 'flags in one line, and another value below'; Old = "jobs:`n"; New = "env:`n  RUSTFLAGS: -C debuginfo=0`n  CARGO_TERM_COLOR: always`njobs:`n" }
        @{ Case = 'a step before it that only looks with git'; Old = "      - name: clippy`n"; New = "      - name: look with git first`n        run: git fetch origin main && git diff --stat`n      - name: clippy`n" }
        @{ Case = 'a printed text beside it'; Old = 'cargo fmt --check'; New = 'echo "format, then test"' }
        @{ Case = 'a comment behind the command'; Old = '-- -D warnings'; New = '-- -D warnings # as before a build' }
        @{ Case = 'a command in two lines'; Old = 'cargo test --workspace'; New = "cargo test \`n            --workspace" }
        @{ Case = 'a chain as the last command'; Old = "          cargo fmt --check`n          cargo test"; New = '          test -d tests && cargo test' }
        @{ Case = 'bash named, on any machine'; Old = "      - run: |`n"; New = "      - shell: bash`n        run: |`n          cargo test --workspace`n"; Also = 'cargo test --workspace --locked' }
        @{ Case = 'PowerShell, as the last command'; Old = "      - run: |`n"; New = "      - shell: pwsh`n        run: |`n" }
        @{ Case = 'its own folder named'; Old = 'cargo test --workspace'; New = 'cargo test --manifest-path ./Cargo.toml --workspace' }
    ) {
        $script:good.Contains($Old) | Should -BeTrue
        $text = $script:good.Replace($Old, $New)
        if ($Also) { $text = $text.Replace($Also, 'echo done').Replace('[self-hosted, Linux, X64]', '${{ matrix.os }}') }
        (Find-Gate (New-Repository $text)).Files | Should -Be '.github/workflows/ci.yml'
    }

    It 'does not take it with <Case>' -ForEach @(
        @{ Case = 'no pull requests'; Old = "  pull_request:`n    branches: [main]`n"; New = '' }
        @{ Case = 'pull requests only in a comment'; Old = '  pull_request:'; New = '  # pull_request:' }
        @{ Case = 'another trigger of a similar name'; Old = '  pull_request:'; New = '  pull_request_review:' }
        @{ Case = 'only some paths'; Old = "  pull_request:`n"; New = "  pull_request:`n    paths: [src/**]`n" }
        @{ Case = 'only some types'; Old = "  pull_request:`n"; New = "  pull_request:`n    types: [labeled]`n" }
        @{ Case = 'another branch'; Old = "  pull_request:`n    branches: [main]"; New = "  pull_request:`n    branches: [release]" }
        @{ Case = 'a condition on the job'; Old = "  lint:`n"; New = "  lint:`n    if: github.event_name == 'push'`n" }
        @{ Case = 'a condition on a job that it needs'; Old = "  lint:`n"; New = "  first:`n    if: false`n  lint:`n    needs: first`n" }
        @{ Case = 'a needed job, two steps back, in lines'; Old = "  lint:`n"; New = "  zero:`n    if: false`n  first:`n    needs:`n      - zero`n  lint:`n    needs:`n    - first`n" }
        @{ Case = 'a condition on the step'; Old = "      - name: clippy`n"; New = "      - name: clippy`n        if: runner.os == 'Linux'`n" }
        @{ Case = 'a job that may fail'; Old = "  test:`n"; New = "  test:`n    continue-on-error: true`n" }
        @{ Case = 'a step that may fail'; Old = "      - name: clippy`n"; New = "      - name: clippy`n        continue-on-error: true`n" }
        @{ Case = 'the command in a comment'; Old = 'cargo test --workspace'; New = '# cargo test --workspace' }
        @{ Case = 'the command only in a name'; Old = 'run: cargo clippy --workspace --all-targets -- -D warnings'; New = "run: 'true'`n      - name: cargo clippy --workspace -- -D warnings" }
        @{ Case = 'the command in a printed text'; Old = 'cargo test --workspace --locked'; New = 'echo "example; cargo test --workspace; echo done"' }
        @{ Case = 'the command in a text with an escaped quote'; Old = 'cargo test --workspace --locked'; New = 'echo "a \"; cargo test --workspace; echo \" b"' }
        @{ Case = 'the manifest of another folder, behind two spaces'; Old = 'cargo test --workspace --locked'; New = 'cargo test --workspace --manifest-path  tools/Cargo.toml' }
        @{ Case = 'an option in the next line of a plain value'; Old = '-- -D warnings'; New = "-- -D warnings`n          -A clippy::all" }
        @{ Case = 'a job that checks out main'; Old = '      - uses: actions/checkout@v7'; New = "      - uses: actions/checkout@v7`n        with: { ref: main }" }
        @{ Case = 'a job that checks out the base'; Old = '      - uses: actions/checkout@v7'; New = "      - uses: actions/checkout@v7`n        with:`n          ref: `${{ github.event.pull_request.base.sha || github.sha }}" }
        @{ Case = 'a job that checks out another repository'; Old = '      - uses: actions/checkout@v7'; New = "      - uses: actions/checkout@v7`n        with:`n          repository: some/other" }
        @{ Case = 'a job that checks out another repository beside its own'; Old = '      - uses: actions/checkout@v7'; New = "      - uses: actions/checkout@v7`n      - uses: actions/checkout@v7`n        with:`n          repository: some/other`n          path: other" }
        @{ Case = 'a step before it that goes to main'; Old = "      - name: clippy`n"; New = "      - run: git checkout --detach origin/main`n      - name: clippy`n" }
        @{ Case = 'a step before it that goes to main in a longer script'; Old = "      - name: clippy`n"; New = "      - run: |`n          if true; then`n            git -C . reset --hard origin/main`n          fi`n      - name: clippy`n" }
        @{ Case = 'a job that checks out main, with a space before the colon'; Old = '      - uses: actions/checkout@v7'; New = "      - uses: actions/checkout@v7`n        with:`n          ref : main" }
        @{ Case = 'a job that checks out a branch by the name of the pull request'; Old = '      - uses: actions/checkout@v7'; New = "      - uses: actions/checkout@v7`n        with:`n          ref: `${{ github.head_ref }}" }
        @{ Case = 'a job that checks out the fork without naming the commit'; Old = '      - uses: actions/checkout@v7'; New = "      - uses: actions/checkout@v7`n        with:`n          repository: `${{ github.event.pull_request.head.repo.full_name }}" }
        @{ Case = 'inputs of the checkout that stand elsewhere'; Old = '      - uses: actions/checkout@v7'; New = "      - uses: actions/checkout@v7`n        env: &other { ref: main }`n        with: *other" }
        @{ Case = 'a script that checks out main'; Old = 'cargo fmt --check'; New = 'git checkout origin/main' }
        @{ Case = 'flags that only the run knows'; Old = "jobs:`n"; New = "env:`n  RUSTFLAGS: `${{ vars.CI_RUSTFLAGS }}`njobs:`n" }
        @{ Case = 'flags in a block below their name'; Old = "jobs:`n"; New = "env:`n  RUSTFLAGS: >-`n    --cap-lints allow`njobs:`n" }
        @{ Case = 'flags that go on in the next line'; Old = "jobs:`n"; New = "env:`n  RUSTFLAGS: -C debuginfo=0`n    -A warnings`njobs:`n" }
        @{ Case = 'the command behind an escaped semicolon'; Old = 'cargo test --workspace --locked'; New = 'echo example\; cargo test --workspace' }
        @{ Case = 'a shell that only reads'; Old = 'cargo fmt --check'; New = 'set -n' }
        @{ Case = 'a shell that only reads, by name'; Old = 'cargo fmt --check'; New = 'set -eo noexec' }
        @{ Case = 'a command that nobody here knows'; Old = 'cargo fmt --check'; New = 'shopt -s expand_aliases' }
        @{ Case = 'a branch that is taken out again'; Old = "  pull_request:`n    branches: [main]"; New = "  pull_request:`n    branches: ['**', '!main']" }
        @{ Case = 'the command only printed'; Old = 'cargo test --workspace'; New = 'echo cargo test --workspace' }
        @{ Case = 'a failure that is swallowed'; Old = 'cargo test --workspace --locked'; New = 'cargo test --workspace --locked || true' }
        @{ Case = 'a failure that is swallowed behind a chain'; Old = 'cargo test --workspace --locked'; New = 'cargo test --workspace && echo passed || true' }
        @{ Case = 'a chain in the background'; Old = 'cargo test --workspace --locked'; New = 'cargo test --workspace && echo passed &' }
        @{ Case = 'a pipe'; Old = 'cargo test --workspace --locked'; New = 'cargo test --workspace --locked | tee log' }
        @{ Case = 'an early end of the script'; Old = 'cargo fmt --check'; New = 'exit 0' }
        @{ Case = 'an if in the script'; Old = 'cargo fmt --check'; New = 'if [ -z "$X" ]; then' }
        @{ Case = 'errors that do not end the script'; Old = 'cargo fmt --check'; New = 'set +e' }
        @{ Case = 'a chain that something follows'; Old = "          cargo fmt --check`n          cargo test --workspace --locked"; New = '          test -d tests && cargo test --workspace; echo done' }
        @{ Case = 'the left of a chain that something follows'; Old = 'cargo test --workspace --locked'; New = "cargo test --workspace && echo well`n          echo done" }
        @{ Case = 'a shell of its own'; Old = "      - run: |`n"; New = "      - shell: bash {0}`n        run: |`n" }
        @{ Case = 'a shell of its own for the job'; Old = "  test:`n"; New = "  test:`n    defaults:`n      run:`n        shell: bash {0}`n" }
        @{ Case = 'a shell of its own for the workflow'; Old = "jobs:`n"; New = "defaults:`n  run:`n    shell: bash {0}`njobs:`n" }
        @{ Case = 'PowerShell, with something after it'; Old = "      - run: |`n          cargo fmt --check`n          cargo test --workspace --locked"; New = "      - shell: pwsh`n        run: |`n          cargo test --workspace`n          cargo fmt --check" }
        @{ Case = 'a Windows machine, with something after it'; Old = "    runs-on: [self-hosted, Linux, X64]`n    needs: [lint]`n    steps:`n      - run: |`n          cargo fmt --check`n          cargo test --workspace --locked"; New = "    runs-on: windows-latest`n    steps:`n      - run: |`n          cargo test --workspace`n          cargo fmt --check" }
        @{ Case = 'a machine that only the run knows, with something after it'; Old = "    runs-on: [self-hosted, Linux, X64]`n    needs: [lint]`n    steps:`n      - run: |`n          cargo fmt --check`n          cargo test --workspace --locked"; New = "    runs-on: `${{ matrix.os }}`n    steps:`n      - run: |`n          cargo test --workspace`n          cargo fmt --check" }
        @{ Case = 'the command inside a text'; Old = "          cargo fmt --check`n          cargo test --workspace --locked"; New = "          echo `"`n          cargo test --workspace`n          `"" }
        @{ Case = 'an exit in the middle of a line'; Old = 'cargo fmt --check'; New = 'cargo fmt --check; exit 0' }
        @{ Case = 'a script read into this one'; Old = 'cargo fmt --check'; New = 'source ./env.sh' }
        @{ Case = 'another folder in the script'; Old = 'cargo fmt --check'; New = 'cd tools' }
        @{ Case = 'another folder of the step'; Old = "      - name: clippy`n"; New = "      - name: clippy`n        working-directory: tools`n" }
        @{ Case = 'another folder of the job'; Old = "  lint:`n"; New = "  lint:`n    defaults:`n      run:`n        working-directory: tools`n" }
        @{ Case = 'another folder of the job, in one line'; Old = "  lint:`n"; New = "  lint:`n    defaults: {run: {working-directory: tools}}`n" }
        @{ Case = 'another folder of the job, half in one line'; Old = "  lint:`n"; New = "  lint:`n    defaults:`n      run: {working-directory: tools}`n" }
        @{ Case = 'another folder of the job, its name in quotes'; Old = "  lint:`n"; New = "  lint:`n    defaults:`n      run:`n        'working-directory': tools`n" }
        @{ Case = 'another folder of the workflow, in one line'; Old = "jobs:`n"; New = "defaults: {run: {working-directory: tools}}`njobs:`n" }
        @{ Case = 'a needed job in one line'; Old = "  lint:`n"; New = "  first: {if: false, runs-on: ubuntu-latest, steps: [{run: echo}]}`n  lint:`n    needs: first`n" }
        @{ Case = 'another folder of the workflow'; Old = "jobs:`n"; New = "defaults:`n  run:`n    working-directory: tools`njobs:`n" }
        @{ Case = 'another manifest'; Old = 'cargo test --workspace'; New = 'cargo test --workspace --manifest-path tools/Cargo.toml' }
        @{ Case = 'warnings that pass'; Old = '-- -D warnings'; New = '-- -W warnings' }
        @{ Case = 'warnings that are capped'; Old = '-- -D warnings'; New = '-- -D warnings --cap-lints warn' }
        @{ Case = 'warnings that are allowed again'; Old = '-- -D warnings'; New = '-- -D warnings -A warnings' }
        @{ Case = 'all of clippy allowed'; Old = '-- -D warnings'; New = '-- -D warnings --allow clippy::all' }
        @{ Case = 'one package'; Old = 'cargo test --workspace'; New = 'cargo test -p a' }
        @{ Case = 'a filter'; Old = 'cargo test --workspace'; New = 'cargo test --workspace parser' }
        @{ Case = 'a choice behind the dashes'; Old = 'cargo test --workspace --locked'; New = 'cargo test --workspace -- --ignored' }
        @{ Case = 'tests that are only compiled'; Old = 'cargo test --workspace'; New = 'cargo test --no-run --workspace' }
        @{ Case = 'an option that nobody here knows'; Old = 'cargo test --workspace'; New = 'cargo test --workspace --help' }
        @{ Case = 'a value of the run'; Old = 'cargo test --workspace'; New = 'cargo test --workspace ${{ matrix.args }}' }
        @{ Case = 'a variable as the value of an option'; Old = 'cargo test --workspace'; New = 'cargo test --workspace --features $FEATURES' }
        @{ Case = 'a variable as the toolchain'; Old = 'cargo test --workspace'; New = 'cargo +$TOOLCHAIN test --workspace' }
        @{ Case = 'flags set in front of the command'; Old = 'run: cargo clippy'; New = 'run: RUSTFLAGS=-Awarnings cargo clippy' }
        @{ Case = 'flags of the workflow that cap the warnings'; Old = "jobs:`n"; New = "env:`n  RUSTFLAGS: --cap-lints warn`njobs:`n" }
        @{ Case = 'an environment that may ask for a person'; Old = "  test:`n"; New = "  test:`n    environment: bench`n" }
        @{ Case = 'a condition written in another way'; Old = "  test:`n"; New = "  test:`n    if : false`n" }
        @{ Case = 'a condition behind a merged block'; Old = "  test:`n"; New = "  test:`n    <<: *common`n" }
        @{ Case = 'a tab, which YAML forbids'; Old = "jobs:`n"; New = "jobs:`n`t`n" }
        @{ Case = 'no clippy'; Old = 'cargo clippy --workspace'; New = 'cargo check --workspace' }
    ) {
        $script:good.Contains($Old) | Should -BeTrue
        $found = Find-Gate (New-Repository $script:good.Replace($Old, $New))
        $found.Files.Count | Should -Be 0
        $found.Why | Should -BeLike 'no workflow here is known to run*'
    }

    It 'clippy and the tests may be in two workflows' {
        $root = New-Repository $script:good.Replace('cargo test', 'cargo build')
        [IO.File]::WriteAllText("$root/.github/workflows/more.yaml", $script:good.Replace('cargo clippy', 'cargo doc'))
        (Find-Gate $root).Files | Should -Be '.github/workflows/ci.yml', '.github/workflows/more.yaml'
    }

    It 'a workspace with a package of its own needs --workspace' {
        $manifest = "[package]`nname = `"p`"`n[workspace]`nmembers = [`"a`"]`n"
        $short = $script:good.Replace('cargo test --workspace', 'cargo test')
        (Find-Gate (New-Repository $script:good $manifest)).Files.Count | Should -Be 1
        (Find-Gate (New-Repository $short $manifest)).Files.Count | Should -Be 0
        (Find-Gate (New-Repository $short "[package]`nname = `"p`"`n")).Files.Count | Should -Be 1
    }

    It 'a nextest that leaves tests out by its own file' {
        $root = New-Repository $script:good.Replace('cargo test', 'cargo nextest run')
        (Find-Gate $root).Files.Count | Should -Be 1
        $null = New-Item -ItemType Directory "$root/.config"
        [IO.File]::WriteAllText("$root/.config/nextest.toml", "[profile.default]`ndefault-filter = 'not test(slow)'`n")
        (Find-Gate $root).Files.Count | Should -Be 0
    }

    It 'a workspace in a folder counts by that folder' {
        $there = $script:good.Replace("jobs:`n", "defaults:`n  run:`n    working-directory: rust`njobs:`n")
        (Find-Gate (New-Repository $there -Folder 'rust') 'rust').Files.Count | Should -Be 1
        (Find-Gate (New-Repository $script:good -Folder 'rust') 'rust').Files.Count | Should -Be 0
    }

    It 'no workflows, or a file that cannot be read: in doubt' {
        (Find-Gate (New-Repository '')).Files.Count | Should -Be 0
        $root = New-Repository $script:good
        $held = [IO.File]::Open("$root/.github/workflows/ci.yml", 'Open', 'ReadWrite', 'None')
        try { (Find-Gate $root).Files.Count | Should -Be 0 } finally { $held.Dispose() }
        (Find-Gate $root).Files.Count | Should -Be 1
    }

    It 'a workflow that is switched off, or no answer from GitHub: in doubt' {
        $root = New-Repository $script:good
        Mock Get-ActiveWorkflow -ModuleName CargoTools { @{ Active = @('.github/workflows/other.yml') } }
        $found = Find-Gate $root
        $found.Files.Count | Should -Be 0
        $found.Why | Should -Be 'the workflow with clippy or the tests is not active on GitHub'
        Mock Get-ActiveWorkflow -ModuleName CargoTools { $null }
        $found = Find-Gate $root
        $found.Files.Count | Should -Be 0
        $found.Why | Should -Be 'GitHub did not say whether the workflows are switched on'
    }
}

# Protects: a build waits for GitHub at most once a day, and never long.
# Detects: a question in every build, an old answer that counts for ever, a failed or slow gh that counts as a yes.
# Needs: git and a stand-in for gh; no network. Breadcrumb: Private/RepositoryGates.ps1 (Get-ActiveWorkflow).
Describe 'Get-ActiveWorkflow' {
    BeforeAll {
        $script:savedPath = $env:PATH; $script:savedData = $env:LOCALAPPDATA
        $script:bin = Join-Path $TestDrive 'bin'; $null = New-Item -ItemType Directory -Force $script:bin
        $env:PATH = "$script:bin;$env:PATH"
        $script:repo = Join-Path $TestDrive 'repo'
        & git init -q $script:repo; & git -C $script:repo config remote.origin.url 'git@github.com:someone/thing.git'
        function Set-Gh([string[]]$Lines, [string]$Actions = 'true') {
            # Each request is written down; the first one asks whether the repository has Actions at all.
            [IO.File]::WriteAllLines((Join-Path $script:bin 'gh.cmd'), [string[]](@('@echo off', "echo %* >> `"$script:bin\calls.txt`"",
                        "if `"%~2`"==`"repos/someone/thing/actions/permissions`" (echo $Actions& exit /b 0)") + $Lines))
        }
        function Request-State { & $script:module { param($r) Get-ActiveWorkflow $r } $script:repo }
        function Get-Request { @(Get-Content "$script:bin\calls.txt" -ErrorAction SilentlyContinue) }
    }
    BeforeEach {
        $env:LOCALAPPDATA = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        Remove-Item "$script:bin\calls.txt" -ErrorAction SilentlyContinue
    }
    AfterAll { $env:PATH = $script:savedPath; $env:LOCALAPPDATA = $script:savedData }

    It 'asks once for this repository and keeps the answer for a day' {
        Set-Gh 'echo .github/workflows/ci.yml'
        (Request-State).Active | Should -Be '.github/workflows/ci.yml'
        (Request-State).Active | Should -Be '.github/workflows/ci.yml'
        @(Get-Request).Count | Should -Be 2
        @(Get-Request)[1] | Should -BeLike '*repos/someone/thing/actions/workflows*active*'
        $kept = Get-ChildItem $env:LOCALAPPDATA -Recurse -File; $kept.LastWriteTimeUtc = [datetime]::UtcNow.AddHours(-25)
        Set-Gh 'echo .github/workflows/new.yml'
        (Request-State).Active | Should -Be '.github/workflows/new.yml'
    }

    It 'a gh that fails gives no answer, and nothing is kept' {
        Set-Gh 'echo .github/workflows/ci.yml', 'exit /b 1'
        Request-State | Should -BeNullOrEmpty
        Request-State | Should -BeNullOrEmpty
        @(Get-Request).Count | Should -Be 4
    }

    It 'a repository with Actions switched off has no active workflow' {
        Set-Gh 'echo .github/workflows/ci.yml' -Actions 'false'
        @((Request-State).Active).Count | Should -Be 0
    }

    It 'a gh that hangs gives no answer after five seconds' {
        Set-Gh 'ping -n 16 127.0.0.1', 'echo .github/workflows/ci.yml'
        $clock = [Diagnostics.Stopwatch]::StartNew()
        Request-State | Should -BeNullOrEmpty
        $clock.Elapsed.TotalSeconds | Should -BeLessThan 14
    }

    It 'a repository that is not on GitHub gives no answer' {
        Set-Gh 'echo .github/workflows/ci.yml'
        & git -C $script:repo config remote.origin.url 'https://example.com/someone/thing.git'
        try { Request-State | Should -BeNullOrEmpty } finally { & git -C $script:repo config remote.origin.url 'git@github.com:someone/thing.git' }
        @(Get-Request).Count | Should -Be 0
    }
}

# Protects: whose checks count for a crate.
# Detects: a crate that its workspace leaves out and that gets the workspace's yes; a word in the Cargo.toml that is not heard.
# Needs: files under TestDrive. Breadcrumb: Private/Preflight.ps1 (Get-BuildProject).
Describe 'Get-BuildProject' {
    It '<Case>' -ForEach @(
        @{ Case = 'a member belongs to the workspace'; Top = "[workspace]`nmembers = [`"in`"]`n"; Workspace = '.'; Setting = $null }
        @{ Case = 'a crate that may be left out has no known workspace'; Top = "[workspace]`nmembers = [`"a`"]`nexclude = [`"in`"]`n"; Workspace = ''; Setting = $null }
        @{ Case = 'a crate alone is its own workspace'; Top = ''; Workspace = 'in'; Setting = $null }
        @{ Case = 'the workspace says no'; Top = "[workspace]`n[workspace.metadata.cargotools]`ngates = false`n"; Workspace = '.'; Setting = $false }
    ) {
        $root = [IO.Path]::GetFullPath((Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))))
        $null = New-Item -ItemType Directory -Force "$root/.git", "$root/in"
        if ($Top) { [IO.File]::WriteAllText("$root/Cargo.toml", $Top) }
        [IO.File]::WriteAllText("$root/in/Cargo.toml", "[package]`nname = `"in`"`n")
        Push-Location "$root/in"
        try { $project = & $script:module { Get-BuildProject @('build') } } finally { Pop-Location }
        $project.Root | Should -Be $root
        $project.Setting | Should -Be $Setting
        $expected = switch ($Workspace) { '' { '' } '.' { $root } 'in' { [IO.Path]::Combine($root, 'in') } }
        "$($project.Workspace)" | Should -Be $expected
    }
}
