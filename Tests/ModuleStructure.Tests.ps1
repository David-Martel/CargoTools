#Requires -Modules Pester
<#
.SYNOPSIS
Structural checks on the module's own source files.
.DESCRIPTION
Why: CargoTools.psm1 dot-sources every Private/*.ps1 and Public/*.ps1 in name order, so a function defined in two
files is silently replaced by the later one. On 2026-12-15 Private/ModuleResolution.ps1 (from PR #39, written before
the disk guard landed) defined its own Test-CargoToolsPathUnder. That replaced the disk guard's version, which resolves
a relative path against PowerShell's location, and DiskSpaceGuard.Tests caught only the symptom.

The same check found Private/Environment-dtm-p1gen7.ps1, a whole-file host copy whose 22 functions Environment.ps1
replaced on every host, so it never ran (#48, removed). Host-specific behaviour belongs in one file behind a host
check, so the scan has no exceptions.
#>

BeforeAll {
    $script:Root = Split-Path -Parent $PSScriptRoot

    function script:Get-DuplicateTopLevelFunction {
        # Names of functions defined at the top level of more than one of $Path, with the files that define them.
        param([string[]]$Path)
        $byName = @{}
        foreach ($file in $Path) {
            $tokens = $null; $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$tokens, [ref]$errors)
            foreach ($fn in $ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] }) {
                $key = $fn.Name.ToLowerInvariant()
                if (-not $byName.ContainsKey($key)) { $byName[$key] = [System.Collections.Generic.List[string]]::new() }
                $byName[$key].Add([System.IO.Path]::GetFileName($file))
            }
        }
        @($byName.GetEnumerator() | Where-Object { $_.Value.Count -gt 1 } | ForEach-Object { "$($_.Key): $($_.Value -join ', ')" } | Sort-Object)
    }
}

Describe 'Module source structure' {
    It 'defines each top-level function in one Private or Public file only' {
        $files = @(Get-ChildItem -Path (Join-Path $script:Root 'Private'), (Join-Path $script:Root 'Public') -Filter *.ps1 -File | ForEach-Object FullName)
        $files.Count | Should -BeGreaterThan 10 -Because 'positive control: the scan must see the module source'
        Get-DuplicateTopLevelFunction -Path $files | Should -BeNullOrEmpty
    }
    It 'reports a function defined in two files (positive control for the check)' {
        $a = Join-Path $TestDrive 'A.ps1'; $b = Join-Path $TestDrive 'B.ps1'
        Set-Content -LiteralPath $a -Value "function Get-Thing { 1 }`nfunction Only-InA { 2 }"
        Set-Content -LiteralPath $b -Value "function get-thing { 3 }`nfunction Outer { function Only-InA { 4 } }"
        # Case-insensitive like PowerShell; a nested function is not a module-level definition.
        Get-DuplicateTopLevelFunction -Path $a, $b | Should -Be @('get-thing: A.ps1, B.ps1')
    }
}
