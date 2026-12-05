<#
.SYNOPSIS
    ChromeFleet - run as many independent Chrome instances as you want on one Windows machine.

.DESCRIPTION
    Each ChromeFleet profile is a completely separate Chrome instance: its own
    profile folder (user-data-dir), its own sign-ins, tabs and cookies, and its
    own optional remote-debugging port. Profiles never share data and never
    interfere with each other - or with a Chrome you already had installed,
    which ChromeFleet does not touch unless you add it as a profile yourself.

    No install, no dependencies: one PowerShell script. Run it with no
    arguments for the window, or use -Action for command-line automation.

.EXAMPLE
    .\ChromeFleet.ps1
    Opens the ChromeFleet window.

.EXAMPLE
    .\ChromeFleet.ps1 -Action list
    Lists profiles and whether each one is running.

.EXAMPLE
    .\ChromeFleet.ps1 -Action add -Name Work
    .\ChromeFleet.ps1 -Action launch -Name Work
    Creates a profile called "Work" (debugging port auto-assigned) and opens it.

.NOTES
    Built by Leads Reactivator Pro - https://leadsreactivatorpro.com
    License: MIT (see LICENSE).
    Requires: Windows 10/11, Windows PowerShell 5.1 or PowerShell 7, Google Chrome.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    # CLI action: list | launch | close | add | remove | launchall | folder. Empty = open the window.
    [Parameter(Position = 0)]
    [string]$Action = '',

    # Profile name for launch / close / add / remove.
    [string]$Name = '',

    # For add: a specific debugging port. 0 = auto-assign the next free port.
    [int]$Port = 0,

    # For add: create the profile WITHOUT a debugging port.
    [switch]$NoDebug,

    # For add: comma-separated URLs to open on launch, e.g. "https://mail.google.com,https://calendar.google.com".
    [string]$StartUrls = '',

    # For remove: also permanently delete the profile folder and all of its data.
    [switch]$DeleteData
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:ChromeFleetVersion = '1.1.1'
$script:DefaultBaseDebugPort = 9222

# Wait budgets (D7): every wait on an external process is bounded, and a
# wait that expires reports an honest timed-out / still-in-progress
# result instead of blocking the caller forever. Script-level variables
# (not constants) so the test suite can shrink them.
$script:CFCloseGraceSeconds = 75        # graceful shutdown window before any force (D4)
$script:CFCloseForceWaitSeconds = 15    # confirm window after a force-kill
$script:CFLaunchWaitSeconds = 30        # confirm window for a launch to register
$script:CFWaitPollMilliseconds = 250

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------

function Get-CFAppRoot {
    # CHROMEFLEET_HOME override exists for portable use and testing.
    if (-not [string]::IsNullOrWhiteSpace($env:CHROMEFLEET_HOME)) {
        return $env:CHROMEFLEET_HOME
    }
    $local = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
    if ([string]::IsNullOrWhiteSpace($local)) { $local = $env:LOCALAPPDATA }
    return (Join-Path $local 'ChromeFleet')
}

function Get-CFConfigPath {
    return (Join-Path (Get-CFAppRoot) 'config.json')
}

function Get-CFProfilesRoot {
    return (Join-Path (Get-CFAppRoot) 'profiles')
}

function Assert-CFDirectory {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        [void](New-Item -ItemType Directory -Path $Path -Force)
    }
}

# ---------------------------------------------------------------------------
# Config model. Internally the config is plain hashtables:
#   @{ Version = 1; BaseDebugPort = 9222; Profiles = @(
#        @{ Name; DataDir; Debug = $true/$false; DebugPort = 9222 or $null;
#           StartUrls = @(...) } ) }
# ---------------------------------------------------------------------------

function New-CFDefaultConfig {
    return @{
        Version       = 1
        BaseDebugPort = $script:DefaultBaseDebugPort
        Profiles      = @()
    }
}

function Get-CFPropValue {
    # Safe property read: returns $null when the property is absent
    # (Set-StrictMode would otherwise throw on hand-edited JSON).
    param($Obj, [Parameter(Mandatory = $true)][string]$Name)
    if ($null -eq $Obj) { return $null }
    $prop = $Obj.PSObject.Properties[$Name]
    if ($null -eq $prop) { return $null }
    return $prop.Value
}

function ConvertTo-CFConfigModel {
    param([Parameter(Mandatory = $true)]$Json)
    $config = New-CFDefaultConfig
    $basePort = Get-CFPropValue -Obj $Json -Name 'BaseDebugPort'
    if ($null -ne $basePort -and [int]$basePort -gt 0) {
        $config.BaseDebugPort = [int]$basePort
    }
    $profiles = @()
    $rawProfiles = Get-CFPropValue -Obj $Json -Name 'Profiles'
    if ($null -ne $rawProfiles) {
        foreach ($p in @($rawProfiles)) {
            $pName = [string](Get-CFPropValue -Obj $p -Name 'Name')
            if ([string]::IsNullOrWhiteSpace($pName)) { continue }
            $port = $null
            $rawPort = Get-CFPropValue -Obj $p -Name 'DebugPort'
            if ($null -ne $rawPort -and [int]$rawPort -gt 0) { $port = [int]$rawPort }
            $urls = @()
            $rawUrls = Get-CFPropValue -Obj $p -Name 'StartUrls'
            if ($null -ne $rawUrls) { $urls = @($rawUrls | ForEach-Object { [string]$_ }) }
            $profiles += @{
                Name      = $pName
                DataDir   = [string](Get-CFPropValue -Obj $p -Name 'DataDir')
                Debug     = [bool](Get-CFPropValue -Obj $p -Name 'Debug')
                DebugPort = $port
                StartUrls = $urls
            }
        }
    }
    $config.Profiles = $profiles
    return $config
}

function Read-CFConfig {
    Assert-CFDirectory -Path (Get-CFAppRoot)
    $path = Get-CFConfigPath
    if (-not (Test-Path -LiteralPath $path)) {
        $config = New-CFDefaultConfig
        Save-CFConfig -Config $config
        return $config
    }
    try {
        $raw = Get-Content -LiteralPath $path -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { throw 'Config file is empty.' }
        return (ConvertTo-CFConfigModel -Json ($raw | ConvertFrom-Json))
    }
    catch {
        # Never destroy a config we cannot read: keep a backup, start clean, say so.
        $backup = "$path.bak"
        Copy-Item -LiteralPath $path -Destination $backup -Force
        Write-Warning "ChromeFleet: could not read config.json ($($_.Exception.Message)). Backed it up to $backup and started with a fresh config."
        $config = New-CFDefaultConfig
        Save-CFConfig -Config $config
        return $config
    }
}

function Save-CFConfig {
    param([Parameter(Mandatory = $true)]$Config)
    Assert-CFDirectory -Path (Get-CFAppRoot)
    $path = Get-CFConfigPath
    $model = @{
        Version       = 1
        BaseDebugPort = [int]$Config.BaseDebugPort
        Profiles      = @($Config.Profiles)
    }
    $json = $model | ConvertTo-Json -Depth 5
    $temp = "$path.tmp"
    Set-Content -LiteralPath $temp -Value $json -Encoding UTF8
    Move-Item -LiteralPath $temp -Destination $path -Force
}

