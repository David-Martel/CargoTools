function Test-CargoMacHost {
    # Windows PowerShell 5.1 does not define $IsMacOS.
    return $PSVersionTable.PSEdition -eq 'Core' -and $IsMacOS
}

function Test-CargoCommandUsesTarget {
    param([string[]]$ArgumentList)
    # Respect value-taking global options and stop at the subcommand. A project
    # named "build" in "cargo new build" is not a request to compile anything.
    for ($i = 0; $i -lt $ArgumentList.Count; $i++) {
        $arg = $ArgumentList[$i]
        if ($arg -eq '--') { break }
        if ($arg -cin @('-Z', '-C', '--color', '--config', '--target', '--target-dir', '--manifest-path')) {
            $i++
            continue
        }
        if ($arg.StartsWith('-') -or $arg.StartsWith('+')) { continue }
        return (Test-CargoCommandNeedsQueue $arg) -or $arg -in @(
            'c', 'd', 'rustdoc', 'fix', 'nextest', 'zigbuild', 'xbuild', 'llvm-cov', 'package', 'publish'
        )
    }
    return $false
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
