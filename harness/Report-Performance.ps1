[CmdletBinding()]
param([Parameter(Mandatory=$true)][string]$Folder,[hashtable]$ValidatedEvidenceCache=$null,
      [hashtable]$ExpectedMatrices=$null)
Set-StrictMode -Version 2
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'BenchValidation.ps1')
$reportValidatorFingerprint=if($null -ne $ValidatedEvidenceCache -and $ValidatedEvidenceCache.Count -gt 0){Get-BenchValidatorFingerprint $PSScriptRoot}else{''}
function F($Value){if($null -eq $Value){return 'missing'};return ([double]$Value).ToString('0.##',[Globalization.CultureInfo]::InvariantCulture)}
$lines=New-Object 'System.Collections.Generic.List[string]'
$lines.Add('# TwitchCraft UltraBench performance evidence')
$lines.Add('')
$lines.Add('CPU: 100% is one logical core. Memory: MiB. Only cases that pass evidence validation enter aggregates. Invalid and missing measurements remain listed. WM_NULL and dispatcher queue latency are separate from frame rendering.')
$lines.Add('')
$lines.Add('The four profiles and 2/4/8/16 GiB maximum heaps are compared within the same workload and duration. A maximum heap is a limit, not consumed RAM. Three repetitions give an initial variability estimate but do not establish statistical significance. No winner is declared for differences smaller than observed variability.')
$lines.Add('Measurement limitation: TwitchCraft CPU and RAM are sampled from the isolated instrumented app, including its existing benchmark-only probes, command scheduler and Minecraft console requests. These are not zero-overhead measurements of the unmodified app. The Java server and Node player clients are measured separately; GPU utilization and presented frame times are not measured.')
$lines.Add('Profile comparisons vary both TwitchCraft settings and Minecraft view/simulation distances. Use matched Maximum cases with a retention override to isolate Twitch log retention.')
$lines.Add('')
$responsivenessIndex=$lines.Count
$responsivenessAnomalies=New-Object 'System.Collections.Generic.List[string]'
$rows=New-Object 'System.Collections.Generic.List[object]'
$powerPlans=New-Object 'System.Collections.Generic.HashSet[string]'
$environmentFlags=New-Object 'System.Collections.Generic.List[string]'
$seenEvidence=New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
$sources=@{}
function Field($Object,[string]$Name){if($null -ne $Object -and $Object.PSObject.Properties[$Name]){return $Object.$Name};return $null}
function Add-DispatcherProbeReport([string]$Priority,[int]$Attempts,[int]$Misses,$Distribution,$MissedTrace) {
    $window=if($Misses -gt 0 -and $MissedTrace.Count){(F ($MissedTrace[0].QueuedMs/1000))+' to '+(F ($MissedTrace[-1].QueuedMs/1000))+' s'}else{'none'}
    $distributionText=if($Attempts -eq $Misses){'no completions'}else{
        (F $Distribution.P50)+' / '+(F $Distribution.P95)+' / '+(F $Distribution.P99)+' / '+(F $Distribution.Max)
    }
    $lines.Add('| '+$Priority+' | '+$Misses+'/'+$Attempts+' ('+(F (100.0*$Misses/$Attempts))+'%) | '+$distributionText+' | '+$window+' |')
}
function Add-SchedulerDiagnostics($Audit) {
    $scheduler=Field $Audit 'Scheduler'
    if($null -eq $scheduler){return}
    $lines.Add('Scheduler (ms from start): start signal '+(F $scheduler.StartSignalObservedMs)+', players released '+(F $scheduler.PlayersReleasedMs)+', first workload loop '+(F $scheduler.FirstLoopMs)+'. Largest loop gap '+(F $scheduler.MaxLoopGapMs)+' ms at '+(F $scheduler.MaxLoopGapAtMs)+' ms.')
    $lines.Add('Command/chat deadline misses: '+$Audit.MissedDeadlines+'/'+$Audit.MissedChatDeadlines+'; first miss at '+(F $scheduler.FirstCommandMissAtMs)+'/'+(F $scheduler.FirstChatMissAtMs)+' ms; maximum lateness '+(F $Audit.MaxLatenessMs)+'/'+(F $Audit.MaxChatLatenessMs)+' ms.')
}
$coverage=@{}
if($null -ne $ExpectedMatrices) {
    $matrices=@(foreach($path in $ExpectedMatrices.Keys){
        $fullPath=[IO.Path]::GetFullPath($path)
        $coverage[$fullPath]=[pscustomobject]@{
            Expected=$ExpectedMatrices[$path].Keys
            Seconds=$ExpectedMatrices[$path].Seconds
            Seen=(New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal))
            Verified=(New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal))
            Unexpected=0;Duplicate=0
        }
        if(Test-Path -LiteralPath $fullPath -PathType Leaf){Get-Item -LiteralPath $fullPath}
    })
} else {
    $matrices=@(Get-ChildItem -LiteralPath $Folder -Recurse -File -Filter '*.csv' | Where-Object {$_.Name -in @('autoheap-matrix.csv','auto-fourphase-matrix.csv','local-irc-path.csv','chat-spike-matrix.csv')})
}
$matrices=@($matrices | Sort-Object FullName -Unique)
foreach($matrix in $matrices){foreach($row in @(Import-Csv -LiteralPath $matrix.FullName)){
    $label=[string]$row.Key
    $check=$coverage[$matrix.FullName]
    if($null -ne $check) {
        if($label -cnotin $check.Expected) {
            $check.Unexpected++
            $lines.Add('- INVALID '+$label+': case is outside this stage plan.')
            continue
        }
        if(-not $check.Seen.Add($label)) {
            $check.Duplicate++
            [void]$check.Verified.Remove($label)
            $lines.Add('- INVALID '+$label+': duplicate index row.')
            continue
        }
    }
    try {
        $validationPassed=$false
        # Rows already marked invalid cannot enter aggregates; preserve their
        # raw diagnostics without the expensive full JVM evidence reparse.
        if($row.ValidRun -ne 'True') {
            $lines.Add('- INVALID '+$label+': '+$row.Reason+'. Case already marked invalid; no evidence revalidation performed.')
        } else {
            $caseDir=Split-Path -Parent $row.AuditPath
            if($null -ne $check -and
                (-not [string]::Equals([IO.Path]::GetFullPath((Split-Path -Parent $caseDir)),$matrix.DirectoryName,[StringComparison]::OrdinalIgnoreCase) -or
                 -not [string]::Equals([IO.Path]::GetFullPath($row.MonitorFolder),(Join-Path ([IO.Path]::GetFullPath($caseDir)) 'monitor'),[StringComparison]::OrdinalIgnoreCase))) {
                throw 'Evidence is outside the planned stage or its case monitor folder.'
            }
            $evidence=Get-BenchReportEvidence $row $ValidatedEvidenceCache $reportValidatorFingerprint
            if(-not $evidence.HashesValid) {
                $lines.Add('- INVALID '+$label+': missing or mismatched indexed evidence.')
            } else {
                $validation=$evidence.Validation
                if($validation.Valid) { $validationPassed=$true }
                else { $lines.Add('- INVALID '+$label+': '+($validation.Issues -join '; ')+'. Execution='+$validation.ExecutionSucceeded+'; delivery='+$validation.WorkloadDelivered+'; Minecraft processing='+$validation.MinecraftProcessed+'; configuration='+$validation.ConfigurationApplied+'; required metrics='+$validation.RequiredMeasurementsValid) }
            }
        }
        if($row.ValidRun -ne 'True' -or -not $validationPassed){
            # Diagnostics from a failed case are useful when the failure IS
            # a slowdown. They remain explicitly unverified and NEVER enter
            # the numerical comparison aggregates.
            if(-not [string]::IsNullOrWhiteSpace([string]$row.AuditPath) -and (Test-Path -LiteralPath $row.AuditPath -PathType Leaf)){
                try {
                    $raw=Get-Content -Encoding UTF8 -LiteralPath $row.AuditPath -Raw | ConvertFrom-Json
                    $lines.Add('  - RAW FAILED-CASE DIAGNOSTIC (not validated, not comparable): attempted seconds='+$raw.ActualSeconds+'/'+$raw.RequestedSeconds+'; command writes='+$raw.WrittenCommands+'/'+$raw.ScheduledCommands+'; workload operations marked Executed='+$raw.ExecutedCommands+'; dispatcher timeouts='+$raw.DispatcherProbeTimeouts+'; missed deadlines='+$raw.MissedDeadlines+'; shutdown graceful='+$raw.ShutdownGraceful+'. See original audit and raw monitor files.')
                    Add-SchedulerDiagnostics $raw
                } catch {$lines.Add('  - Raw audit could not be read: '+$_.Exception.Message)}
            }
            continue
        }
        $a=Get-Content -Encoding UTF8 -LiteralPath $row.AuditPath -Raw | ConvertFrom-Json
        $realHandler=Field $a 'RealCommandHandler'
        $s=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $row.MonitorFolder 'summary.json') -Raw | ConvertFrom-Json
        if($null -ne $check -and $a.RequestedSeconds -ne $check.Seconds){
            throw 'Recorded duration differs from the planned measurement window.'
        }
        $m=$validation.Metrics
        $evidenceId=[string]$s.AppProcessId+'_'+[string]$s.AppProcessStartUtcTicks+'|'+[string]$a.JavaPid+'_'+[string]$a.JavaStartUtcTicks
        if(-not $seenEvidence.Add($evidenceId)){
            $lines.Add('- DUPLICATE '+$label+': the same process measurement was already included; excluded from aggregates.')
            continue
        }
        $matrixRoot=[IO.Path]::GetFullPath((Split-Path -Parent $caseDir))
        $machine=Field $s 'Machine'
        $binary=Field $machine 'BinaryFingerprint'
        if([string]::IsNullOrWhiteSpace([string]$binary)){$binary='unknown-build/'+$caseDir}
        $context=$matrixRoot+'|'+$binary+'|'+(Field $machine 'CpuModel')+'|'+(Field $machine 'LogicalProcessors')+'|'+(Field $machine 'TotalRamMB')+'|'+(Field $machine 'OsBuild')
        if(-not $sources.ContainsKey($context)){$sources[$context]=[pscustomobject]@{Id=('S'+($sources.Count+1));Directory=$matrixRoot;Binary=$binary}}
        $sourceId=$sources[$context].Id
        $planName=[string]$s.Machine.PowerPlan
        if (-not [string]::IsNullOrWhiteSpace($planName)) {[void]$powerPlans.Add($planName)}
        # These per-case observations are already emitted by the monitor.
        # Surface the warnings together at the end for easier comparisons.
        foreach($w in @($s.Warnings)) {
            if ($w -match 'background CPU load|sampling gaps') {
                $environmentFlags.Add(($label+': '+$w))
            }
        }
        $lines.Add('## '+$label)
        $lines.Add('')
        $lines.Add('Source group: '+$sourceId+'.')
        $lines.Add('| Measurement | TwitchCraft (.NET) | Minecraft JVM |')
        $lines.Add('| --- | ---: | ---: |')
        $lines.Add('| CPU average (core %) | '+(F $s.Metrics.AppCpuCorePctTimeWeighted)+' | '+(F $m.JavaCpuCorePctWindows)+' (JVM clock: '+(F $m.JavaCpuCorePctJvm)+') |')
        $lines.Add('| Resident / private committed mean (MiB) | '+(F $m.AppResidentMiB.Mean)+' / '+(F $m.AppPrivateMiB.Mean)+' | '+(F $m.JavaResidentMiB.Mean)+' / '+(F $m.JavaPrivateMiB.Mean)+' |')
        $lines.Add('| JVM heap used / committed / max (MiB) | n/a | '+(F $m.HeapUsedMiB.Mean)+' / '+(F $m.HeapCommittedMiB.Mean)+' / '+(F $m.HeapMaxMiB)+' |')
        $lines.Add('| JVM heap used P95 (% max) | n/a | '+(F $m.HeapUsedPctMax.P95)+' |')
        $lines.Add('| Java GC collections / minute | n/a | '+(F $m.JavaGCCollectionsPerMinute)+' |')
        $pauseText=if($m.JavaGCPauseMs.Count -eq 0){'0 pauses observed (JFR enabled)'}else{(F $m.JavaGCPauseMs.P50)+' / '+(F $m.JavaGCPauseMs.P95)+' / '+(F $m.JavaGCPauseMs.P99)+' / '+(F $m.JavaGCPauseMs.Max)}
        $lines.Add('| Java GC pause P50 / P95 / P99 / max (ms) | n/a | '+$pauseText+' |')
        $lines.Add('| Sampled allocation estimate (MiB/s) | n/a | '+(F $m.AllocationEstimatedMiBPerSecond)+' |')
        $lines.Add('| TPS mean / median | n/a | '+(F $m.TPS.Mean)+' / '+(F $m.TPS.P50)+' |')
        $lines.Add('| Observed tick mean / P95 / P99 / peak (ms) | n/a | '+(F $m.ObservedTickMs.Mean)+' / '+(F $m.ObservedTickMs.P95)+' / '+(F $m.ObservedTickMs.P99)+' / '+(F $m.ObservedTickMs.Max)+' |')
        $lines.Add('| Observed tick overruns >50ms / TPS intervals <18 | n/a | '+$m.ObservedTickOverruns50Ms+' / '+$m.LowTpsIntervals+' |')
        $lines.Add('| WM_NULL responsiveness P95 (ms) | '+(F $m.UiPingMs.P95)+' | n/a |')
        $lines.Add('| WM_NULL timeout rate (%) | '+(F $m.UiFailureRatePct)+' | n/a |')
        $lines.Add('| Minecraft startup / graceful shutdown (ms) | n/a | '+(F $a.StartupMs)+' / '+(F $a.ShutdownMs)+' (exit '+$a.JavaExitCode+') |')
        $lines.Add('')
        $lines.Add('| Dispatcher priority | Deadline misses ('+$a.DispatcherDeadlineMs+' ms) | Completed-only P50 / P95 / P99 / max (ms) | First to last missed enqueue |')
        $lines.Add('| --- | ---: | ---: | ---: |')
        $dispatcherTrace=@(Read-BenchJsonArray (Join-Path $caseDir 'dispatcher-probes.json'))
        $backgroundMisses=@($dispatcherTrace | Where-Object Status -ceq 'TimedOut')
        Add-DispatcherProbeReport 'Background' $m.DispatcherAttempts $m.DispatcherTimeouts $a.DispatcherLatencyMs $backgroundMisses
        $anomalies=@()
        if($m.DispatcherTimeouts -gt 0){$anomalies+='Background '+$m.DispatcherTimeouts+'/'+$m.DispatcherAttempts}
        foreach($priority in @('Input','Render')){
            $observations=Field $a ($priority+'PriorityProbes')
            if(-not $observations){continue}
            $completed=@($observations | Where-Object {$null -ne $_.LatencyMs} | ForEach-Object {[double]$_.LatencyMs})
            $misses=@($observations | Where-Object {$null -eq $_.LatencyMs})
            Add-DispatcherProbeReport $priority @($observations).Count $misses.Count (Get-BenchDistribution $completed) $misses
            if($misses.Count -gt 0){$anomalies+=$priority+' '+$misses.Count+'/'+@($observations).Count}
        }
        $lines.Add('')
        if($anomalies.Count){$responsivenessAnomalies.Add('- '+$label+' has deadline misses ('+($anomalies -join ', ')+').')}
        $retention=Field $a 'EffectiveTwitchLogLines'
        if($retention){$lines.Add('Effective Twitch log retention: '+$retention+' entries.')}
        $smoke=Field $a 'RegisteredCommandSmoke'
        if($smoke){
            $lines.Add('Simulated IRC '+$smoke.Command+' used the registered handler. Frame-to-handler-completion '+(F $smoke.DispatchCompletedMs)+' ms; frame-to-Minecraft verification '+(F $smoke.ServerVerifiedMs)+' ms; tokens charged '+$smoke.TokensCharged+'. This single pre-measurement check excludes Twitch network traffic.')
        }
        Add-SchedulerDiagnostics $a
        $needsWorkloadTrace=$a.ChatSpikeRecovery -or ($a.PhaseMode -eq 'FourPhase' -and -not $a.LocalIRCPath)
        $workloadOps=@()
        if($needsWorkloadTrace){
            $workloadOps=@(Read-BenchJsonArray (Join-Path $caseDir 'operations.json') |
                Where-Object {$_.Kind -in @('Workload','LocalIRC')})
        }
        if($realHandler -and $a.GameplayCommand -eq 'Mixed'){
            $commandCounts=[System.Collections.Generic.Dictionary[string,int]]::new([StringComparer]::Ordinal)
            if($needsWorkloadTrace){
                foreach($op in $workloadOps){
                    $name=[string]$op.Command
                    if($commandCounts.ContainsKey($name)){$commandCounts[$name]++}
                    else{$commandCounts[$name]=1}
                }
            } else {
                // The independent validator proved the complete command sequence.
                // A fixed-rate report does not need to reparse operations.json.
                for($i=0;$i -lt [int]$a.ScheduledCommands;$i++){
                    $name=if($i%$a.AnvilInterval -eq ($a.AnvilInterval-1)){'!anvil'}else{[string]$a.CommandMix[$i%($a.CommandMix.Count-1)]}
                    if($commandCounts.ContainsKey($name)){$commandCounts[$name]++}
                    else{$commandCounts[$name]=1}
                }
            }
            $parts=@(foreach($command in @($a.CommandMix)){
                $count=if($commandCounts.ContainsKey([string]$command)){$commandCounts[[string]$command]}else{0}
                $command+': '+$count
            })
            $lines.Add('Registered command mix (one !anvil per 64 commands): '+($parts -join '; ')+'.')
            $lines.Add('Expected gameplay token spend: '+$a.ExpectedGameplayTokenSpend+' across '+$a.BenchmarkViewerCount+' separate viewers; !night cost: '+$a.GameplayNightCost+'; !troll cost: '+$a.GameplayTrollCost+'; !anvil cost: '+$a.GameplayAnvilCost+'.')
        }
        $lines.Add('Commands scheduled / attempted / written / executed / failed / timed out: '+$a.ScheduledCommands+' / '+$a.AttemptedCommands+' / '+$a.WrittenCommands+' / '+$a.ExecutedCommands+' / '+$a.FailedCommands+' / '+$a.TimedOutCommands+'. Executed rate: '+(F $a.AchievedCommandRate)+'/s; chat rate: '+(F $a.AchievedChatRate)+'/s. Maximum backlog: '+$a.MaxBacklog+'; missed deadlines: '+$a.MissedDeadlines+'; timing drift: '+(F $a.TimingDriftMs)+' ms.')
        $lines.Add('')
        $lines.Add('Real handler completion latency (verification excluded) P50 / P95 / P99 / max: '+(F $a.CommandLatencyMs.P50)+' / '+(F $a.CommandLatencyMs.P95)+' / '+(F $a.CommandLatencyMs.P99)+' / '+(F $a.CommandLatencyMs.Max)+' ms.')
        if($a.SchemaVersion -eq 5){
            $lines.Add('Minecraft '+$m.Players.MinecraftVersion+'; connected players: '+$a.PlayerCount+'; server-observed horizontal travel: '+(F $m.Players.ServerDistanceBlocks)+' blocks. Client CPU mean: '+(F $m.Players.NodeCpuCorePct)+' core %; resident memory mean: '+(F $m.Players.NodeWorkingMiB.Mean)+' MiB (separate from TwitchCraft/JVM).')
            $lines.Add('Server-observed mean horizontal speed per active player: '+(F $m.Players.ServerMeanSpeedBlocksPerSecond)+' blocks/s; client-reported travel: '+(F $m.Players.ClientReportedDistanceBlocks)+' blocks; server/client distance ratio: '+(F $m.Players.ServerToClientDistanceRatio)+'. These are estimated travel diagnostics, not fixed-speed guarantees: sampled axis displacements may miss reversals or overstate diagonal travel, so they are not exact path lengths.')
            if($m.Players.DamageProtectionVerified){
                $lines.Add('Creative mode, Resistance V, full health and safe flight altitude verified for all simulated players. New anvil-compatible scenario flies at Y=300 (legacy Y=320 results are not comparable).')
            }
            $lines.Add('')
            $lines.Add('Client chunk deliveries count the increase between the first and last observed samples within each interval. Sample offsets are seconds from workload start.')
            $lines.Add('')
            $lines.Add('| Interval | Player | First sample (s) | Last sample (s) | Chunk deliveries |')
            $lines.Add('| --- | --- | ---: | ---: | ---: |')
            foreach($window in $m.Players.ChunkWindows){
                $lines.Add('| '+$window.Phase+' | '+$window.Player+' | '+(F $window.FirstSeconds)+' | '+(F $window.LastSeconds)+' | '+$window.Deliveries+' |')
            }
        }
        if($realHandler){$lines.Add('Offline IRC-to-handler completion P50 / P95 / P99 / max: '+(F $a.EndToEndMs.P50)+' / '+(F $a.EndToEndMs.P95)+' / '+(F $a.EndToEndMs.P99)+' / '+(F $a.EndToEndMs.Max)+' ms. Stages are preserved in operations.json. Eight genuine registered TwitchCraft handlers run, including !anvil placing an anvil every 64 commands. Each operation checks handler success and token spending across 32 viewers. !night independently verifies Minecraft nighttime; the shared heartbeat monitors server liveness without a redundant query after every other handler. The sound effect and transient anvil state are not independently proved. No Twitch network or outgoing chat delivery is measured.')}
        if($realHandler){
            $lines.Add('')
            $lines.Add('| IRC stage | P50 ms | P95 ms | P99 ms | Maximum ms |')
            $lines.Add('| --- | ---: | ---: | ---: | ---: |')
            foreach($stage in $a.LocalIRCStagesMs.PSObject.Properties){$v=$stage.Value;$lines.Add('| '+$stage.Name+' | '+(F $v.P50)+' | '+(F $v.P95)+' | '+(F $v.P99)+' | '+(F $v.Max)+' |')}
        }
        $lines.Add('')
        $lines.Add('Requested view/simulation: '+$a.RequestedViewDistance+'/'+$a.RequestedSimulationDistance+'; effective runtime properties: '+$a.EffectiveViewDistance+'/'+$a.EffectiveSimulationDistance+'. '+$a.EffectiveSettingsSource+'. '+$m.TickMethod)
        if($a.PSObject.Properties.Name -contains 'ProfilerStoppedEarly'){
            $lines.Add('Pre-measurement Minecraft profiler early stop acknowledged: '+[string]([bool]$a.ProfilerStoppedEarly)+'.')
        }
        if($a.ChatSpikeRecovery){
            # These 30s baseline/peak/recovery intervals repeat four times.
            # Classification uses the originally SCHEDULED time, not late delivery.
            $trace=@($workloadOps | Where-Object {$_.Kind -eq 'LocalIRC' -and $_.Status -eq 'Executed'})
            $lines.Add('')
            $lines.Add('### Chat spike and recovery (four reproducible 30-second cycles)')
            $lines.Add('')
            $lines.Add('| Period | Executed commands | Local IRC P95 end-to-end (ms) | Handler completion P95 (ms) |')
            $lines.Add('| --- | ---: | ---: | ---: |')
            foreach($period in @(@{Name='Baseline 15s';Low=0;High=15000},@{Name='Spike 5s';Low=15000;High=20000},@{Name='Recovery 10s';Low=20000;High=30000})){
                $segment=@($trace | Where-Object { ($_.ScheduledMs % 30000) -ge $period.Low -and ($_.ScheduledMs % 30000) -lt $period.High })
                $endToEnd=Get-BenchDistribution @($segment | ForEach-Object {[double]$_.EndToEndMs})
                $handlerLatency=Get-BenchDistribution @($segment | ForEach-Object {[double]$_.LatencyMs})
                $lines.Add('| '+$period.Name+' | '+$segment.Count+' | '+(F $endToEnd.P95)+' | '+(F $handlerLatency.P95)+' |')
            }
            $lines.Add('')
            $lines.Add('Spike/recovery is synthetic local IRC + UI chat-log pressure, with connected simulated players; no Twitch network latency is measured.')
        }
        if($a.PhaseMode -eq 'FourPhase' -and -not $a.LocalIRCPath){
          try {
            $lines.Add('')
            $lines.Add('### Four-phase breakdown (verified evidence)')
            $lines.Add('')
            $lines.Add('Each phase is grouped by its measured-time interval. JVM heap/GC/tick data come from the real JVM. TPS is estimated from consecutive acknowledged game-time heartbeats wholly within a phase. Tick-ring observations are sampled, not exhaustive. WPF CPU, memory and responsiveness are from the independently monitored application.')
            $lines.Add('')
            $lines.Add('| Phase | Samples | App CPU % | JVM CPU % | JVM private MiB | JVM heap used MiB | GC pause count / P95 ms | TPS estimate | Tick P95 ms | Executed commands | Handler completion P95 ms | UI deadline failures |')
            $lines.Add('| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |')
            $samples=@(Read-BenchJsonLines (Join-Path $caseDir 'jvm-samples.jsonl'))
            $events=@(Read-BenchJsonLines (Join-Path $caseDir 'jvm-events.jsonl'))
            $beats=@(Read-BenchJsonArray (Join-Path $caseDir 'heartbeats.json') | Sort-Object AtMs)
            $ops=$workloadOps
            $ui=$dispatcherTrace
            $ranges=@([pscustomobject]@{Name='Idle / baseline';Start=0;End=240},[pscustomobject]@{Name='Normal command workload';Start=240;End=660},[pscustomobject]@{Name='Peak workload';Start=660;End=1020},[pscustomobject]@{Name='Recovery';Start=1020;End=1200})
            foreach($range in $ranges){
                $name=[string]$range.Name;$from=[double]$range.Start;$to=[double]$range.End
                $phase=@($s.Phases | Where-Object {$_.Name -ceq $name})
                if($phase.Count -ne 1){throw ('Missing measured four-phase section '+$name)}
                $within=@($samples | Where-Object {$_.EpochMs -ge $a.MeasureStartEpochMs+($from*1000) -and $_.EpochMs -lt $a.MeasureStartEpochMs+($to*1000)})
                $gc=@($events | Where-Object {$_.Kind -eq 'GCPause' -and $_.StartEpochMs -ge $a.MeasureStartEpochMs+($from*1000) -and $_.StartEpochMs -lt $a.MeasureStartEpochMs+($to*1000)})
                $tix=@($within | ForEach-Object {$_.ObservedTickMs})
                $phaseOps=@($ops | Where-Object {$_.ScheduledMs -ge $from*1000 -and $_.ScheduledMs -lt $to*1000})
                $handlerP95=(Get-BenchDistribution @($phaseOps | ForEach-Object {[double]$_.LatencyMs})).P95
                $segment=@($beats | Where-Object {$_.AtMs -ge $from*1000 -and $_.AtMs -lt $to*1000})
                $rates=New-Object 'System.Collections.Generic.List[double]'
                for($i=1;$i -lt $segment.Count;$i++){
                    $elapsed=([double]$segment[$i].AtMs-[double]$segment[$i-1].AtMs)/1000
                    if($elapsed -gt 0){$rates.Add(([double]$segment[$i].GameTick-[double]$segment[$i-1].GameTick)/$elapsed)}
                }
                $gcP95=(Get-BenchDistribution @($gc | ForEach-Object {$_.DurationMs})).P95
                $executed=@($phaseOps | Where-Object {$_.Status -eq 'Executed'}).Count
                $timedOut=@($ui | Where-Object {$_.QueuedMs -ge $from*1000 -and $_.QueuedMs -lt $to*1000 -and $_.Status -eq 'TimedOut'}).Count
                $heap=(Get-BenchDistribution @($within | ForEach-Object {$_.HeapUsedBytes/1MB})).Mean
                $tpsMean=(Get-BenchDistribution $rates.ToArray()).Mean
                $tickP95=(Get-BenchDistribution $tix).P95
                $lines.Add('| '+$name+' | '+$phase[0].Samples+' | '+(F $phase[0].AppCpuCorePct.Mean)+' | '+(F $phase[0].JavaCpuCorePct.Mean)+' | '+(F $phase[0].JavaPrivateMB.Mean)+' | '+(F $heap)+' | '+$gc.Count+' / '+(F $gcP95)+' | '+(F $tpsMean)+' | '+(F $tickP95)+' | '+$executed+' / '+$phaseOps.Count+' | '+(F $handlerP95)+' | '+$timedOut+' |')
            }
            $lines.Add('')
            $lines.Add('Idle and Recovery have no scheduled payload commands; command latency is reported as missing for those phases, not zero. GC pause counts indicate events whose start falls within the phase; straddling boundary effects are possible.')
          } catch {
            $lines.Add('- OPTIONAL PHASE BREAKDOWN UNAVAILABLE: '+$_.Exception.Message+'. The independently validated full-run measurements above remain available.')
          }
        }

        $lines.Add('')
        foreach($warning in @($validation.Warnings)){$lines.Add('- '+$warning)}
        $lines.Add('')
        $rows.Add([pscustomobject]@{Source=$sourceId;Profile=$row.Profile;HeapGB=[int]$row.HeapGB;Workload=$row.Workload;Experiment=($(if($a.LocalIRCPath){'Focused registered IRC'}else{'Registered IRC'})+$(if($a.SchemaVersion -eq 5){' / '+$a.PlayerCount+' player(s) / '+$a.PlayerScenario+' / Minecraft '+$m.Players.MinecraftVersion}else{' / no players'}));Seconds=$a.RequestedSeconds;Repeat=$row.Repeat;JavaCpu=$m.JavaCpuCorePctWindows;PrivateMiB=$m.JavaPrivateMiB.Mean;HeapMiB=$m.HeapUsedMiB.Mean;TPS=$m.TPS.Mean;TickP95=$m.ObservedTickMs.P95;CommandP95=$a.CommandLatencyMs.P95;DispatcherTimeouts=$m.DispatcherTimeouts})
        if($null -ne $check){[void]$check.Verified.Add($label)}
    } catch {$lines.Add('- INVALID/MISSING '+$label+': '+$_.Exception.Message)}
}}
$responsivenessHeader=[string[]]@('## Responsiveness in verified cases','',
    'Verification covers evidence and workload delivery. A dispatcher deadline miss is a performance anomaly. Completed-only percentiles exclude misses and cannot describe the full latency distribution when misses occur.',
    'Background, Input, and Render measure WPF queue service at those priorities. Input and Render are proxies for UI work and do not measure physical input or displayed frames. Input and Render probes may be absent in older results.','')