function Get-CFProfile {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)][string]$Name
    )
    foreach ($p in @($Config.Profiles)) {
        if ($p.Name -ieq $Name) { return $p }
    }
    return $null
}

# ---------------------------------------------------------------------------
# Validation and ports
# ---------------------------------------------------------------------------

function Test-CFProfileName {
    # A profile name becomes a folder name, so it has to be folder-safe.
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Name)
    $trimmed = $Name.Trim()
    if ([string]::IsNullOrWhiteSpace($trimmed)) {
        return @{ Valid = $false; Reason = 'Name is empty.' }
    }
    if ($trimmed.Length -gt 40) {
        return @{ Valid = $false; Reason = 'Name is too long (40 characters max).' }
    }
    if ($trimmed -match '[\\/:*?"<>|]') {
        return @{ Valid = $false; Reason = 'Name contains a character Windows forbids in folder names: \ / : * ? " < > |' }
    }
    if ($trimmed -eq '.' -or $trimmed -eq '..') {
        return @{ Valid = $false; Reason = 'Name cannot be "." or "..".' }
    }
    if ($trimmed.EndsWith('.') -or $trimmed.EndsWith(' ')) {
        return @{ Valid = $false; Reason = 'Name cannot end with a dot or a space.' }
    }
    return @{ Valid = $true; Reason = '' }
}

function Get-CFListeningTcpPorts {
    # Ports something is already listening on, on this machine.
    try {
        $listeners = [System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()
        return @($listeners | ForEach-Object { $_.Port } | Select-Object -Unique)
    }
    catch {
        return @()
    }
}

function Select-CFDebugPort {
    # First port at or above the base that is not claimed by another profile
    # and not already listening on this machine. Pure logic - unit-testable.
    param(
        [Parameter(Mandatory = $true)]$Config,
        [string]$ExcludeName = '',
        [int[]]$ListeningPorts = @()
    )
    $used = @{}
    foreach ($p in @($Config.Profiles)) {
        if (-not [string]::IsNullOrWhiteSpace($ExcludeName) -and $p.Name -ieq $ExcludeName) { continue }
        if ($null -ne $p.DebugPort) { $used[[int]$p.DebugPort] = $true }
    }
    foreach ($lp in @($ListeningPorts)) { $used[[int]$lp] = $true }
    $candidate = [int]$Config.BaseDebugPort
    while ($used.ContainsKey($candidate)) { $candidate++ }
    return $candidate
}

function Test-CFPortClaimedByOtherProfile {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][int]$Port
    )
    foreach ($p in @($Config.Profiles)) {
        if ($p.Name -ine $Name -and $null -ne $p.DebugPort -and [int]$p.DebugPort -eq $Port) {
            return $p.Name
        }
    }
    return $null
}

# ---------------------------------------------------------------------------
# Chrome discovery and process matching.
# A Chrome process belongs to a profile only when its command line carries
# that profile's exact --user-data-dir. Anything else is never touched.
# ---------------------------------------------------------------------------

function Get-CFChromeExe {
    $candidates = @()
    if (-not [string]::IsNullOrWhiteSpace($env:ProgramFiles)) {
        $candidates += (Join-Path $env:ProgramFiles 'Google\Chrome\Application\chrome.exe')
    }
    $pf86 = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
    if (-not [string]::IsNullOrWhiteSpace($pf86)) {
        $candidates += (Join-Path $pf86 'Google\Chrome\Application\chrome.exe')
    }
    if (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
        $candidates += (Join-Path $env:LOCALAPPDATA 'Google\Chrome\Application\chrome.exe')
    }
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c) { return $c }
    }
    try {
        $reg = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\chrome.exe' -ErrorAction Stop
        if ($null -ne $reg.'(default)' -and (Test-Path -LiteralPath $reg.'(default)')) {
            return [string]$reg.'(default)'
        }
    }
    catch { }
    return $null
}

function ConvertTo-CFNormalizedDir {
    param([Parameter(Mandatory = $true)][string]$Path)
    $full = $Path.Trim().Trim('"')
    try { $full = [System.IO.Path]::GetFullPath($full) } catch { }
    return $full.TrimEnd('\', '/').ToLowerInvariant()
}

function Get-CFDataDirFromCommandLine {
    # The --user-data-dir value out of a Chrome command line, normalized;
    # $null when the flag is absent. Pure - unit-testable.
    param([AllowNull()][AllowEmptyString()][string]$CommandLine)
    if ([string]::IsNullOrWhiteSpace($CommandLine)) { return $null }
    if ($CommandLine -match '--user-data-dir=(?:"([^"]+)"|(\S+))') {
        $dir = $null
        if (-not [string]::IsNullOrWhiteSpace($Matches[1])) { $dir = $Matches[1] }
        elseif (-not [string]::IsNullOrWhiteSpace($Matches[2])) { $dir = $Matches[2] }
        if ($null -ne $dir) { return (ConvertTo-CFNormalizedDir -Path $dir) }
    }
    return $null
}

# ---------------------------------------------------------------------------
# Command-line reading without WMI.
# Status detection originally read command lines through WMI/CIM. That had
# two failure modes, both proven live on a real machine:
#   D1 - a CIM enumeration could block indefinitely (a launcher calling it
#        sat idle for 15+ minutes), hanging every launch/close/list.
#   D2 - WMI kept returning a process for ~10 minutes after it had died,
#        so a dead profile read as "Running".
# The primary transport below never touches WMI: it enumerates the live
# process table (Get-Process) and reads each command line out of the
# process's PEB with NtQueryInformationProcess - the same data WMI
# exposes, read directly. WMI remains only as a hardened fallback.
# ---------------------------------------------------------------------------

$script:CFCmdLineReaderTried = $false
$script:CFCmdLineReaderReady = $false

function Test-CFIsWindows {
    return ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT)
}

