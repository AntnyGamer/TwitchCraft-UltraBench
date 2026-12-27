# TwitchCraft UltraBench 1.0
# Windows PowerShell 5.1, x64 or x86. No admin rights, SDK or external packages required.
# Monitors existing processes or processes explicitly started by this script.
# Never kills processes or sends Twitch / Minecraft commands.
[CmdletBinding()]
param(
    [ValidateSet('Menu','Attach','Launch','Startup','Compare')][string]$Mode = 'Menu',
    [string]$Exe = '',
    [ValidateRange(1,1440)][int]$Minutes = 15,
    [ValidateRange(0.5,10)][double]$IntervalSeconds = 1,
    [ValidateRange(1,30)][int]$Repeats = 7,
    [string]$Baseline = '',
    [string]$Candidate = '',
    [ValidateRange(0,2147483647)][int]$TargetPid = 0,
    [ValidateRange(0,2147483647)][int]$JavaPid = 0,
    [string]$Scenario = '',
    [ValidateSet('Manual','Synthetic')][string]$WorkloadSource = 'Manual',
    [ValidateSet('FourPhase','Fixed')][string]$PhaseMode = 'FourPhase',
    [switch]$NoReportOpen,
    [string]$StartSignalFile = '',
    [string]$OutputFolder = '',
    [string]$FinishSignalFile = '',
    [string]$PauseAfterCaseFile = ''
)

Set-StrictMode -Version 2
. (Join-Path $PSScriptRoot 'BenchValidation.ps1')
$ErrorActionPreference = 'Stop'
$script:ToolVersion = '1.0'
$script:Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$script:OutRoot = Join-Path $script:Root 'Results'
[void][System.IO.Directory]::CreateDirectory($script:OutRoot)
$script:Cores = [Environment]::ProcessorCount
$script:History = @{}
$script:NativeAvailable = $false
$script:Warnings = New-Object 'System.Collections.Generic.List[string]'

