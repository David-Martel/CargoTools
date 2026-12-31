#Requires -Version 5.1
<#
.SYNOPSIS
TOML config file read/write/merge primitives for CargoTools.
.DESCRIPTION
Provides minimal TOML parsing and generation for cargo config, rustfmt, clippy,
and rust-analyzer configuration files. Supports flat sections (no arrays-of-tables
or inline tables) which covers the cargo config subset.
#>

function Read-TomlSections {
    <#
    .SYNOPSIS
    Parses a TOML file into an ordered hashtable of sections.
    .PARAMETER Path
    Path to the TOML file.
    .DESCRIPTION
    Returns an ordered hashtable where keys are section names (e.g., 'build',
    'registries.crates-io') and values are ordered hashtables of key-value pairs.
    Top-level keys (before any section header) go under the '' (empty string) key.
    Comments are preserved as-is in a '_comments' key per section.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    if (-not (Test-Path $Path)) {
        return [ordered]@{}
    }

    $lines = Get-Content -Path $Path -ErrorAction Stop
    $result = [ordered]@{}
    $currentSection = ''
    $result[$currentSection] = [ordered]@{}

    $inArray = $false
    $arrayKey = ''
    $arrayBuf = ''

    foreach ($line in $lines) {
        $trimmed = $line.Trim()

        # Accumulate multi-line arrays
        if ($inArray) {
            $arrayBuf += " $trimmed"
            if ($trimmed.Contains(']')) {
                $inArray = $false
                if (-not $result.Contains($currentSection)) {
                    $result[$currentSection] = [ordered]@{}
                }
                # Store the raw array literal as-is (Format-TomlValue will pass it through)
                $result[$currentSection][$arrayKey] = $arrayBuf.Trim()
            }
            continue
        }

        # Skip empty lines and comments
        if ([string]::IsNullOrWhiteSpace($trimmed) -or $trimmed.StartsWith('#')) {
            continue
        }

        # Section header: [section] or [section.subsection]
        if ($trimmed -match '^\[([^\]]+)\]\s*$') {
            $currentSection = $Matches[1].Trim()
            if (-not $result.Contains($currentSection)) {
                $result[$currentSection] = [ordered]@{}
            }
            continue
        }

        # Key-value pair: key = value
        $eqIndex = $trimmed.IndexOf('=')
        if ($eqIndex -gt 0) {
            $key = $trimmed.Substring(0, $eqIndex).Trim()
            $rawValue = $trimmed.Substring($eqIndex + 1).Trim()

            # Detect multi-line array start
            if ($rawValue.StartsWith('[') -and -not $rawValue.Contains(']')) {
                $inArray = $true
                $arrayKey = $key
                $arrayBuf = $rawValue
                continue
            }

            # Strip inline comments (only if not inside a quoted string)
            $value = ConvertFrom-TomlValue -RawValue $rawValue -Section $currentSection -Key $key

            if (-not $result.Contains($currentSection)) {
                $result[$currentSection] = [ordered]@{}
            }
            $result[$currentSection][$key] = $value
        }
    }

    # Remove empty root section if no top-level keys
    if ($result.Contains('') -and $result[''].Count -eq 0) {
        $result.Remove('')
    }

    return $result
}

function Get-TomlMangledValueRepair {
    <#
    .SYNOPSIS
    Returns the regex that recognises a value mangled by the old comment bug for this key, or $null.
    .DESCRIPTION
    Before the closing-quote scan in ConvertFrom-TomlValue, `split-debuginfo = "packed"  # note` was read
    as the text `"packed"  # note` and written back as `"\"packed\"  # note"`. Only profile keys whose
    values are a fixed set of words are repaired, and only when the stored text is one of those words in
    quotes followed by a comment. Any other string with that shape is real user data and is kept as is,
    for example `[env] BUILD_LABEL = "\"release\" #42"`. The keys are the ones found mangled on the fleet
    (dtm-p1gen7, 2026-12-12; no other host had any).
    #>
    [CmdletBinding()]
    param(
        [string]$Section,
        [string]$Key
    )

    if (-not $Section -or $Section -notmatch '^profile\.[A-Za-z0-9_-]+$') { return $null }
    $words = switch ($Key) {
        'split-debuginfo' { 'off|packed|unpacked' }
        'lto' { 'thin|fat|off' }
        default { $null }
    }
    if (-not $words) { return $null }
    return "^(?:""($words)""|'($words)')\s*#"
}