function Initialize-CFCmdLineReader {
    # Compiles (once per session) the small native helper that reads
    # another process's command line from its PEB.
    if ($script:CFCmdLineReaderTried) { return $script:CFCmdLineReaderReady }
    $script:CFCmdLineReaderTried = $true
    if (-not (Test-CFIsWindows)) { return $false }
    if ($null -ne ('ChromeFleet.CmdLine' -as [type])) {
        $script:CFCmdLineReaderReady = $true
        return $true
    }
    try {
        $code = @'
using System;
using System.Runtime.InteropServices;
using System.Text;

namespace ChromeFleet
{
    public static class CmdLine
    {
        [StructLayout(LayoutKind.Sequential)]
        private struct ProcessBasicInformation
        {
            public IntPtr ExitStatus;
            public IntPtr PebBaseAddress;
            public IntPtr AffinityMask;
            public IntPtr BasePriority;
            public IntPtr UniqueProcessId;
            public IntPtr InheritedFromUniqueProcessId;
        }

        [DllImport("ntdll.dll")]
        private static extern int NtQueryInformationProcess(IntPtr handle, int infoClass, ref ProcessBasicInformation pbi, int size, out int returnLength);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern IntPtr OpenProcess(int access, bool inheritHandle, int processId);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool ReadProcessMemory(IntPtr handle, IntPtr address, byte[] buffer, int size, out IntPtr bytesRead);

        [DllImport("kernel32.dll")]
        private static extern bool CloseHandle(IntPtr handle);

        private static bool ReadBytes(IntPtr handle, IntPtr address, byte[] buffer)
        {
            IntPtr read;
            return ReadProcessMemory(handle, address, buffer, buffer.Length, out read) && read.ToInt64() == buffer.Length;
        }

        private static IntPtr ReadPointer(IntPtr handle, IntPtr address)
        {
            byte[] buf = new byte[IntPtr.Size];
            if (!ReadBytes(handle, address, buf)) return IntPtr.Zero;
            return IntPtr.Size == 8 ? new IntPtr(BitConverter.ToInt64(buf, 0)) : new IntPtr(BitConverter.ToInt32(buf, 0));
        }

        public static string Read(int processId)
        {
            // PROCESS_QUERY_INFORMATION (0x0400) | PROCESS_VM_READ (0x0010)
            IntPtr handle = OpenProcess(0x0400 | 0x0010, false, processId);
            if (handle == IntPtr.Zero) return null;
            try
            {
                ProcessBasicInformation pbi = new ProcessBasicInformation();
                int retLen;
                int status = NtQueryInformationProcess(handle, 0, ref pbi, Marshal.SizeOf(typeof(ProcessBasicInformation)), out retLen);
                if (status != 0 || pbi.PebBaseAddress == IntPtr.Zero) return null;

                int paramsOffset = IntPtr.Size == 8 ? 0x20 : 0x10;
                IntPtr paramsPtr = ReadPointer(handle, IntPtr.Add(pbi.PebBaseAddress, paramsOffset));
                if (paramsPtr == IntPtr.Zero) return null;

                int cmdLineOffset = IntPtr.Size == 8 ? 0x70 : 0x40;
                byte[] us = new byte[IntPtr.Size == 8 ? 16 : 8];
                if (!ReadBytes(handle, IntPtr.Add(paramsPtr, cmdLineOffset), us)) return null;
                ushort length = BitConverter.ToUInt16(us, 0);
                IntPtr bufferPtr = IntPtr.Size == 8 ? new IntPtr(BitConverter.ToInt64(us, 8)) : new IntPtr(BitConverter.ToInt32(us, 4));
                if (length == 0 || length > 32766 || bufferPtr == IntPtr.Zero) return null;

                byte[] text = new byte[length];
                if (!ReadBytes(handle, bufferPtr, text)) return null;
                return Encoding.Unicode.GetString(text);
            }
            catch { return null; }
            finally { CloseHandle(handle); }
        }
    }
}
'@
        Add-Type -TypeDefinition $code -Language CSharp -ErrorAction Stop
        $script:CFCmdLineReaderReady = $true
    }
    catch {
        $script:CFCmdLineReaderReady = $false
    }
    return $script:CFCmdLineReaderReady
}

function Get-CFProcessCommandLine {
    param([Parameter(Mandatory = $true)][int]$ProcessId)
    if (-not (Initialize-CFCmdLineReader)) { return $null }
    try { return [ChromeFleet.CmdLine]::Read($ProcessId) } catch { return $null }
}

function Get-CFChromeProcessesViaProcessTable {
    # Primary transport: live process table + PEB command-line reads.
    # Returns $null when this transport is unavailable or degraded, so
    # the caller can fall back to CIM. Returns @() when it worked and
    # there is simply no Chrome running.
    if (-not (Test-CFIsWindows)) { return $null }
    if (-not (Initialize-CFCmdLineReader)) { return $null }
    $procs = @()
    try { $procs = @(Get-Process -Name 'chrome' -ErrorAction SilentlyContinue) }
    catch { return $null }
    $result = @()
    $readable = 0
    foreach ($proc in $procs) {
        $cmd = Get-CFProcessCommandLine -ProcessId $proc.Id
        if (-not [string]::IsNullOrWhiteSpace($cmd)) { $readable++ }
        $result += @{
            ProcessId    = [int]$proc.Id
            CommandLine  = [string]$cmd
            DataDir      = (Get-CFDataDirFromCommandLine -CommandLine $cmd)
            CreationDate = $null
        }
    }
    if ($result.Count -gt 0 -and $readable -eq 0) {
        # Chrome is running but not one command line could be read (for
        # example every instance is elevated): degraded - fall back.
        return $null
    }
    return $result
}

function Resolve-CFCimOperationTimeout {
    # Which spelling of the CIM operation-timeout parameter this
    # PowerShell offers (PowerShell 7 renamed it). Pure - unit-testable.
    param([string[]]$ParameterNames = @())
    if ($ParameterNames -contains 'OperationTimeoutSec') { return 'OperationTimeoutSec' }
    if ($ParameterNames -contains 'OperationTimeout') { return 'OperationTimeout' }
    return $null
}

function Get-CFLiveProcessRows {
    # The live process table as plain rows for Select-CFLiveChromeRows.
    $rows = @()
    try {
        foreach ($p in @(Get-Process -ErrorAction SilentlyContinue)) {
            $start = $null
            try { $start = $p.StartTime } catch { }
            $rows += @{ Id = [int]$p.Id; Name = [string]$p.ProcessName; StartTime = $start }
        }
    }
    catch { }
    return $rows
}

function Select-CFLiveChromeRows {
    # Cross-check process rows from an external source (WMI/CIM) against
    # the live process table. A row survives only when a live chrome.exe
    # with the same PID exists - and, when both timestamps are known,
    # started at the same time (a PID-reuse guard). This is what stops a
    # stale WMI row for a long-dead process reading as "Running" (D2).
    # Pure given its inputs - unit-testable.
    param(
        [array]$Rows = @(),
        [array]$LiveProcesses = @()
    )
    $live = @{}
    foreach ($lp in @($LiveProcesses)) { $live[[int]$lp.Id] = $lp }
    $kept = @()
    foreach ($row in @($Rows)) {
        $match = $live[[int]$row.ProcessId]
        if ($null -eq $match) { continue }
        if ([string]$match.Name -ine 'chrome') { continue }
        $created = $null
        if ($row.ContainsKey('CreationDate')) { $created = $row.CreationDate }
        if ($null -ne $created -and $null -ne $match.StartTime) {
            try {
                $delta = [Math]::Abs((([datetime]$match.StartTime) - ([datetime]$created)).TotalSeconds)
                if ($delta -gt 5) { continue }
            }
            catch { }
        }
        $kept += $row
    }
    return $kept
}

