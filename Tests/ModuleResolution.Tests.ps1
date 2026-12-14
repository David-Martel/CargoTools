#Requires -Modules Pester
<#
.SYNOPSIS
Tests for the module-resolution check (Private/ModuleResolution.ps1) that Test-BuildEnvironment runs.
docs/troubleshooting.md, "Module resolution: another CargoTools wins", describes the findings.
.DESCRIPTION
Why these tests exist:
- PowerShell searches [MyDocuments]\PowerShell\Modules before $env:LOCALAPPDATA\PowerShell\Modules, and on these hosts
  Documents is a OneDrive folder that syncs to every host. A CargoTools folder there is inert while it has no manifest and
  silently replaces the maintained copy the moment a sync restores one. Nothing reported that until this check.
- A check that cannot fail is not a check: each finding has a fixture that must raise it, and the clean fixture
  (positive control) must raise nothing, so a check that always returns "ok" or always warns fails here.
- A junction from a non-synced folder to the loaded copy is the same copy (dtm-work and the NUC load CargoTools that way)
  and must not be reported as a second one.
Everything runs against a fake PSModulePath and fake Documents/OneDrive roots under $TestDrive; nothing reads or
changes the real module folders.
#>

BeforeAll {
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'CargoTools.psd1') -Force
    $script:M = Get-Module CargoTools
    $script:Docs = Join-Path $TestDrive 'OneDrive\Documents'
    $script:DocsModules = Join-Path $script:Docs 'PowerShell\Modules'
    $script:LocalModules = Join-Path $TestDrive 'AppData\Local\PowerShell\Modules'
    $script:Other = Join-Path $TestDrive 'Other\Modules'
    foreach ($d in @($script:DocsModules, $script:LocalModules, $script:Other)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }

    function New-CargoToolsFixture {
        param([string]$Root, [string]$Version = '0.9.2', [switch]$NoManifest)
        $dir = Join-Path $Root 'CargoTools'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $dir 'CargoTools.psm1') -Value '# fixture'
        if (-not $NoManifest) { Set-Content -LiteralPath (Join-Path $dir 'CargoTools.psd1') -Value "@{ ModuleVersion = '$Version'; RootModule = 'CargoTools.psm1' }" }
        return $dir
    }
    function Invoke-Resolution {
        param([string]$LoadedBase, [string[]]$Path)
        & $script:M {
            param($lb, $mp, $docs)
            Test-CargoToolsModuleResolution -ModulePath ($mp -join ';') -LoadedBase $lb -SyncedRoot @($docs)
        } $LoadedBase $Path $script:Docs
    }
    function Reset-Fixture {
        foreach ($d in @($script:DocsModules, $script:LocalModules, $script:Other)) {
            Get-ChildItem -LiteralPath $d -Force -ErrorAction SilentlyContinue | ForEach-Object {
                if ($_.LinkType) { $_.Delete() } else { Remove-Item -LiteralPath $_.FullName -Recurse -Force }
            }
        }
    }
}