function ConvertFrom-TomlValue {
    <#
    .SYNOPSIS
    Converts a raw TOML value string to a PowerShell value.
    .PARAMETER Section
    The section the value was read from. With Key, it enables the repair of a value mangled by the old
    comment bug (see Get-TomlMangledValueRepair). Without them no repair is attempted.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$RawValue,

        [string]$Section,

        [string]$Key
    )

    $v = $RawValue.Trim()

    # Quoted strings: find the closing quote (a basic string honours backslash escapes), then allow only
    # whitespace and an optional `# comment` after it. The old check (`^".*"`) treated
    # `"packed"  # note` as one unquoted token and wrote it back as an escaped string.
    if ($v.StartsWith('"') -or $v.StartsWith("'")) {
        $quote = $v[0]
        $close = -1
        for ($i = 1; $i -lt $v.Length; $i++) {
            if ($quote -eq '"' -and $v[$i] -eq '\') { $i++; continue }
            if ($v[$i] -eq $quote) { $close = $i; break }
        }
        $rest = if ($close -gt 0) { $v.Substring($close + 1).Trim() } else { $null }
        if ($close -gt 0 -and ($rest -eq '' -or $rest.StartsWith('#'))) {
            $inner = $v.Substring(1, $close - 1)
            if ($quote -eq "'") { return $inner }
            $inner = $inner.Replace('\\', '\').Replace('\"', '"')
            # Repair a value the old parser already mangled (`"\"packed\"  # note"`), for the known profile
            # keys only. Everywhere else the text is real data and is returned unchanged.
            $repair = Get-TomlMangledValueRepair -Section $Section -Key $Key
            if ($repair -and $inner -match $repair) {
                return $(if ($Matches[1]) { $Matches[1] } else { $Matches[2] })
            }
            return $inner
        }
    } else {
        $commentIdx = $v.IndexOf('#')
        if ($commentIdx -gt 0) {
            $v = $v.Substring(0, $commentIdx).Trim()
        }
    }

    # Boolean
    if ($v -eq 'true') { return $true }
    if ($v -eq 'false') { return $false }

    # Integer
    if ($v -match '^\d+$') { return [int]$v }

    # Return as-is (unquoted string)
    return $v
}

function ConvertTo-TomlString {
    <#
    .SYNOPSIS
    Serializes an ordered hashtable to a TOML string.
    .PARAMETER Data
    Ordered hashtable where keys are section names and values are ordered hashtables of key-value pairs.
    .PARAMETER Header
    Optional comment header to prepend to the output.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.Specialized.OrderedDictionary]$Data,

        [Parameter()]
        [string]$Header
    )

    $sb = New-Object System.Text.StringBuilder

    if ($Header) {
        foreach ($headerLine in ($Header -split "`n")) {
            [void]$sb.AppendLine("# $($headerLine.TrimEnd())")
        }
        [void]$sb.AppendLine()
    }

    $first = $true
    foreach ($section in $Data.Keys) {
        $entries = $Data[$section]
        if ($null -eq $entries -or $entries.Count -eq 0) { continue }

        # Top-level keys (empty section name)
        if ([string]::IsNullOrEmpty($section)) {
            foreach ($key in $entries.Keys) {
                $formatted = Format-TomlValue $entries[$key]
                [void]$sb.AppendLine("$key = $formatted")
            }
            [void]$sb.AppendLine()
            $first = $false
            continue
        }

        if (-not $first) { [void]$sb.AppendLine() }
        [void]$sb.AppendLine("[$section]")
        foreach ($key in $entries.Keys) {
            $formatted = Format-TomlValue $entries[$key]
            [void]$sb.AppendLine("$key = $formatted")
        }
        $first = $false
    }

    return $sb.ToString().TrimEnd("`r", "`n") + "`n"
}