function Get-CFChromeProcessesViaCim {
    # Fallback transport: WMI/CIM, hardened two ways - an operation
    # timeout so the query itself is bounded and throws instead of
    # hanging (D1), and a live-table cross-check on every row (D2).
    if (-not (Get-Command Get-CimInstance -ErrorAction SilentlyContinue)) { return @() }
    $params = @{
        ClassName   = 'Win32_Process'
        Filter      = "Name = 'chrome.exe'"
        ErrorAction = 'Stop'
    }
    $timeoutParam = Resolve-CFCimOperationTimeout -ParameterNames @((Get-Command Get-CimInstance).Parameters.Keys)
    if ($null -ne $timeoutParam) { $params[$timeoutParam] = 15 }
    try {
        $procs = Get-CimInstance @params
    }
    catch {
        return @()
    }
    $result = @()
    foreach ($proc in @($procs)) {
        $cmd = [string]$proc.CommandLine
        $created = $null
        try { $created = $proc.CreationDate } catch { }
        $result += @{
            ProcessId    = [int]$proc.ProcessId
            CommandLine  = $cmd
            DataDir      = (Get-CFDataDirFromCommandLine -CommandLine $cmd)
            CreationDate = $created
        }
    }
    return @(Select-CFLiveChromeRows -Rows $result -LiveProcesses (Get-CFLiveProcessRows))
}

function Get-CFChromeProcesses {
    # Every chrome.exe process with the user-data-dir parsed from its
    # command line. Returns @(@{ ProcessId; CommandLine; DataDir
    # (normalized); CreationDate }). Two transports, in order:
    #   1. Live process table + PEB command-line reads - no WMI, so it
    #      cannot wedge the way a CIM enumeration can (D1), and it only
    #      ever sees processes that exist right now (D2).
    #   2. WMI/CIM with an operation timeout, every row cross-checked
    #      against the live process table (D1 + D2 hardening).
    # On a machine where neither transport works, returns @().
    $viaTable = Get-CFChromeProcessesViaProcessTable
    if ($null -ne $viaTable) { return $viaTable }
    return @(Get-CFChromeProcessesViaCim)
}

function Get-CFProfileProcesses {
    param(
        [Parameter(Mandatory = $true)]$Profile,
        $AllProcesses = $null
    )
    if ($null -eq $AllProcesses) { $AllProcesses = Get-CFChromeProcesses }
    $target = ConvertTo-CFNormalizedDir -Path $Profile.DataDir
    return @($AllProcesses | Where-Object { $null -ne $_.DataDir -and $_.DataDir -eq $target })
}

function Get-CFProfileStatus {
    param(
        [Parameter(Mandatory = $true)]$Profile,
        $AllProcesses = $null
    )
    # NOTE: @( ) wrapping at every call site below is load-bearing - a
    # function returning one match would otherwise unwrap to a bare hashtable
    # (whose .Count is its key count) and zero matches to $null.
    $mine = @(Get-CFProfileProcesses -Profile $Profile -AllProcesses $AllProcesses)
    if ($mine.Count -gt 0) { return 'Running' }
    return 'Stopped'
}

function Wait-CFUntil {
    # Bounded wait (D7): poll a condition scriptblock until it returns
    # $true or the budget expires. Always returns - never blocks past the
    # budget. Result: @{ Met = $true/$false; ElapsedSec = <seconds> }.
    # Pure given its inputs - unit-testable.
    param(
        [Parameter(Mandatory = $true)][scriptblock]$Condition,
        [Parameter(Mandatory = $true)][int]$TimeoutSec,
        [int]$PollMilliseconds = 250
    )
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        while ($true) {
            $met = $false
            try { $met = [bool](& $Condition) } catch { $met = $false }
            if ($met) { return @{ Met = $true; ElapsedSec = [Math]::Round($sw.Elapsed.TotalSeconds, 1) } }
            if ($sw.Elapsed.TotalSeconds -ge $TimeoutSec) {
                return @{ Met = $false; ElapsedSec = [Math]::Round($sw.Elapsed.TotalSeconds, 1) }
            }
            Start-Sleep -Milliseconds $PollMilliseconds
        }
    }
    finally { $sw.Stop() }
}

function Wait-CFProfileProcessesGone {
    # Bounded wait for every process of a profile to exit.
    param(
        [Parameter(Mandatory = $true)]$Profile,
        [Parameter(Mandatory = $true)][int]$TimeoutSec
    )
    $prof = $Profile
    return (Wait-CFUntil -TimeoutSec $TimeoutSec -PollMilliseconds $script:CFWaitPollMilliseconds -Condition {
        @(Get-CFProfileProcesses -Profile $prof).Count -eq 0
    })
}

function Wait-CFProfileRunning {
    # Bounded wait for a profile's first process to appear after launch.
    param(
        [Parameter(Mandatory = $true)]$Profile,
        [Parameter(Mandatory = $true)][int]$TimeoutSec
    )
    $prof = $Profile
    return (Wait-CFUntil -TimeoutSec $TimeoutSec -PollMilliseconds $script:CFWaitPollMilliseconds -Condition {
        @(Get-CFProfileProcesses -Profile $prof).Count -gt 0
    })
}

# ---------------------------------------------------------------------------
# Core actions. Each returns @{ Ok = $true/$false; Message = '...' } and
# prints nothing itself, so the GUI and the CLI can both use them.
# ---------------------------------------------------------------------------

