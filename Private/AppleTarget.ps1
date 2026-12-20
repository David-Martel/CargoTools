function Test-CargoMacHost {
    # Windows PowerShell 5.1 does not define $IsMacOS.
    return $PSVersionTable.PSEdition -eq 'Core' -and $IsMacOS
}

function Test-CargoAppleSiliconRequest {
    param([string[]]$ArgumentList)
    # Cargo permits repeated --target. Do not inspect arguments for the built program.
    $explicit = $false
    for ($i = 0; $i -lt $ArgumentList.Count; $i++) {
        $arg = $ArgumentList[$i]
        if ($arg -eq '--') { break }
        if ($arg -eq '--target' -and $i + 1 -lt $ArgumentList.Count) {
            $target = $ArgumentList[++$i]
        } elseif ($arg -like '--target=*') {
            $target = $arg.Substring(9)
        } else { continue }
        $explicit = $true
        if ($target -match '^(aarch64|arm64)e?-apple-darwin$') { return $true }
    }
    return -not $explicit -and $env:CARGO_BUILD_TARGET -match '^(aarch64|arm64)e?-apple-darwin$'
}