Describe 'Test-CargoToolsModuleResolution' {
    BeforeEach { Reset-Fixture }

    It 'reports nothing for one copy outside the synced folders (positive control)' {
        $loaded = New-CargoToolsFixture -Root $script:LocalModules
        $r = Invoke-Resolution -LoadedBase $loaded -Path @($script:DocsModules, $script:LocalModules)
        $r.Ok | Should -BeTrue
        $r.Findings | Should -HaveCount 0
        @($r.Candidates) | Should -HaveCount 1
    }

    It 'reports a manifest-less copy under Documents, naming both folders' {
        $loaded = New-CargoToolsFixture -Root $script:LocalModules
        $stale = New-CargoToolsFixture -Root $script:DocsModules -NoManifest
        $r = Invoke-Resolution -LoadedBase $loaded -Path @($script:DocsModules, $script:LocalModules)
        $r.Ok | Should -BeFalse
        $f = @($r.Findings)
        $f | Should -HaveCount 1
        $f[0].Kind | Should -Be 'SyncedCopy'
        $f[0].Message | Should -BeLike "*$stale*"
        $f[0].Message | Should -BeLike "*$loaded*"
        $f[0].Message | Should -BeLike '*no manifest*'
    }

    It 'reports a copy with a manifest that comes earlier on PSModulePath as shadowing' {
        $loaded = New-CargoToolsFixture -Root $script:LocalModules -Version '0.9.2'
        $early = New-CargoToolsFixture -Root $script:Other -Version '0.8.0'
        $r = Invoke-Resolution -LoadedBase $loaded -Path @($script:Other, $script:LocalModules)
        $f = @($r.Findings)
        $f | Should -HaveCount 1
        $f[0].Kind | Should -Be 'Shadowed'
        $f[0].Message | Should -BeLike "*0.8.0*$early*"
        $f[0].Message | Should -BeLike "*$loaded*"
    }

    It 'does not call a manifest copy that comes LATER on PSModulePath a shadow (order matters)' {
        $loaded = New-CargoToolsFixture -Root $script:LocalModules
        New-CargoToolsFixture -Root $script:Other -Version '0.1.0' | Out-Null
        $r = Invoke-Resolution -LoadedBase $loaded -Path @($script:LocalModules, $script:Other)
        $r.Findings | Should -HaveCount 0
    }

    It 'reports a Documents copy that has a manifest and is earlier as shadowing, not only as synced' {
        $loaded = New-CargoToolsFixture -Root $script:LocalModules
        New-CargoToolsFixture -Root $script:DocsModules -Version '0.9.0' | Out-Null
        $r = Invoke-Resolution -LoadedBase $loaded -Path @($script:DocsModules, $script:LocalModules)
        @($r.Findings | ForEach-Object Kind) | Should -Be @('Shadowed')
    }

    It 'reports a loaded copy that itself lives under Documents' {
        $loaded = New-CargoToolsFixture -Root $script:DocsModules
        $r = Invoke-Resolution -LoadedBase $loaded -Path @($script:DocsModules)
        @($r.Findings | ForEach-Object Kind) | Should -Be @('LoadedSynced') -Because 'the loaded copy is not also reported as a second copy of itself'
        (@($r.Findings | Where-Object Kind -eq 'LoadedSynced'))[0].Message | Should -BeLike "*$($env:LOCALAPPDATA)\PowerShell\Modules*"
    }

    It 'treats a junction from a non-synced folder to the loaded copy as the same copy' {
        $real = New-CargoToolsFixture -Root (Join-Path $TestDrive 'checkout')
        $link = Join-Path $script:LocalModules 'CargoTools'
        New-Item -ItemType Junction -Path $link -Target $real | Out-Null
        $r = Invoke-Resolution -LoadedBase $real -Path @($script:LocalModules, (Join-Path $TestDrive 'checkout'))
        $r.Findings | Should -HaveCount 0
        @($r.Candidates) | Should -HaveCount 1 -Because 'two PSModulePath spellings of one folder are one copy'
        $r.Candidates[0].IsLink | Should -BeTrue
    }

    It 'still reports a real second copy next to a junction (control for the case above)' {
        $real = New-CargoToolsFixture -Root (Join-Path $TestDrive 'checkout2')
        New-Item -ItemType Junction -Path (Join-Path $script:LocalModules 'CargoTools') -Target $real | Out-Null
        New-CargoToolsFixture -Root $script:DocsModules -NoManifest | Out-Null
        $r = Invoke-Resolution -LoadedBase $real -Path @($script:DocsModules, $script:LocalModules)
        @($r.Findings | ForEach-Object Kind) | Should -Be @('SyncedCopy')
    }

    It 'sees a junction INTO the synced folder as a copy there (the layout that deleted tracked files)' {
        $loaded = New-CargoToolsFixture -Root $script:LocalModules
        $repo = New-CargoToolsFixture -Root (Join-Path $TestDrive 'repo') -NoManifest
        New-Item -ItemType Junction -Path (Join-Path $script:DocsModules 'CargoTools') -Target $repo | Out-Null
        $r = Invoke-Resolution -LoadedBase $loaded -Path @($script:DocsModules, $script:LocalModules)
        $r.Findings | Should -HaveCount 1
        $r.Findings[0].Kind | Should -Be 'SyncedCopy'
    }

    It 'finds a versioned layout CargoTools\<version>\CargoTools.psd1' {
        $loaded = New-CargoToolsFixture -Root $script:LocalModules
        $verDir = Join-Path $script:Other 'CargoTools\0.5.0'
        New-Item -ItemType Directory -Path $verDir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $verDir 'CargoTools.psd1') -Value "@{ ModuleVersion = '0.5.0' }"
        $r = Invoke-Resolution -LoadedBase $loaded -Path @($script:Other, $script:LocalModules)
        @($r.Findings | ForEach-Object Kind) | Should -Be @('Shadowed')
        $r.Findings[0].Message | Should -BeLike '*0.5.0*'
    }
}

Describe 'Test-BuildEnvironment module resolution line' {
    It 'adds ModuleResolution and lists each finding under Issues' {
        $out = & $script:M {
            Mock Test-CargoToolsModuleResolution {
                [pscustomobject]@{ Ok = $false; LoadedBase = 'L'; Candidates = @(); Findings = @([pscustomobject]@{ Kind = 'SyncedCopy'; Message = 'fixture-finding-text' }) }
            }
            Test-BuildEnvironment 6>&1 | Out-String
        } 2>&1
        $out | Should -BeLike '*ModuleResolution*1 finding(s)*'
        $out | Should -Match ([regex]::Escape('[SyncedCopy] fixture-finding-text'))
    }
    It 'says one CargoTools wins when there is nothing to report (positive control)' {
        $out = & $script:M {
            Mock Test-CargoToolsModuleResolution { [pscustomobject]@{ Ok = $true; LoadedBase = 'L'; Candidates = @(); Findings = @() } }
            Test-BuildEnvironment 6>&1 | Out-String
        } 2>&1
        $out | Should -BeLike '*ModuleResolution*one CargoTools wins*'
        $out | Should -Not -Match ([regex]::Escape('[SyncedCopy]'))
    }
}

Describe 'Documented install location' {
    It 'tells the reader to clone into LOCALAPPDATA, never into Documents' {
        $root = Split-Path -Parent $PSScriptRoot
        foreach ($doc in 'README.md', 'docs/troubleshooting.md') {
            $text = Get-Content -LiteralPath (Join-Path $root $doc) -Raw
            $text | Should -Not -Match 'git clone[^\r\n]*Documents\\PowerShell' -Because "$doc must not tell anyone to install into the synced Documents folder"
            $text | Should -Match 'LOCALAPPDATA\\PowerShell\\Modules'
        }
    }
    It 'searches the non-synced module folder before Documents when a wrapper looks for the manifest' {
        $text = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'wrappers/_WrapperHelpers.psm1') -Raw
        foreach ($m in [regex]::Matches($text, '(?s)\$candidates = @\((.*?)\)\s*\|')) {
            $body = $m.Groups[1].Value
            if ($body -notmatch 'LOCALAPPDATA') { continue }
            $body.IndexOf('LOCALAPPDATA') | Should -BeLessThan $body.IndexOf('Documents\PowerShell')
        }
    }
}
