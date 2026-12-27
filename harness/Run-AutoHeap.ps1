# Automated genuine Minecraft Java-process heap matrix. Uses only the isolated
# instrumented TwitchCraft build and a disposable Minecraft world. No prompts.
[CmdletBinding()]
param([Parameter(Mandatory=$true)][string]$SyntheticFolder,
      [Parameter(Mandatory=$true)][string]$OutputFolder,
      [ValidateRange(1,30)][int]$Repeats=2,
      [ValidateRange(1,30)][int]$Minutes=2,
      [switch]$FourPhase, [string[]]$OnlyCase=@(), [switch]$LocalPath,
      [ValidateSet(0,250,5000)][int]$TwitchLogLines=0, [switch]$RegisteredCommandSmoke,
      [ValidateSet('Standard','ChatSpike')][string]$ExtraMode='Standard',
      [ValidateCount(1,8)][ValidateRange(1,8)][int[]]$PlayerCounts=@(1,2), [string]$BenchmarkVersion='', [string]$BenchmarkServerJar='',
      [string]$BenchmarkJavaExe='', [hashtable]$ValidatedEvidenceCache=$null, [string]$BenchmarkServerDirectory='',
      [switch]$DeferStageReport)
Set-StrictMode -Version 2
$ErrorActionPreference='Stop'
$root=Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $root 'BenchValidation.ps1')
. (Join-Path $root 'Setup-Players.ps1')
$reportValidatorFingerprint=Get-BenchValidatorFingerprint $root
$reportEvidenceCache=if($null -ne $ValidatedEvidenceCache){$ValidatedEvidenceCache}else{@{}}
if([bool]$BenchmarkVersion -ne [bool]$BenchmarkServerJar){throw 'Supply both -BenchmarkVersion and -BenchmarkServerJar, or neither.'}
if(@($PlayerCounts | Select-Object -Unique).Count -ne $PlayerCounts.Count){throw 'PlayerCounts must be unique.'}
$OutputFolder=[IO.Path]::GetFullPath($OutputFolder)
$SyntheticFolder=[IO.Path]::GetFullPath($SyntheticFolder)
if ($ExtraMode -ne 'Standard' -and ($FourPhase -or $LocalPath)) {throw 'Additional performance scenarios must use their own isolated output folder.'}
if ($LocalPath -and ($FourPhase -or $OnlyCase)) {throw 'LocalPath is a separate performance experiment; use a separate output directory.'}
if ($LocalPath) {$Repeats=1}
if (($TwitchLogLines -or $RegisteredCommandSmoke) -and ($FourPhase -or $LocalPath -or $ExtraMode -ne 'Standard' -or -not $OnlyCase)) {
    throw 'Retention and registered-command experiments require explicitly selected standard cases in a separate output directory.'
}
if ($ExtraMode -eq 'ChatSpike' -and ($Minutes -ne 2 -or $Repeats -ne 3)) {throw 'Automated chat spike/recovery requires two minutes and three repetitions.'}
function Assert-NoLinkedAncestor([string]$Path) {
    $candidate=[IO.Path]::GetFullPath($Path)
    while (-not [string]::IsNullOrWhiteSpace($candidate)) {
        if (Test-Path -LiteralPath $candidate) {
            if (((Get-Item -LiteralPath $candidate -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {throw 'Refusing a benchmark cleanup path with a linked ancestor.'}
        }
        $parent=Split-Path -Parent $candidate
        if ([string]::IsNullOrWhiteSpace($parent) -or $parent -eq $candidate) { break }
        $candidate=$parent
    }
}
Assert-NoLinkedAncestor $OutputFolder
$exe=Join-Path $SyntheticFolder 'app\TwitchCraft.exe'
$csv=Join-Path $OutputFolder $(if($ExtraMode -eq 'ChatSpike'){'chat-spike-matrix.csv'}elseif($LocalPath){'local-irc-path.csv'}elseif($FourPhase){'auto-fourphase-matrix.csv'}else{'autoheap-matrix.csv'})
$expectedCount=if($OnlyCase){$OnlyCase.Count}elseif($ExtraMode -ne 'Standard'){$Repeats*$PlayerCounts.Count}elseif($FourPhase -or $LocalPath){$PlayerCounts.Count}else{4*4*3*$Repeats*$PlayerCounts.Count}
if ($FourPhase -and ($Minutes -ne 20 -or $Repeats -ne 1)) {throw 'Automated four-phase requires exactly 20 minutes and one run.'}
$serverWork=Join-Path $OutputFolder 'server-work'
$planPath=Join-Path $OutputFolder 'autoheap-plan.json'
$envs=@('TCB_PLAYER_NODE','TCB_PLAYER_SCRIPT','TCB_PLAYER_COUNT','TCB_JVM_AGENT','TCB_JVM_DIR','TCB_JVM_NONCE','TCB_LOCAL_PATH','TCB_HEAP_PHASE_MODE','TCB_HEAP_MODE','TCB_HEAP_CONFIG','TCB_BENCH_SERVER_DIR','TCB_DATA_DIR','TCB_HEAP_GB','TCB_PROFILE','TCB_WORKLOAD','TCB_SECONDS','TCB_READY_FLAG','TCB_START_FLAG','TCB_AUDIT','TCB_JAVA_SPAWN_FLAG','TCB_SYNTHETIC')
$envs+=@('TCB_TWITCH_LOG_LINES','TCB_REGISTERED_COMMAND_SMOKE','TCB_FINISH_FLAG')
$running=$null
$javaIdentity=$null
$lockStream=$null
# Prevent concurrent runs from modifying the same world, CSV or progress plan.

function Assert-OwnedProcessExit($PidValue, $StartTicks) {
    if ($PidValue -le 0 -or $StartTicks -le 0) {return}
    try {
        $p=Get-Process -Id $PidValue -ErrorAction Ignore
        if ($null -eq $p -or $p.StartTime.ToUniversalTime().Ticks -ne $StartTicks) {return}
        if (-not $p.HasExited) {
            # ONLY processes identified as created for this private workload.
            Stop-Process -Id $PidValue -Force -ErrorAction Stop
            Write-Warning ('Stopped leftover isolated benchmark process PID '+$PidValue)
        }
    } catch { }
}
function Confirm-JavaHeapArguments([int]$JavaPid, [long]$JavaStartTicks, [int]$HeapGB) {
    $jvm=Confirm-BenchJvm $script:activeCase $script:activeNonce $runPid $runStart (Join-Path $serverWork 'server.jar') $HeapGB
    if($jvm.Pid -ne $JavaPid -or $jvm.StartTicks -ne $JavaStartTicks){throw 'Ready identity did not match the actual instrumented Minecraft JVM.'}
    Assert-BenchRuntimeFingerprint $script:activeCase $OutputFolder
    return (Get-StringSha256 $jvm.CommandLine)
}
function Get-StringSha256([string]$Value) {
    $bytes=[Text.Encoding]::UTF8.GetBytes($Value)
    $hasher=[Security.Cryptography.SHA256]::Create()
    try {return ([BitConverter]::ToString($hasher.ComputeHash($bytes))).Replace('-','')} finally {$hasher.Dispose()}
}
function Stop-StrayBenchmarkJava {
    # Never inspect/terminate processes for a linked or unverified world folder.
    # The private marker is also required before New-ServerFolder will clear it.
    if (-not (Test-Path -LiteralPath $serverWork -PathType Container)) {return}
    $candidateDir=Get-Item -LiteralPath $serverWork -Force
    if (($candidateDir.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 -or
        -not (Test-Path -LiteralPath (Join-Path $serverWork '.ultrabench-private-server') -PathType Leaf)) {
        throw 'Refusing cleanup for a linked or unverified benchmark server folder.'
    }
    # A crash can occur after Java starts but before the instrumented process
    # writes spawn.json. Only a Java process whose command line includes THIS
    # disposable benchmark JAR may be cleaned up. Never touch normal servers.
    $jar=(Join-Path $serverWork 'server.jar')
    $jarToken='(?i)(?:^|[\s"])'+[regex]::Escape($jar)+'(?=$|[\s"])'
    try {
        $matches=@(Get-CimInstance -ClassName Win32_Process -Filter "Name='java.exe' OR Name='javaw.exe'" -ErrorAction Stop |
            Where-Object { $_.CommandLine -and
                $_.CommandLine -match $jarToken })
        foreach($candidate in $matches) {
            $javaProcess=Get-Process -Id ([int]$candidate.ProcessId) -ErrorAction SilentlyContinue
            if ($null -eq $javaProcess) { continue }
            # Recheck that the *same* observed PID still has the expected image
            # and creation timestamp before requesting termination.
            $start=$javaProcess.StartTime.ToUniversalTime().Ticks
            $live=Get-CimInstance -ClassName Win32_Process -Filter ('ProcessId='+[int]$candidate.ProcessId) -ErrorAction Stop
            if ($null -eq $live -or [string]$live.CommandLine -notmatch $jarToken) { continue }
            $same=Get-Process -Id ([int]$candidate.ProcessId) -ErrorAction SilentlyContinue
            if ($null -ne $same -and $same.StartTime.ToUniversalTime().Ticks -eq $start) {
                Stop-Process -Id ([int]$candidate.ProcessId) -Force -ErrorAction Stop
                $same.WaitForExit(3000) | Out-Null
                if(-not $same.HasExited){throw 'A private Java process could not be stopped; world cleanup is unsafe.'}
                Write-Warning ('Cleaned up orphaned Java process for disposable benchmark world, PID '+$candidate.ProcessId)
            }
        }
    } catch {
        throw ('Cannot establish safe private Java cleanup: '+$_.Exception.Message)
    }
}
function Save-Checkpoint {
    $tmp=$csv+'.tmp'
    # Preserve saved cases not yet visited during this resumed execution.
    # Otherwise an interruption would discard valid later results.
    $combined=New-Object 'System.Collections.Generic.List[object]'
    $seen=@{}
    foreach($row in $script:results) { $combined.Add($row); $seen[[string]$row.Key]=$true }
    foreach($key in $existing.Keys) {if (-not $seen.ContainsKey([string]$key)) {$combined.Add($existing[$key])}}
    Export-BenchCsvInvariant $combined $tmp
    Publish-BenchCheckpoint $tmp $csv
}
function Assert-Environment {
    if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) {throw 'Instrumented TwitchCraft missing. Run the synthetic stage first.'}
    Assert-BenchBuildFingerprint $SyntheticFolder $root
    Assert-BenchAgentPackage $root
    $inputs=Resolve-BenchServerInputs $BenchmarkVersion $BenchmarkServerJar $BenchmarkJavaExe $BenchmarkServerDirectory
    $script:javaExe=$inputs.Java
    $script:version=$inputs.Version
    $script:originalDir=$inputs.Directory
    # A linked source could alias server-work while evading lexical overlap
    # checks. Refuse ambiguity instead of risking the normal server/world.
    Assert-NoLinkedAncestor $script:originalDir
    $script:sourceJar=$inputs.Jar
    Assert-NoLinkedAncestor $script:sourceJar
    # Never recycle a test world that overlaps the user's actual Minecraft
    # server directory or the original JAR. Even an incorrectly configured
    # results destination must not allow deletion of original server files.
    $sourceRoot=[IO.Path]::GetFullPath($script:originalDir).TrimEnd([char[]]@('\','/'))
    $benchRoot=[IO.Path]::GetFullPath($serverWork).TrimEnd([char[]]@('\','/'))
    $sourceJarFull=[IO.Path]::GetFullPath($script:sourceJar)
    if ($sourceRoot.Equals($benchRoot,[StringComparison]::OrdinalIgnoreCase) -or
        $sourceRoot.StartsWith($benchRoot+'\',[StringComparison]::OrdinalIgnoreCase) -or
        $benchRoot.StartsWith($sourceRoot+'\',[StringComparison]::OrdinalIgnoreCase) -or
        $sourceJarFull.StartsWith($benchRoot+'\',[StringComparison]::OrdinalIgnoreCase) -or
        $sourceJarFull.Equals($benchRoot,[StringComparison]::OrdinalIgnoreCase)) {
        throw 'Refusing benchmark: the disposable world overlaps the original Minecraft server directory or JAR.'
    }
    if (-not (Test-Path -LiteralPath $script:javaExe -PathType Leaf) -or
        -not (Test-Path -LiteralPath $script:sourceJar -PathType Leaf)) {throw 'Configured Java executable or Minecraft server JAR is missing.'}
    $script:eula=Join-Path $script:originalDir 'eula.txt'
    Assert-NoLinkedAncestor $script:eula
    if (-not (Test-BenchAcceptedEula $script:originalDir)) {
        throw (Get-BenchServerSetupHelp "An accepted Minecraft EULA is required at $script:eula.")
    }
    if ([string]::IsNullOrWhiteSpace($script:version)) {throw 'MinecraftVersion was missing from TwitchCraft config.'}
    $script:javaHash=(Get-FileHash -LiteralPath $script:javaExe -Algorithm SHA256).Hash
    $script:jarHash=(Get-FileHash -LiteralPath $script:sourceJar -Algorithm SHA256).Hash
    # TwitchCraft.exe is an apphost and may stay identical while the actual
    # TwitchCraft.dll/dependency binaries change. Fingerprint the published
    # executable, libraries and runtime configuration as one build identity.
    $buildFiles=@(Get-ChildItem -LiteralPath (Split-Path -Parent $exe) -File -ErrorAction Stop |
        Where-Object {$_.Extension -in @('.exe','.dll','.json')} | Sort-Object Name)
    if ($buildFiles.Count -lt 2) {throw 'Published TwitchCraft build has no verifiable DLL/dependency set.'}
    $buildManifest=[Text.StringBuilder]::new()
    foreach($buildFile in $buildFiles) {
        [void]$buildManifest.Append($buildFile.Name).Append(':').Append((Get-FileHash -LiteralPath $buildFile.FullName -Algorithm SHA256).Hash).Append("`n")
    }
    $script:appHash=Get-StringSha256 ($buildManifest.ToString())
    $script:validationHash=(Get-FileHash -LiteralPath (Join-Path $root 'BenchValidation.ps1') -Algorithm SHA256).Hash
    $script:agentHash=(Get-FileHash -LiteralPath (Join-Path $root 'BenchJvmAgent.jar') -Algorithm SHA256).Hash
    $script:evidenceHash=(Get-FileHash -LiteralPath (Join-Path $root 'BenchEvidence.cs.txt') -Algorithm SHA256).Hash
    $script:localPathHash=(Get-FileHash -LiteralPath (Join-Path $root 'BenchLocalPath.cs.txt') -Algorithm SHA256).Hash
    $script:harnessHash=(Get-FileHash -LiteralPath (Join-Path $root 'BenchAutoHeap.cs.txt') -Algorithm SHA256).Hash
    $script:runnerHash=(Get-FileHash -LiteralPath (Join-Path $root 'Run-AutoHeap.ps1') -Algorithm SHA256).Hash
    $script:monitorHash=(Get-FileHash -LiteralPath (Join-Path $root 'TwitchCraftBench.ps1') -Algorithm SHA256).Hash
    $script:playerRuntime=Initialize-BenchPlayers $script:version
    if($script:playerRuntime.Protocol -ne (Get-BenchExpectedProtocol $script:version)){throw 'Player runtime protocol does not match the selected server.'}
    $script:sourceDetails=[pscustomobject]@{PlayerCounts=$PlayerCounts;PlayerRuntime=$script:playerRuntime;PlayerScriptSha256=(Get-FileHash -LiteralPath (Join-Path $root 'BenchPlayers.cjs') -Algorithm SHA256).Hash;PlayerHarnessSha256=(Get-FileHash -LiteralPath (Join-Path $root 'BenchPlayers.cs.txt') -Algorithm SHA256).Hash;Version=$script:version;JavaSha256=$script:javaHash;JarSha256=$script:jarHash;AppBuildFingerprint=$script:appHash;HarnessSha256=$script:harnessHash;RunnerSha256=$script:runnerHash;MonitorSha256=$script:monitorHash;Minutes=$Minutes;Repeats=$Repeats;LocalPath=[bool]$LocalPath;ExtraMode=$ExtraMode;ValidationSha256=$script:validationHash;JvmAgentSha256=$script:agentHash;EvidenceSha256=$script:evidenceHash;LocalPathSha256=$script:localPathHash;Scheme=$(if($FourPhase){'20min real Java four-phase with registered mixed TwitchCraft IRC commands and synthetic chat UI'}else{'real Java Xms2G Xmx2/4/8/16G + registered mixed TwitchCraft IRC commands and synthetic chat UI; not live Twitch'})}
}
function Assert-BenchmarkPortAvailable {
    # Both the server port and TwitchCraft's own RCON port are used by the
    # instrumented real Java server. Check before starting a new world.
    foreach ($port in @(25597,25598)) {
        $listener=$null
        try {
            $listener=[Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,$port)
            $listener.Start()
        } catch {
            throw ('Isolated Minecraft benchmark TCP port '+$port+' is occupied or unavailable.')
        } finally { if ($null -ne $listener) {$listener.Stop()} }
    }
}
function New-ServerFolder([string]$Profile) {
    $jar=Join-Path $serverWork 'server.jar'
    $marker=Join-Path $serverWork '.ultrabench-private-server'
    if (Test-Path -LiteralPath $serverWork -PathType Container) {
        $dir=Get-Item -LiteralPath $serverWork -Force
        if (($dir.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 -or
            -not (Test-Path -LiteralPath $marker -PathType Leaf)) {
            throw 'Refusing to clear an unverified or linked server-work folder. Start a fresh results folder for this version.'
        }
        Assert-NoLinkedAncestor $serverWork
        if (@(Get-ChildItem -LiteralPath $serverWork -Force -Recurse | Where-Object {($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0}).Count -gt 0) {throw 'Refusing to clear a private server containing a linked child.'}
        # Reuse only a byte-identical private JAR. Never hard-link the source.
        if((Get-FileHash -LiteralPath $script:sourceJar -Algorithm SHA256).Hash -ine $script:jarHash){
            throw 'Source server JAR changed during the run. Start a fresh run.'
        }
        $keepJar=(Test-Path -LiteralPath $jar -PathType Leaf) -and
            (Get-FileHash -LiteralPath $jar -Algorithm SHA256).Hash -ieq $script:jarHash
        foreach($item in @(Get-ChildItem -LiteralPath $serverWork -Force)){
            if($item.Name -ceq '.ultrabench-private-server' -or ($keepJar -and $item.Name -ceq 'server.jar')){continue}
            Remove-Item -LiteralPath $item.FullName -Recurse -Force -ErrorAction Stop
        }
    }
    if(-not (Test-Path -LiteralPath $serverWork)){
        [void][IO.Directory]::CreateDirectory($serverWork)
        [IO.File]::WriteAllText($marker,'Private disposable TwitchCraft UltraBench world. Not an original Minecraft world.')
    }
    if(-not (Test-Path -LiteralPath $jar -PathType Leaf)){
        [IO.File]::Copy($script:sourceJar,$jar,$false)
        if((Get-FileHash -LiteralPath $jar -Algorithm SHA256).Hash -ine $script:jarHash){
            throw 'Source server JAR changed during the run or its private copy is corrupt. Refusing mixed server versions.'
        }
    }
    Copy-Item -LiteralPath $script:eula -Destination (Join-Path $serverWork 'eula.txt') -Force
    # Original stress-extreme profile requests; Minecraft may clamp unsupported
    # low values. Record these as REQUESTED values, not verified effective values.
    $view=if($Profile -eq 'Minimum'){2}elseif($Profile -eq 'Maximum'){32}else{12}
    $simulation=if($Profile -eq 'Minimum'){2}elseif($Profile -eq 'Maximum'){32}else{10}
    # Consistent world seed; bind only to localhost; never join public servers.
    $lines=@('server-ip=127.0.0.1','server-port=25597','enable-rcon=false',
      'online-mode=false','enforce-secure-profile=false','allow-flight=true','level-seed=481295',
      'gamemode=creative','force-gamemode=true',
      'pause-when-empty-seconds=0','enable-jmx-monitoring=true',
      'level-name=world','generate-structures=false','spawn-protection=0',
      ('max-players='+[Math]::Max(2,$PlayerCount)),'player-idle-timeout=0','motd=UltraBench disposable isolated test',
      ('view-distance='+$view),('simulation-distance='+$simulation))
    [IO.File]::WriteAllLines((Join-Path $serverWork 'server.properties'),[string[]]$lines)
}
function Test-SavedRow($row, $ValidatedJustNow=$null,[hashtable]$Cache=$null) {
    # Fresh results were independently validated immediately before manifest creation.
    # Reusing that immutable in-memory verdict for the SAME case saves a second
    # full parse of the workload, JVM and Windows telemetry files. Hashes and
    # identity checks below still run. Resume passes no verdict and ALWAYS
    # independently validates saved evidence.

    try {
        if (-not (Test-BenchStagePaths $row $OutputFolder) -or
            $row.ValidRun -ne 'True' -or $row.JavaCommandlineSha256 -notmatch '^[0-9A-Fa-f]{64}$' -or
            -not (Test-BenchIndexedHashes $row)) {return $false}
        $dir=[string]$row.MonitorFolder
        $summary=Join-Path $dir 'summary.json'
        $samples=Join-Path $dir 'samples.csv'
        $audit=[string]$row.AuditPath
        $caseFolder=Split-Path -Parent $audit
        $validation=if($null -eq $ValidatedJustNow){Test-BenchHeapEvidence $caseFolder $dir}else{$ValidatedJustNow}
        if (-not $validation.Valid) {return $false}
        $s=Get-Content -Encoding UTF8 -LiteralPath $summary -Raw | ConvertFrom-Json
        $a=Get-Content -Encoding UTF8 -LiteralPath $audit -Raw | ConvertFrom-Json
        $ok=($s.Completion -eq 'Completed duration' -and $s.Scenario -ceq $row.Key -and
          $s.WorkloadSource -eq 'Synthetic' -and
          $s.AppProcessId -eq [int]$row.AppPid -and
          $s.AppProcessStartUtcTicks -eq [long]$row.AppStartUtcTicks -and
          $row.JavaStamp -ceq ([string]$a.JavaPid+'_'+[string]$a.JavaStartUtcTicks) -and
          $s.JavaTargetPid -eq $a.JavaPid -and
          $s.JavaTargetStartUtcTicks -eq $a.JavaStartUtcTicks -and
          $s.Metrics.JavaWorkingMB.Count -ge $Minutes*50 -and
          $s.Metrics.JavaCpuCorePct.Count -ge $Minutes*45 -and
          $s.Metrics.AppCpuCorePct.Count -ge $Minutes*45 -and
          $a.ServerReady -eq $true -and $a.StartupPropertiesVerified -eq $true -and
          $a.Failures -eq 0 -and
          $a.HeapGB -eq [int]$row.HeapGB -and
          $a.Profile -ceq $row.Profile -and $a.Workload -ceq $row.Workload -and
          $a.RequestedSeconds -eq ($Minutes*60) -and
          $a.ActualSeconds -ge ($Minutes*60-1) -and $a.ActualSeconds -le ($Minutes*60+10) -and
          [string]::IsNullOrWhiteSpace([string]$a.Error) -and $a.ConsoleCommands -gt 0 -and
          $a.ConsoleCommands -eq $a.ExpectedConsoleCommands -and
          $a.SyntheticChatLines -eq $a.ExpectedSyntheticChatLines)
        if (-not $ok -or $a.SchemaVersion -ne 5 -or $a.PlayerCount -ne $PlayerCount -or
            $validation.Metrics.Players.MinecraftVersion -cne $script:version -or
            $validation.Metrics.Players.Protocol -ne $script:playerRuntime.Protocol) {return $false}
        if ($TwitchLogLines -and $a.EffectiveTwitchLogLines -ne $TwitchLogLines) {return $false}
        if ($RegisteredCommandSmoke -and -not $a.RegisteredCommandSmoke.Verified) {return $false}
        $viewExpected=if($row.Profile -eq 'Minimum'){2}elseif($row.Profile -eq 'Maximum'){32}else{12}
        $simExpected=if($row.Profile -eq 'Minimum'){2}elseif($row.Profile -eq 'Maximum'){32}else{10}
        if ($a.RequestedViewDistance -ne $viewExpected -or
            $a.RequestedSimulationDistance -ne $simExpected -or
            $a.RequestedLowResourceMode -ne ($row.Profile -in @('Minimum','LowResource')) -or
            $a.RequestedMinHeapGB -ne 2) {return $false}
        if ($FourPhase) {
            if ($s.PhaseMode -ne 'FourPhase' -or $a.PhaseMode -ne 'FourPhase' -or
                $row.Key -cne ('AUTOMATED_FOUR_PHASE_MINECRAFT_P'+$PlayerCount)) {return $false}
            $expectedPhases=@{'Idle / baseline'=240;'Normal command workload'=420;'Peak workload'=360;'Recovery'=180}
            if (@($s.Phases).Count -ne 4) {return $false}
            foreach($phase in @($s.Phases)) {
                if (-not $expectedPhases.ContainsKey([string]$phase.Name)) {return $false}
                $needed=[int][Math]::Floor($expectedPhases[[string]$phase.Name]*0.90)
                if ($phase.Samples -lt $needed -or $null -eq $phase.JavaCpuCorePct -or
                    $phase.JavaCpuCorePct.Count -lt [int]($needed*0.88) -or
                    $null -eq $phase.JavaPrivateMB -or $phase.JavaPrivateMB.Count -lt [int]($needed*0.88) -or
                    $phase.UiObserved -lt [int]($needed*0.88)) {return $false}
            }
        } elseif ($s.PhaseMode -ne 'Fixed' -or $a.PhaseMode -ne 'Fixed') {return $false}
        if($null -ne $Cache) {
            $Cache[(Get-BenchEvidenceCacheKey $row)]=[pscustomobject]@{ValidatorFingerprint=$reportValidatorFingerprint;Validation=$validation}
        }
        return $true
    } catch { return $false }
}
$machineLock=$null
try {
    $machineLock=Enter-BenchMachineLock
    Assert-Environment
    [void][IO.Directory]::CreateDirectory($OutputFolder)
    $lockPath=Join-Path $OutputFolder 'autoheap-running.lock'
    try {
        $lockStream=[IO.File]::Open($lockPath,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    } catch { throw 'Another benchmark process is already running against this result folder. Cannot safely run both.' }
    $plan=[pscustomobject]@{SchemaVersion=5;Source=$script:sourceDetails;Seed=481295;Mode=$(if($ExtraMode -eq 'ChatSpike'){'ChatSpike'}elseif($FourPhase){'FourPhase'}else{'HeapMatrix'});Heaps=@(2,4,8,16);Profiles=@('Minimum','LowResource','Normal','Maximum');Loads=@('Low','Normal','Heavy');Minutes=$Minutes;Repeats=$Repeats}
    if ($TwitchLogLines -or $RegisteredCommandSmoke) {
        $plan.Source | Add-Member -NotePropertyName TwitchLogLines -NotePropertyValue $TwitchLogLines
        $plan.Source | Add-Member -NotePropertyName RegisteredCommandSmoke -NotePropertyValue ([bool]$RegisteredCommandSmoke)
    }
    if (Test-Path -LiteralPath $planPath -PathType Leaf) {
        $old=Get-Content -Encoding UTF8 -LiteralPath $planPath -Raw | ConvertFrom-Json
        # Older plans embedded a selection parameter in Source; it has no
        # effect on workload or measurements. Accept a full saved plan only.
        if ($old.Source.PSObject.Properties['OnlyCase']) {
            if (-not [string]::IsNullOrWhiteSpace([string]$old.Source.OnlyCase)) {
                throw 'A saved single-case plan cannot be treated as a full matrix; use its original folder.'
            }
            $old.Source.PSObject.Properties.Remove('OnlyCase')
        }
        if (($old | ConvertTo-Json -Depth 9 -Compress) -cne ($plan | ConvertTo-Json -Depth 9 -Compress)) {
            throw 'The Minecraft version, server JAR, Java executable, harness, or test plan changed. Start a new all-in-one run; do not mix results.'
        }
    } else {
        # Do not assign today's build and server identity to an existing matrix.
        foreach($indexName in @('autoheap-matrix.csv','auto-fourphase-matrix.csv','local-irc-path.csv','chat-spike-matrix.csv')){
            if(Test-Path -LiteralPath (Join-Path $OutputFolder $indexName)){
                throw 'Saved Minecraft results lack autoheap-plan.json. Restore the original plan or start a separate run.'
            }
        }
        $pendingPlan=$planPath+'.'+[Guid]::NewGuid().ToString('N')+'.tmp'
        [IO.File]::WriteAllText($pendingPlan,($plan | ConvertTo-Json -Depth 9),(New-Object Text.UTF8Encoding($false)))
        [IO.File]::Move($pendingPlan,$planPath)
    }
    $existing=@{}
    $script:results=New-Object 'System.Collections.Generic.List[object]'
    if (Test-Path -LiteralPath $csv -PathType Leaf) {
        foreach($r in @(Import-Csv -LiteralPath $csv)) {
            if ($existing.ContainsKey([string]$r.Key)) {throw ('Duplicate autoheap case in CSV: '+$r.Key)}
            if($r.ValidRun -eq 'True' -and -not (Test-BenchStagePaths $r $OutputFolder)){
                throw ('Saved evidence points outside its stage or case monitor folder for '+$r.Key+'. Use the original result paths or a fresh run.')
            }
            $existing[[string]$r.Key]=$r
        }
    }
    $mode=if($LocalPath){'LocalPath'}else{$plan.Mode}
    $cases=@(Get-BenchMinecraftCases $PlayerCounts $Repeats $mode)
    $fullPlanKeys=@{}
    foreach($planned in $cases) {
        $plannedKey=$planned.Key
        if($fullPlanKeys.ContainsKey($plannedKey)){throw 'Duplicate player scenario in plan.'}
        $fullPlanKeys[$plannedKey]=$true
    }
    if($OnlyCase){
        $selected=@($cases | Where-Object {$OnlyCase -ccontains $_.Key})
        if($selected.Count -ne $OnlyCase.Count){throw 'OnlyCase must contain unique, exact case keys, including each _P1 or _P2 suffix.'}
        if($TwitchLogLines -and @($selected | Where-Object Profile -ne 'Maximum').Count){throw 'The controlled retention experiment requires Maximum profile cases.'}
        $cases=$selected
    }
    foreach($savedKey in $existing.Keys){if(-not $fullPlanKeys.ContainsKey([string]$savedKey)){throw ('Checkpoint contains a case outside the saved full plan: '+$savedKey)}}
    $rng=New-Object -TypeName System.Random -ArgumentList @(48129)
    for($i=$cases.Count-1;$i -gt 0;$i--) {
        $j=$rng.Next($i+1);$temp=$cases[$i];$cases[$i]=$cases[$j];$cases[$j]=$temp
    }
    $idx=0
    $consecutiveReadinessFailures=0
    foreach($test in $cases) {
        $idx++
        $key=$test.Key; $PlayerCount=[int]$test.PlayerCount
        if ($existing.ContainsKey($key) -and (Test-SavedRow $existing[$key] $null $reportEvidenceCache)) {
            $script:results.Add($existing[$key]);Write-Host ('SKIP validated ['+$idx+'/'+$expectedCount+']: '+$key) -ForegroundColor DarkGreen;continue
        }
        $freeBefore=Assert-BenchSpace $OutputFolder (Get-Item -LiteralPath $script:sourceJar).Length
        Write-Host ('AUTO MINECRAFT ['+$idx+'/'+$expectedCount+']: '+$key) -ForegroundColor Cyan
        $caseDir=Join-Path $OutputFolder ('case_'+$idx+'_'+[Guid]::NewGuid().ToString('N').Substring(0,6))
        # A name collision must never reopen a previous attempt.
        [void](New-Item -Path $caseDir -ItemType Directory -ErrorAction Stop)
        $audit=Join-Path $caseDir 'audit.json';$ready=Join-Path $caseDir 'ready.json';$spawn=Join-Path $caseDir 'spawn.json';$go=Join-Path $caseDir 'go.flag'
        $pauseAfterCase=Join-Path $caseDir 'pause-after-case.flag'
        $data=Join-Path $caseDir 'data';[void][IO.Directory]::CreateDirectory($data)
        $monitor=Join-Path $caseDir 'monitor'
        $valid=$false;$reason='';$javaStamp='';$heapCommandHash='';$javaIdentity=$null;$runPid=0;$runStart=0
        $storageFailure=$false
        $failureKind='Setup'
        try {
            # Remove only previously orphaned Java processes running this
            # private results folder's server.jar before destroying its world.
            Stop-StrayBenchmarkJava
            Assert-BenchmarkPortAvailable
            New-ServerFolder $test.Profile
            $cfg=[ordered]@{Server=[ordered]@{
                MinecraftVersion=$script:version;ServerDirectory=$serverWork;
                JarPath=(Join-Path $serverWork 'server.jar');
                Java=@{ExecutablePath=$script:javaExe};BindIP='127.0.0.1';
                Port=25597;MemoryMinGB=2;MemoryMaxGB=[int]$test.HeapGB;
                RCON=@{Port=25598;Password=([Guid]::NewGuid().ToString('N')+[Guid]::NewGuid().ToString('N'))}
            }}
            $cfgPath=Join-Path $caseDir 'config.json'
            [IO.File]::WriteAllText($cfgPath,($cfg | ConvertTo-Json -Depth 8),(New-Object Text.UTF8Encoding($false)))
            $script:activeCase=$caseDir;$script:activeNonce=[Guid]::NewGuid().ToString('N')
            $env:TCB_JVM_AGENT=Join-Path $root 'BenchJvmAgent.jar';$env:TCB_JVM_DIR=$caseDir;$env:TCB_JVM_NONCE=$script:activeNonce
            $env:TCB_PLAYER_NODE=$script:playerRuntime.Node;$env:TCB_PLAYER_SCRIPT=Join-Path $root 'BenchPlayers.cjs';$env:TCB_PLAYER_COUNT=[string]$PlayerCount
            $env:TCB_LOCAL_PATH=$(if($LocalPath -or $ExtraMode -eq 'ChatSpike'){'1'}else{$null})
            $env:TCB_HEAP_MODE='1' ;$env:TCB_HEAP_PHASE_MODE=$(if($FourPhase){'1'}else{$null});$env:TCB_SYNTHETIC=$null
            $env:TCB_HEAP_CONFIG=$cfgPath;$env:TCB_BENCH_SERVER_DIR=$serverWork;$env:TCB_DATA_DIR=$data
            $env:TCB_HEAP_GB=[string]$test.HeapGB;$env:TCB_PROFILE=$test.Profile
            $env:TCB_TWITCH_LOG_LINES=[string]$TwitchLogLines
            $env:TCB_REGISTERED_COMMAND_SMOKE=$(if($RegisteredCommandSmoke){'1'}else{$null})
            $env:TCB_WORKLOAD=$test.Load;$env:TCB_SECONDS=[string]($Minutes*60)
            $env:TCB_READY_FLAG=$ready;$env:TCB_JAVA_SPAWN_FLAG=$spawn;$env:TCB_START_FLAG=$go;$env:TCB_AUDIT=$audit
            $env:TCB_FINISH_FLAG=Join-Path $caseDir 'monitor-finished.flag'
            $running=Start-Process -FilePath $exe -WorkingDirectory (Split-Path -Parent $exe) -WindowStyle Hidden -PassThru
            $runPid=$running.Id;$runStart=$running.StartTime.ToUniversalTime().Ticks
            $failureKind='Readiness'
            $clock=[Diagnostics.Stopwatch]::StartNew()
            # Allow the existing five-minute server boot, perf report, up to
            # 90 seconds for player joins, acknowledged setup and warmup.
            while (-not (Test-Path -LiteralPath $ready -PathType Leaf) -and $clock.Elapsed.TotalMinutes -lt 10) {
                if ($javaIdentity -eq $null -and (Test-Path -LiteralPath $spawn -PathType Leaf)) {
                    try {
                        $sp=Get-Content -Encoding UTF8 -LiteralPath $spawn -Raw | ConvertFrom-Json
                        if ($sp.JavaPid -gt 0 -and $sp.JavaStartUtcTicks -gt 0) {
                            $javaIdentity=@([int]$sp.JavaPid,[long]$sp.JavaStartUtcTicks)
                        }
                    } catch { }
                }
                if ($running.HasExited) {
                    Assert-BenchEvidenceExit $running.ExitCode $data
                    throw 'Instrumented TwitchCraft exited before Minecraft was ready.'
                }
                Start-Sleep -Milliseconds 200
            }
            if (-not (Test-Path -LiteralPath $ready -PathType Leaf)) {throw 'Minecraft/player startup timed out after ten minutes.'}
            $r=Get-Content -Encoding UTF8 -LiteralPath $ready -Raw | ConvertFrom-Json
            if ($r.HeapGB -ne $test.HeapGB -or $r.JavaPid -le 0 -or $r.JavaStartUtcTicks -le 0) {throw 'Minecraft ready flag had wrong heap or Java identity.'}
            $javaIdentity=@([int]$r.JavaPid,[long]$r.JavaStartUtcTicks)
            $javaStamp=[string]$r.JavaPid+'_'+[string]$r.JavaStartUtcTicks
            $heapCommandHash=Confirm-JavaHeapArguments ([int]$r.JavaPid) ([long]$r.JavaStartUtcTicks) ([int]$test.HeapGB)
            $failureKind='Measurements'
            $consecutiveReadinessFailures=0
            & (Join-Path $root 'TwitchCraftBench.ps1') -Mode Attach -Exe $exe -TargetPid $runPid -JavaPid ([int]$r.JavaPid) -Minutes $Minutes -IntervalSeconds 1 -Scenario $key -PhaseMode $(if($FourPhase){'FourPhase'}else{'Fixed'}) -WorkloadSource Synthetic -NoReportOpen -StartSignalFile $go -FinishSignalFile $env:TCB_FINISH_FLAG -PauseAfterCaseFile $pauseAfterCase -OutputFolder $monitor
            if ($LASTEXITCODE -eq 3) {throw [IO.IOException]::new("Monitor could not save $monitor.")}
            if ($LASTEXITCODE -ne 0) {throw 'Monitor failed.'}
            # Maximum profile allows 60 s graceful Java shutdown; leave room
            # for Java flushing and WPF closure before declaring failure.
            $running.WaitForExit(120000) | Out-Null
            if($running.HasExited){Assert-BenchEvidenceExit $running.ExitCode $data}
            if (-not $running.HasExited -or $running.ExitCode -ne 0) {throw 'Instrumented application failed to close successfully.'}
            $validation=Test-BenchHeapEvidence $caseDir $monitor
            [IO.File]::WriteAllText((Join-Path $caseDir 'validation.json'),($validation | ConvertTo-Json -Depth 10))
            Write-BenchEvidenceManifest $caseDir
            if(-not $validation.Valid){throw ('Evidence invalid: '+($validation.Issues -join '; '))}
            $record=[pscustomobject]@{Key=$key;PlayerCount=$PlayerCount;Profile=$test.Profile;HeapGB=$test.HeapGB;Workload=$test.Load;Repeat=$test.Repeat;
                ValidRun='True';Reason='';AppPid=$runPid;AppStartUtcTicks=$runStart;JavaStamp=$javaStamp;JavaCommandlineSha256=$heapCommandHash;
                MonitorFolder=$monitor;AuditPath=$audit;EvidenceManifestSha256=(Get-FileHash -LiteralPath (Join-Path $caseDir 'evidence-sha256.txt') -Algorithm SHA256).Hash;
                SummarySha256=(Get-FileHash -LiteralPath (Join-Path $monitor 'summary.json') -Algorithm SHA256).Hash;
                SamplesSha256=(Get-FileHash -LiteralPath (Join-Path $monitor 'samples.csv') -Algorithm SHA256).Hash;
                AuditSha256=(Get-FileHash -LiteralPath $audit -Algorithm SHA256).Hash}
            if (-not (Test-SavedRow $record $validation $reportEvidenceCache)) {throw 'Monitor/audit evidence did not meet validity requirements.'}
            if($validation.Metrics.DispatcherTimeouts -gt 0){
                Write-Warning ('Verified evidence; Background dispatcher deadline misses in '+$key+': '+$validation.Metrics.DispatcherTimeouts+'/'+$validation.Metrics.DispatcherAttempts+'. See the performance report.')
            }
            $valid=$true
        } catch {
            $reason=$_.Exception.Message
            $storageFailure=Test-BenchStorageError $_.Exception
            if($failureKind -eq 'Readiness'){
                $consecutiveReadinessFailures++
                if(Test-Path -LiteralPath $audit -PathType Leaf) {
                    try {
                        $setupError=(Get-Content -LiteralPath $audit -Encoding UTF8 -Raw | ConvertFrom-Json).Error
                        if($setupError){$reason+=' '+($setupError -split '\r?\n')[0]}
                    } catch {}
                }
            }
            Write-Warning ($key+' INVALID: '+$reason)
        } finally {
            if ($null -ne $running) {Assert-OwnedProcessExit $runPid $runStart; $running.Dispose()}
            if ($javaIdentity -ne $null) {Assert-OwnedProcessExit $javaIdentity[0] $javaIdentity[1]}
            $running=$null
            foreach($envName in $envs) {[Environment]::SetEnvironmentVariable($envName,$null,'Process')}
        }
        if ($valid) {$script:results.Add($record)} else {
            $script:results.Add([pscustomobject]@{Key=$key;PlayerCount=$PlayerCount;Profile=$test.Profile;HeapGB=$test.HeapGB;Workload=$test.Load;Repeat=$test.Repeat;
                ValidRun='False';Reason=$reason;AppPid='';AppStartUtcTicks='';JavaStamp=$javaStamp;JavaCommandlineSha256='';
                MonitorFolder=$monitor;AuditPath=$audit;EvidenceManifestSha256='';SummarySha256='';SamplesSha256='';AuditSha256=''})
        }
        if($storageFailure){
            Write-Warning "Paused after I/O failure in $caseDir. The previous index is unchanged."
            exit 3
        }
        Save-Checkpoint
        Write-BenchSpaceChange $OutputFolder $freeBefore
        if(Test-Path -LiteralPath $pauseAfterCase -PathType Leaf){
            Write-Host ('Paused after saving '+$key+'. Results: '+$csv) -ForegroundColor Cyan
            exit 3
        }
        if(-not $valid -and ($failureKind -eq 'Setup' -or $consecutiveReadinessFailures -ge 2)){
            throw ('Paused after '+$failureKind+' failure in '+$key+'. '+$reason+' Completed cases are saved.')
        }
    }
    # Full runs generate these reports again after visiting the entire stage.
    if(-not ($DeferStageReport -and $OnlyCase)){
        & (Join-Path $root 'Report-Performance.ps1') -Folder $OutputFolder -ValidatedEvidenceCache $reportEvidenceCache
    }
    $passed=@($script:results | Where-Object {$_.ValidRun -eq 'True'}).Count
    Write-Host ('AUTOMATED MINECRAFT RUNS: '+$passed+'/'+$expectedCount+' valid. Results: '+$csv) -ForegroundColor $(if($passed -eq $expectedCount){'Green'}else{'Yellow'})
    if ($passed -ne $expectedCount) {exit 2}
    exit 0
} catch {
    Write-Host ('AUTOHEAP ERROR: '+$_.Exception.Message) -ForegroundColor Red
    if(Test-BenchStorageError $_.Exception){exit 3}
    exit 1
} finally {
    if ($null -ne $running) {Assert-OwnedProcessExit $runPid $runStart; $running.Dispose()}
    if ($javaIdentity -ne $null) {Assert-OwnedProcessExit $javaIdentity[0] $javaIdentity[1]}
    if ($lockStream -ne $null) { $lockStream.Dispose(); $lockStream=$null }
    foreach($envName in $envs) {[Environment]::SetEnvironmentVariable($envName,$null,'Process')}
    Exit-BenchMachineLock $machineLock
}