function Build-CFLaunchArgumentString {
    param([Parameter(Mandatory = $true)]$Profile)
    $parts = @()
    $parts += '--user-data-dir="' + $Profile.DataDir + '"'
    # D5: without this, Chrome's first-run experience consumes a virgin
    # profile's first launch and silently drops the start URLs below.
    $parts += '--no-first-run'
    if ($Profile.Debug -and $null -ne $Profile.DebugPort) {
        $parts += '--remote-debugging-port=' + [int]$Profile.DebugPort
        # Fleet-proven requirement: without this, Chrome rejects DevTools
        # websocket connections from automation tools.
        $parts += '--remote-allow-origins=*'
    }
    $urls = @($Profile.StartUrls | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    if ($urls.Count -eq 0) {
        # Session restore (D6): the supported route is this launch switch,
        # proven live to surface an intact previous session. The v1.1.0
        # approach - writing session.restore_on_startup into Preferences -
        # can never work: that pref is MAC-protected and Chrome discards
        # unsigned external writes by design. When start URLs ARE
        # configured they are the explicit launch set, so the restore
        # switch steps aside for them.
        $parts += '--restore-last-session'
    }
    foreach ($url in $urls) { $parts += [string]$url }
    return ($parts -join ' ')
}

function Start-CFProfile {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)][string]$Name
    )
    $profile = Get-CFProfile -Config $Config -Name $Name
    if ($null -eq $profile) { return @{ Ok = $false; Message = "No profile named '$Name'." } }

    $running = @(Get-CFProfileProcesses -Profile $profile)
    if ($running.Count -gt 0) {
        return @{ Ok = $true; Message = "'$($profile.Name)' is already running." }
    }

    $chrome = Get-CFChromeExe
    if ($null -eq $chrome) {
        return @{ Ok = $false; Message = 'Google Chrome was not found on this machine. Install Chrome, then try again.' }
    }

    Assert-CFDirectory -Path $profile.DataDir

    if ($profile.Debug) {
        if ($null -eq $profile.DebugPort -or [int]$profile.DebugPort -le 0) {
            $profile.DebugPort = Select-CFDebugPort -Config $Config -ExcludeName $profile.Name -ListeningPorts (Get-CFListeningTcpPorts)
            Save-CFConfig -Config $Config
        }
        $claimedBy = Test-CFPortClaimedByOtherProfile -Config $Config -Name $profile.Name -Port ([int]$profile.DebugPort)
        if ($null -ne $claimedBy) {
            return @{ Ok = $false; Message = "Port $($profile.DebugPort) is also assigned to profile '$claimedBy'. Edit the config or remove one assignment - ChromeFleet will not steal a port." }
        }
        $listening = Get-CFListeningTcpPorts
        if ($listening -contains [int]$profile.DebugPort) {
            return @{ Ok = $false; Message = "Port $($profile.DebugPort) is already in use by another program. '$($profile.Name)' was not launched - ChromeFleet never steals a port. Close that program, or assign a different port." }
        }
    }

    $argString = Build-CFLaunchArgumentString -Profile $profile
    try {
        [void](Start-Process -FilePath $chrome -ArgumentList $argString)
    }
    catch {
        return @{ Ok = $false; Message = "Could not start Chrome: $($_.Exception.Message)" }
    }
    # D7: confirm the launch registered, but only within a bounded
    # window - on a wedged machine Chrome can take far longer than any
    # caller should block. Not confirmed is reported honestly as
    # still-starting, never as a silent hang and never as a failure of
    # an instruction Chrome did receive.
    $wait = Wait-CFProfileRunning -Profile $profile -TimeoutSec $script:CFLaunchWaitSeconds
    if ($wait.Met) {
        return @{ Ok = $true; Confirmed = $true; TimedOut = $false; Message = "Launched '$($profile.Name)'." }
    }
    return @{ Ok = $true; Confirmed = $false; TimedOut = $true; Message = "Launch issued for '$($profile.Name)', but it is still starting - no process registered within $($script:CFLaunchWaitSeconds)s. It may open late on a busy machine; check 'list' shortly." }
}

function Stop-CFProfile {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)][string]$Name
    )
    $profile = Get-CFProfile -Config $Config -Name $Name
    if ($null -eq $profile) { return @{ Ok = $false; Message = "No profile named '$Name'." } }

    $mine = @(Get-CFProfileProcesses -Profile $profile)
    if ($mine.Count -eq 0) {
        return @{ Ok = $true; Message = "'$($profile.Name)' is not running." }
    }

    # Ask the main window(s) to close gracefully, then give Chrome its
    # FULL real shutdown window before force is even considered (D4:
    # natural exits on a loaded machine run 10 s to minutes; v1.1.0's
    # 4 s fuse force-killed inside that window as a matter of routine,
    # leaving exit_type = "Crashed" and a damaged session store behind).
    # Force is the last resort after the whole grace window, and every
    # wait here is bounded (D7).
    $mainPids = @($mine | Where-Object { $_.CommandLine -notmatch '--type=' } | ForEach-Object { $_.ProcessId })
    foreach ($pidToClose in $mainPids) {
        try {
            $proc = Get-Process -Id $pidToClose -ErrorAction Stop
            [void]$proc.CloseMainWindow()
        }
        catch { }
    }
    $grace = Wait-CFProfileProcessesGone -Profile $profile -TimeoutSec $script:CFCloseGraceSeconds
    if ($grace.Met) {
        return @{ Ok = $true; Forced = $false; TimedOut = $false; ElapsedSec = $grace.ElapsedSec; Message = "Closed '$($profile.Name)'." }
    }
    $remaining = @(Get-CFProfileProcesses -Profile $profile)
    foreach ($r in $remaining) {
        try { Stop-Process -Id $r.ProcessId -Force -ErrorAction Stop } catch { }
    }
    $confirm = Wait-CFProfileProcessesGone -Profile $profile -TimeoutSec $script:CFCloseForceWaitSeconds
    $totalSec = [Math]::Round($grace.ElapsedSec + $confirm.ElapsedSec, 1)
    if ($confirm.Met) {
        return @{ Ok = $true; Forced = $true; TimedOut = $false; ElapsedSec = $totalSec; Message = "Closed '$($profile.Name)' (needed a forced stop after the full $($script:CFCloseGraceSeconds)s graceful window)." }
    }
    $left = @(Get-CFProfileProcesses -Profile $profile).Count
    return @{ Ok = $false; Forced = $true; TimedOut = $true; ElapsedSec = $totalSec; Message = "'$($profile.Name)' is still closing: $left process(es) had not exited after the $($script:CFCloseGraceSeconds)s graceful window and a forced stop. ChromeFleet did not force further - check 'list' shortly." }
}

# Session restore used to live here (v1.1.0's Set-CFSessionRestore wrote
# session.restore_on_startup into Default\Preferences at creation). It was
# removed in v1.1.1 - defect D6: that pref is MAC-protected, so Chrome
# discards unsigned external writes by design and the setting never
# engaged on a real machine (proven live, 3/3 profiles). Restore is now
# driven by the --restore-last-session launch switch - see
# Build-CFLaunchArgumentString. Do not re-add a Preferences write for a
# protected pref without live proof the value survives a full run cycle.

function Add-CFProfile {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)][string]$Name,
        [bool]$DebugEnabled = $true,
        [int]$RequestedPort = 0,
        [string[]]$StartUrls = @()
    )
    $check = Test-CFProfileName -Name $Name
    if (-not $check.Valid) { return @{ Ok = $false; Message = $check.Reason } }
    $cleanName = $Name.Trim()
    if ($null -ne (Get-CFProfile -Config $Config -Name $cleanName)) {
        return @{ Ok = $false; Message = "A profile named '$cleanName' already exists." }
    }

    $dataDir = Join-Path (Get-CFProfilesRoot) $cleanName
    $port = $null
    if ($DebugEnabled) {
        if ($RequestedPort -gt 0) {
            $claimedBy = Test-CFPortClaimedByOtherProfile -Config $Config -Name $cleanName -Port $RequestedPort
            if ($null -ne $claimedBy) {
                return @{ Ok = $false; Message = "Port $RequestedPort is already assigned to profile '$claimedBy'." }
            }
            if ((Get-CFListeningTcpPorts) -contains $RequestedPort) {
                return @{ Ok = $false; Message = "Port $RequestedPort is already in use by another program." }
            }
            $port = $RequestedPort
        }
        else {
            $port = Select-CFDebugPort -Config $Config -ListeningPorts (Get-CFListeningTcpPorts)
        }
    }

    $cleanUrls = @($StartUrls | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { ([string]$_).Trim() })
    $Config.Profiles = @($Config.Profiles) + @{
        Name      = $cleanName
        DataDir   = $dataDir
        Debug     = [bool]$DebugEnabled
        DebugPort = $port
        StartUrls = $cleanUrls
    }
    Save-CFConfig -Config $Config
    Assert-CFDirectory -Path $dataDir
    $portText = $(if ($null -ne $port) { "debug port $port" } else { 'debug off' })
    return @{ Ok = $true; Message = "Added profile '$cleanName' ($portText). Folder: $dataDir" }
}

