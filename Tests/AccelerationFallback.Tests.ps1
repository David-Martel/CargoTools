#Requires -Version 5.1
Describe 'CargoTools acceleration bootstrap' -Tag 'Unit' {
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