try {
    if (-not ('TCBWin32' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class TCBWin32 {
    [StructLayout(LayoutKind.Sequential)]
    public struct IoCounters {
        public ulong ReadOperationCount;
        public ulong WriteOperationCount;
        public ulong OtherOperationCount;
        public ulong ReadTransferCount;
        public ulong WriteTransferCount;
        public ulong OtherTransferCount;
    }
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool GetProcessIoCounters(IntPtr processHandle, out IoCounters counters);
    [DllImport("kernel32.dll")]
    public static extern void SetLastError(uint errorCode);
    [DllImport("user32.dll", SetLastError = true)]
    public static extern IntPtr SendMessageTimeout(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam, uint flags, uint timeout, out IntPtr result);
    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool IsWindowVisible(IntPtr hwnd);
}
'@ -ErrorAction Stop | Out-Null
    }
    $script:NativeAvailable = $true
} catch {
    [void]$script:Warnings.Add('Win32 interop was unavailable: I/O and UI-response measurements are missing. ' + $_.Exception.Message)
}

# Host CPU counters use a cheap native call, not registry performance counters.
try {
    if (-not ('TCBHostTimes' -as [type])) {
        Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public static class TCBHostTimes { [DllImport("kernel32.dll")] [return:MarshalAs(UnmanagedType.Bool)] public static extern bool GetSystemTimes(out long idle,out long kernel,out long user); }' -ErrorAction Stop
    }
} catch { [void]$script:Warnings.Add('Host CPU context unavailable: '+$_.Exception.Message) }
$script:HostCpuPrevious=$null
function Get-HostCpuContext {
    try {
        $idle=0L;$kernel=0L;$user=0L
        if(-not [TCBHostTimes]::GetSystemTimes([ref]$idle,[ref]$kernel,[ref]$user)){return $null}
        $total=$kernel+$user;$old=$script:HostCpuPrevious;$script:HostCpuPrevious=@{Idle=$idle;Total=$total}
        if($null -eq $old -or $total -le $old.Total){return $null}
        return [Math]::Min(100.0,[Math]::Max(0.0,100.0*(($total-$old.Total)-($idle-$old.Idle))/($total-$old.Total)))
    } catch {return $null}
}
function Write-Info([string]$Message) { Write-Host $Message -ForegroundColor Cyan }
function Write-Warn([string]$Message) { Write-Host $Message -ForegroundColor Yellow }
# Preserve the full numeric values in CSV/JSON, even when callers previously
# requested display rounding. Display precision is handled separately below.
function Round-Optional($Value, [int]$Digits = 15) {
    if ($null -eq $Value -or [double]::IsNaN([double]$Value) -or [double]::IsInfinity([double]$Value)) { return $null }
    return [double]$Value
}
function Format-Measure($Value, [int]$Digits = 3) {
    if ($null -eq $Value) { return 'n/a' }
    try {
        $n = [double]$Value
        if ([double]::IsNaN($n) -or [double]::IsInfinity($n)) { return 'n/a' }
        return $n.ToString(('F' + [Math]::Min(3, [Math]::Max(0, $Digits))), [Globalization.CultureInfo]::InvariantCulture)
    } catch { return 'n/a' }
}
function Choose-File([string]$Filter, [string]$Title) {
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        $picker = New-Object System.Windows.Forms.OpenFileDialog
        $picker.Title = $Title
        $picker.Filter = $Filter
        $picker.CheckFileExists = $true
        if ($picker.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { return $picker.FileName }
    } catch { Write-Warn ('File picker unavailable: ' + $_.Exception.Message) }
    return (Read-Host 'Paste the full path, or leave blank to cancel').Trim([char[]]@('"', ' '))
}
function Resolve-Exe([string]$File) {
    if ([string]::IsNullOrWhiteSpace($File)) { $File = Choose-File 'TwitchCraft (TwitchCraft.exe)|TwitchCraft.exe|Executables (*.exe)|*.exe' 'Choose the TwitchCraft.exe you want to benchmark' }
    $File = $File.Trim([char[]]@('"', ' '))
    if (-not (Test-Path -LiteralPath $File -PathType Leaf)) { throw 'Executable not found. No benchmark started.' }
    if ([System.IO.Path]::GetExtension($File) -ine '.exe') { throw 'Choose a Windows .exe file.' }
    $item = Get-Item -LiteralPath $File
    if ($item.Name -ine 'TwitchCraft.exe') {
        Write-Warn "Selected executable is $($item.Name), not TwitchCraft.exe."
        if ((Read-Host 'Continue anyway? (y/N)') -notmatch '^(y|yes)$') { throw 'Cancelled.' }
    }
    return $item.FullName
}
function New-RunFolder([string]$Label) {
    if ($OutputFolder) {
        $custom=[IO.Path]::GetFullPath($OutputFolder)
        if (Test-Path -LiteralPath $custom) { throw 'Explicit output folder already exists; refusing to overwrite any previous result.' }
        [void][IO.Directory]::CreateDirectory($custom)
        return $custom
    }
    $time = Get-Date -Format 'yyyyMMdd_HHmmss'
    $folder = Join-Path $script:OutRoot ("${time}_${Label}_" + [Guid]::NewGuid().ToString('N').Substring(0,6))
    [void][System.IO.Directory]::CreateDirectory($folder)
    return $folder
}
function Get-BinaryFingerprint([string]$File) {
    if ([string]::IsNullOrWhiteSpace($File) -or -not (Test-Path -LiteralPath $File -PathType Leaf)) { return $null }
    try {
        $dir = [System.IO.Path]::GetDirectoryName($File)
        $files = @(Get-ChildItem -LiteralPath $dir -File -ErrorAction Stop |
            Where-Object { $_.Extension -in @('.exe','.dll') -or $_.Name -match '\.(deps|runtimeconfig)\.json$' })
        $runtimeDir=Join-Path $dir 'runtimes'
        if (Test-Path -LiteralPath $runtimeDir -PathType Container) {
            $files += @(Get-ChildItem -LiteralPath $runtimeDir -Recurse -File -ErrorAction Stop |
                Where-Object { $_.Extension -in @('.dll','.exe') })
        }
        if ($files.Count -gt 1024) { return $null }
        $lines=New-Object 'System.Collections.Generic.List[string]'
        foreach ($item in @($files | Sort-Object FullName)) {
            $relative=$item.FullName.Substring($dir.Length).TrimStart([char[]]@('\','/')).ToLowerInvariant()
            $hash=(Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash
            $lines.Add($relative+' | '+$hash)
        }
        $bytes=[Text.Encoding]::UTF8.GetBytes(($lines -join "`n"))
        $digest=[Security.Cryptography.SHA256]::Create()
        try { return ([BitConverter]::ToString($digest.ComputeHash($bytes))).Replace('-','') }
        finally { $digest.Dispose() }
    } catch { return $null }
}
function Get-EnvironmentData([string]$File = '') {
    $cpu = $null; $os = $null; $ram = $null
    try { $processor = Get-CimInstance Win32_Processor | Select-Object -First 1; $cpu=$processor.Name } catch { $processor=$null }
    try { $os = Get-CimInstance Win32_OperatingSystem | Select-Object -First 1 } catch {}
    $power = ''
    try { $power = ((powercfg /getactivescheme 2>$null) -join ' ').Trim() } catch {}
    $v = ''; $hash = ''; $sizeBytes = $null
    if ($File -and (Test-Path -LiteralPath $File)) {
        try { $v = (Get-Item -LiteralPath $File).VersionInfo.FileVersion } catch {}
        try { $hash = (Get-FileHash -LiteralPath $File -Algorithm SHA256).Hash } catch {}
        try { $sizeBytes = (Get-Item -LiteralPath $File).Length } catch {}
    }
    if ($null -ne $os) { $ram = Round-Optional ($os.TotalVisibleMemorySize / 1024) 0 }
    return [pscustomobject]@{
        CpuModel = $cpu; LogicalProcessors = $script:Cores
        TotalRamMB = $ram; OsName = $(if ($null -ne $os) { $os.Caption } else { '' })
        OsBuild = $(if ($null -ne $os) { $os.BuildNumber } else { '' })
        PowerPlan = $power
        ProcessorMaxClockMHz=$(if($null -ne $processor){$processor.MaxClockSpeed}else{$null})
        ProcessorReportedClockMHz=$(if($null -ne $processor){$processor.CurrentClockSpeed}else{$null})
        FreeRamMB=$(if($null -ne $os){$os.FreePhysicalMemory/1024.0}else{$null})
        ThermalThrottlingVerified=$false
        ToolVersion = $script:ToolVersion
        File = $File; FileVersion = $v; Sha256 = $hash; ExeSizeBytes = $sizeBytes
        BinaryFingerprint = $(if ($File) { Get-BinaryFingerprint $File } else { $null })
        CollectedUtc = [DateTime]::UtcNow.ToString('o')
    }
}
function Get-ProcessById([int]$PidValue) {
    try { return [System.Diagnostics.Process]::GetProcessById($PidValue) } catch { return $null }
}
function Get-ProcessStartTicks([int]$PidValue) {
    $proc = Get-ProcessById $PidValue
    if ($null -eq $proc) { return 0L }
    try { return [long]$proc.StartTime.ToUniversalTime().Ticks }
    catch { return 0L }
    finally { $proc.Dispose() }
}
function Get-JavaChildren([int]$RootPid, [long]$RootStartTicks) {
    # Use a CIM process/parent snapshot and check exact process birth times.
    # Return a typed result to distinguish an empty tree from a failed query.
    try { $all = @(Get-CimInstance Win32_Process -Property ProcessId,ParentProcessId,Name -ErrorAction Stop) }
    catch { return [pscustomobject]@{Success=$false;Java=@();Error=$_.Exception.Message} }
    $byParent = @{}
    foreach ($item in $all) {
        $parentId = [int]$item.ParentProcessId
        if (-not $byParent.ContainsKey($parentId)) {
            $byParent[$parentId] = New-Object 'System.Collections.Generic.List[object]'
        }
        $byParent[$parentId].Add($item)
    }
    $queue = New-Object 'System.Collections.Generic.Queue[object]'
    $queue.Enqueue([pscustomobject]@{Pid=$RootPid;Start=$RootStartTicks})
    $seen = New-Object 'System.Collections.Generic.HashSet[int]'
    [void]$seen.Add($RootPid)
    $children = New-Object 'System.Collections.Generic.List[object]'
    while ($queue.Count -gt 0 -and $seen.Count -le 128) {
        $parent = $queue.Dequeue()
        if (-not $byParent.ContainsKey([int]$parent.Pid)) { continue }
        foreach ($child in $byParent[[int]$parent.Pid]) {
            $id = [int]$child.ProcessId
            if (-not $seen.Add($id)) { continue }
            $created = Get-ProcessStartTicks $id
            if ($created -le 0 -or ($parent.Start -gt 0 -and $created -lt $parent.Start)) { continue }
            $queue.Enqueue([pscustomobject]@{Pid=$id;Start=$created})
            if ($child.Name -match '^javaw?\.exe$') {
                $children.Add([pscustomobject]@{Pid=$id;Start=$created})
            }
        }
    }
    return [pscustomobject]@{Success=$true;Java=$children.ToArray();Error=''}
}
function Get-Ping([IntPtr]$Handle) {
    if (-not $script:NativeAvailable -or $Handle -eq [IntPtr]::Zero) { return [pscustomobject]@{Ms=$null;Ok=$null} }
    $reply = [IntPtr]::Zero
    $clock = [Diagnostics.Stopwatch]::StartNew()
    try {
        # Windows documents that SendMessageTimeout may not update the last error.
        # Clear it first so an unrelated stale error cannot corrupt classification.
        [TCBWin32]::SetLastError(0)
        # WM_NULL; SMTO_BLOCK + SMTO_ABORTIFHUNG; timeout = 200 ms.
        $result = [TCBWin32]::SendMessageTimeout($Handle, 0, [IntPtr]::Zero, [IntPtr]::Zero, 3, 200, [ref]$reply)
        $clock.Stop()
        if ($result -eq [IntPtr]::Zero) {
            # Only ERROR_TIMEOUT (1460) is counted as a timeout. Other failures
            # and an unset LastError are unknown, not proof of an unresponsive UI.
            $errorCode = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
            if ($errorCode -eq 1460) { return [pscustomobject]@{Ms=$null;Ok=$false} }
            return [pscustomobject]@{Ms=$null;Ok=$null}
        }
        return [pscustomobject]@{Ms=$clock.Elapsed.TotalMilliseconds; Ok=$true}
    } catch { return [pscustomobject]@{Ms=$null;Ok=$null} }
}
function Read-ProcessSample([int]$PidValue, [double]$AtSeconds, [long]$ExpectedStartTicks = 0, [switch]$SkipAuxiliary) {
    $proc = Get-ProcessById $PidValue
    if ($null -eq $proc) { return $null }
    try {
        $proc.Refresh()
        if ($proc.HasExited) { return $null }
        $startTicks = 0L
        try { $startTicks = [long]$proc.StartTime.ToUniversalTime().Ticks } catch {}
        if ($ExpectedStartTicks -gt 0 -and $startTicks -ne $ExpectedStartTicks) { return $null }
        $cpuTicks = [long]$proc.TotalProcessorTime.Ticks
        $cpuReadTimestamp = [Diagnostics.Stopwatch]::GetTimestamp()
        $cpuMs = $cpuTicks / 10000.0
        $workingBytes = [long]$proc.WorkingSet64
        $privateBytes = [long]$proc.PrivateMemorySize64
        $workingMB = $workingBytes / 1MB
        $privateMB = $privateBytes / 1MB
        # Optional counters must never suppress valid CPU/RAM measurements.
        $threads=$null; $handles=$null; $handle=[IntPtr]::Zero; $main=[IntPtr]::Zero
        if (-not $SkipAuxiliary) {
            try { $threads=$proc.Threads.Count } catch {}
            try { $handles=$proc.HandleCount } catch {}
            try { $main=$proc.MainWindowHandle } catch {}
        }
        if ($script:NativeAvailable) { try { $handle=$proc.Handle } catch {} }
        $readBytes = $null; $writeBytes = $null
        if ($script:NativeAvailable -and $handle -ne [IntPtr]::Zero) {
            try {
                $io = New-Object TCBWin32+IoCounters
                if ([TCBWin32]::GetProcessIoCounters($handle, [ref]$io)) {
                    $readBytes = [double]$io.ReadTransferCount
                    $writeBytes = [double]$io.WriteTransferCount
                }
            } catch {}
        }
        $key = "${PidValue}:$startTicks"
        $cpuCore = $null; $readRate = $null; $writeRate = $null
        if ($script:History.ContainsKey($key)) {
            $old = $script:History[$key]
            $deltaS = ($cpuReadTimestamp - $old.T) / [double][Diagnostics.Stopwatch]::Frequency
            if ($deltaS -gt 0.01) {
                $cpuCore = [Math]::Max(0.0, (($cpuMs - $old.Cpu) / (1000.0 * $deltaS)) * 100.0)
                if ($null -ne $readBytes -and $null -ne $old.Read) { $readRate = [Math]::Max(0.0, ($readBytes - $old.Read) / (1MB * $deltaS)) }
                if ($null -ne $writeBytes -and $null -ne $old.Write) { $writeRate = [Math]::Max(0.0, ($writeBytes - $old.Write) / (1MB * $deltaS)) }
            }
        }
        $script:History[$key] = @{T=$cpuReadTimestamp;Cpu=$cpuMs;Read=$readBytes;Write=$writeBytes}
        return [pscustomobject]@{
            Pid = $PidValue; Name = $proc.ProcessName; StartUtcTicks=$startTicks
            CpuCores = $cpuCore; CpuMachine = $(if ($null -ne $cpuCore) { $cpuCore / $script:Cores } else { $null })
            WorkingMB = $workingMB; PrivateMB = $privateMB
            WorkingBytes = $workingBytes; PrivateBytes = $privateBytes; CpuTimeTicks = $cpuTicks
            CpuReadMonotonicTicks = $cpuReadTimestamp
            Threads = $threads; Handles = $handles
            ReadMBs = $readRate; WriteMBs = $writeRate; MainWindow = $main
        }
    } catch { return $null }
    finally { $proc.Dispose() }
}
function Sum-CompleteField($Objects, [string]$Property) {
    $total = 0.0
    $found = $false
    foreach ($item in $Objects) {
        if ($null -eq $item -or $null -eq $item.$Property) { return $null }
        $total += [double]$item.$Property
        $found = $true
    }
    if (-not $found) { return $null }
    return $total
}
function Get-Metric($Samples, [string]$Field) {
    $arr=[System.Collections.Generic.List[double]]::new()
    foreach($sample in $Samples){
        $value=$sample.$Field
        if($null -ne $value){$arr.Add([double]$value)}
    }
    if ($arr.Count -eq 0) { return [pscustomobject]@{Count=0;Mean=$null;Median=$null;P95=$null;P99=$null;Max=$null;Min=$null} }
    $arr.Sort()
    $sum=0.0; foreach ($x in $arr) { $sum += $x }
    $mid=[int][Math]::Floor($arr.Count/2)
    $median= $(if ($arr.Count%2 -eq 1) { $arr[$mid] } else { ($arr[$mid - 1]+$arr[$mid])/2 })
    $p95Index=[int][Math]::Ceiling($arr.Count*0.95)-1
    $p95=$arr[$p95Index]
    $p99=$arr[[int][Math]::Ceiling($arr.Count*0.99)-1]
    return [pscustomobject]@{
        Count=$arr.Count;Mean=(Round-Optional ($sum/$arr.Count));Median=(Round-Optional $median)
        P95=(Round-Optional $p95);P99=(Round-Optional $p99);Max=(Round-Optional $arr[-1]);Min=(Round-Optional $arr[0])
    }
}
# CPU percent averaged over the actually observed elapsed span. This avoids
# bias from uneven sample intervals in arithmetic averages of per-sample rates.
# Compute the average over the first and last VALID process CPU counter observations.
# Report the fraction of the requested measured period represented by these
# endpoints; a partial run must not masquerade as a full-duration CPU average.
function Get-TimeWeightedAppCpuResult($Samples, [double]$MeasuredSeconds) {
    $valid = @($Samples | Where-Object {
        $null -ne $_.AppCpuTimeTicks -and $null -ne $_.AppCpuReadMonotonicTicks -and
        [double]$_.AppCpuReadMonotonicTicks -gt 0
    })
    if ($valid.Count -lt 2) {
        return [pscustomobject]@{Value=$null;CoverageSeconds=0.0;CoveragePct=0.0;CounterPairs=$valid.Count}
    }
    $first=$valid[0]; $last=$valid[$valid.Count-1]
    $dt=([double]$last.AppCpuReadMonotonicTicks-[double]$first.AppCpuReadMonotonicTicks) / [double][Diagnostics.Stopwatch]::Frequency
    $cpuTicks=[double]$last.AppCpuTimeTicks-[double]$first.AppCpuTimeTicks
    if ($dt -le 0 -or $cpuTicks -lt 0) {
        return [pscustomobject]@{Value=$null;CoverageSeconds=0.0;CoveragePct=0.0;CounterPairs=$valid.Count}
    }
    $coverage=if ($MeasuredSeconds -gt 0) {100.0*$dt/$MeasuredSeconds} else {0.0}
    return [pscustomobject]@{
        Value=($cpuTicks / 10000000.0 / $dt) * 100.0
        CoverageSeconds=$dt
        CoveragePct=[Math]::Min(100.0,[Math]::Max(0.0,$coverage))
        CounterPairs=$valid.Count
    }
}
function Get-Phase([double]$Seconds, [double]$Total) {
    $fraction=$Seconds / $Total
    if ($fraction -lt .20) { return 'Idle / baseline' }
    if ($fraction -lt .55) { if($WorkloadSource -eq 'Synthetic'){return 'Normal command workload'}; return 'Normal gameplay' }
    if ($fraction -lt .85) { return 'Peak workload' }
    return 'Recovery'
}
function Console-Keys {
    try {
        if ([Console]::KeyAvailable) {
            $key = [Console]::ReadKey($true)
            return $key.KeyChar.ToString().ToLowerInvariant()
        }
    } catch {}
    return ''
}
function New-Event([string]$Type, [string]$Detail, [double]$Seconds) {
    return [pscustomobject]@{Utc=[DateTime]::UtcNow.ToString('o');ElapsedS=(Round-Optional $Seconds);Type=$Type;Detail=$Detail}
}
function Monitor-App([int]$RootPid, [int]$RunMinutes, [double]$Interval, [bool]$OwnLaunch, [string]$AppExe) {
    if($FinishSignalFile -and (Test-Path -LiteralPath $FinishSignalFile)){
        throw 'Monitor finish signal already exists. Start this attempt with a fresh signal path.'
    }
    $expectedSamples=[Math]::Ceiling($RunMinutes*60.0/$Interval)
    if ($expectedSamples -gt 25000) {
        throw 'Duration/interval would generate over 25,000 in-memory samples. Increase the sampling interval or shorten the test.'
    }
    $folder = New-RunFolder 'monitor'
    if($WorkloadSource -ne 'Synthetic' -and -not $OwnLaunch){[void](Assert-BenchSpace $folder)}
    Write-Info "Output: $folder"
    if ($WorkloadSource -ne 'Synthetic') { Write-Warn 'This monitor does not generate load. Use actual TwitchCraft gameplay/commands during Normal and Peak phases.' }
    if ($WorkloadSource -ne 'Synthetic') { Write-Warn 'Make a BACKUP of your Minecraft world before aggressive command testing.' }
    if($PauseAfterCaseFile){Write-Host 'Press M to mark an event or Q to save this case and pause the suite.'}
    else {Write-Host 'Press M to mark an event or Q to stop monitoring.'}
    $metadata = Get-EnvironmentData $AppExe
    $started = [DateTime]::UtcNow
    $samples=New-Object 'System.Collections.Generic.List[object]'
    $events=New-Object 'System.Collections.Generic.List[object]'
    $javaTracked = @{}
    $rootStartTicks = Get-ProcessStartTicks $RootPid
    $javaTargetTicks=0L
    if ($JavaPid -gt 0) {
        $requestedJava=Get-ProcessById $JavaPid
        if ($null -eq $requestedJava) { throw ('Java server PID '+$JavaPid+' is no longer running.') }
        try {
            if ($requestedJava.ProcessName -notmatch '^javaw?$') { throw ('PID '+$JavaPid+' is not java.exe or javaw.exe.') }
            $javaTargetTicks=[long]$requestedJava.StartTime.ToUniversalTime().Ticks
        } finally { $requestedJava.Dispose() }
        if ($javaTargetTicks -le 0) { throw 'Cannot verify selected Java process creation time; refusing an ambiguous Java measurement.' }
        Write-Info ('Tracking explicitly selected Java server PID '+$JavaPid+' (birth ticks '+$javaTargetTicks+').')
        $descendants=Get-JavaChildren $JavaPid $javaTargetTicks
        if($descendants.Success -and @($descendants.Java).Count -gt 0) {
            throw ('Selected Java PID is a launcher/ancestor with Java children. Select the actual JVM PID: '+((@($descendants.Java) | ForEach-Object {$_.Pid}) -join ', '))
        }
        [void]$script:Warnings.Add('The selected java.exe/javaw.exe process is operator-declared to be the Minecraft server; the tool cannot independently verify its workload or Java heap settings.')
    }
    if ($rootStartTicks -eq 0) { [void]$script:Warnings.Add('Could not verify TwitchCraft process creation time; PID reuse detection is limited.') }
    $script:History = @{}
    $script:HostCpuPrevious=$null
    if ($JavaPid -gt 0) { $javaTracked[[int]$JavaPid]=[long]$javaTargetTicks }
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $measureStartTimestamp=[Diagnostics.Stopwatch]::GetTimestamp()
    $measureEpochMs=[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    if ($StartSignalFile) {
        if (Test-Path -LiteralPath $StartSignalFile -PathType Leaf) { throw 'Start signal file already exists, refusing a stale start flag.' }
        [IO.File]::WriteAllText($StartSignalFile+'.tmp',(@{StartTimestamp=$measureStartTimestamp;EpochMs=$measureEpochMs;Frequency=[Diagnostics.Stopwatch]::Frequency} | ConvertTo-Json -Compress))
        [IO.File]::Move($StartSignalFile+'.tmp',$StartSignalFile)
    }
    $lengthS=$RunMinutes*60.0
    $nextSample=0.0; $lastDiscovery=-999.0; $lastPhase=''; $reason='Completed duration'
    $lastReport=-999.0; $discoveryFailures=0; $discoveryFailuresTotal=0; $readFailures=0
    $lastSampleTime=$null; $longSampleGaps=0; $maximumGap=0.0
    while ($clock.Elapsed.TotalSeconds -lt $lengthS) {
        $elapsed=$clock.Elapsed.TotalSeconds
        # An explicitly selected JVM stays pinned to its original PID and birth time.
        if ($JavaPid -le 0 -and $elapsed -ge $lastDiscovery + 5.0) {
            try { $snapshot = Get-JavaChildren $RootPid $rootStartTicks }
            catch { $snapshot=[pscustomobject]@{Success=$false;Java=@();Error=$_.Exception.Message} }
            if ($snapshot.Success) {
                $discoveryFailures=0
                $javaTracked = @{}
                foreach ($child in @($snapshot.Java)) {
                    if ($null -ne $child) { $javaTracked[[int]$child.Pid] = [long]$child.Start }
                }
            } else {
                $discoveryFailures++
                $discoveryFailuresTotal++
                if ($discoveryFailures -eq 1) {
                    $events.Add((New-Event 'Warning' 'Java discovery failed; reusing only previously verified child process IDs.' $elapsed))
                }
            }
            $lastDiscovery=$clock.Elapsed.TotalSeconds
        }
        # Correct elapsed time for query overhead before measuring CPU deltas.
        $elapsed=$clock.Elapsed.TotalSeconds
        $app = Read-ProcessSample $RootPid $elapsed $rootStartTicks
        if ($null -eq $app) {
            $check=Get-ProcessById $RootPid
            $currentStart=Get-ProcessStartTicks $RootPid
            $sameProcess=($null -ne $check -and $rootStartTicks -gt 0 -and $currentStart -eq $rootStartTicks)
            if ($null -ne $check) { $check.Dispose() }
            if ($sameProcess) {
                $readFailures++
                $events.Add((New-Event 'Missing sample' 'TwitchCraft metrics temporarily unavailable.' $elapsed))
                # Skip the missed slot. A retry must not trigger a catch-up sample.
                $now=$clock.Elapsed.TotalSeconds
                do { $nextSample += $Interval } while ($nextSample -le $now)
                if ($readFailures -lt 3 -and $nextSample -lt $lengthS) {
                    Start-Sleep -Milliseconds ([int][Math]::Ceiling(($nextSample-$now)*1000))
                    if ($clock.Elapsed.TotalSeconds -lt $lengthS) { continue }
                }
                $reason='Unable to read TwitchCraft process metrics'
            } else {
                $reason='TwitchCraft exited or could not be identified'
            }
            $events.Add((New-Event 'Exit/metrics error' $reason $elapsed))
            break
        }
        $readFailures=0
        $java=New-Object 'System.Collections.Generic.List[object]'
        foreach ($child in @($javaTracked.Keys)) {
            $detail = Read-ProcessSample ([int]$child) $elapsed ([long]$javaTracked[$child]) -SkipAuxiliary
            if ($null -ne $detail -and $detail.Name -match '^javaw?$') { $java.Add($detail) }
        }
        $phase=$(if ($PhaseMode -eq 'Fixed') { 'Fixed workload' } else { Get-Phase $elapsed $lengthS })
        $allJavaRead = $java.Count -eq $javaTracked.Count -and $discoveryFailures -eq 0
        if ($phase -ne $lastPhase) { $lastPhase=$phase; $events.Add((New-Event 'Phase' $phase $elapsed)); Write-Info "[$([Math]::Round($elapsed))s] Phase: $phase"; if($WorkloadSource -ne 'Synthetic'){try { [Console]::Beep(1000,125) } catch {}} }
        $ping=Get-Ping $app.MainWindow
        $sampleGap=$(if ($null -ne $lastSampleTime) { [Math]::Max(0.0, $elapsed-$lastSampleTime) } else { $null })
        if ($null -ne $sampleGap) {
            $maximumGap=[Math]::Max($maximumGap,$sampleGap)
            if ($sampleGap -gt $Interval*1.5) { $longSampleGaps++ }
        }
        $lastSampleTime=$elapsed
        $hostCpu=Get-HostCpuContext
        $backgroundCpu=$null
        if($null -ne $hostCpu -and $null -ne $app.CpuMachine -and $allJavaRead) {
            $javaMachine=Sum-CompleteField $java 'CpuMachine'
            if($null -ne $javaMachine){$backgroundCpu=[Math]::Max(0.0,$hostCpu-$app.CpuMachine-$javaMachine)}
        }
        $samples.Add([pscustomobject]@{
            Utc=[DateTime]::UtcNow.ToString('o');ElapsedS=$elapsed;SampleGapSeconds=$sampleGap;Phase=$phase
            HostCpuMachinePct=$hostCpu;BackgroundCpuMachinePctEstimate=$backgroundCpu
            AppPid=$RootPid;AppCpuCorePct=(Round-Optional $app.CpuCores);AppCpuMachinePct=(Round-Optional $app.CpuMachine)
            AppWorkingMB=$app.WorkingMB;AppPrivateMB=$app.PrivateMB
            AppWorkingBytes=$app.WorkingBytes;AppPrivateBytes=$app.PrivateBytes;AppCpuTimeTicks=$app.CpuTimeTicks;AppCpuReadMonotonicTicks=$app.CpuReadMonotonicTicks
            AppThreads=$app.Threads;AppHandles=$app.Handles
            AppReadMBs=(Round-Optional $app.ReadMBs);AppWriteMBs=(Round-Optional $app.WriteMBs)
            UiPingMs=$ping.Ms;UiResponsive=$ping.Ok
            JavaCount=$java.Count;JavaMetricsComplete=$allJavaRead
            JavaPid=$(if($allJavaRead -and $java.Count -eq 1){$java[0].Pid}else{$null})
            JavaStartUtcTicks=$(if($allJavaRead -and $java.Count -eq 1){$java[0].StartUtcTicks}else{$null})
            JavaCpuCorePct=$(if ($allJavaRead) {Round-Optional (Sum-CompleteField $java 'CpuCores')} else {$null})
            JavaCpuMachinePct=$(if ($allJavaRead) {Round-Optional (Sum-CompleteField $java 'CpuMachine')} else {$null})
            JavaWorkingMB=$(if ($allJavaRead) {Sum-CompleteField $java 'WorkingMB'} else {$null})
            JavaPrivateMB=$(if ($allJavaRead) {Sum-CompleteField $java 'PrivateMB'} else {$null})
            JavaCpuTimeTicks=$(if ($allJavaRead) {Sum-CompleteField $java 'CpuTimeTicks'} else {$null})
            JavaCpuReadMonotonicTicks=$(if ($allJavaRead -and $java.Count -eq 1) {$java[0].CpuReadMonotonicTicks} else {$null})
            JavaWorkingBytes=$(if ($allJavaRead) {Sum-CompleteField $java 'WorkingBytes'} else {$null})
            JavaPrivateBytes=$(if ($allJavaRead) {Sum-CompleteField $java 'PrivateBytes'} else {$null})
            JavaReadMBs=$(if ($allJavaRead) {Round-Optional (Sum-CompleteField $java 'ReadMBs')} else {$null})
            JavaWriteMBs=$(if ($allJavaRead) {Round-Optional (Sum-CompleteField $java 'WriteMBs')} else {$null})
        })
        if (($elapsed - $lastReport) -ge 15) {
            $lastReport=$elapsed
            $javaLabel=$(if (-not $allJavaRead) {'Java metrics unavailable'} elseif ($java.Count -eq 0) {'no Java process observed'} else {(Format-Measure (Sum-CompleteField $java 'WorkingMB'))+' MB resident'})
            $uiLabel=$(if ($null -eq $ping.Ok) {'unknown'} elseif ($ping.Ok) {'OK '+(Format-Measure $ping.Ms)+' ms'} else {'TIMEOUT'})
            Write-Host (" {0}s | App CPU {1} core% | resident {2} MB | private committed {3} MB | Java {4} | UI {5}" -f (Format-Measure $elapsed), (Format-Measure $app.CpuCores), (Format-Measure $app.WorkingMB), (Format-Measure $app.PrivateMB), $javaLabel, $uiLabel)
        }
        $key=Console-Keys
        if ($key -eq 'q') {
            if(-not $PauseAfterCaseFile){$reason='Stopped by user';$events.Add((New-Event 'Stop' $reason $elapsed));break}
            if(-not [IO.File]::Exists($PauseAfterCaseFile)){
                [IO.File]::Open($PauseAfterCaseFile,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::Read).Dispose()
                $events.Add((New-Event 'Pause requested' 'Pause after this case' $elapsed))
                Write-Info 'Pause requested. The suite will stop after saving this case.'
            }
        }
        if ($key -eq 'm') { $events.Add((New-Event 'Marker' 'Manual M key marker' $elapsed));Write-Info "Marker at $([Math]::Round($elapsed,1))s" }
        $nextSample += $Interval
        $remain=$nextSample - $clock.Elapsed.TotalSeconds
        if ($remain -gt 0.003) { Start-Sleep -Milliseconds ([int][Math]::Ceiling($remain*1000)) }
        else { $nextSample = $clock.Elapsed.TotalSeconds }
    }
    $clock.Stop()
    $finished=[DateTime]::UtcNow
    if($FinishSignalFile -and $reason -eq 'Completed duration'){
        # The app can exit after the last sample. Everything below uses saved counters.
        [IO.File]::Open($FinishSignalFile,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::Read).Dispose()
    }
    $list=$samples.ToArray()
    $timeouts=@($list | Where-Object { $null -ne $_.UiResponsive -and $_.UiResponsive -eq $false }).Count
    $uiObserved=@($list | Where-Object { $null -ne $_.UiResponsive }).Count
    $uiUnknown=$list.Count-$uiObserved
    $uiFailurePct=$(if ($uiObserved -gt 0) {Round-Optional (100.0*$timeouts/$uiObserved)} else {$null})
    $phases = New-Object 'System.Collections.Generic.List[object]'
    $normalPhase=if($WorkloadSource -eq 'Synthetic'){'Normal command workload'}else{'Normal gameplay'}
    $phaseNames=$(if ($PhaseMode -eq 'Fixed') {@('Fixed workload')} else {@('Idle / baseline',$normalPhase,'Peak workload','Recovery')})
    foreach ($name in $phaseNames) {
        $part=@($list | Where-Object { $_.Phase -eq $name })
        $phases.Add([pscustomobject]@{
            Name=$name;Samples=$part.Count
            AppCpuCorePct=(Get-Metric $part 'AppCpuCorePct')
            AppPrivateMB=(Get-Metric $part 'AppPrivateMB')
            JavaCpuCorePct=(Get-Metric $part 'JavaCpuCorePct')
            JavaPrivateMB=(Get-Metric $part 'JavaPrivateMB')
            UiPingMs=(Get-Metric $part 'UiPingMs')
            # A UI timeout is a measured failure, not a missing probe. Preserve
            # per-phase observed probe coverage even if successful latency is absent.
            UiObserved=@($part | Where-Object { $null -ne $_.UiResponsive }).Count
            UiUnresponsive=@($part | Where-Object { $_.UiResponsive -eq $false }).Count
        })
    }
    $firstCount=[int][Math]::Max(1,[Math]::Floor($list.Count*.1))
    $endCount=$firstCount
    $first=@($list | Select-Object -First $firstCount)
    $last=@($list | Select-Object -Last $endCount)
    $startMedian=(Get-Metric $first 'AppPrivateMB').Median
    $endMedian=(Get-Metric $last 'AppPrivateMB').Median
    $warnings=@($script:Warnings.ToArray())
    if ($reason -ne 'Completed duration') { $warnings += 'This test ended early or failed. Do not compare its averages directly with a completed run.' }
    if ($uiObserved -eq 0) { $warnings += 'No usable UI response probes were observed. The UI response metric is unavailable (not zero latency).' }
    if ($uiUnknown -gt 0) { $warnings += "$uiUnknown of $($list.Count) UI probes were unavailable. Those are NOT zero-latency successes." }
    if ($discoveryFailuresTotal -gt 0) { $warnings += "Minecraft Java discovery failed $discoveryFailuresTotal time(s). Java measurements are missing during those intervals." }
    if ($timeouts -gt 0) { $warnings += 'UI reply time averages exclude failed probes; compare failure rate together with reply times.' }
    if ($uiObserved -gt 0) { $warnings += 'WM_NULL UI ping is a coarse responsiveness proxy, NOT input-to-display latency or frame time. UI probe failures can also be caused by OS restrictions.' }
    if (@($list | Where-Object { $_.JavaCount -gt 0 }).Count -eq 0) { $warnings += 'No Java server process was sampled. Separately launched servers require -JavaPid; remote servers cannot be sampled locally.' }
    if ($list.Count -lt 20) { $warnings += 'Very short benchmark: summary statistics will be unstable.' }
    if ($longSampleGaps -gt 0) { $warnings += "$longSampleGaps sampling gaps exceeded 1.5x the requested interval. Short spikes may have been missed." }
    $warnings += 'Values are saved without decimal rounding, and original integer process byte/tick counters are included. Extra decimals do NOT increase Windows counter resolution or measurement accuracy.' 
    if ($WorkloadSource -eq 'Synthetic' -and $JavaPid -gt 0) {
        $warnings += 'Source-instrumented isolated real Minecraft server, connected simulated players and local IRC command workload. No live Twitch network, human gameplay or graphics rendering is measured.'
    } elseif ($WorkloadSource -eq 'Synthetic') {
        $warnings += 'Source-instrumented isolated UI/roster workload. No Twitch network or Minecraft gameplay is measured. See audit JSON for attempted rates.'
    } elseif ($PhaseMode -eq 'Fixed') { $warnings += 'Fixed workload is OPERATOR-PERFORMED, not verified or generated by this monitor. Scenario labels are operator declarations.' } else { $warnings += 'Workload phases are time labels only. User actions / chat command rates are NOT automatically verified.' }
    if((Get-Metric $list 'BackgroundCpuMachinePctEstimate').P95 -gt 20){
        $warnings += $(if($JavaPid -gt 0 -and $WorkloadSource -eq 'Synthetic'){
            'High other-process CPU estimate (P95 >20%) includes the benchmark Node.js player simulator; not all of it is unrelated background activity.'
        }else{
            'High background CPU load (estimated machine P95 >20%); profile/heap comparisons may be confounded.'
        })
    }
    if($JavaPid -gt 0 -and $WorkloadSource -eq 'Synthetic'){
        $warnings += 'Background CPU subtracts TwitchCraft and Java, but still includes the separate benchmark Node.js player process.'
    }
    $warnings += 'Host/background CPU is contextual; the background estimate subtracts asynchronous app/Java samples. Clock-speed snapshots do not establish thermal throttling.'
    $warnings += 'CPU time-weighted average uses the difference in accumulated CPU time between first and last measured samples. Per-sample CPU means remain available for historical comparisons.'
    $warnings += 'Process I/O byte counters include cached/file-device I/O and do not equal physical disk throughput.'
    $warnings += 'Private committed memory and physically resident working set are separate measures. Growth alone is not proof of a memory leak.'
    $warnings += 'Sampling statistics are per observed sample (not time-weighted); delays and missed samples can bias short CPU spikes.'
    $warnings += 'A binary fingerprint includes local executable files and dependencies, but not all resources, user configuration, Twitch activity or Java runtime changes.'
    $cpuSpan=Get-TimeWeightedAppCpuResult $list $clock.Elapsed.TotalSeconds
    if ($cpuSpan.CoveragePct -lt 90.0) {
        $warnings += ('App CPU weighted average covers only '+(Format-Measure $cpuSpan.CoveragePct 3)+'% of the measured period; do not use it as a full-run CPU estimate.')
    }
    $summary=[pscustomobject]@{
        SchemaVersion=1;ProcessCounterRateVersion=2;Type='Monitor';ToolVersion=$script:ToolVersion;StartedUtc=$started.ToString('o');FinishedUtc=$finished.ToString('o')
        DurationSeconds=(Round-Optional $clock.Elapsed.TotalSeconds 2);SampleIntervalSeconds=$Interval;SampleCount=$list.Count
        Completion=$reason;LaunchByTool=$OwnLaunch;Machine=$metadata;Scenario=$Scenario;WorkloadSource=$WorkloadSource;PhaseMode=$PhaseMode
        AppProcessId=$RootPid;AppProcessStartUtcTicks=$rootStartTicks
        MeasureStartTimestamp=$measureStartTimestamp;MeasureStartEpochMs=$measureEpochMs;MonotonicFrequency=[Diagnostics.Stopwatch]::Frequency
        JavaCollectionMode=$(if ($JavaPid -gt 0) {'ExplicitPid'} else {'DescendantDiscovery'})
        JavaTargetPid=$JavaPid;JavaTargetStartUtcTicks=$javaTargetTicks
        Metrics=[pscustomobject]@{
            AppCpuCorePct=(Get-Metric $list 'AppCpuCorePct')
            AppCpuCorePctTimeWeighted=$cpuSpan.Value
            AppCpuWeightedCoveragePct=$cpuSpan.CoveragePct
            AppCpuWeightedCoverageSeconds=$cpuSpan.CoverageSeconds
            AppCpuWeightedCounterPairs=$cpuSpan.CounterPairs
            AppCpuMachinePct=(Get-Metric $list 'AppCpuMachinePct')
            AppWorkingMB=(Get-Metric $list 'AppWorkingMB')
            AppPrivateMB=(Get-Metric $list 'AppPrivateMB')
            AppThreads=(Get-Metric $list 'AppThreads')
            AppHandles=(Get-Metric $list 'AppHandles')
            AppReadMBs=(Get-Metric $list 'AppReadMBs')
            AppWriteMBs=(Get-Metric $list 'AppWriteMBs')
            JavaCpuCorePct=(Get-Metric $list 'JavaCpuCorePct')
            JavaPrivateMB=(Get-Metric $list 'JavaPrivateMB')
            JavaWorkingMB=(Get-Metric $list 'JavaWorkingMB')
            JavaReadMBs=(Get-Metric $list 'JavaReadMBs')
            JavaWriteMBs=(Get-Metric $list 'JavaWriteMBs')
            UiPingMs=(Get-Metric $list 'UiPingMs')
            HostCpuMachinePct=(Get-Metric $list 'HostCpuMachinePct')
            BackgroundCpuMachinePctEstimate=(Get-Metric $list 'BackgroundCpuMachinePctEstimate')
        }
        UnresponsivePings=$timeouts;ObservedPings=$uiObserved;UnavailablePings=$uiUnknown;UiFailureRatePct=$uiFailurePct
        JavaDiscoveryFailures=$discoveryFailuresTotal
        LongSampleGaps=$longSampleGaps;MaxSampleGapSeconds=$maximumGap
        StartAppPrivateMedianMB=$startMedian;EndAppPrivateMedianMB=$endMedian
        AppPrivateEndMinusStartMB=$(if ($null -ne $startMedian -and $null -ne $endMedian) { Round-Optional ($endMedian-$startMedian) } else { $null })
        Phases=$phases.ToArray(); Warnings=$warnings
    }
    Write-Outputs $folder $summary $list $events.ToArray() $null
    Write-Info "Done: $reason. Results: $folder"
    Show-Report (Join-Path $folder 'report.html')
}
function Start-TrackedApp([string]$File) {
    $dir=Split-Path -Parent $File
    $process=Start-Process -FilePath $File -WorkingDirectory $dir -PassThru -ErrorAction Stop
    return $process.Id
}
function Start-MonitorLauncher([string]$File) {
    if (@(Get-Process -Name TwitchCraft -ErrorAction SilentlyContinue).Count -gt 0) {
        throw 'TwitchCraft is already running. Choose Attach instead, or close it manually before Launch.'
    }
    $File=Resolve-Exe $File
    [void](Assert-BenchSpace $(if($OutputFolder){$OutputFolder}else{$script:OutRoot}))
    $pidValue=Start-TrackedApp $File
    Write-Info "Launched TwitchCraft PID $pidValue. Start its server and perform real actions during the phases."
    Monitor-App $pidValue $Minutes $IntervalSeconds $true $File
    Write-Warn 'TwitchCraft was left running; the benchmark did not close it.'
}
function Start-Attach {
    if ($TargetPid -gt 0) {
        $verified=Get-ProcessById $TargetPid
        if ($null -eq $verified) { throw 'Target PID is not running.' }
        try {
            if ($verified.ProcessName -ine 'TwitchCraft') { throw 'Target PID is not TwitchCraft. Aborting benchmark.' }
            $file=$Exe
            if (-not $file) { try { $file=$verified.MainModule.FileName } catch {} }
        } finally { $verified.Dispose() }
        Monitor-App $TargetPid $Minutes $IntervalSeconds $false $file
        return
    }
    $candidates=@(Get-Process -Name TwitchCraft -ErrorAction SilentlyContinue | Sort-Object Id)
    if ($candidates.Count -eq 0) { throw 'No running TwitchCraft.exe was found. Launch TwitchCraft first, or choose Launch.' }
    foreach ($item in $candidates) { Write-Host "  PID $($item.Id)  Started: $($item.StartTime)" }
    $chosen=$candidates[0].Id
    if ($candidates.Count -gt 1) {
        $answer=Read-Host 'Enter the TwitchCraft PID to monitor'
        $n=0; if (-not [int]::TryParse($answer,[ref]$n) -or @($candidates | Where-Object { $_.Id -eq $n }).Count -eq 0) { throw 'Invalid PID.' }
        $chosen=$n
    }
    $file=''
    try { $file=(Get-Process -Id $chosen).Path } catch {}
    Monitor-App $chosen $Minutes $IntervalSeconds $false $file
}
function Run-Startup([string]$File, [int]$Count) {
    if (-not $script:NativeAvailable) { throw 'Native Windows UI probe could not initialize. Startup benchmarking cannot give reliable responsiveness timings.' }
    if (@(Get-Process -Name TwitchCraft -ErrorAction SilentlyContinue).Count -gt 0) { throw 'Close ALL TwitchCraft windows manually before the startup benchmark. No processes were closed.' }
    $File=Resolve-Exe $File
    $folder=New-RunFolder 'startup'
    Write-Info "Startup test: $Count measured launches + 1 unmeasured warm-up. Output: $folder"
    Write-Warn 'Measures first visible/responsive window, NOT a Twitch connection or Minecraft server being ready.'
    Write-Warn 'Cold OS disk-cache state is not controlled. Results are warm/mixed start measurements.'
    $metadata=Get-EnvironmentData $File
    $runs=New-Object 'System.Collections.Generic.List[object]'
    $events=New-Object 'System.Collections.Generic.List[object]'
    $startUtc=[DateTime]::UtcNow
    $completion='Completed'
    for ($index=0; $index -le $Count; $index++) {
        [void](Assert-BenchSpace $folder)
        $warmup=$index -eq 0
        $label= $(if ($warmup) {'warm-up'} else {"run $index/$Count"})
        Write-Info "Starting $label ..."
        $clock=[Diagnostics.Stopwatch]::StartNew()
        $pidValue=Start-TrackedApp $File
        $proc=Get-ProcessById $pidValue
        if ($null -eq $proc) { throw 'Launched process disappeared before startup monitoring could begin.' }
        $visible=$null; $responsive=$null; $stable=$null; $consecutive=0; $peakMB=0.0
        $status='OK'
        while ($clock.Elapsed.TotalSeconds -lt 60.0) {
            if ($proc.HasExited) { $status='Exited before UI ready';break }
            $proc.Refresh()
            if ($proc.PeakWorkingSet64 / 1MB -gt $peakMB) { $peakMB=$proc.PeakWorkingSet64 / 1MB }
            $h=$proc.MainWindowHandle
            if ($h -ne [IntPtr]::Zero -and [TCBWin32]::IsWindowVisible($h)) {
                if ($null -eq $visible) { $visible=$clock.Elapsed.TotalMilliseconds }
                $ping=Get-Ping $h
                if ($ping.Ok -eq $true) {
                    if ($null -eq $responsive) { $responsive=$clock.Elapsed.TotalMilliseconds }
                    $consecutive++
                    if ($consecutive -ge 3) { $stable=$clock.Elapsed.TotalMilliseconds;break }
                } else { $consecutive=0 }
            }
            Start-Sleep -Milliseconds 100
        }
        if ($null -eq $stable -and $status -eq 'OK') { $status='UI timeout (60s)' }
        $cpuMs=$null
        try { $proc.Refresh();$cpuMs=$proc.TotalProcessorTime.TotalMilliseconds } catch {}
        $closeMs=$null
        $canClose=$false
        try { if (-not $proc.HasExited) { $canClose=$proc.CloseMainWindow() } } catch {}
        if ($canClose) {
            $closingClock=[Diagnostics.Stopwatch]::StartNew()
            if ($proc.WaitForExit(30000)) { $closeMs=$closingClock.Elapsed.TotalMilliseconds }
            else { $status+='; graceful close timed out' }
        } elseif (-not $proc.HasExited) { $status+='; failed to request graceful close' }
        $stillOpen=$false
        try { $stillOpen=-not $proc.HasExited } catch {}
        if (-not $warmup) {
            $runs.Add([pscustomobject]@{
                Run=$index;Status=$status;VisibleMs=(Round-Optional $visible)
                ResponsiveMs=(Round-Optional $responsive);StableResponsiveMs=(Round-Optional $stable)
                CloseMs=(Round-Optional $closeMs);CpuUntilReadyMs=(Round-Optional $cpuMs)
                PeakWorkingMB=(Round-Optional $peakMB)
            })
        }
        $events.Add((New-Event 'Startup' "$label`: $status" 0))
        Write-Host (" $label`: visible={0} ms; responsive={1} ms; stable={2} ms; close={3} ms; status={4}" -f (Format-Measure $visible),(Format-Measure $responsive),(Format-Measure $stable),(Format-Measure $closeMs),$status)
        $proc.Dispose()
        if ($stillOpen) {
            $completion="Stopped: launch $index did not close gracefully. User must close it manually."
            Write-Warn $completion
            break
        }
        if ($status -ne 'OK') { $completion="Stopped: $status";break }
        if ($index -lt $Count) { Start-Sleep -Seconds 2 }
    }
    $actual=$runs.ToArray()
    $metrics=[pscustomobject]@{
        VisibleMs=(Get-Metric $actual 'VisibleMs')
        ResponsiveMs=(Get-Metric $actual 'ResponsiveMs')
        StableResponsiveMs=(Get-Metric $actual 'StableResponsiveMs')
        CloseMs=(Get-Metric $actual 'CloseMs')
        CpuUntilReadyMs=(Get-Metric $actual 'CpuUntilReadyMs')
        PeakWorkingMB=(Get-Metric $actual 'PeakWorkingMB')
    }
    $summary=[pscustomobject]@{
        SchemaVersion=1;Type='Startup';ToolVersion=$script:ToolVersion
        StartedUtc=$startUtc.ToString('o');FinishedUtc=[DateTime]::UtcNow.ToString('o')
        Completion=$completion;SampleCount=$actual.Count;RequestedRepeats=$Count;Machine=$metadata;Metrics=$metrics
        Warnings=@('One warm-up launch is discarded. Cold starts/disk caches are not controlled. The application may write its normal logs and settings during startup/shutdown.',
        'Visible is first top-level window, responsive is first successful WM_NULL reply, stable is three consecutive replies approximately 100 ms apart.',
        'No Twitch authorization / Minecraft-server initialization / network readiness is timed.',
        'One run is not statistically meaningful. Compare medians on identical machines and conditions.',
        'Startup window visibility is checked with IsWindowVisible. Window-ready timing is NOT a completed WPF layout or usable settings page.')
    }
    Write-Outputs $folder $summary @() $events.ToArray() $actual
    Write-Info "Startup test saved: $(Join-Path $folder 'report.html')"
    Show-Report (Join-Path $folder 'report.html')
}
function Export-JsonFile([string]$File, $Object) {
    $json=ConvertTo-Json -InputObject $Object -Depth 12
    [IO.File]::WriteAllText($File,$json,(New-Object Text.UTF8Encoding($false)))
}
function Escape-Html([string]$Text) { return [System.Net.WebUtility]::HtmlEncode($Text) }
function Write-Outputs([string]$Folder,$Summary,$Samples,$Events,$Startups) {
    Export-JsonFile (Join-Path $Folder 'summary.json') $Summary
    if ($Samples.Count -gt 0) { Export-BenchCsvInvariant $Samples (Join-Path $Folder 'samples.csv') }
    if ($Startups -and $Startups.Count -gt 0) { Export-BenchCsvInvariant $Startups (Join-Path $Folder 'startups.csv') }
    if ($Events.Count -gt 0) { Export-BenchCsvInvariant $Events (Join-Path $Folder 'events.csv') }
    # Batch users can opt out of duplicating raw samples inside an HTML document.
    if($NoReportOpen -and $WorkloadSource -eq 'Synthetic' -and $env:TCB_SKIP_CASE_HTML -eq '1'){return}
    $data=[pscustomobject]@{Summary=$Summary;Samples=$Samples;Events=$Events;Startups=$Startups}
    Write-ReportHtml (Join-Path $Folder 'report.html') $data
}
function Write-ReportHtml([string]$File, $Data) {
    $json = ConvertTo-Json -InputObject $Data -Depth 14 -Compress
    $json = $json.Replace('<','\u003c').Replace('>','\u003e').Replace('&','\u0026').Replace([char]0x2028,' ').Replace([char]0x2029,' ')
    $html=@'
<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>TwitchCraft UltraBench Report</title><style>
:root{color-scheme:dark;background:#0a0e19;color:#e2e8f0;font:15px system-ui,Segoe UI,Arial,sans-serif}*{box-sizing:border-box}
body{max-width:1250px;margin:auto;padding:32px 22px}h1{font-size:2.1rem;margin:0 0 3px;color:#f1f5f9}h2{margin-top:35px;font-size:1.16rem}
.sub{color:#94a3b8}.cards{display:grid;grid-template-columns:repeat(auto-fit,minmax(185px,1fr));gap:12px;margin:20px 0}
.card,.panel{background:#141c2d;border:1px solid #29344a;border-radius:12px;padding:16px}.card strong{display:block;font-size:1.6rem;margin-top:5px}
.card span,.dim{color:#9fb0c5}.panel{margin-top:14px}canvas{display:block;width:100%;height:255px}select{background:#1d2b43;color:#f1f5f9;border:1px solid #354053;border-radius:6px;padding:6px}.pill{display:inline-block;padding:4px 9px;background:#254161;border-radius:50px;margin:3px 6px 3px 0}
table{width:100%;border-collapse:collapse;font-variant-numeric:tabular-nums}th,td{border-bottom:1px solid #354053;padding:9px;text-align:left}th{color:#9fb0c5}code{overflow-wrap:anywhere}li{margin:6px 0}a{color:#88bdff}
</style></head><body><h1>TwitchCraft UltraBench</h1><div class="sub" id="subtitle"></div><div class="cards" id="cards"></div>
<p class="sub">Display precision: <select id="precision" aria-label="Decimal places"><option value="3" selected>3 decimals</option><option value="6">6 decimals</option><option value="9">9 decimals</option><option value="12">12 decimals</option><option value="15">15 decimals (may exceed instrument precision)</option></select>. CSV/JSON preserve unrounded numbers; more digits do not mean more accuracy.</p>
<h2>Measured trends</h2><p class="sub" id="chartdesc"></p><div id="charts"></div>
<h2>Detailed results</h2><div class="panel" id="phases"></div><h2>System and version</h2><div class="panel" id="environment"></div>
<h2>Interpretation and limitations</h2><div class="panel"><ul id="warnings"></ul></div>
<script>const R=__DATA__;
const S=R.Summary, M=S.Metrics||{}, D=R.Samples||[], ST=R.Startups||[];
let displayDigits=9;
const f=(v,n=displayDigits)=>v===null||v===undefined||!Number.isFinite(Number(v))?'n/a':Number(v).toFixed(n);
const str=(v)=>v===null||v===undefined?'n/a':String(v);
const text=(el,v)=>{const e=document.createElement(el);e.textContent=v;return e;};
const put=(id,v)=>document.getElementById(id).textContent=v;
function render(){
for(const id of ['cards','charts','phases','environment','warnings']) document.getElementById(id).replaceChildren();
put('subtitle',`${S.Type} / ${str(S.StartedUtc)} / ${str(S.Completion)} / TwitchCraft ${str(S.Machine?.FileVersion)}`);
const card=(name,value,detail)=>{const x=document.createElement('div');x.className='card';x.append(text('span',name),text('strong',value),text('span',detail));document.getElementById('cards').append(x);};
if(S.Type==='Monitor'){
card('App CPU, time-weighted',f(M.AppCpuCorePctTimeWeighted ?? M.AppCpuCorePct?.Mean)+'%', 'From cumulative CPU ticks over observed span; 100% = one core');
card('App CPU, peak',f(M.AppCpuCorePct?.Max)+'%', 'Core equivalents, all app threads');
card('App private committed, peak',f(M.AppPrivateMB?.Max)+' MB', 'Private committed memory; not physically resident RAM');
card('Java private committed, peak',f(M.JavaPrivateMB?.Max)+' MB', 'Selected Java PID or discovered child processes; not resident RAM');
card('Failed UI checks',String(S.UnresponsivePings)+' / '+String(S.ObservedPings), 'Unknown probes: '+String(S.UnavailablePings??0)+'; not verified freezes');
card('Memory, end minus start',f(S.AppPrivateEndMinusStartMB)+' MB', '10% start/end sample medians');
put('chartdesc','Charts show measured points (sample interval: '+S.SampleIntervalSeconds+' seconds). They do not imply action rate or Minecraft TPS.');
const defs=[['TwitchCraft CPU','AppCpuCorePct', 'JavaCpuCorePct','CPU (core %; 100% = one core)'],
['Private committed memory','AppPrivateMB','JavaPrivateMB','Private committed memory (MB)'],
['Working set','AppWorkingMB','JavaWorkingMB','Resident working set (MB)'],
['Process I/O reads','AppReadMBs','JavaReadMBs','Process I/O read bytes / second (MB/s; not necessarily disk)'],
['Process I/O writes','AppWriteMBs','JavaWriteMBs','Process I/O write bytes / second (MB/s; not necessarily disk)'],
['UI response sample','UiPingMs',null,'Reply time (ms; failure markers shown separately)']];
for(const [title,a,b,axis] of defs){const p=document.createElement('div');p.className='panel';p.append(text('h3',title));const c=document.createElement('canvas');p.append(c);p.append(text('div',axis));document.getElementById('charts').append(p);draw(c,D,a,b);}
const tbody=document.createElement('table');tbody.innerHTML='<thead><tr><th>Phase</th><th>Samples</th><th>App CPU avg</th><th>App private committed avg</th><th>Java CPU avg</th><th>Java private committed avg</th></tr></thead>';
for(const p of S.Phases||[]){const tr=document.createElement('tr');for(const v of [p.Name,p.Samples,f(p.AppCpuCorePct?.Mean)+'%',f(p.AppPrivateMB?.Mean)+' MB',f(p.JavaCpuCorePct?.Mean)+'%',f(p.JavaPrivateMB?.Mean)+' MB'])tr.append(text('td',String(v)));tbody.append(tr);}document.getElementById('phases').append(tbody);
}else{
card('Stable window, median',f(M.StableResponsiveMs?.Median)+' ms','Three consecutive replies');
card('First response, median',f(M.ResponsiveMs?.Median)+' ms','First successful UI reply');
card('Stable window, P95',f(M.StableResponsiveMs?.P95)+' ms','Nearest-rank sample percentile');
card('Launches measured',String(S.SampleCount),`Requested: ${S.RequestedRepeats}`);
put('chartdesc','Startup results are process-to-window timings, not Minecraft or Twitch readiness.');
const t=document.createElement('table');t.innerHTML='<thead><tr><th>Run</th><th>Status</th><th>Visible</th><th>Responsive</th><th>Stable responsive</th><th>Graceful close</th><th>Peak RAM</th></tr></thead>';
for(const r of ST){const tr=document.createElement('tr');for(const v of [r.Run,r.Status,f(r.VisibleMs)+' ms',f(r.ResponsiveMs)+' ms',f(r.StableResponsiveMs)+' ms',f(r.CloseMs)+' ms',f(r.PeakWorkingMB)+' MB'])tr.append(text('td',String(v)));t.append(tr);}document.getElementById('phases').append(t);
}
const machine=S.Machine||{};const env=document.getElementById('environment');for(const [k,v] of Object.entries(machine)){const p=document.createElement('p');p.style.margin='5px 0';p.append(text('strong',k+': '),text('span',str(v)));env.append(p);}for(const w of S.Warnings||[])document.getElementById('warnings').append(text('li',w));
}
document.getElementById('precision').addEventListener('change',e=>{displayDigits=Number(e.target.value);render();});
render();
function draw(canvas,rows,k1,k2){const ctx=canvas.getContext('2d');const cssW=Math.max(350,canvas.getBoundingClientRect().width||850),cssH=255,dpr=window.devicePixelRatio||1;canvas.width=Math.round(cssW*dpr);canvas.height=Math.round(cssH*dpr);ctx.scale(dpr,dpr);
const left=110,right=16,top=12,bottom=27,w=cssW-left-right,h=cssH-top-bottom;
const series=[{k:k1,c:'#69b3ff',label:'TwitchCraft'}];if(k2)series.push({k:k2,c:'#ffb96a',label:'Selected/discovered Java'});
let topValue=0,observed=false;for(const r of rows)for(const s of series)if(r[s.k]!==null&&r[s.k]!==undefined&&Number.isFinite(Number(r[s.k]))){topValue=Math.max(topValue,Number(r[s.k]));observed=true;}let max=observed&&topValue>0?topValue*1.08:1,min=0;
ctx.font='11px system-ui';ctx.strokeStyle='#354153';ctx.fillStyle='#9baac0';ctx.lineWidth=1;
for(let i=0;i<=4;i++){let y=top+h*(i/4);ctx.beginPath();ctx.moveTo(left,y);ctx.lineTo(left+w,y);ctx.stroke();ctx.fillText(f(max*(1-i/4),Math.min(displayDigits,9)),2,y+3);}
let duration=rows.length?Number(rows[rows.length-1].ElapsedS):1;
for(const s of series){ctx.strokeStyle=s.c;ctx.lineWidth=1.75;ctx.beginPath();let started=false;for(const r of rows){let value=r[s.k];if(value===null||value===undefined||!Number.isFinite(Number(value))){started=false;continue}let x=left+Number(r.ElapsedS)/Math.max(duration,1)*w,y=top+h-(Number(value)-min)/(max-min)*h;if(!started){ctx.moveTo(x,y);started=true}else ctx.lineTo(x,y);}ctx.stroke();}
ctx.fillStyle='#9baac0';for(let i=0;i<=4;i++){const sec=duration*i/4;ctx.fillText(sec>=120?`${(sec/60).toFixed(1)}m`:`${sec.toFixed(0)}s`,left+w*i/4-11,cssH-5);}
let x=left;for(const s of series){ctx.fillStyle=s.c;ctx.fillRect(x,2,10,4);ctx.fillStyle='#cbd5e1';ctx.fillText(s.label,x+15,8);x+=140;}
}
</script></body></html>
'@
    $html=$html.Replace('__DATA__',$json)
    [IO.File]::WriteAllText($File,$html,(New-Object Text.UTF8Encoding($false)))
}
function Show-Report([string]$File) {
    if ($NoReportOpen) { return }
    try { Start-Process -FilePath $File | Out-Null } catch { Write-Warn "Open this file in your browser: $File" }
}
function Compare-Reports([string]$PathA, [string]$PathB) {
    if (-not $PathA) { $PathA=Choose-File 'Benchmark summary (summary.json)|summary.json|JSON files|*.json' 'Choose the OLDER/baseline summary.json' }
    if (-not $PathB) { $PathB=Choose-File 'Benchmark summary (summary.json)|summary.json|JSON files|*.json' 'Choose the NEWER/candidate summary.json' }
    if (-not (Test-Path -LiteralPath $PathA -PathType Leaf) -or -not (Test-Path -LiteralPath $PathB -PathType Leaf)) { throw 'You must select two existing summary.json files.' }
    $old=Get-Content -LiteralPath $PathA -Raw | ConvertFrom-Json
    $new=Get-Content -LiteralPath $PathB -Raw | ConvertFrom-Json
    if ($old.Type -ne $new.Type) { throw 'Cannot compare different test types (Startup vs Monitor).' }
    if (@('Monitor','Startup') -notcontains $old.Type) { throw 'Unrecognized benchmark type.' }
    if ($old.SchemaVersion -ne 1 -or $new.SchemaVersion -ne 1) { throw 'Incompatible summary schema version.' }
    $folder=New-RunFolder 'comparison'
    $notes=New-Object 'System.Collections.Generic.List[string]'
    $scenarioOld=$old.PSObject.Properties['Scenario'];$scenarioNew=$new.PSObject.Properties['Scenario']
    if ($scenarioOld -and $scenarioNew -and $scenarioOld.Value -and $scenarioNew.Value -and $scenarioOld.Value -cne $scenarioNew.Value) {
        $notes.Add('WARNING: Different scenario labels. Confirm identical workloads and profiles before interpreting deltas.')
    }
    $sourceOld=$old.PSObject.Properties['WorkloadSource'];$sourceNew=$new.PSObject.Properties['WorkloadSource']
    if ($sourceOld -and $sourceNew -and $sourceOld.Value -ne $sourceNew.Value) {
        $notes.Add('WARNING: Comparing synthetic and manual workloads is NOT a controlled comparison.')
    }

    $oldFingerprint=$old.Machine.PSObject.Properties['BinaryFingerprint']
    $newFingerprint=$new.Machine.PSObject.Properties['BinaryFingerprint']
    if ($null -ne $oldFingerprint -and $null -ne $newFingerprint -and $oldFingerprint.Value -and $newFingerprint.Value) {
        if ($oldFingerprint.Value -eq $newFingerprint.Value) {
            $notes.Add('TwitchCraft executable and local binary/dependency fingerprints match (not necessarily all resource files).')
        } else {
            $notes.Add('Executable/dependency binaries differ, as expected for a build change. Verify all other workload conditions match.')
        }
    } else {
        $notes.Add('Full executable/dependency fingerprint is missing from one or both runs; executable SHA-256 alone does not identify every dependency.')
    }
    if ([string]::IsNullOrWhiteSpace($old.Machine.Sha256) -or [string]::IsNullOrWhiteSpace($new.Machine.Sha256)) {
        $notes.Add('WARNING: Executable SHA-256 is missing from at least one report. The exact TwitchCraft builds are not verified.')
    } elseif ($old.Machine.Sha256 -eq $new.Machine.Sha256) {
        $notes.Add('Both reports use the same TwitchCraft.exe hash. Dependencies or other files may still differ; this is not proof that the complete app builds are identical.')
    }
    if ($old.Machine.CpuModel -ne $new.Machine.CpuModel -or $old.Machine.OsBuild -ne $new.Machine.OsBuild -or $old.Machine.LogicalProcessors -ne $new.Machine.LogicalProcessors) { $notes.Add('Different CPU, processor count or OS build. Differences are not directly attributable to TwitchCraft.') }
    if ($old.Machine.PowerPlan -ne $new.Machine.PowerPlan) { $notes.Add('Power plans differ. Performance comparison may be confounded.') }
    if ($old.Completion -notin @('Completed','Completed duration') -or $new.Completion -notin @('Completed','Completed duration')) {
        $notes.Add('WARNING: One or both runs did not complete normally. Treat comparison as inconclusive.')
    }
    if ($old.SampleCount -le 0 -or $new.SampleCount -le 0) {
        $notes.Add('WARNING: One or both reports have no measured samples.')
    }
    if ($old.Type -eq 'Monitor') {
        $durationA = [double]$old.DurationSeconds
        $durationB = [double]$new.DurationSeconds
        if ($durationA -gt 0 -and $durationB -gt 0 -and [Math]::Abs($durationA-$durationB) -gt [Math]::Max(3.0, 0.02*[Math]::Min($durationA,$durationB))) {
            $notes.Add('WARNING: Monitoring durations differ by more than 2% / 3 seconds. Phase mix and averages are not directly comparable.')
        }
        if ([Math]::Abs([double]$old.SampleCount-[double]$new.SampleCount) -gt [Math]::Max(5.0,.05*[Math]::Min([double]$old.SampleCount,[double]$new.SampleCount))) {
            $notes.Add('WARNING: Sample counts differ by more than 5% / 5 samples; sampling coverage may differ.')
        }
    } else {
        if ($old.SampleCount -ne $new.SampleCount) { $notes.Add('WARNING: Different numbers of measured startup runs.') }
    }
    if ($old.Type -eq 'Monitor') {
        if ($old.SampleIntervalSeconds -ne $new.SampleIntervalSeconds) { $notes.Add('WARNING: Sampling intervals differ.') }
        if ($old.Metrics.JavaPrivateMB.Count -eq 0 -or $new.Metrics.JavaPrivateMB.Count -eq 0) { $notes.Add('Java server metrics are missing from one or both runs. Java comparisons are not valid.') }
        $oldFailureProp=$old.PSObject.Properties['UiFailureRatePct'];$newFailureProp=$new.PSObject.Properties['UiFailureRatePct']
        $oldFailure=$(if ($null -ne $oldFailureProp) { $oldFailureProp.Value } else { $null })
        $newFailure=$(if ($null -ne $newFailureProp) { $newFailureProp.Value } else { $null })
        if ($null -eq $oldFailure -or $null -eq $newFailure) {
            $notes.Add('WARNING: UI timeout rate cannot be compared because one or both runs lack usable UI probes.')
        } elseif ($oldFailure -gt 0 -or $newFailure -gt 0) {
            $notes.Add('WARNING: UI failures occurred. Lower successful-ping latency can be MISLEADING if the failure rate increased.')
        }
        $oldUnknown=$old.PSObject.Properties['UnavailablePings'];$newUnknown=$new.PSObject.Properties['UnavailablePings']
        if (($null -ne $oldUnknown -and $oldUnknown.Value -gt 0) -or ($null -ne $newUnknown -and $newUnknown.Value -gt 0)) {
            $notes.Add('Some UI probes were unavailable. The timeout rate excludes those unknown probes.')
        }
        $oldFailures=$old.PSObject.Properties['JavaDiscoveryFailures'];$newFailures=$new.PSObject.Properties['JavaDiscoveryFailures']
        if (($null -ne $oldFailures -and $oldFailures.Value -gt 0) -or ($null -ne $newFailures -and $newFailures.Value -gt 0)) {
            $notes.Add('WARNING: Java process discovery failed in one or both runs. Java results have coverage gaps.')
        }
        $fields=@(@('AppCpuCorePct','App CPU average','Mean','%'),@('AppPrivateMB','App private committed average','Mean','MB'),@('AppPrivateMB','App private committed peak','Max','MB'),@('JavaCpuCorePct','Java CPU average','Mean','%'),@('JavaPrivateMB','Java private committed peak','Max','MB'),@('UiPingMs','UI ping P95','P95','ms'))
        $notes.Add('Workloads are not generated or verified by this program. Version comparisons need a matching manual script and similar activity.')
    } else {
        $fields=@(@('StableResponsiveMs','Stable UI median','Median','ms'),@('ResponsiveMs','First UI response median','Median','ms'),@('StableResponsiveMs','Stable UI P95','P95','ms'),@('PeakWorkingMB','Startup working-set peak median','Median','MB'))
    }
    $lines=New-Object 'System.Collections.Generic.List[object]'
    foreach ($def in $fields) {
        $a=$null;$b=$null;$delta=$null;$percent=$null
        $metricA=$old.Metrics.PSObject.Properties[$def[0]]
        $metricB=$new.Metrics.PSObject.Properties[$def[0]]
        if ($null -ne $metricA) {
            $value=$metricA.Value.PSObject.Properties[$def[2]]
            if ($null -ne $value) { $a=$value.Value }
        }
        if ($null -ne $metricB) {
            $value=$metricB.Value.PSObject.Properties[$def[2]]
            if ($null -ne $value) { $b=$value.Value }
        }
        if ($null -ne $a -and $null -ne $b) {
            $delta=[double]$b-[double]$a
            if ([double]$a -ne 0) { $percent=$delta/[double]$a*100.0 }
        }
        $lines.Add([pscustomobject]@{Metric=$def[1];Baseline=$a;Candidate=$b;Delta=(Round-Optional $delta);ChangePercent=(Round-Optional $percent);Units=$def[3]})
    }
    if ($old.Type -eq 'Monitor') {
        $fa=$(if ($null -ne $oldFailureProp) {$oldFailureProp.Value} else {$null})
        $fb=$(if ($null -ne $newFailureProp) {$newFailureProp.Value} else {$null})
        $change=$(if ($null -ne $fa -and $null -ne $fb) {Round-Optional ([double]$fb-[double]$fa)} else {$null})
        $changePct=$(if ($null -ne $fa -and [double]$fa -ne 0 -and $null -ne $change) {Round-Optional (100.0*$change/[double]$fa)} else {$null})
        $lines.Add([pscustomobject]@{Metric='UI timeout rate (%)';Baseline=$fa;Candidate=$fb;Delta=$change;ChangePercent=$changePct;Units='percentage points'})
    }
    Export-BenchCsvInvariant $lines (Join-Path $folder 'comparison.csv')
    $compare=[pscustomobject]@{ToolVersion=$script:ToolVersion;BaselineFile=$PathA;CandidateFile=$PathB;BaselineVersion=$old.Machine.FileVersion;CandidateVersion=$new.Machine.FileVersion;BaselineHash=$old.Machine.Sha256;CandidateHash=$new.Machine.Sha256;Metrics=$lines.ToArray();Cautions=$notes.ToArray()}
    Export-JsonFile (Join-Path $folder 'comparison.json') $compare
    $thead='<tr><th>Metric</th><th>Baseline</th><th>Candidate</th><th>Change</th><th>Change %</th></tr>'
    $trs=New-Object 'System.Collections.Generic.List[string]'
    foreach ($r in $lines) {
        $pctText = $(if ($null -eq $r.ChangePercent) { 'n/a' } else { (fnum $r.ChangePercent) + '%' })
        $trs.Add('<tr><td>'+(Escape-Html $r.Metric)+'</td><td>'+(fnum $r.Baseline)+'</td><td>'+(fnum $r.Candidate)+'</td><td>'+(fnum $r.Delta)+'</td><td>'+$pctText+'</td></tr>')
    }
    $items=($notes | ForEach-Object { '<li>'+(Escape-Html $_)+'</li>' }) -join "`r`n"
    $html='<!doctype html><html><head><meta charset="utf-8"><title>TwitchCraft Comparison</title><style>body{font:16px Segoe UI,sans-serif;background:#101626;color:#ecf2ff;max-width:1000px;margin:45px auto;padding:20px}table{width:100%;border-collapse:collapse}td,th{padding:12px;border-bottom:1px solid #526078;text-align:left}th{color:#90b8ff}p{color:#9db2cf}</style></head><body><h1>TwitchCraft version comparison</h1><p>Baseline '+(Escape-Html ([string]$old.Machine.FileVersion))+' vs candidate '+(Escape-Html ([string]$new.Machine.FileVersion))+'</p><p>Lower values generally mean lower resource use / faster UI. Changes are candidate minus baseline, not statistical significance.</p><table>'+$thead+($trs -join '')+'</table><h2>Important cautions</h2><ul>'+$items+'</ul><p>Raw data is in comparison.csv and source report folders.</p></body></html>'
    [IO.File]::WriteAllText((Join-Path $folder 'comparison.html'),$html,(New-Object Text.UTF8Encoding($false)))
    Write-Info "Comparison: $(Join-Path $folder 'comparison.html')"
    Show-Report (Join-Path $folder 'comparison.html')
}
function fnum($val) {return Format-Measure $val}
function Run-Menu {
    while ($true) {
        Write-Host '';Write-Host '========================================================' -ForegroundColor DarkCyan
        Write-Host ' TWITCHCRAFT ULTRABENCH 1.0  |  No install, no admin' -ForegroundColor Cyan
        Write-Host '========================================================' -ForegroundColor DarkCyan
        Write-Host ' 1. Monitor TwitchCraft already running (best for gameplay)'
        Write-Host ' 2. Launch TwitchCraft and monitor (does NOT close app)'
        Write-Host ' 3. Startup benchmark (7 launches + warm-up by default)'
        Write-Host ' 4. Compare two completed reports'
        Write-Host ' 5. Exit'
        $choice=Read-Host 'Choose 1-5'
        if ($choice -eq '5') { return }
        try {
            switch ($choice) {
                '1' { $script:Minutes=Get-Duration;Start-Attach }
                '2' { $script:Minutes=Get-Duration;Start-MonitorLauncher '' }
                '3' { Run-Startup '' $Repeats }
                '4' { Compare-Reports '' '' }
                default {Write-Warn 'Choose 1 through 5.'}
            }
        } catch { Write-Warn ('Could not finish: ' + $_.Exception.Message) }
        Write-Host '';[void](Read-Host 'Press ENTER for the menu')
    }
}
function Get-Duration {
    $a=Read-Host "Duration in minutes (ENTER = $Minutes, recommended: 15-30)"
    if (-not $a) { return $Minutes }
    $n=0;if (-not [int]::TryParse($a,[ref]$n) -or $n -lt 1 -or $n -gt 1440) {throw 'Duration must be between 1 and 1440 minutes.'}
    return $n
}
try {
    switch ($Mode) {
        'Menu' { Run-Menu }
        'Attach' { Start-Attach }
        'Launch' { Start-MonitorLauncher $Exe }
        'Startup' { Run-Startup $Exe $Repeats }
        'Compare' { Compare-Reports $Baseline $Candidate }
    }
} catch {
    Write-Warn ('Benchmark error: ' + $_.Exception.Message)
    if(Test-BenchStorageError $_.Exception){exit 3}
    exit 1
}
exit 0
