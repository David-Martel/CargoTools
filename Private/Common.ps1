# C# accelerators for shell-escaping, argument manipulation, and concurrency.
#
# Why this is not a bare Add-Type: compiling this source with Roslyn (or csc.exe on Windows PowerShell)
# took about 0.6 to 0.9 s of CPU on EVERY module import, and the cargo wrappers import the module in a
# fresh process per command, so every cargo call paid it. The compiled assembly is now cached on disk,
# keyed by a hash of this source and the PowerShell edition, and later imports load the bytes (about
# 0.1 s). Loading from bytes leaves no file lock, so a rebuilt cache never blocks another session.
# Every failure falls back to the old inline Add-Type, so behavior never depends on the cache.
# Test: Tests/NativeHelperCache.Tests.ps1. Measurements: docs/native-helper-cache.md.
$script:CargoToolsNativeSource = @'
using System;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

namespace CargoTools
{
    public static class ShellEscape
    {
        private static readonly Regex UnsafePattern = new Regex(@"[^A-Za-z0-9_./:=@,+\-]", RegexOptions.Compiled);

        public static string QuoteArg(string value)
        {
            if (value == null) return "''";
            if (value.Length == 0) return "''";
            if (!UnsafePattern.IsMatch(value)) return value;
            return "'" + value.Replace("'", "'\"'\"'") + "'";
        }

        public static string JoinArgs(string[] values)
        {
            if (values == null || values.Length == 0) return "";
            var sb = new StringBuilder();
            for (int i = 0; i < values.Length; i++)
            {
                if (i > 0) sb.Append(' ');
                sb.Append(QuoteArg(values[i]));
            }
            return sb.ToString();
        }
    }

    /// <summary>
    /// Named mutex helper for cross-process synchronization.
    /// Used to prevent sccache startup races when multiple agents call cargo concurrently.
    /// </summary>
    public static class ProcessMutex
    {
        /// <summary>
        /// Acquires a named system mutex. Returns a disposable handle or null on timeout.
        /// Caller MUST dispose the result to release the mutex.
        /// </summary>
        public static MutexHandle TryAcquire(string name, int timeoutMs)
        {
            bool createdNew;
            Mutex mutex = null;
            try
            {
                mutex = new Mutex(false, @"Global\" + name, out createdNew);
                if (mutex.WaitOne(timeoutMs))
                {
                    return new MutexHandle(mutex);
                }
                mutex.Dispose();
                return null;
            }
            catch (AbandonedMutexException)
            {
                // Previous holder crashed - we now own the mutex
                if (mutex != null) return new MutexHandle(mutex);
                return null;
            }
            catch
            {
                if (mutex != null) mutex.Dispose();
                return null;
            }
        }
    }

    public class MutexHandle : IDisposable
    {
        private Mutex _mutex;
        private bool _disposed;

        public MutexHandle(Mutex mutex) { _mutex = mutex; }

        public void Dispose()
        {
            if (!_disposed && _mutex != null)
            {
                try { _mutex.ReleaseMutex(); } catch { }
                _mutex.Dispose();
                _disposed = true;
            }
        }
    }

    /// <summary>
    /// Robust file copy with retry logic for concurrent access scenarios.
    /// Handles file-in-use errors from parallel builds sharing CARGO_TARGET_DIR.
    /// </summary>
    public static class FileCopy
    {
        public static CopyResult CopyWithRetry(string source, string dest, int maxRetries, int retryDelayMs)
        {
            var result = new CopyResult { Source = source, Destination = dest };
            for (int attempt = 0; attempt <= maxRetries; attempt++)
            {
                try
                {
                    File.Copy(source, dest, true);
                    result.Success = true;
                    result.Attempts = attempt + 1;
                    return result;
                }
                catch (IOException ex)
                {
                    result.LastError = ex.Message;
                    if (attempt < maxRetries)
                    {
                        // Exponential backoff: 100ms, 200ms, 400ms, ...
                        Thread.Sleep(retryDelayMs * (1 << attempt));
                    }
                }
                catch (UnauthorizedAccessException ex)
                {
                    result.LastError = ex.Message;
                    if (attempt < maxRetries)
                    {
                        Thread.Sleep(retryDelayMs * (1 << attempt));
                    }
                }
            }
            result.Attempts = maxRetries + 1;
            return result;
        }
    }