function Remove-CFProfile {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)][string]$Name,
        [bool]$DeleteData = $false
    )
    $profile = Get-CFProfile -Config $Config -Name $Name
    if ($null -eq $profile) { return @{ Ok = $false; Message = "No profile named '$Name'." } }

    if (@(Get-CFProfileProcesses -Profile $profile).Count -gt 0) {
        return @{ Ok = $false; Message = "'$($profile.Name)' is running. Close it before removing the profile." }
    }

    if ($DeleteData -and (Test-Path -LiteralPath $profile.DataDir)) {
        # Hard guard: only ever delete inside our own profiles folder.
        $rootFull = [System.IO.Path]::GetFullPath((Get-CFProfilesRoot)).TrimEnd('\', '/')
        $dirFull = [System.IO.Path]::GetFullPath($profile.DataDir).TrimEnd('\', '/')
        if (-not $dirFull.StartsWith($rootFull + '\', [System.StringComparison]::OrdinalIgnoreCase) -and
            -not $dirFull.StartsWith($rootFull + '/', [System.StringComparison]::OrdinalIgnoreCase)) {
            return @{ Ok = $false; Message = "Refused: '$($profile.DataDir)' is outside the ChromeFleet profiles folder, so ChromeFleet will not delete it." }
        }
        try {
            Remove-Item -LiteralPath $profile.DataDir -Recurse -Force -ErrorAction Stop
        }
        catch {
            return @{ Ok = $false; Message = "Could not delete the profile folder: $($_.Exception.Message)" }
        }
    }

    $Config.Profiles = @($Config.Profiles | Where-Object { $_.Name -ine $profile.Name })
    Save-CFConfig -Config $Config
    $tail = $(if ($DeleteData) { ' Its folder and data were permanently deleted.' } else { ' Its folder and data are still on disk.' })
    return @{ Ok = $true; Message = "Removed profile '$($profile.Name)'.$tail" }
}

# ---------------------------------------------------------------------------
# CLI mode
# ---------------------------------------------------------------------------

function Write-CFUsage {
    Write-Host 'ChromeFleet - run as many independent Chrome instances as you want.'
    Write-Host ''
    Write-Host 'Usage:'
    Write-Host '  ChromeFleet.ps1                                  Open the window'
    Write-Host '  ChromeFleet.ps1 -Action list                     List profiles and status'
    Write-Host '  ChromeFleet.ps1 -Action add -Name Work [-Port 9222] [-NoDebug] [-StartUrls "https://..."]'
    Write-Host '  ChromeFleet.ps1 -Action launch -Name Work        Launch a profile'
    Write-Host '  ChromeFleet.ps1 -Action close -Name Work         Close only that profile'
    Write-Host '  ChromeFleet.ps1 -Action launchall                Launch every profile'
    Write-Host '  ChromeFleet.ps1 -Action remove -Name Work [-DeleteData]'
    Write-Host '  ChromeFleet.ps1 -Action folder                   Open the profiles folder'
}

function Invoke-CFCli {
    $config = Read-CFConfig
    $action = $Action.ToLowerInvariant()
    $exitCode = 0

    switch ($action) {
        'list' {
            $all = Get-CFChromeProcesses
            if (@($config.Profiles).Count -eq 0) {
                Write-Host 'No profiles yet. Add one:  .\ChromeFleet.ps1 -Action add -Name Work'
            }
            foreach ($p in @($config.Profiles)) {
                $status = Get-CFProfileStatus -Profile $p -AllProcesses $all
                $portText = $(if ($p.Debug -and $null -ne $p.DebugPort) { [string]$p.DebugPort } else { '-' })
                Write-Host ("{0}`t{1}`tport {2}`t{3}" -f $p.Name, $status, $portText, $p.DataDir)
            }
        }
        { $_ -in 'launch', 'start', 'open' } {
            if ([string]::IsNullOrWhiteSpace($Name)) {
                Write-Host 'Which profile? Pass -Name.'
                $exitCode = 1
            }
            else {
                $result = Start-CFProfile -Config $config -Name $Name
                Write-Host $result.Message
                if (-not $result.Ok) { $exitCode = 1 }
            }
        }
        { $_ -in 'close', 'stop' } {
            if ([string]::IsNullOrWhiteSpace($Name)) {
                Write-Host 'Which profile? Pass -Name.'
                $exitCode = 1
            }
            else {
                $result = Stop-CFProfile -Config $config -Name $Name
                Write-Host $result.Message
                if (-not $result.Ok) { $exitCode = 1 }
            }
        }
        'launchall' {
            foreach ($p in @($config.Profiles)) {
                $result = Start-CFProfile -Config $config -Name $p.Name
                Write-Host $result.Message
                if (-not $result.Ok) { $exitCode = 1 }
            }
        }
        'add' {
            if ([string]::IsNullOrWhiteSpace($Name)) {
                Write-Host 'Pass -Name for the new profile.'
                $exitCode = 1
            }
            else {
                $urls = @()
                if (-not [string]::IsNullOrWhiteSpace($StartUrls)) { $urls = @($StartUrls -split ',' | ForEach-Object { $_.Trim() }) }
                $result = Add-CFProfile -Config $config -Name $Name -DebugEnabled (-not $NoDebug) -RequestedPort $Port -StartUrls $urls
                Write-Host $result.Message
                if (-not $result.Ok) { $exitCode = 1 }
            }
        }
        'remove' {
            if ([string]::IsNullOrWhiteSpace($Name)) {
                Write-Host 'Which profile? Pass -Name.'
                $exitCode = 1
            }
            else {
                $result = Remove-CFProfile -Config $config -Name $Name -DeleteData ([bool]$DeleteData)
                Write-Host $result.Message
                if (-not $result.Ok) { $exitCode = 1 }
            }
        }
        'folder' {
            Assert-CFDirectory -Path (Get-CFProfilesRoot)
            Start-Process -FilePath 'explorer.exe' -ArgumentList ('"' + (Get-CFProfilesRoot) + '"')
            Write-Host ('Profiles folder: ' + (Get-CFProfilesRoot))
        }
        default {
            Write-CFUsage
            $exitCode = 1
        }
    }
    exit $exitCode
}

# ---------------------------------------------------------------------------
# GUI mode (WinForms - ships with Windows, nothing to install)
# ---------------------------------------------------------------------------

$script:GuiConfig = $null
$script:GuiList = $null
$script:GuiStatusLabel = $null

function Get-CFSelectedProfileName {
    if ($null -eq $script:GuiList -or $script:GuiList.SelectedItems.Count -eq 0) { return $null }
    return [string]$script:GuiList.SelectedItems[0].Text
}

function Refresh-CFList {
    if ($null -eq $script:GuiList) { return }
    $selectedName = Get-CFSelectedProfileName
    $all = Get-CFChromeProcesses
    $script:GuiList.BeginUpdate()
    try {
        $script:GuiList.Items.Clear()
        $runningCount = 0
        foreach ($p in @($script:GuiConfig.Profiles)) {
            $status = Get-CFProfileStatus -Profile $p -AllProcesses $all
            if ($status -eq 'Running') { $runningCount++ }
            $item = New-Object System.Windows.Forms.ListViewItem($p.Name)
            $item.UseItemStyleForSubItems = $false
            $statusItem = $item.SubItems.Add('')
            if ($status -eq 'Running') {
                $statusItem.Text = [char]0x25CF + ' Running'   # filled circle
                $statusItem.ForeColor = [System.Drawing.Color]::FromArgb(0, 128, 0)
            }
            else {
                $statusItem.Text = [char]0x25CB + ' Stopped'   # hollow circle
                $statusItem.ForeColor = [System.Drawing.Color]::Gray
            }
            $portText = $(if ($p.Debug -and $null -ne $p.DebugPort) { [string]$p.DebugPort } else { '-' })
            [void]$item.SubItems.Add($portText)
            [void]$item.SubItems.Add($p.DataDir)
            [void]$script:GuiList.Items.Add($item)
            if ($null -ne $selectedName -and $p.Name -ieq $selectedName) { $item.Selected = $true }
        }
        if ($null -ne $script:GuiStatusLabel) {
            $script:GuiStatusLabel.Text = ("{0} profile(s), {1} running.  Config: {2}" -f @($script:GuiConfig.Profiles).Count, $runningCount, (Get-CFConfigPath))
        }
    }
    finally {
        $script:GuiList.EndUpdate()
    }
}

function Show-CFMessage {
    param([string]$Text, [string]$Title = 'ChromeFleet', [string]$Icon = 'Information')
    [void][System.Windows.Forms.MessageBox]::Show($Text, $Title, [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::$Icon)
}

function Show-CFAddDialog {
    $form = New-Object System.Windows.Forms.Form
    $form.Text = 'Add Profile'
    $form.Size = New-Object System.Drawing.Size(430, 300)
    $form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterParent
    $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false

    $lblName = New-Object System.Windows.Forms.Label
    $lblName.Text = 'Profile name (becomes its folder name):'
    $lblName.Location = New-Object System.Drawing.Point(16, 14)
    $lblName.AutoSize = $true
    $form.Controls.Add($lblName)

    $txtName = New-Object System.Windows.Forms.TextBox
    $txtName.Location = New-Object System.Drawing.Point(16, 36)
    $txtName.Size = New-Object System.Drawing.Size(380, 23)
    $form.Controls.Add($txtName)

    $chkDebug = New-Object System.Windows.Forms.CheckBox
    $chkDebug.Text = 'Enable remote debugging (needed for automation tools)'
    $chkDebug.Checked = $true
    $chkDebug.Location = New-Object System.Drawing.Point(16, 72)
    $chkDebug.AutoSize = $true
    $form.Controls.Add($chkDebug)

    $lblPort = New-Object System.Windows.Forms.Label
    $lblPort.Text = 'Debug port (blank = auto-assign):'
    $lblPort.Location = New-Object System.Drawing.Point(16, 104)
    $lblPort.AutoSize = $true
    $form.Controls.Add($lblPort)

    $txtPort = New-Object System.Windows.Forms.TextBox
    $txtPort.Location = New-Object System.Drawing.Point(16, 126)
    $txtPort.Size = New-Object System.Drawing.Size(120, 23)
    $form.Controls.Add($txtPort)

    $lblUrls = New-Object System.Windows.Forms.Label
    $lblUrls.Text = 'Start URLs, comma-separated (optional):'
    $lblUrls.Location = New-Object System.Drawing.Point(16, 162)
    $lblUrls.AutoSize = $true
    $form.Controls.Add($lblUrls)

    $txtUrls = New-Object System.Windows.Forms.TextBox
    $txtUrls.Location = New-Object System.Drawing.Point(16, 184)
    $txtUrls.Size = New-Object System.Drawing.Size(380, 23)
    $form.Controls.Add($txtUrls)

    $btnOk = New-Object System.Windows.Forms.Button
    $btnOk.Text = 'Add'
    $btnOk.Location = New-Object System.Drawing.Point(236, 224)
    $btnOk.Size = New-Object System.Drawing.Size(75, 27)
    $form.Controls.Add($btnOk)

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = 'Cancel'
    $btnCancel.Location = New-Object System.Drawing.Point(321, 224)
    $btnCancel.Size = New-Object System.Drawing.Size(75, 27)
    $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $form.Controls.Add($btnCancel)
    $form.CancelButton = $btnCancel
    $form.AcceptButton = $btnOk

    $btnOk.Add_Click({
        $portValue = 0
        if (-not [string]::IsNullOrWhiteSpace($txtPort.Text)) {
            $parsed = 0
            if (-not [int]::TryParse($txtPort.Text.Trim(), [ref]$parsed) -or $parsed -le 0 -or $parsed -gt 65535) {
                Show-CFMessage -Text 'The port must be a number between 1 and 65535, or blank for auto-assign.' -Icon 'Warning'
                $form.DialogResult = [System.Windows.Forms.DialogResult]::None
                return
            }
            $portValue = $parsed
        }
        $urls = @()
        if (-not [string]::IsNullOrWhiteSpace($txtUrls.Text)) { $urls = @($txtUrls.Text -split ',' | ForEach-Object { $_.Trim() }) }
        $result = Add-CFProfile -Config $script:GuiConfig -Name $txtName.Text -DebugEnabled ([bool]$chkDebug.Checked) -RequestedPort $portValue -StartUrls $urls
        if ($result.Ok) {
            $form.DialogResult = [System.Windows.Forms.DialogResult]::OK
            $form.Close()
        }
        else {
            Show-CFMessage -Text $result.Message -Icon 'Warning'
            $form.DialogResult = [System.Windows.Forms.DialogResult]::None
        }
    })

    return $form.ShowDialog()
}

function Invoke-CFGUI {
    # WinForms needs an STA thread; relaunch ourselves if we are not in one.
    if ([System.Threading.Thread]::CurrentThread.ApartmentState -ne [System.Threading.ApartmentState]::STA) {
        if (-not [string]::IsNullOrWhiteSpace($PSCommandPath)) {
            Start-Process -FilePath 'powershell.exe' -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -STA -File "' + $PSCommandPath + '"')
            return
        }
    }

    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    [System.Windows.Forms.Application]::EnableVisualStyles()

    $script:GuiConfig = Read-CFConfig

    $form = New-Object System.Windows.Forms.Form
    $form.Text = 'ChromeFleet - Chrome Instance Manager'
    $form.Size = New-Object System.Drawing.Size(800, 520)
    $form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
    $form.MinimumSize = New-Object System.Drawing.Size(640, 420)

    $list = New-Object System.Windows.Forms.ListView
    $list.View = [System.Windows.Forms.View]::Details
    $list.FullRowSelect = $true
    $list.GridLines = $true
    $list.MultiSelect = $false
    $list.Dock = [System.Windows.Forms.DockStyle]::Fill
    [void]$list.Columns.Add('Profile', 170)
    [void]$list.Columns.Add('Status', 110)
    [void]$list.Columns.Add('Debug Port', 90)
    [void]$list.Columns.Add('Data Directory', 400)
    $form.Controls.Add($list)
    $script:GuiList = $list

    $panel = New-Object System.Windows.Forms.FlowLayoutPanel
    $panel.Dock = [System.Windows.Forms.DockStyle]::Top
    $panel.Height = 46
    $panel.Padding = New-Object System.Windows.Forms.Padding(8, 8, 0, 0)
    $form.Controls.Add($panel)

    $statusLabel = New-Object System.Windows.Forms.Label
    $statusLabel.Dock = [System.Windows.Forms.DockStyle]::Bottom
    $statusLabel.Height = 22
    $statusLabel.Padding = New-Object System.Windows.Forms.Padding(8, 4, 0, 0)
    $form.Controls.Add($statusLabel)
    $script:GuiStatusLabel = $statusLabel

    $footer = New-Object System.Windows.Forms.Label
    $footer.Text = 'Built by Leads Reactivator Pro - leadsreactivatorpro.com'
    $footer.Dock = [System.Windows.Forms.DockStyle]::Bottom
    $footer.Height = 20
    $footer.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
    $footer.Padding = New-Object System.Windows.Forms.Padding(0, 0, 8, 0)
    $footer.ForeColor = [System.Drawing.Color]::Gray
    $form.Controls.Add($footer)

    $makeButton = {
        param([string]$Text)
        $b = New-Object System.Windows.Forms.Button
        $b.Text = $Text
        $b.AutoSize = $true
        $b.Height = 30
        $b.Margin = New-Object System.Windows.Forms.Padding(0, 0, 8, 0)
        return $b
    }

    $btnLaunch = & $makeButton 'Launch'
    $btnLaunch.Add_Click({
        $name = Get-CFSelectedProfileName
        if ($null -eq $name) { Show-CFMessage -Text 'Select a profile first.'; return }
        $result = Start-CFProfile -Config $script:GuiConfig -Name $name
        if (-not $result.Ok) { Show-CFMessage -Text $result.Message -Icon 'Warning' }
        Start-Sleep -Milliseconds 600
        Refresh-CFList
    })
    $panel.Controls.Add($btnLaunch)

    $btnClose = & $makeButton 'Close'
    $btnClose.Add_Click({
        $name = Get-CFSelectedProfileName
        if ($null -eq $name) { Show-CFMessage -Text 'Select a profile first.'; return }
        $result = Stop-CFProfile -Config $script:GuiConfig -Name $name
        if (-not $result.Ok) { Show-CFMessage -Text $result.Message -Icon 'Warning' }
        Refresh-CFList
    })
    $panel.Controls.Add($btnClose)

    $btnLaunchAll = & $makeButton 'Launch All'
    $btnLaunchAll.Add_Click({
        $errors = @()
        foreach ($p in @($script:GuiConfig.Profiles)) {
            $result = Start-CFProfile -Config $script:GuiConfig -Name $p.Name
            if (-not $result.Ok) { $errors += $result.Message }
        }
        if ($errors.Count -gt 0) { Show-CFMessage -Text ($errors -join "`r`n") -Icon 'Warning' }
        Start-Sleep -Milliseconds 600
        Refresh-CFList
    })
    $panel.Controls.Add($btnLaunchAll)

    $btnAdd = & $makeButton 'Add Profile'
    $btnAdd.Add_Click({
        [void](Show-CFAddDialog)
        Refresh-CFList
    })
    $panel.Controls.Add($btnAdd)

    $btnRemove = & $makeButton 'Remove Profile'
    $btnRemove.Add_Click({
        $name = Get-CFSelectedProfileName
        if ($null -eq $name) { Show-CFMessage -Text 'Select a profile first.'; return }
        $profile = Get-CFProfile -Config $script:GuiConfig -Name $name
        if ($null -eq $profile) { Refresh-CFList; return }
        if (@(Get-CFProfileProcesses -Profile $profile).Count -gt 0) {
            Show-CFMessage -Text "'$name' is running. Close it before removing the profile." -Icon 'Warning'
            return
        }
        $answer = [System.Windows.Forms.MessageBox]::Show(
            "Remove profile '$name' from ChromeFleet?`r`n`r`nIts folder and data will stay on disk.",
            'Remove Profile', [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
        if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }
        $deleteAnswer = [System.Windows.Forms.MessageBox]::Show(
            "Also permanently delete the profile folder and ALL of its data?`r`n`r`n$($profile.DataDir)`r`n`r`nThis deletes sign-ins, cookies, history and extensions for this profile. It cannot be undone.",
            'Delete Profile Data?', [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Warning,
            [System.Windows.Forms.MessageBoxDefaultButton]::Button2)
        $result = Remove-CFProfile -Config $script:GuiConfig -Name $name -DeleteData ($deleteAnswer -eq [System.Windows.Forms.DialogResult]::Yes)
        if (-not $result.Ok) { Show-CFMessage -Text $result.Message -Icon 'Warning' }
        Refresh-CFList
    })
    $panel.Controls.Add($btnRemove)

    $btnFolder = & $makeButton 'Open Profiles Folder'
    $btnFolder.Add_Click({
        Assert-CFDirectory -Path (Get-CFProfilesRoot)
        Start-Process -FilePath 'explorer.exe' -ArgumentList ('"' + (Get-CFProfilesRoot) + '"')
    })
    $panel.Controls.Add($btnFolder)

    $btnRefresh = & $makeButton 'Refresh'
    $btnRefresh.Add_Click({ Refresh-CFList })
    $panel.Controls.Add($btnRefresh)

    $list.Add_DoubleClick({
        $name = Get-CFSelectedProfileName
        if ($null -eq $name) { return }
        $result = Start-CFProfile -Config $script:GuiConfig -Name $name
        if (-not $result.Ok) { Show-CFMessage -Text $result.Message -Icon 'Warning' }
        Start-Sleep -Milliseconds 600
        Refresh-CFList
    })

    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 3000
    $timer.Add_Tick({ Refresh-CFList })
    $timer.Start()

    Refresh-CFList
    [void]$form.ShowDialog()
    $timer.Stop()
}

# ---------------------------------------------------------------------------
# Entry point. CHROMEFLEET_NO_MAIN=1 lets tests dot-source the functions
# without launching anything.
# ---------------------------------------------------------------------------

if ($env:CHROMEFLEET_NO_MAIN -ne '1') {
    if ([string]::IsNullOrWhiteSpace($Action)) {
        Invoke-CFGUI
    }
    else {
        Invoke-CFCli
    }
}
