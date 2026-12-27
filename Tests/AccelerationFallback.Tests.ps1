#Requires -Version 5.1
Describe 'CargoTools acceleration bootstrap' -Tag 'Unit' {
    # Protects: a first command lookup must not initialize unrelated PC-AI modules.
    # Detects: unnecessary bootstrap, missing native or bypass support, and repeated imports.
    # Needs: an isolated module with an import double and a counted working fallback.
    # Breadcrumb: Private/Environment.ps1 Initialize-CargoToolsCommandAcceleration.
    It 'loads a complete accelerator once and falls back for missing or partial modules' {
        $source = Join-Path $PSScriptRoot '../Private/Environment.ps1'
        foreach ($mode in 'complete', 'missing', 'old', 'noNative') {
            $fixture = New-Module -ArgumentList $source, $mode -ScriptBlock {
                param($Source, $Mode)
                . $Source
                $script:Attempts = 0
                $script:Fallbacks = 0
                function Import-Module {
                    param($Name, [switch]$PassThru)
                    if ($Name -ne 'ProfileAccelerator' -or !$PassThru) { throw 'unexpected import' }
                    $script:Attempts++
                    if ($Mode -eq 'missing') { throw 'module unavailable' }
                    $exports = @{ 'Find-CommandCached' = @{ Parameters = @{} } }
                    if ($Mode -ne 'old') { $exports['Find-CommandCached'].Parameters['BypassCache'] = $true }
                    if ($Mode -ne 'noNative') { $exports['Find-CommandNative'] = $true }
                    [pscustomobject]@{ ExportedCommands = $exports }
                }
                function Import-CargoToolsAccelerationStack {
                    $script:Fallbacks++
                    [pscustomobject]@{ CommandLookupAvailable = $true }
                }
                Export-ModuleMember -Function @()
            }
            & $fixture { Initialize-CargoToolsCommandAcceleration } | Should -BeTrue
            & $fixture { Initialize-CargoToolsCommandAcceleration } | Should -BeTrue
            & $fixture { $script:Attempts } | Should -Be 1 -Because $mode
            & $fixture { $script:Fallbacks } | Should -Be ([int]($mode -ne 'complete')) -Because $mode
        }
    }

    # Protects: command discovery on machines with only the canonical PC-AI checkout.
    # Detects: a missing or misspelled fallback and a checkout shadowing an installed module.
    # Needs: isolated module lookup doubles, no installed acceleration modules.
    # Breadcrumb: Private/Environment.ps1 Import-CargoToolsAccelerationStack.
    It 'uses the canonical checkout only when module discovery fails' {
        $source = Join-Path $PSScriptRoot '../Private/Environment.ps1'
        $checkout = 'C:\codedev\PC-AI\Modules\PC-AI.Common\PC-AI.Common.psm1'
        foreach ($available in @('PC-AI.Common', $checkout)) {
            $fixture = New-Module -ArgumentList $source, $available -ScriptBlock {
                param($Source, $Available)
                . $Source
                $script:Imported = @()
                function Import-Module {
                    param($Name)
                    $script:Imported += $Name
                    if ($Name -cne $Available) { throw 'Module unavailable' }
                }
                function Test-Path {
                    param($LiteralPath, $PathType)
                    return $PathType -eq 'Leaf' -and $LiteralPath -ceq $Available
                }
                function Import-PcaiAccelerationStack {
                    param($Modules)
                    if ($script:Imported[-1] -ceq $Available) { return $Modules }
                }
                Export-ModuleMember -Function @()
            }
            & $fixture { Import-CargoToolsAccelerationStack } | Should -BeExactly 'ProfileAccelerator'
            $expected = if ($available -eq $checkout) { "PC-AI.Common|$checkout" } else { 'PC-AI.Common' }
            & $fixture { $script:Imported -join '|' } | Should -BeExactly $expected
        }
    }
}