    public class CopyResult
    {
        public string Source { get; set; }
        public string Destination { get; set; }
        public bool Success { get; set; }
        public int Attempts { get; set; }
        public string LastError { get; set; }
    }
}
'@


# The target-drive guard's free-space and volume probes live in their own assembly, not in the helpers above: a
# long-lived session (an editor host, a service) may already hold an older CargoTools.ShellEscape from before these
# existed, and a type name that is loaded cannot be redefined. Each source is cached and loaded on its own, keyed by
# its own hash, so a missing DiskSpace type is detected and repaired without touching the other helpers.
$script:CargoToolsDiskSpaceSource = @'
using System;
using System.Collections.Generic;
using System.Net;
using System.Net.NetworkInformation;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace CargoTools
{
    /// <summary>
    /// Free space and volume identity of an existing path, for the target-drive guard.
    /// GetDiskFreeSpaceEx and CreateFile follow junctions and volume mount points, which DriveInfo does not.
    /// Overloads with out win32Error capture Marshal.GetLastWin32Error() inside C# immediately after the
    /// failing Win32 call so CLR/PowerShell interop never clobbers the error code before it is read.
    /// </summary>
    public static class DiskSpace
    {
        private const uint FileShareReadWriteDelete = 0x00000001 | 0x00000002 | 0x00000004;
        private const uint OpenExisting = 3;
        private const uint FileFlagBackupSemantics = 0x02000000;

        [StructLayout(LayoutKind.Sequential)]
        private struct BY_HANDLE_FILE_INFORMATION
        {
            public uint FileAttributes;
            public System.Runtime.InteropServices.ComTypes.FILETIME CreationTime;
            public System.Runtime.InteropServices.ComTypes.FILETIME LastAccessTime;
            public System.Runtime.InteropServices.ComTypes.FILETIME LastWriteTime;
            public uint VolumeSerialNumber;
            public uint FileSizeHigh;
            public uint FileSizeLow;
            public uint NumberOfLinks;
            public uint FileIndexHigh;
            public uint FileIndexLow;
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool GetDiskFreeSpaceEx(string directory, out ulong freeToCaller, out ulong total, out ulong totalFree);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool GetVolumePathName(string path, StringBuilder volumePathName, int bufferLength);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool GetVolumeNameForVolumeMountPoint(string mountPoint, StringBuilder volumeName, int bufferLength);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern SafeFileHandle CreateFile(
            string lpFileName,
            uint dwDesiredAccess,
            uint dwShareMode,
            IntPtr lpSecurityAttributes,
            uint dwCreationDisposition,
            uint dwFlagsAndAttributes,
            IntPtr hTemplateFile);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetFileInformationByHandle(
            SafeFileHandle hFile,
            out BY_HANDLE_FILE_INFORMATION lpFileInformation);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern uint GetFinalPathNameByHandle(
            SafeFileHandle hFile,
            StringBuilder lpszFilePath,
            uint cchFilePath,
            uint dwFlags);

        private static readonly Lazy<HashSet<IPAddress>> LocalAddresses = new Lazy<HashSet<IPAddress>>(ReadLocalAddresses);

        private static HashSet<IPAddress> ReadLocalAddresses()
        {
            var set = new HashSet<IPAddress>();
            try
            {
                foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
                {
                    foreach (var unicast in nic.GetIPProperties().UnicastAddresses)
                    {
                        if (unicast.Address != null) set.Add(unicast.Address);
                    }
                }
            }
            catch { }
            return set;
        }

        /// <summary>True when a UNC server component refers to this machine.</summary>
        public static bool IsLocalHost(string host)
        {
            if (string.IsNullOrWhiteSpace(host)) return false;
            var trimmed = host.Trim();
            if (trimmed == "." ||
                string.Equals(trimmed, "localhost", StringComparison.OrdinalIgnoreCase) ||
                string.Equals(trimmed, Environment.MachineName, StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }
            try
            {
                var dnsHost = Dns.GetHostName();
                if (!string.IsNullOrEmpty(dnsHost) &&
                    (string.Equals(trimmed, dnsHost, StringComparison.OrdinalIgnoreCase) ||
                     trimmed.StartsWith(dnsHost + ".", StringComparison.OrdinalIgnoreCase)))
                {
                    return true;
                }
            }
            catch { }
            if (trimmed.StartsWith(Environment.MachineName + ".", StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }
            IPAddress ip;
            if (IPAddress.TryParse(trimmed, out ip))
            {
                if (IPAddress.IsLoopback(ip)) return true;
                if (ip.IsIPv4MappedToIPv6 && IPAddress.IsLoopback(ip.MapToIPv4())) return true;
                if (LocalAddresses.Value.Contains(ip)) return true;
            }
            return false;
        }

        /// <summary>Normalizes the host authority of a DOS or UNC path: "local" for local/loopback/self UNC paths, else uppercase server name.</summary>
        public static string HostAuthority(string path)
        {
            if (string.IsNullOrWhiteSpace(path)) return "local";
            var p = path.Replace('/', '\\');
            string rest = null;
            if (p.StartsWith(@"\\?\UNC\", StringComparison.OrdinalIgnoreCase))
            {
                rest = p.Substring(8);
            }
            else if (p.StartsWith(@"\\", StringComparison.Ordinal) &&
                     !p.StartsWith(@"\\?\", StringComparison.Ordinal) &&
                     !p.StartsWith(@"\\.\", StringComparison.Ordinal))
            {
                rest = p.Substring(2);
            }
            if (rest == null) return "local";
            int slash = rest.IndexOf('\\');
            string host = slash >= 0 ? rest.Substring(0, slash) : rest;
            return IsLocalHost(host) ? "local" : host.ToUpperInvariant();
        }

        /// <summary>Bytes available to the calling user on the volume that holds an existing directory, or -1.</summary>
        public static long FreeBytes(string existingDirectory)
        {
            int err;
            return FreeBytes(existingDirectory, out err);
        }

        /// <summary>Bytes available to the calling user on the volume that holds an existing directory, or -1 with exact Win32 error.</summary>
        public static long FreeBytes(string existingDirectory, out int win32Error)
        {
            ulong free, total, totalFree;
            if (!GetDiskFreeSpaceEx(existingDirectory, out free, out total, out totalFree))
            {
                win32Error = Marshal.GetLastWin32Error();
                return -1;
            }
            win32Error = 0;
            return free > long.MaxValue ? long.MaxValue : (long)free;
        }

        /// <summary>
        /// Identity of the volume that holds an existing path. Uses handle-based volume serial number scoped by
        /// host authority so local paths, junctions, and UNC paths to the same local volume (\\localhost\T$\...,
        /// \\127.0.0.1\T$\..., \\MACHINE\T$\...) report the exact same identity, falling back to volume GUID or mount point.
        /// </summary>
        public static string VolumeId(string existingPath)
        {
            int err;
            return VolumeId(existingPath, out err);
        }

        /// <summary>Identity of the volume that holds an existing path, or null with exact Win32 error.</summary>
        public static string VolumeId(string existingPath, out int win32Error)
        {
            if (string.IsNullOrWhiteSpace(existingPath))
            {
                win32Error = 87; // ERROR_INVALID_PARAMETER
                return null;
            }

            int handleError = 0;
            using (var handle = CreateFile(existingPath, 0, FileShareReadWriteDelete, IntPtr.Zero, OpenExisting, FileFlagBackupSemantics, IntPtr.Zero))
            {
                if (!handle.IsInvalid)
                {
                    BY_HANDLE_FILE_INFORMATION info;
                    if (GetFileInformationByHandle(handle, out info) && info.VolumeSerialNumber != 0)
                    {
                        var finalPath = new StringBuilder(1024);
                        uint len = GetFinalPathNameByHandle(handle, finalPath, (uint)finalPath.Capacity, 0);
                        string authorityPath = (len > 0 && len < finalPath.Capacity) ? finalPath.ToString() : existingPath;
                        win32Error = 0;
                        return HostAuthority(authorityPath) + ":" + info.VolumeSerialNumber.ToString("X8");
                    }
                    handleError = Marshal.GetLastWin32Error();
                }
                else
                {
                    handleError = Marshal.GetLastWin32Error();
                }
            }

            var mount = new StringBuilder(1024);
            if (!GetVolumePathName(existingPath, mount, mount.Capacity))
            {
                int mountError = Marshal.GetLastWin32Error();
                win32Error = mountError != 0 ? mountError : handleError;
                return null;
            }

            win32Error = 0;
            var guid = new StringBuilder(1024);
            if (GetVolumeNameForVolumeMountPoint(mount.ToString(), guid, guid.Capacity)) return guid.ToString();
            return mount.ToString();
        }
    }
}
'@

function Import-CargoToolsNativeHelpers {
    <#
    .SYNOPSIS
    Defines the CargoTools C# helper types, from a disk cache when possible.
    .DESCRIPTION
    Returns how the types became available, for tests and diagnostics:
    'present' (already loaded in this session), 'cache' (loaded from a cached assembly),
    'compiled-cache' (compiled once, cached, then loaded), 'inline' (cache unavailable; compiled in
    memory as before) or 'unavailable' (no compiler; callers use their PowerShell fallbacks).
    The cache directory is $env:CARGOTOOLS_NATIVE_CACHE, else $env:LOCALAPPDATA\CargoTools\native.
    Core and Desktop editions get separate files because a Core-built assembly does not load in
    Windows PowerShell 5.1.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [string]$Source = $script:CargoToolsNativeSource,
        # A type the source defines; the source is loaded only when this one is missing.
        [string]$TypeName = 'CargoTools.ShellEscape'
    )

    $typeName = $TypeName
    if (([System.Management.Automation.PSTypeName]$typeName).Type) { return 'present' }

    $cacheDir = if ($env:CARGOTOOLS_NATIVE_CACHE) { $env:CARGOTOOLS_NATIVE_CACHE }
                elseif ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'CargoTools\native' }
                else { $null }
    if ($cacheDir) {
        try {
            $sha = [System.Security.Cryptography.SHA256]::Create()
            try { $hash = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Source))).Replace('-', '').Substring(0, 16) }
            finally { $sha.Dispose() }
            $edition = if ($PSVersionTable.PSEdition -eq 'Core') { 'core' } else { 'desktop' }
            $dll = Join-Path $cacheDir "CargoTools.Native-$hash-$edition.dll"
            $how = 'cache'
            if (-not (Test-Path -LiteralPath $dll -PathType Leaf)) {
                [void](New-Item -ItemType Directory -Path $cacheDir -Force -ErrorAction Stop)
                # Unique temp name: concurrent first imports must not write the same file.
                $tmp = "$dll.$PID.$([guid]::NewGuid().ToString('N')).tmp"
                try {
                    Add-Type -TypeDefinition $Source -Language CSharp -OutputAssembly $tmp -OutputType Library -ErrorAction Stop
                    Move-Item -LiteralPath $tmp -Destination $dll -Force -ErrorAction Stop
                } finally {
                    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
                }
                $how = 'compiled-cache'
            }
            # Add-Type -OutputAssembly may already have loaded the types into this session (Windows PowerShell does).
            if (-not ([System.Management.Automation.PSTypeName]$typeName).Type) {
                [void][System.Reflection.Assembly]::Load([System.IO.File]::ReadAllBytes($dll))
            }
            if (([System.Management.Automation.PSTypeName]$typeName).Type) { return $how }
        } catch {
            # Fall through to the in-memory compile below.
        }
    }
    try {
        Add-Type -TypeDefinition $Source -Language CSharp -ErrorAction Stop
        return 'inline'
    } catch {
        # Silently continue - PowerShell fallback will be used
        return 'unavailable'
    }
}

$script:CargoToolsNativeLoad = Import-CargoToolsNativeHelpers
# Loaded separately and checked by type name, so a session that already holds an older ShellEscape still gets DiskSpace.
$script:CargoToolsDiskSpaceLoad = Import-CargoToolsNativeHelpers -Source $script:CargoToolsDiskSpaceSource -TypeName 'CargoTools.DiskSpace'
function Test-Truthy {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $false }
    $v = $Value.Trim().ToLowerInvariant()
    return ($v -ne '0' -and $v -ne 'false' -and $v -ne 'no' -and $v -ne 'off')
}

function Normalize-ArgsList {
    param($ArgsList)
    if ($null -eq $ArgsList) { Write-Output @() -NoEnumerate; return }
    if ($ArgsList -is [System.Array]) { Write-Output $ArgsList -NoEnumerate; return }
    Write-Output @($ArgsList) -NoEnumerate
}

function Get-EnvValue {
    param([string]$Name)
    try {
        $item = Get-Item -Path "Env:$Name" -ErrorAction SilentlyContinue
        if ($item) { return $item.Value }
    } catch {}
    return $null
}

function Add-RustFlags {
    <#
    .SYNOPSIS
    Appends flags to RUSTFLAGS, skipping any that are already there.
    .DESCRIPTION
    RUSTFLAGS is part of every sccache key, so it must be the same string on every call of the same
    build. The wrapper runs Initialize-CargoEnv and the linker/CPU helpers on each invocation in a
    long-lived session; appending unconditionally made RUSTFLAGS grow ("-C target-cpu=native -C
    target-cpu=native ...") and each length was a different cache key. Each argument is one flag
    (possibly several words, e.g. '-C lto=thin') and is added only if that exact word sequence is not
    already present. Several flags may be passed in one call.
    #>
    param([Parameter(ValueFromRemainingArguments = $true)][string[]]$NewFlags)

    foreach ($flag in @($NewFlags)) {
        if ([string]::IsNullOrWhiteSpace($flag)) { continue }
        $flag = ($flag.Trim() -replace '\s+', ' ')
        $current = if ($env:RUSTFLAGS) { ($env:RUSTFLAGS.Trim() -replace '\s+', ' ') } else { '' }
        $setting = Get-CodegenSetting $flag
        if ($setting) {
            # rustc takes the LAST value of a codegen option, so an earlier matching occurrence proves
            # nothing: `-C debuginfo=1 -C debuginfo=0` still needs `-C debuginfo=1` appended.
            $last = Get-LastCodegenValue -RustFlags $current -Key $setting.Key
            if ($null -ne $last -and $last -eq $setting.Value) { continue }
        } elseif ((" $current ").Contains(" $flag ")) {
            continue
        }
        $env:RUSTFLAGS = if ($current) { "$current $flag" } else { $flag }
    }
}

# Codegen options rustc accumulates instead of overriding; for these a repeat is a new entry.
$script:CumulativeCodegenOptions = @('link-arg', 'link-args', 'llvm-args', 'passes', 'remark')

function ConvertTo-CodegenKey {
    # rustc treats `_` and `-` in codegen option names alike (debug_info == debug-info).
    param([string]$Name)
    return $Name.Replace('_', '-')
}

function Get-CodegenSetting {
    # A single last-wins codegen flag as @{ Key; Value }, else $null. Accepts every spelling rustc does:
    # `-C k=v`, `-Ck=v`, `--codegen k=v` and `--codegen=k=v`.
    param([string]$Flag)
    if ($Flag -notmatch '^(?:-C\s*|--codegen(?:\s+|=))([A-Za-z0-9_-]+)(?:=(.*))?$') { return $null }
    $key = ConvertTo-CodegenKey $Matches[1]
    if ($key -in $script:CumulativeCodegenOptions) { return $null }
    $value = if ($null -ne $Matches[2]) { $Matches[2] } else { '' }
    return @{ Key = $key; Value = $value }
}

function Get-LastCodegenValue {
    # The effective (last) value of codegen option $Key in a RUSTFLAGS string, or $null if absent.
    param([string]$RustFlags, [string]$Key)
    $last = $null
    $words = @($RustFlags -split ' ' | Where-Object { $_ })
    for ($i = 0; $i -lt $words.Count; $i++) {
        $spec = $null
        if ($words[$i] -in @('-C', '--codegen') -and $i + 1 -lt $words.Count) { $spec = $words[$i + 1]; $i++ }
        elseif ($words[$i].StartsWith('--codegen=')) { $spec = $words[$i].Substring('--codegen='.Length) }
        elseif ($words[$i].Length -gt 2 -and $words[$i].StartsWith('-C')) { $spec = $words[$i].Substring(2) }
        if (-not $spec) { continue }
        $parts = $spec -split '=', 2
        if ((ConvertTo-CodegenKey $parts[0]) -eq (ConvertTo-CodegenKey $Key)) { $last = if ($parts.Count -gt 1) { $parts[1] } else { '' } }
    }
    return $last
}

# Variables this module defines and reads itself. They are not cargo settings.
$script:CargoToolsPrivateEnvPattern = '^CARGO_(USE_[A-Z]+|PREFLIGHT[A-Z_]*|RA_PREFLIGHT|ROUTE_[A-Z]+|WSL_[A-Z]+|LLM_[A-Z]+|DOCKER_[A-Z]+|AUTO_COPY(_EXAMPLES|_EXTRA)?|QUICK_CHECK|VERBOSITY|PROFILE|RAW|LLD_PATH|TIMINGS|RELEASE_LTO|TOOLCHAIN)$'

function Add-CargoTargetDirArg {
    <#
    .SYNOPSIS
    Moves the target directory from CARGO_TARGET_DIR into a --target-dir argument.
    .DESCRIPTION
    sccache hashes every CARGO_* variable that rustc inherits, so an exported CARGO_TARGET_DIR makes
    each distinct directory a separate cache (a build in a second directory missed 57 of 57 units).
    A command-line flag is not in rustc's environment. This only builds the argument list;
    Invoke-RustupCargo removes the variable for the duration of the call.
    Returns the arguments unchanged when the variable is unset, the subcommand does not take the
    flag, or the caller already passed one. The flag goes before a bare `--` so it is never handed to
    a test harness or to `cargo run`.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [AllowNull()][string]$TargetDir = $env:CARGO_TARGET_DIR,
        [string]$PrimaryCommand,
        [string[]]$ArgsList
    )

    # cargo-llvm-cov rejects --target-dir ("invalid option", 0.9.1) and reads CARGO_TARGET_DIR instead,
    # so it keeps the variable. nextest takes the flag only on the subcommands that build.
    $supported = @('build', 'check', 'clippy', 'test', 'doc', 'run', 'bench', 'rustc', 'rustdoc', 'nextest')
    if ([string]::IsNullOrWhiteSpace($TargetDir) -or $PrimaryCommand -notin $supported) { return $ArgsList }
    if ($PrimaryCommand -eq 'nextest') {
        $sub = $null
        $seenNextest = $false
        foreach ($a in $ArgsList) {
            if ($a -eq '--') { break }
            if (-not $seenNextest) { if ($a -eq 'nextest') { $seenNextest = $true }; continue }
            if (-not $a.StartsWith('-')) { $sub = $a; break }
        }
        if ($sub -notin @('run', 'r', 'list', 'archive')) { return $ArgsList }
        # Reusing an archived build rejects build options such as --target-dir.
        $reuse = '^--(archive-file|archive-format|extract-to|extract-overwrite|persist-extract-tempdir|cargo-metadata|workspace-remap|binaries-metadata|target-dir-remap)(=|$)'
        foreach ($a in $ArgsList) {
            if ($a -eq '--') { break }
            if ($a -match $reuse) { return $ArgsList }
        }
    }
    foreach ($a in $ArgsList) {
        if ($a -eq '--') { break }
        if ($a -eq '--target-dir' -or $a.StartsWith('--target-dir=')) { return $ArgsList }
    }

    $out = New-Object System.Collections.Generic.List[string]
    $inserted = $false
    foreach ($a in $ArgsList) {
        if ($a -eq '--' -and -not $inserted) {
            $out.Add('--target-dir'); $out.Add($TargetDir); $inserted = $true
        }
        $out.Add($a)
    }
    if (-not $inserted) { $out.Add('--target-dir'); $out.Add($TargetDir) }
    return $out.ToArray()
}

function Invoke-RustupCargo {
    <#
    .SYNOPSIS
    Runs `rustup run <toolchain> cargo ...` with the target directory passed as a flag.
    .DESCRIPTION
    See Add-CargoTargetDirArg for why. CARGO_TARGET_DIR is restored afterwards because the wrapper's
    own post-build steps read it. Output and $LASTEXITCODE behave as for a direct call.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RustupPath,
        [Parameter(Mandatory)][string]$Toolchain,
        [Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][string[]]$CargoArgs
    )

    $savedTargetDir = $env:CARGO_TARGET_DIR
    $finalArgs = @(Add-CargoTargetDirArg -TargetDir $savedTargetDir -PrimaryCommand (Get-PrimaryCommand $CargoArgs) -ArgsList $CargoArgs)
    if ($savedTargetDir -and $finalArgs.Count -ne $CargoArgs.Count) { Remove-Item Env:CARGO_TARGET_DIR -ErrorAction SilentlyContinue }

    # CargoTools' own switches (CARGO_USE_LLD, CARGO_PREFLIGHT_*, ...) are read by this module, not by
    # cargo, but they start with CARGO_ and so end up in every sccache key: a build with one toggled
    # cannot share a cache with a build without it. Hide them from cargo for the call.
    $savedToggles = @{}
    foreach ($entry in @(Get-ChildItem Env: | Where-Object { $_.Name -match $script:CargoToolsPrivateEnvPattern })) {
        $savedToggles[$entry.Name] = $entry.Value
        Remove-Item "Env:$($entry.Name)" -ErrorAction SilentlyContinue
    }
    try {
        & $RustupPath run $Toolchain cargo @finalArgs
    } finally {
        if ($savedTargetDir) { $env:CARGO_TARGET_DIR = $savedTargetDir }
        foreach ($name in $savedToggles.Keys) { Set-Item "Env:$name" $savedToggles[$name] }
    }
}

function Get-PrimaryCommand {
    param([string[]]$ArgsList)
    $ArgsList = Normalize-ArgsList $ArgsList
    for ($i = 0; $i -lt $ArgsList.Count; $i++) {
        $arg = $ArgsList[$i]
        if ($arg.StartsWith('-') -or $arg.StartsWith('+')) { continue }
        return $arg
    }
    return $null
}

function Ensure-MessageFormatShort {
    param([string[]]$ArgsList)
    $ArgsList = Normalize-ArgsList $ArgsList
    foreach ($arg in $ArgsList) {
        if ($arg -eq '--message-format' -or $arg -like '--message-format=*') {
            return $ArgsList
        }
    }
    $out = New-Object System.Collections.Generic.List[string]
    $out.AddRange($ArgsList)
    $out.Add('--message-format=short')
    return $out
}

function Convert-ArgsToShell {
    param([string[]]$Values)
    $Values = Normalize-ArgsList $Values
    # Use C# accelerator when available for performance and correctness
    if (([System.Management.Automation.PSTypeName]'CargoTools.ShellEscape').Type) {
        return [CargoTools.ShellEscape]::JoinArgs([string[]]$Values)
    }
    # PowerShell fallback: whitelist approach (shlex.quote style)
    $single = "'"
    $double = '"'
    $replacement = $single + $double + $single + $double + $single
    $escaped = foreach ($v in $Values) {
        if ($v -match '[^A-Za-z0-9_./:=@,+\-]') {
            $safe = $v.Replace($single, $replacement)
            $single + $safe + $single
        } else {
            $v
        }
    }
    return ($escaped -join ' ')
}

function Get-TargetFromArgs {
    param([string[]]$ArgsList)
    $ArgsList = Normalize-ArgsList $ArgsList
    for ($i = 0; $i -lt $ArgsList.Count; $i++) {
        $arg = $ArgsList[$i]
        if ($arg -eq '--') { break }
        if ($arg -eq '--target') {
            if ($i + 1 -lt $ArgsList.Count) { return $ArgsList[$i + 1] }
        }
        if ($arg -like '--target=*') {
            return $arg.Substring(9)
        }
    }
    if ($env:CARGO_BUILD_TARGET) { return $env:CARGO_BUILD_TARGET }
    return $null
}

function Classify-Target {
    param([string]$Target)
    if (-not $Target) { return 'unknown' }
    if ($Target -match 'windows') { return 'windows' }
    if ($Target -match 'wasm') { return 'wasm' }
    if ($Target -match 'apple') { return 'apple' }
    if ($Target -match 'linux' -or $Target -match 'gnu' -or $Target -match 'musl') { return 'linux' }
    return 'other'
}

function Assert-AllowedValue {
    [CmdletBinding()]
    param(
        [string]$Name,
        [string]$Value,
        [string[]]$Allowed
    )

    if ([string]::IsNullOrWhiteSpace($Value)) { return $true }
    if ($Allowed -contains $Value) { return $true }

    $allowedText = $Allowed -join ', '
    Write-Error "$Name must be one of: $allowedText. Got: $Value"
    return $false
}

function Assert-NotBoth {
    [CmdletBinding()]
    param(
        [string]$Name,
        [bool]$A,
        [bool]$B
    )

    if ($A -and $B) {
        Write-Error "$Name options are mutually exclusive."
        return $false
    }

    return $true
}

function Strip-ArgsAfterDoubleDash {
    param([string[]]$ArgsList)

    return (Split-CargoArgsAtDoubleDash -ArgsList $ArgsList).CargoArgs
}

function Get-ClippyFixArgs {
    [CmdletBinding()]
    param([string[]]$ArgsList)

    $cargoArgs = Normalize-ArgsList (Strip-ArgsAfterDoubleDash $ArgsList)
    $result = New-Object System.Collections.Generic.List[string]
    $commandRemoved = $false
    $optionsWithValues = @(
        '-p', '--package', '--exclude', '-m', '--manifest-path',
        '-F', '--features', '--target', '--target-dir', '--profile',
        '-j', '--jobs', '--bin', '--example', '--test', '--bench',
        '--config'
    )
    $standaloneOptions = @(
        '--workspace', '--all', '--all-features', '--no-default-features',
        '-r', '--release', '--locked', '--offline', '--frozen', '--keep-going',
        '--ignore-rust-version', '--lib', '--bins', '--examples', '--tests',
        '--benches', '--all-targets'
    )
    $valuePrefixes = @(
        '--package=', '--exclude=', '--manifest-path=', '--features=',
        '--target=', '--target-dir=', '--profile=', '--jobs=',
        '--bin=', '--example=', '--test=', '--bench=', '--config='
    )

    for ($i = 0; $i -lt $cargoArgs.Count; $i++) {
        $arg = [string]$cargoArgs[$i]

        if (-not $commandRemoved -and @('build', 'check', 'test', 'bench', 'run') -contains $arg) {
            $commandRemoved = $true
            continue
        }
        if ($arg.StartsWith('+')) { continue }

        if ($optionsWithValues -contains $arg) {
            if ($i + 1 -lt $cargoArgs.Count) {
                $result.Add($arg)
                $i++
                $result.Add([string]$cargoArgs[$i])
            }
            continue
        }
        if ($standaloneOptions -contains $arg) {
            $result.Add($arg)
            continue
        }

        $isValueOption = $false
        foreach ($prefix in $valuePrefixes) {
            if ($arg.StartsWith($prefix, [System.StringComparison]::Ordinal)) {
                $isValueOption = $true
                break
            }
        }
        if ($isValueOption -or $arg -match '^-[pFjm].+') {
            $result.Add($arg)
        }
    }

    return $result.ToArray()
}

function Split-CargoArgsAtDoubleDash {
    param([string[]]$ArgsList)

    $ArgsList = Normalize-ArgsList $ArgsList
    if (-not $ArgsList -or $ArgsList.Count -eq 0) {
        return [pscustomobject]@{
            CargoArgs = @()
            ToolArgs = @()
            HasSeparator = $false
        }
    }

    $index = [Array]::IndexOf($ArgsList, '--')
    if ($index -lt 0) {
        return [pscustomobject]@{
            CargoArgs = $ArgsList
            ToolArgs = @()
            HasSeparator = $false
        }
    }

    $cargoArgs = if ($index -eq 0) { @() } else { @($ArgsList[0..($index - 1)]) }
    $toolArgs = if ($index + 1 -ge $ArgsList.Count) { @() } else { @($ArgsList[($index + 1)..($ArgsList.Count - 1)]) }

    return [pscustomobject]@{
        CargoArgs = $cargoArgs
        ToolArgs = $toolArgs
        HasSeparator = $true
    }
}

function Test-SccacheInfrastructureFailureText {
    <#
    .SYNOPSIS
    Detects sccache infrastructure failures, not Rust compiler diagnostics.
    #>
    param(
        [AllowNull()][string]$Text
    )

    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }

    $patterns = @(
        'sccache:\s*error:\s*failed to execute compile',
        'sccache:\s*error:\s*timed out',
        'Failed to send data to or receive data from server',
        'Failed to read response header',
        'forcibly closed by the remote host',
        'failed to persist temporary file',
        'Only one usage of each socket address',
        'An attempt was made to access a socket in a way forbidden',
        'Failed to bind socket'
    )

    foreach ($pattern in $patterns) {
        if ($Text -match $pattern) { return $true }
    }
    return $false
}

function Test-SccacheInfrastructureFailureFromLog {
    <#
    .SYNOPSIS
    Checks whether the current build window logged an sccache infrastructure failure.
    #>
    [CmdletBinding()]
    param(
        [datetime]$SinceUtc = (Get-Date).ToUniversalTime().AddMinutes(-5),
        [string]$LogPath = $env:SCCACHE_ERROR_LOG,
        [int]$Tail = 400
    )

    if (-not $LogPath -or -not (Test-Path -LiteralPath $LogPath)) {
        return $false
    }

    $since = if ($SinceUtc.Kind -eq [DateTimeKind]::Utc) {
        $SinceUtc
    } else {
        $SinceUtc.ToUniversalTime()
    }
    $windowStart = $since.AddSeconds(-5)
    $logItem = Get-Item -LiteralPath $LogPath -ErrorAction SilentlyContinue
    $untimestampedMatch = $false

    foreach ($line in @(Get-Content -LiteralPath $LogPath -Tail $Tail -ErrorAction SilentlyContinue)) {
        if (-not (Test-SccacheInfrastructureFailureText -Text $line)) { continue }

        $match = [regex]::Match($line, '^\[(?<ts>\d{4}-\d{2}-\d{2}T[^\s\]]+)')
        if ($match.Success) {
            $parsed = [datetime]::MinValue
            if ([datetime]::TryParse(
                    $match.Groups['ts'].Value,
                    [Globalization.CultureInfo]::InvariantCulture,
                    [Globalization.DateTimeStyles]::AdjustToUniversal,
                    [ref]$parsed
                ) -and $parsed.ToUniversalTime() -ge $windowStart) {
                return $true
            }
        } else {
            $untimestampedMatch = $true
        }
    }

    if ($untimestampedMatch -and $logItem -and $logItem.LastWriteTimeUtc -ge $windowStart) {
        return $true
    }
    return $false
}

function Add-NoSccacheCargoConfigArgs {
    <#
    .SYNOPSIS
    Prepends a cargo config override that clears build.rustc-wrapper.
    #>
    param(
        [AllowNull()][string[]]$ArgsList
    )

    $args = New-Object System.Collections.Generic.List[string]
    $args.Add('--config')
    $args.Add('build.rustc-wrapper=""')
    foreach ($arg in @($ArgsList)) {
        if ($null -ne $arg) { $args.Add($arg) }
    }
    return $args.ToArray()
}

function Test-SccacheRustcWrapper {
    <#
    .SYNOPSIS
    Tests whether a rustc-wrapper value resolves to the sccache executable.

    .DESCRIPTION
    Callers may configure RUSTC_WRAPPER as either the command name (`sccache`)
    or an absolute executable path. Comparing only to the command name misses
    repositories that deliberately pin the canonical workstation binary.
    #>
    param(
        [AllowNull()][string]$Wrapper = $env:RUSTC_WRAPPER
    )

    if ([string]::IsNullOrWhiteSpace($Wrapper)) { return $false }

    $wrapperPath = $Wrapper.Trim().Trim('"')
    $wrapperName = [System.IO.Path]::GetFileNameWithoutExtension($wrapperPath)
    return $wrapperName -ieq 'sccache'
}

function Ensure-RunArgSeparator {
    param([string[]]$ArgsList)

    $ArgsList = Normalize-ArgsList $ArgsList
    if (-not $ArgsList -or $ArgsList.Count -eq 0) { return $ArgsList }
    if ($ArgsList -contains '--') { return $ArgsList }

    $primary = Get-PrimaryCommand $ArgsList
    if ($primary -ne 'run') { return $ArgsList }

    $flagsWithValue = @(
        '--bin','--example','--package','-p','--profile','--target','--features','-F','--target-dir',
        '--manifest-path','-m','--jobs','-j','--color','--config','--message-format','-Z'
    )
    $flagsNoValue = @(
        '--release','-r','--all-features','--no-default-features','--quiet','-q','--verbose','--help','-h',
        '--locked','--offline','--frozen','--keep-going','--ignore-rust-version','--timings','--unit-graph'
    )
    # Attached short forms that a program is unlikely to use itself. -papp and -Ffull stay with the program, because
    # they look the same as single-dash program options such as -port.
    $attachedShort = '^-(?:[rqv]*j\d+|[rqv]{2,}|Z[\w-]+|m.+\.toml)$'

    $seenRun = $false
    $expectValue = $false
    for ($i = 0; $i -lt $ArgsList.Count; $i++) {
        $arg = $ArgsList[$i]
        if (-not $seenRun) {
            if ($arg -eq 'run') { $seenRun = $true }
            continue
        }

        if ($expectValue) {
            $expectValue = $false
            continue
        }

        if ($flagsWithValue -ccontains $arg) {
            $expectValue = $true
            continue
        }

        if ($flagsNoValue -ccontains $arg) { continue }
        if ($arg -cmatch $attachedShort) { continue }
        if ($arg -like '--*=*' -and $flagsWithValue -ccontains ($arg -split '=', 2)[0]) { continue }
        if ($arg -like '-*' -and $flagsWithValue -cnotcontains $arg -and $flagsNoValue -cnotcontains $arg) {
            $result = New-Object System.Collections.Generic.List[string]
            for ($j = 0; $j -lt $i; $j++) { $result.Add([string]$ArgsList[$j]) }
            $result.Add('--')
            for ($j = $i; $j -lt $ArgsList.Count; $j++) { $result.Add([string]$ArgsList[$j]) }
            return $result.ToArray()
        }
        if (-not $arg.StartsWith('-')) {
            $result = New-Object System.Collections.Generic.List[string]
            for ($j = 0; $j -lt $i; $j++) { $result.Add([string]$ArgsList[$j]) }
            $result.Add('--')
            for ($j = $i; $j -lt $ArgsList.Count; $j++) { $result.Add([string]$ArgsList[$j]) }
            return $result.ToArray()
        }
    }

    return $ArgsList
}

function Insert-ArgSeparatorAt {
    param(
        [string[]]$ArgsList,
        [int]$Index
    )

    $ArgsList = Normalize-ArgsList $ArgsList
    if ($Index -lt 0 -or $Index -ge $ArgsList.Count) { return $ArgsList }

    $result = New-Object System.Collections.Generic.List[string]
    for ($j = 0; $j -lt $Index; $j++) { $result.Add([string]$ArgsList[$j]) }
    $result.Add('--')
    for ($j = $Index; $j -lt $ArgsList.Count; $j++) { $result.Add([string]$ArgsList[$j]) }
    return $result.ToArray()
}

function Ensure-CargoDriverArgSeparator {
    param([string[]]$ArgsList)

    $ArgsList = Normalize-ArgsList $ArgsList
    if (-not $ArgsList -or $ArgsList.Count -eq 0) { return $ArgsList }
    if ($ArgsList -contains '--') { return $ArgsList }

    $primary = Get-PrimaryCommand $ArgsList
    if (-not $primary) { return $ArgsList }

    $rustcExactFlags = @(
        '-A', '-W', '-D', '-F', '-C', '-L', '-l',
        '--cap-lints', '--cfg', '--check-cfg', '--crate-name', '--crate-type',
        '--diagnostic-width', '--edition', '--emit', '--error-format', '--extern',
        '--out-dir', '--remap-path-prefix', '--sysroot', '--target-feature'
    )
    $rustcPrefixFlags = @('-A', '-W', '-D', '-F', '-C', '-L', '-l')
    $testHarnessFlags = @(
        '--bench', '--exact', '--format', '--ignored', '--include-ignored',
        '--list', '--nocapture', '--show-output', '--skip', '--test-threads'
    )

    for ($i = 0; $i -lt $ArgsList.Count; $i++) {
        $arg = $ArgsList[$i]
        if ($i -eq 0 -and $arg -like '+*') { continue }
        if ($arg -eq $primary) { continue }

        if ($primary -in @('clippy', 'rustc')) {
            if ($rustcExactFlags -contains $arg) {
                return Insert-ArgSeparatorAt -ArgsList $ArgsList -Index $i
            }
            foreach ($prefix in $rustcPrefixFlags) {
                if ($arg.StartsWith($prefix) -and $arg.Length -gt $prefix.Length) {
                    return Insert-ArgSeparatorAt -ArgsList $ArgsList -Index $i
                }
            }
        }

        if ($primary -in @('test', 'bench') -and $testHarnessFlags -contains $arg) {
            return Insert-ArgSeparatorAt -ArgsList $ArgsList -Index $i
        }
    }

    return $ArgsList
}