function Format-TomlValue {
    <#
    .SYNOPSIS
    Formats a PowerShell value as a TOML value string.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        $Value
    )

    if ($Value -is [bool]) {
        if ($Value) { return 'true' } else { return 'false' }
    }

    if ($Value -is [int] -or $Value -is [long]) {
        return $Value.ToString()
    }

    # String - check for raw TOML arrays/inline tables first
    $str = [string]$Value
    if ($str.TrimStart().StartsWith('[') -or $str.TrimStart().StartsWith('{')) {
        return $str
    }

    # Quote with double quotes, escape backslashes in paths
    $escaped = $str.Replace('\', '\\').Replace('"', '\"')
    return "`"$escaped`""
}

function New-CargoEnvInlineTable {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Value,

        [switch]$NoForce
    )

    $forceLiteral = if ($NoForce) { 'false' } else { 'true' }
    return "{ value = $(Format-TomlValue $Value), force = $forceLiteral }"
}

function Get-ManagedCargoEnvDefaults {
    [CmdletBinding()]
    param()

    $cacheRoot = Resolve-CacheRoot
    $sccacheDir = if ($cacheRoot) { Join-Path $cacheRoot 'sccache' } else { Join-Path $HOME '.cache\sccache' }
    $sccacheErrorLog = Join-Path $sccacheDir 'error.log'

    return [ordered]@{
        RUST_BACKTRACE          = '1'
        RUST_MIN_STACK         = '8388608'
        CARGO_INCREMENTAL      = '0'
        SCCACHE_DIR            = $sccacheDir
        SCCACHE_CACHE_SIZE     = '30G'
        SCCACHE_IDLE_TIMEOUT   = '3600'
        SCCACHE_DIRECT         = 'true'
        SCCACHE_ERROR_LOG      = $sccacheErrorLog
        SCCACHE_NO_DAEMON      = '0'
        SCCACHE_STARTUP_TIMEOUT = '30'
        SCCACHE_REQUEST_TIMEOUT = '180'
        SCCACHE_MAX_CONNECTIONS = '8'
        SCCACHE_CACHE_COMPRESSION = 'zstd'
        # A compile whose sccache server is being restarted (remote level applied or dropped) or cannot be
        # reached runs rustc directly instead of failing; see docs/remote-sccache.md.
        SCCACHE_IGNORE_SERVER_IO_ERROR = '1'
        # CargoTools' own switches. sccache puts nearly every CARGO_* variable into its key. The wrapper hides these from
        # cargo, but a direct `cargo` call hands rustc whatever the host has set for good, and then shares nothing with a
        # host that has set something else. rustc reads none of them, so it gets one fixed value; cargo and the wrapper
        # still read the host's own (docs/remote-sccache.md, "One key for a direct cargo call").
        CARGO_LLD_PATH           = ''
        CARGO_PREFLIGHT          = ''
        CARGO_PREFLIGHT_BLOCKING = ''
        CARGO_PREFLIGHT_FORCE    = ''
        CARGO_PREFLIGHT_IDE_GUARD = ''
        CARGO_PREFLIGHT_MODE     = ''
        CARGO_PREFLIGHT_STRICT   = ''
        CARGO_RA_PREFLIGHT       = ''
        CARGO_ROUTE_MACOS        = ''
        CARGO_ROUTE_WASM         = ''
        CARGO_USE_FASTLINK       = ''
        CARGO_USE_LLD            = ''
        CARGO_USE_NATIVE         = ''
        CARGO_WSL_CACHE          = ''
    }
}

function Get-CargoEnvValueText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$RawValue,

        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$DefaultValue
    )

    $text = $RawValue.Trim()

    if ($text.StartsWith('{')) {
        if ($text -match 'value\s*=\s*"(?<raw>(?:\\.|[^"])*)"') {
            $inner = $Matches['raw'].Replace('\"', '"').Replace('\\', '\')
            if ($inner -match '^"(?<value>[^"\\]+)\\?$') {
                return $Matches['value']
            }
            if ($inner -match '^"(?<value>[^"]*)"\s*(#.*)?$') {
                return $Matches['value']
            }
            return $inner
        }

        return $DefaultValue
    }

    if ($text -match '^"(?<value>[^"]*)"\s*(#.*)?$') {
        return $Matches['value']
    }

    return $text
}

function Normalize-CargoConfigEnvTables {
    <#
    .SYNOPSIS
    Converts CargoTools-managed [env] scalar values to Cargo inline table values.
    .DESCRIPTION
    Cargo merges config files by key and type. A home config with
    SCCACHE_REQUEST_TIMEOUT = "180" conflicts with another config that uses
    SCCACHE_REQUEST_TIMEOUT = { value = "180", force = true }. Normalize only
    CargoTools-managed environment keys so user-owned settings are preserved.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.Specialized.OrderedDictionary]$Config
    )

    $normalized = [ordered]@{}
    foreach ($section in $Config.Keys) {
        $normalized[$section] = [ordered]@{}
        foreach ($key in $Config[$section].Keys) {
            $normalized[$section][$key] = $Config[$section][$key]
        }
    }

    $changes = @()
    if (-not $normalized.Contains('env')) {
        return [PSCustomObject]@{
            Config  = $normalized
            Changes = $changes
        }
    }

    $managed = Get-ManagedCargoEnvDefaults
    foreach ($key in $managed.Keys) {
        if (-not $normalized['env'].Contains($key)) { continue }

        $current = $normalized['env'][$key]
        $currentString = [string]$current
        $cleanValue = Get-CargoEnvValueText -RawValue $currentString -DefaultValue ([string]$managed[$key])
        $newValue = New-CargoEnvInlineTable -Value $cleanValue
        if ($currentString.Trim() -ne $newValue.Trim()) {
            $normalized['env'][$key] = $newValue
            $changes += "Normalized $key in [env] to Cargo inline table format"
        }
    }

    return [PSCustomObject]@{
        Config  = $normalized
        Changes = $changes
    }
}

function Normalize-CargoConfigUnsupportedKeys {
    <#
    .SYNOPSIS
    Removes Cargo config keys known to be ignored by Cargo.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.Specialized.OrderedDictionary]$Config
    )

    $normalized = [ordered]@{}
    foreach ($section in $Config.Keys) {
        $normalized[$section] = [ordered]@{}
        foreach ($key in $Config[$section].Keys) {
            $normalized[$section][$key] = $Config[$section][$key]
        }
    }

    $changes = @()
    if ($normalized.Contains('cargo-new') -and $normalized['cargo-new'].Contains('edition')) {
        $normalized['cargo-new'].Remove('edition')
        $changes += 'Removed unsupported cargo-new.edition key'
    }
    if ($normalized.Contains('alias') -and $normalized['alias'].Contains('fix')) {
        $normalized['alias'].Remove('fix')
        $changes += 'Removed alias.fix because it is shadowed by Cargo built-in command'
    }

    return [PSCustomObject]@{
        Config  = $normalized
        Changes = $changes
    }
}

function Update-CargoConfigManagedLinker {
    <#
    .SYNOPSIS
    Replaces a linker that an earlier CargoTools wrote into the cargo config by the name `rust-lld`.
    .DESCRIPTION
    Earlier versions wrote lld-link, its path or the full path of a toolchain's rust-lld.exe, so every host had other
    rustc flags and none could use what another compiled. Any other linker is somebody's choice and stays, link.exe
    included. Without a rust-lld in the active toolchain nothing changes.
    #>
    param([System.Collections.IDictionary]$Config)
    $changes = @()
    $section = $Config['target.x86_64-pc-windows-msvc']
    $linker = if ($section) { [string]$section['linker'] }
    $managed = '^(lld-link(\.exe)?|C:[\\/]Program Files[\\/]LLVM[\\/]bin[\\/]lld-link\.exe|.+[\\/]toolchains[\\/].+[\\/]rust-lld(\.exe)?)$'
    if ($linker -match $managed -and (Resolve-BundledRustLld)) {
        $section['linker'] = 'rust-lld'
        $changes += "linker '$linker' is now 'rust-lld', the same on every host"
    }
    [PSCustomObject]@{ Config = $Config; Changes = $changes }
}

function Get-LegacyDevProfileOverride {
    <#
    .SYNOPSIS
    The dev-profile dependency overrides that older hand-written managed configs carry.
    .DESCRIPTION
    No CargoTools version writes these, but merge-not-overwrite kept them wherever they were. `package."*"`
    outranks `build-override` in cargo's precedence, so proc-macros and build scripts compile at opt-level 2
    (syn/quote/proc-macro2 at 3). sccache cannot cache proc-macro crates, so they recompile on every warm build.
    Measured on dtm-carbon-two (docs/remote-sccache.md, "Legacy dev-profile overrides"): cold builds about 3x
    slower and warm rebuilds about 3x slower. Each entry is matched only when the section holds exactly these
    keys and values, so a deliberate customisation survives.
    #>
    [CmdletBinding()]
    param()

    $legacy = [ordered]@{}
    $legacy['*'] = [ordered]@{ 'opt-level' = 2; 'debug' = $false }
    foreach ($name in 'syn', 'quote', 'proc-macro2') { $legacy[$name] = [ordered]@{ 'opt-level' = 3 } }
    return $legacy
}

function Get-LegacyKeySplittingSection {
    <#
    .SYNOPSIS
    The dev and test profiles of the same hand-written configs.
    .DESCRIPTION
    A profile in $CARGO_HOME/config.toml outranks the one of every project and changes the rustc command line of every
    crate, so the host shares no compiled crate with a host that has none. Measured on 2026-12-31 (docs/remote-sccache.md,
    "What still split the keys"): 0 of 6 crates from the store with these sections, 6 of 6 without.
    #>
    [CmdletBinding()]
    param()

    [ordered]@{
        'profile.dev'  = [ordered]@{
            'opt-level' = 0; 'debug' = 1; 'incremental' = $false; 'lto' = $false; 'codegen-units' = 256
            'overflow-checks' = $true; 'panic' = 'unwind'; 'split-debuginfo' = 'packed'; 'rpath' = $false
        }
        'profile.test' = [ordered]@{ 'opt-level' = 1; 'debug' = 1; 'codegen-units' = 256; 'incremental' = $false }
    }
}

function Test-SameTomlTable {
    # The same keys and values, of the same types and in the same case, and nothing else.
    param([System.Collections.IDictionary]$Have, [System.Collections.IDictionary]$Want)
    if ($Have.Count -ne $Want.Count) { return $false }
    $haveKeys = @($Have.Keys)
    foreach ($k in $Want.Keys) {
        if ($haveKeys -cnotcontains $k -or $Have[$k] -isnot $Want[$k].GetType() -or $Have[$k] -cne $Want[$k]) { return $false }
    }
    return $true
}

function Split-CargoConfigLegacyDevProfile {
    <#
    .SYNOPSIS
    Removes the legacy dev-profile dependency overrides from a parsed cargo config, and the other parts of the same
    hand-written configs that change every rustc command line: the dev and test profiles and /DEBUG:FULL.
    .OUTPUTS
    PSCustomObject with Config (the remaining config), Removed (the removed sections, for a restore file) and
    Changes (messages).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.Specialized.OrderedDictionary]$Config
    )

    $kept = [ordered]@{}
    $removed = [ordered]@{}
    $changes = @()
    $legacy = Get-LegacyDevProfileOverride
    $splitting = Get-LegacyKeySplittingSection
    foreach ($section in $Config.Keys) {
        $match = $null
        # Case-sensitive throughout: Cargo treats a custom profile `Dev` as distinct from `dev`, and TOML keys and
        # package names are case-sensitive, so `[profile.Dev.package."*"]` or `OPT-LEVEL` is user data, not this block.
        if ($section -cmatch '^profile\.dev\.package\.(?:"([^"]+)"|([A-Za-z0-9_-]+))$') {
            $pkg = if ($Matches[1]) { $Matches[1] } else { $Matches[2] }
            if (@($legacy.Keys) -ccontains $pkg) {
                if (Test-SameTomlTable -Have $Config[$section] -Want $legacy[$pkg]) { $match = $pkg }
            }
        }
        if ($match) {
            $removed[$section] = $Config[$section]
            $changes += "Removed legacy [$section] override (dependencies and proc-macros built optimised in dev)"
        } elseif (@($splitting.Keys) -ccontains $section -and (Test-SameTomlTable -Have $Config[$section] -Want $splitting[$section])) {
            $removed[$section] = $Config[$section]
            $changes += "Removed legacy [$section] (it gave every crate a cache key that no other host has)"
        } else {
            $kept[$section] = $Config[$section]
        }
    }

    # rustc asks the MSVC linker for debug information by itself. As a rustflag the word is part of every crate's key.
    $target = 'target.x86_64-pc-windows-msvc'
    if ($kept.Contains($target) -and ([string]$kept[$target]['rustflags'] -replace '\s', '') -ceq '["-C","link-arg=/DEBUG:FULL"]') {
        $removed[$target] = [ordered]@{ rustflags = $kept[$target]['rustflags'] }
        $rest = [ordered]@{}
        foreach ($key in $kept[$target].Keys) { if ($key -cne 'rustflags') { $rest[$key] = $kept[$target][$key] } }
        $kept[$target] = $rest
        $changes += "Removed legacy rustflags /DEBUG:FULL from [$target] (it gave every crate a cache key that no other host has)"
    }

    return [PSCustomObject]@{
        Config  = $kept
        Removed = $removed
        Changes = $changes
    }
}

function Merge-TomlConfig {
    <#
    .SYNOPSIS
    Merges default config into existing config, adding missing keys without overwriting.
    .PARAMETER Existing
    The existing configuration (ordered hashtable of sections).
    .PARAMETER Defaults
    The default configuration to merge in.
    .PARAMETER Force
    When set, overwrites existing values instead of preserving them.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.Specialized.OrderedDictionary]$Existing,

        [Parameter(Mandatory)]
        [System.Collections.Specialized.OrderedDictionary]$Defaults,

        [Parameter()]
        [switch]$Force
    )

    $merged = [ordered]@{}
    $additions = @()

    # Copy all existing sections first
    foreach ($section in $Existing.Keys) {
        $merged[$section] = [ordered]@{}
        foreach ($key in $Existing[$section].Keys) {
            $merged[$section][$key] = $Existing[$section][$key]
        }
    }

    # Merge in defaults
    foreach ($section in $Defaults.Keys) {
        if (-not $merged.Contains($section)) {
            $merged[$section] = [ordered]@{}
            $additions += "Added section [$section]"
        }

        foreach ($key in $Defaults[$section].Keys) {
            if (-not $merged[$section].Contains($key) -or $Force) {
                if (-not $merged[$section].Contains($key)) {
                    $additions += "Added $key to [$section]"
                }
                $merged[$section][$key] = $Defaults[$section][$key]
            }
        }
    }

    return [PSCustomObject]@{
        Config    = $merged
        Additions = $additions
    }
}

function Write-ConfigFile {
    <#
    .SYNOPSIS
    Writes a TOML config file with backup support.
    .PARAMETER Path
    Path to write the config file.
    .PARAMETER Content
    The TOML string content to write.
    .PARAMETER Backup
    Create a .bak backup before overwriting. Defaults to $true.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [string]$Content,

        [Parameter()]
        [switch]$NoBackup
    )

    $dir = Split-Path -Path $Path -Parent
    if ($dir -and -not (Test-Path $dir)) {
        if ($PSCmdlet.ShouldProcess($dir, 'Create directory')) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
    }

    if (Test-Path $Path) {
        try {
            $existingContent = [System.IO.File]::ReadAllText($Path)
            if ($existingContent -eq $Content) {
                Write-Verbose "Config file '$Path' is already up to date."
                return
            }
        } catch {
            Write-Verbose "Could not compare existing config file '$Path': $($_.Exception.Message)"
        }
    }

    if ((Test-Path $Path) -and -not $NoBackup) {
        $bakPath = "$Path.bak"
        if ($PSCmdlet.ShouldProcess($bakPath, 'Create backup')) {
            try {
                Copy-Item -LiteralPath $Path -Destination $bakPath -Force -ErrorAction Stop
            } catch {
                $timestamp = [DateTime]::UtcNow.ToString('yyyyMMddHHmmss')
                $fallbackBakPath = "$Path.cargotools.bak.$timestamp"
                Copy-Item -LiteralPath $Path -Destination $fallbackBakPath -Force -ErrorAction Stop
                Write-Verbose "Primary backup path '$bakPath' was unavailable; wrote '$fallbackBakPath'."
            }
        }
    }

    if ($PSCmdlet.ShouldProcess($Path, 'Write config file')) {
        $leaf = Split-Path -Path $Path -Leaf
        # Resolve to absolute so the temp file is always on the same volume as $Path,
        # preventing Move-Item from failing with a cross-volume error when $Path has no
        # directory component (Split-Path returns "" → falsy → wrong fallback).
        $absPath  = [System.IO.Path]::GetFullPath($Path)
        $writeDir = [System.IO.Path]::GetDirectoryName($absPath)
        if (-not $writeDir) { $writeDir = (Get-Location).Path }
        $tmpPath = Join-Path $writeDir ".$leaf.cargotools.tmp"
        $encoding = [System.Text.UTF8Encoding]::new($false)
        # A .NET method failure is only statement-terminating, so without this the Move-Item below would still run
        # and promote a stale or truncated temp file. Rethrowing from catch stops the caller too.
        try {
            [System.IO.File]::WriteAllText($tmpPath, $Content, $encoding)
        } catch {
            throw "Write-ConfigFile: could not write '$tmpPath' for '$Path': $($_.Exception.Message)"
        }
        $moved = $false
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            try {
                Move-Item -LiteralPath $tmpPath -Destination $Path -Force -ErrorAction Stop
                $moved = $true
                break
            } catch {
                if ($attempt -ge 3) {
                    throw
                }
                Start-Sleep -Milliseconds (50 * $attempt)
            }
        }
        if (-not $moved -and (Test-Path $tmpPath)) {
            Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Get-DefaultCargoConfig {
    <#
    .SYNOPSIS
    Returns optimal ~/.cargo/config.toml defaults.
    #>
    [CmdletBinding()]
    param()

    # Use machine-aware build jobs
    $mc = Get-MachineConfig
    $buildJobs = if ($mc['BuildJobs']) { [int]$mc['BuildJobs'] } else { 4 }

    # Resolve linker: rust-lld of the toolchain by name, the same word on every host > LLVM lld-link > MSVC link.exe
    $linker = 'link.exe'
    if (Resolve-BundledRustLld) {
        $linker = 'rust-lld'
    } elseif ($mc['LldLinkExe'] -and (Test-Path $mc['LldLinkExe'])) {
        $linker = $mc['LldLinkExe']
    } elseif (Resolve-LldLinker) {
        $linker = 'lld-link'
    }

    # Only set rustc-wrapper to sccache if it's actually installed
    $sccacheCmd = Resolve-Sccache
    $buildSection = [ordered]@{ jobs = $buildJobs }
    if ($sccacheCmd) { $buildSection['rustc-wrapper'] = 'sccache' }

    $envSection = [ordered]@{}
    $managedEnv = Get-ManagedCargoEnvDefaults
    foreach ($envKey in $managedEnv.Keys) {
        $envSection[$envKey] = New-CargoEnvInlineTable -Value ([string]$managedEnv[$envKey])
    }

    $config = [ordered]@{
        'registries.crates-io' = [ordered]@{
            protocol = 'sparse'
        }
        'build' = $buildSection
        'alias' = [ordered]@{
            nt = 'nextest run'
            ntall = 'nextest run --all-targets --all-features'
            cov = 'llvm-cov nextest'
        }
        'target.x86_64-pc-windows-msvc' = [ordered]@{
            linker = $linker
        }
        'env' = $envSection
        'term' = [ordered]@{
            color = 'auto'
        }
    }

    return $config
}

function Get-DefaultRustfmtConfig {
    <#
    .SYNOPSIS
    Returns optimal rustfmt.toml defaults.
    #>
    [CmdletBinding()]
    param()

    return [ordered]@{
        '' = [ordered]@{
            edition = '2021'
            max_width = 100
            tab_spaces = 4
            hard_tabs = $false
            newline_style = 'Auto'
            reorder_imports = $true
            reorder_modules = $true
            merge_derives = $true
            use_field_init_shorthand = $true
            use_try_shorthand = $true
        }
    }
}

function Get-StableRustfmtConfigKeys {
    <#
    .SYNOPSIS
    Returns the CargoTools-managed stable rustfmt key set.
    .DESCRIPTION
    These keys are treated as the supported global baseline for the home-level
    rustfmt.toml. Local project rustfmt.toml files remain free to define their
    own overrides.
    #>
    [CmdletBinding()]
    param()

    return @(
        'edition',
        'max_width',
        'tab_spaces',
        'hard_tabs',
        'newline_style',
        'reorder_imports',
        'reorder_modules',
        'merge_derives',
        'use_field_init_shorthand',
        'use_try_shorthand'
    )
}

function Normalize-RustfmtConfig {
    <#
    .SYNOPSIS
    Prunes unsupported keys from a rustfmt config object.
    .DESCRIPTION
    Used for the global home-level rustfmt.toml so stable rustfmt defaults can
    be enforced without noisy warnings from nightly-only options. Project-local
    rustfmt.toml files can still opt into their own settings independently.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [hashtable]$Config,

        [string[]]$AllowedKeys = (Get-StableRustfmtConfigKeys)
    )

    $allowed = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($key in @($AllowedKeys)) {
        if (-not [string]::IsNullOrWhiteSpace($key)) {
            $null = $allowed.Add([string]$key)
        }
    }

    $root = [ordered]@{}
    if ($Config.Contains('')) {
        foreach ($entry in $Config[''].GetEnumerator()) {
            if ($allowed.Contains([string]$entry.Key)) {
                $root[[string]$entry.Key] = $entry.Value
            }
        }
    }

    $removed = [System.Collections.Generic.List[string]]::new()
    if ($Config.Contains('')) {
        foreach ($entry in $Config[''].GetEnumerator()) {
            if (-not $allowed.Contains([string]$entry.Key)) {
                $removed.Add([string]$entry.Key)
            }
        }
    }

    return [pscustomobject]@{
        Config = [ordered]@{ '' = $root }
        RemovedKeys = $removed.ToArray()
    }
}

function Get-DefaultClippyConfig {
    <#
    .SYNOPSIS
    Returns optimal .clippy.toml defaults.
    #>
    [CmdletBinding()]
    param()

    return [ordered]@{
        '' = [ordered]@{
            # Clippy inherits this file under HOME. Leave the minimum Rust version to each package.
            'too-many-arguments-threshold' = 8
            'type-complexity-threshold' = 500
        }
    }
}

function Get-DefaultRustAnalyzerConfig {
    <#
    .SYNOPSIS
    Returns optimal rust-analyzer.toml defaults.
    #>
    [CmdletBinding()]
    param()

    return [ordered]@{
        'check' = [ordered]@{
            command = 'clippy'
        }
        'procMacro' = [ordered]@{
            enable = $true
        }
        'cachePriming' = [ordered]@{
            numThreads = 1
        }
        'diagnostics' = [ordered]@{
            disabled = '[]'
        }
    }
}
