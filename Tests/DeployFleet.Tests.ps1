#Requires -Version 7.0
# Protects tools/Deploy-CargoToolsFleet.ps1 against executing a partially overwritten script body
# after `git pull --ff-only origin main` advances HEAD, and verifies -SkipPull/-WhatIf guards.

BeforeAll {
    $script:RepoRoot = Split-Path -Parent $PSScriptRoot
    $script:DeployScript = Join-Path $script:RepoRoot 'tools/Deploy-CargoToolsFleet.ps1'
    $script:Pwsh = (Get-Command pwsh -CommandType Application | Select-Object -First 1).Source
}

Describe 'Deploy-CargoToolsFleet self-pull reload' {
    It 're-invokes the updated Deploy-CargoToolsFleet.ps1 when git pull advances HEAD' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        [void](New-Item -ItemType Directory -Path $root)
        $bare = Join-Path $root 'remote.git'
        $work = Join-Path $root 'CargoTools'
        $localApp = Join-Path $root 'LocalAppData'
        $userHome = Join-Path $root 'UserHome'
        $marker = Join-Path $root 'reloaded.txt'
        [void](New-Item -ItemType Directory -Path $localApp, $userHome)

        git clone --quiet --bare --no-hardlinks $script:RepoRoot $bare 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'bare clone failed' }
        # Ensure refs/heads/main exists even when CI checks out a detached HEAD.
        git -C $bare update-ref refs/heads/main HEAD
        git -C $bare symbolic-ref HEAD refs/heads/main
        git clone --quiet $bare $work 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'work clone failed' }

        # Push a newer commit from a temporary seed clone that replaces the target deploy script with a sentinel.
        $seed = Join-Path $root 'seed'
        git clone --quiet $bare $seed 2>&1 | Out-Null
        git -C $seed config user.email 'fixture@example.invalid'
        git -C $seed config user.name 'Fixture'
        $sentinel = @"
param([string]`$RepoPath, [switch]`$SkipPull, [switch]`$CleanOneDriveDebris, [switch]`$SkipWrappers, [switch]`$NoFetch)
Set-Content -LiteralPath '$marker' -Value "reloaded|SkipPull=`$SkipPull|SkipWrappers=`$SkipWrappers|NoFetch=`$NoFetch|Clean=`$CleanOneDriveDebris"
exit 0
"@
        Set-Content -LiteralPath (Join-Path $seed 'tools/Deploy-CargoToolsFleet.ps1') -Value $sentinel
        git -C $seed add tools/Deploy-CargoToolsFleet.ps1
        git -C $seed -c commit.gpgsign=false commit --quiet -m 'advance deploy script'
        if ($LASTEXITCODE -ne 0) { throw 'seed commit failed' }
        git -C $seed push --quiet origin HEAD:refs/heads/main
        if ($LASTEXITCODE -ne 0) { throw 'seed push failed' }

        $prevLocal = $env:LOCALAPPDATA
        $prevProfile = $env:USERPROFILE
        $prevHome = $env:HOME
        try {
            $env:LOCALAPPDATA = $localApp
            $env:USERPROFILE = $userHome
            $env:HOME = $userHome
            $out = & $script:Pwsh -NoLogo -NoProfile -File $script:DeployScript -RepoPath $work -SkipWrappers -NoFetch -CleanOneDriveDebris 2>&1 | Out-String
            $LASTEXITCODE | Should -Be 0 -Because $out
            $out | Should -Match '\[RELOAD\]'
            Test-Path -LiteralPath $marker | Should -BeTrue
            (Get-Content -LiteralPath $marker -Raw).Trim() | Should -Be 'reloaded|SkipPull=True|SkipWrappers=True|NoFetch=True|Clean=True'
        } finally {
            $env:LOCALAPPDATA = $prevLocal
            $env:USERPROFILE = $prevProfile
            $env:HOME = $prevHome
        }
    }

    It 'does not pull or re-invoke when -SkipPull is passed' {
        $text = Get-Content -LiteralPath $script:DeployScript -Raw
        $text | Should -Match '\$headBefore\s*='
        $text | Should -Match '\$headAfter\s*='
        $text | Should -Match '\bSkipPull\s+=\s+\$true'
        $localApp = Join-Path $TestDrive 'skip-local'
        $userHome = Join-Path $TestDrive 'skip-home'
        [void](New-Item -ItemType Directory -Path $localApp, $userHome -Force)
        $prevLocal = $env:LOCALAPPDATA
        $prevProfile = $env:USERPROFILE
        $prevHome = $env:HOME
        try {
            $env:LOCALAPPDATA = $localApp
            $env:USERPROFILE = $userHome
            $env:HOME = $userHome
            $out = & $script:Pwsh -NoLogo -NoProfile -File $script:DeployScript -RepoPath $script:RepoRoot -SkipPull -SkipWrappers -NoFetch -WhatIf 2>&1 | Out-String
            $LASTEXITCODE | Should -Be 0 -Because $out
            $out | Should -Not -Match '\[RELOAD\]'
            $out | Should -Not -Match 'git pull'
        } finally {
            $env:LOCALAPPDATA = $prevLocal
            $env:USERPROFILE = $prevProfile
            $env:HOME = $prevHome
        }
    }

    It 'refuses an OneDrive RepoPath before touching git' {
        $od = Join-Path $TestDrive 'OneDrive/CargoTools'
        [void](New-Item -ItemType Directory -Path $od -Force)
        Set-Content -LiteralPath (Join-Path $od 'CargoTools.psd1') -Value '@{}'
        $out = & $script:Pwsh -NoLogo -NoProfile -File $script:DeployScript -RepoPath $od -SkipPull 2>&1 | Out-String
        $LASTEXITCODE | Should -Not -Be 0
        $out | Should -Match 'OneDrive'
    }
}