$lines.InsertRange($responsivenessIndex,$responsivenessHeader)
$lines.InsertRange($responsivenessIndex+$responsivenessHeader.Count,$responsivenessAnomalies)
if(-not $responsivenessAnomalies.Count){$lines.Insert($responsivenessIndex+$responsivenessHeader.Count,'No dispatcher deadline misses were reported in verified cases.')}
$lines.Insert($responsivenessIndex+$responsivenessHeader.Count+[Math]::Max(1,$responsivenessAnomalies.Count),'')
$lines.Add('## Measurement-environment warnings')
$lines.Add('')
$lines.Add('Warnings are informational. They never change evidence acceptance or exclude an otherwise valid case from numerical aggregates.')
if($powerPlans.Count -gt 1){$environmentFlags.Add('Different recorded Windows power plans across valid cases: '+([string]::Join('; ', [string[]]@($powerPlans)))+'.')}
if($environmentFlags.Count -eq 0){$lines.Add('No environment threshold warnings were detected in accepted cases. This does NOT rule out temperature/clock or external interference.')}
else {foreach($flag in $environmentFlags){$lines.Add('- '+$flag)}}
$lines.Add('')
$lines.Add('## Valid-case comparisons and variability')
$lines.Add('')
foreach($source in @($sources.Values | Sort-Object Id)){$lines.Add('- '+$source.Id+': '+$source.Directory+'; application fingerprint '+$source.Binary+'.')}
$lines.Add('Source groups keep different matrix roots, builds and hardware contexts separate; duplicated process captures never increase n.')
$lines.Add('')
$lines.Add('| Source | Profile | Xmx GiB | Workload | Seconds | n | Java CPU mean (range) | Private MiB mean (range) | TPS mean | Tick P95 mean ms | Command P95 mean ms | Cases with dispatcher timeouts |')
$lines.Add('| --- | --- | ---: | --- | ---: | ---: | --- | --- | ---: | ---: | ---: | ---: |')
foreach($group in @($rows | Group-Object Source,Profile,HeapGB,Workload,Seconds,Experiment | Sort-Object Name)){
    $g=@($group.Group);$first=$g[0]
    $cpu=$g | Measure-Object JavaCpu -Average -Minimum -Maximum;$mem=$g | Measure-Object PrivateMiB -Average -Minimum -Maximum
    $timeouts=@($g | Where-Object {$_.DispatcherTimeouts -gt 0}).Count
    $lines.Add('| '+$first.Source+' | '+$first.Profile+' | '+$first.HeapGB+' | '+$first.Workload+' ('+$first.Experiment+') | '+$first.Seconds+' | '+$g.Count+' | '+(F $cpu.Average)+' ('+(F $cpu.Minimum)+' - '+(F $cpu.Maximum)+') | '+(F $mem.Average)+' ('+(F $mem.Minimum)+' - '+(F $mem.Maximum)+') | '+(F ($g | Measure-Object TPS -Average).Average)+' | '+(F ($g | Measure-Object TickP95 -Average).Average)+' | '+(F ($g | Measure-Object CommandP95 -Average).Average)+' | '+$timeouts+'/'+$g.Count+' |')
}
if($rows.Count -eq 0){$lines.Add('No valid Minecraft cases are available; no performance averages or heap rankings were computed.')}
$lines.Add('')
$lines.Add('Application startup and synthetic .NET GC/diagnostic measurements, including WPF CompositionTarget.Rendering callback intervals and populated SQLite token throughput, remain in their startup/synthetic reports. Rendering callbacks are NOT GPU-presented FPS. Windows power plan, CPU model and RAM are recorded per monitor. Background CPU includes the separate Node.js player simulator in automated Minecraft runs, so it is not purely unrelated system load. CPU/frequency observations are contextual; thermal throttling is not independently verified.')
$status=@{}
foreach($path in @($coverage.Keys | Sort-Object)){
    $check=$coverage[$path]
    $missing=@($check.Expected | Where-Object {-not $check.Verified.Contains($_)})
    $status[$path]=[pscustomobject]@{
        Verified=$check.Verified.Count;Expected=$check.Expected.Count
        Missing=$missing;Unexpected=$check.Unexpected;Duplicate=$check.Duplicate
        Complete=($missing.Count -eq 0 -and $check.Unexpected -eq 0 -and $check.Duplicate -eq 0)
    }
    $lines.Add('')
    $lines.Add(('Verified {0}/{1} for {2}. Unexpected rows {3}, duplicate rows {4}.' -f $check.Verified.Count,$check.Expected.Count,(Split-Path -Leaf $path),$check.Unexpected,$check.Duplicate))
    if($missing.Count){$lines.Add('Missing or unverified case keys: '+($missing -join ', '))}
}
[IO.File]::WriteAllLines((Join-Path $Folder 'PERFORMANCE-REPORT.md'),$lines.ToArray(),(New-Object Text.UTF8Encoding($false)))
Write-Host ('Performance report: '+(Join-Path $Folder 'PERFORMANCE-REPORT.md'))
if($null -ne $ExpectedMatrices){return $status}
