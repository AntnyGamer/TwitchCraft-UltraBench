# Additional schema-5 evidence checks. Throws on incomplete player workloads.
function Get-BenchPlayerPhase([double]$AtMs,[bool]$FourPhase) {
    if(-not $FourPhase){return 'Active'}
    # Ignore one second on either side of transitions when checking motion;
    # a flight/acknowledgment can straddle a phase boundary.
    if($AtMs -lt 239000){return 'Idle'}
    if($AtMs -ge 241000 -and $AtMs -lt 659000){return 'Normal'}
    if($AtMs -ge 661000 -and $AtMs -lt 1019000){return 'Peak'}
    if($AtMs -ge 1021000){return 'Recovery'}
    return 'Boundary'
}
function Test-BenchPlayerEvidence([string]$CaseDir,$Audit,$Operations) {
    $a=$Audit
    if($a.PlayerSimulation -ne $true -or $a.ConnectedPlayer -ne $true -or $a.PlayerScenario -cnotin @('CreativeFlightSquare128-v1','CreativeFlightSquare128-v2','CreativeFlightSquare128-v3','CreativeFlightSquare128-v4','CreativeFlightSquare128-v5','CreativeFlightSquare128-v6') -or
        $a.PlayerCount -lt 1 -or $a.PlayerCount -gt 8 -or $a.PlayerCount -ne [Math]::Floor($a.PlayerCount) -or $a.PlayerNonce -cnotmatch '^[0-9a-f]{32}$') {throw 'Missing/invalid live-player scenario identity.'}
    $plan=Get-Content -LiteralPath (Join-Path $CaseDir 'player-plan.json') -Raw | ConvertFrom-Json
    $identity=Get-Content -LiteralPath (Join-Path $CaseDir 'player-process.json') -Raw | ConvertFrom-Json
    $summary=Get-Content -LiteralPath (Join-Path $CaseDir 'player-summary.json') -Raw | ConvertFrom-Json
    if($plan.host -cne '127.0.0.1' -or $plan.port -ne 25597 -or $plan.count -ne $a.PlayerCount -or $plan.seconds -ne $a.RequestedSeconds -or
        $plan.fourPhase -ne ($a.PhaseMode -ceq 'FourPhase') -or $plan.nonce -cne $a.PlayerNonce -or $identity.Nonce -cne $a.PlayerNonce -or
        $identity.Pid -le 0 -or $identity.StartUtcTicks -le 0 -or $summary.Count -ne $a.PlayerCount -or $summary.Nonce -cne $a.PlayerNonce -or
        $summary.Graceful -ne $true -or -not [string]::IsNullOrWhiteSpace([string]$summary.Error)) {throw 'Player plan/process/cleanup evidence does not agree.'}
    $events=@(Read-BenchJsonLines (Join-Path $CaseDir 'player-events.jsonl'))
    $sequence=@('ready','armed','started')
    if($events.Count -lt 4){throw 'Incomplete player lifecycle.'}
    for($i=0;$i -lt $events.Count;$i++){
        $event=$events[$i]
        $expectedType=if($i -lt 3){$sequence[$i]}else{'sample'}
        if($event.nonce -cne $a.PlayerNonce -or $event.pid -ne $identity.Pid -or $event.type -cne $expectedType){throw 'Unexpected player event, order or identity.'}
    }
    $ready=$events[0]
    $protocol=Get-BenchExpectedProtocol $plan.version
    # Older 777/778 traces predate the protocol field. 779 always requires it.
    $observedProtocol=Get-BenchConfigField $ready 'protocol'
    if(-not $protocol -or $ready.count -ne $a.PlayerCount -or $ready.version -cne $plan.version -or
        (($protocol -eq 779 -or $ready.PSObject.Properties['protocol']) -and $observedProtocol -ne $protocol)){throw 'Player protocol version/count mismatch.'}
    if($a.PlayerScenario -cne 'CreativeFlightSquare128-v1' -and $ready.viewDistance -ne 32){throw 'Player view request would cap the Maximum server profile.'}
    $requiresProtection=$a.PlayerScenario -cin @('CreativeFlightSquare128-v4','CreativeFlightSquare128-v5','CreativeFlightSquare128-v6')
    $reducedProbeRate=$a.PlayerScenario -ceq 'CreativeFlightSquare128-v6'
    $expectedY=if($a.PlayerScenario -cin @('CreativeFlightSquare128-v5','CreativeFlightSquare128-v6')){300}else{320}
    if($requiresProtection){
        $armed=$events[1]
        if($armed.protectedCount -ne $a.PlayerCount){throw 'Not all players confirmed damage protection before the case.'}
        for($i=1;$i -le $a.PlayerCount;$i++){
            $name='TCB_Player'+$i.ToString('00')
            $effect='effect give '+$name+' minecraft:resistance '+($a.RequestedSeconds+180)+' 4 true'
            $confirmed=@($Operations | Where-Object {$_.Kind -ceq 'PlayerSetup' -and $_.TimeBasis -ceq 'Startup' -and
                $_.Command -ceq $effect -and $_.Status -ceq 'Executed' -and $_.Result -eq 1}).Count
            if($confirmed -ne 1){throw ('Missing server acknowledgment of protection for '+$name)}
            if($a.PlayerScenario -cin @('CreativeFlightSquare128-v5','CreativeFlightSquare128-v6')){
                $teleport='tp '+$name+' '+(($i-1)*64)+' 300 0'
                if(@($Operations | Where-Object {$_.Kind -ceq 'PlayerSetup' -and $_.TimeBasis -ceq 'Startup' -and
                    $_.Command -ceq $teleport -and $_.Status -ceq 'Executed' -and $_.Result -eq 1}).Count -ne 1){
                    throw ('Missing safe-altitude teleport acknowledgment for '+$name)
                }
            }
            if($plan.version -like '26.*'){
                $damage='damage '+$name+' 1 minecraft:generic'
                $rejected=@($Operations | Where-Object {$_.Kind -ceq 'PlayerSetup' -and $_.TimeBasis -ceq 'Startup' -and
                    $_.Command -ceq $damage -and $_.Status -ceq 'Executed' -and $_.Result -eq 0}).Count
                if($rejected -ne 1){throw ('Missing server evidence for rejected damage to '+$name)}
            }
        }
    }
    $traceData=Get-Content -LiteralPath (Join-Path $CaseDir 'player-samples.json') -Raw | ConvertFrom-Json
    $trace=@($traceData)
    if($events.Count-3 -ne $trace.Count){throw 'Player raw/received sample counts do not match.'}
    for($index=0;$index -lt $trace.Count;$index++){
        $rawJson=ConvertTo-Json -InputObject $events[$index+3] -Depth 15 -Compress
        $receivedJson=ConvertTo-Json -InputObject $trace[$index].Payload -Depth 15 -Compress
        if($rawJson -cne $receivedJson){throw 'Player raw/received telemetry values do not match.'}
    }
    $duration=1000.0*$a.RequestedSeconds
    $during=@($trace | Where-Object {$_.AtMs -ge 0 -and $_.AtMs -lt $duration})
    if($during.Count -lt [int]($a.RequestedSeconds*.9) -or $during[0].AtMs -gt 1500 -or $during[-1].AtMs -lt $duration-1500){throw 'Insufficient connected-player time coverage.'}
    $previousTime=-1.0;$previousElapsed=-1.0;$previousCpu=-1.0;$playerState=@{};$phaseStates=@{};$chunks=0
    $fourPhase=$a.PhaseMode -ceq 'FourPhase'
    $samplePlayers=[System.Collections.Generic.List[object]]::new($during.Count)
    foreach($sample in $during) {
        $at=Get-BenchFiniteNumber $sample.AtMs 'player sample time'
        $elapsed=Get-BenchFiniteNumber $sample.Payload.elapsedMs 'player elapsed time'
        $cpuMs=Get-BenchFiniteNumber $sample.CpuMs 'player CPU counter'
        $workingMiB=Get-BenchFiniteNumber $sample.WorkingMiB 'player resident memory'
        if($cpuMs -lt 0 -or $cpuMs -lt $previousCpu -or $workingMiB -le 0){throw 'Missing/regressing player CPU or resident memory measurement.'}
        if($at -le $previousTime -or ($previousTime -ge 0 -and $at-$previousTime -gt 2500) -or $elapsed -le $previousElapsed -or
            [Math]::Abs($at-$elapsed) -gt 500 -or $sample.Payload.pid -ne $identity.Pid -or $sample.Payload.nonce -cne $a.PlayerNonce) {throw 'Player samples have gaps, clock drift or mixed process identities.'}
        $seen=[System.Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
        foreach($p in @($sample.Payload.players)) {
            if($seen.ContainsKey([string]$p.name)){throw 'Duplicate player in one sample.'};$seen.Add([string]$p.name,$p)
            foreach($field in @('x','y','z','moves','distance','chunks')){[void](Get-BenchFiniteNumber $p.$field ('player '+$field))}
            if($requiresProtection -and ($p.protected -isnot [bool] -or -not $p.protected -or
                (Get-BenchFiniteNumber $p.health 'simulated player health') -ne 20 -or $p.y -lt ($expectedY-1) -or $p.y -gt ($expectedY+1))){
                throw 'Simulated player damage protection or safe altitude was lost during measurement.'
            }
            if($p.y -lt ($expectedY-10) -or $p.y -gt ($expectedY+10) -or $p.moves -lt 0 -or $p.distance -lt 0 -or $p.chunks -lt 0 -or
                $p.moves -ne [Math]::Floor($p.moves) -or $p.chunks -ne [Math]::Floor($p.chunks)){throw 'Invalid player position/counters.'}
            if($playerState.ContainsKey([string]$p.name)){
                $before=$playerState[[string]$p.name]
                if($p.moves -lt $before.moves -or $p.distance -lt $before.distance -or $p.chunks -lt $before.chunks){throw 'Regressing player counters.'}
            }
            $playerState[[string]$p.name]=$p
            $phase=Get-BenchPlayerPhase $at $fourPhase
            if($phase -ne 'Boundary'){
                $phaseKey=[string]$p.name+'/'+$phase
                if(-not $phaseStates.ContainsKey($phaseKey)){$phaseStates[$phaseKey]=@{First=$p;Last=$p}}
                $first=$phaseStates[$phaseKey].First
                if($phase -in @('Idle','Recovery') -and ($p.moves -ne $first.moves -or [Math]::Abs($p.distance-$first.distance) -gt .001 -or
                    [Math]::Abs($p.x-$first.x)+[Math]::Abs($p.z-$first.z) -gt .5)){throw 'Player moved during four-phase idle/recovery.'}
                $phaseStates[$phaseKey].Last=$p
            }
        }
        if($seen.Count -ne $a.PlayerCount){throw 'A simulated player was missing during measurement.'}
        for($i=1;$i -le $a.PlayerCount;$i++){if(-not $seen.ContainsKey(('TCB_Player'+$i.ToString('00')))){throw 'Unexpected simulated player name.'}}
        $samplePlayers.Add($seen)
        $previousTime=$at;$previousElapsed=$elapsed;$previousCpu=$cpuMs
    }
    $serverDistance=0.0
    $clientDistance=0.0
    $probesByCommand=[System.Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    foreach($op in $Operations){
        if($op.Kind -cne 'PlayerProbe'){continue}
        $submitted=Get-BenchFiniteNumber $op.SubmittedMs 'player probe submission'
        $written=Get-BenchFiniteNumber $op.WrittenMs 'player probe write'
        $ack=Get-BenchFiniteNumber $op.AckMs 'player probe acknowledgment'
        $result=Get-BenchFiniteNumber $op.Result 'player probe result'
        # ReadOutputAsync may observe the reply before WriteLineAsync/FlushAsync
        # resumes. Both timestamps must follow submission; their order can vary.
        if($op.TimeBasis -cne 'Measured' -or $op.Status -cne 'Executed' -or $submitted -lt 0 -or $written -lt $submitted -or
            $ack -lt $submitted -or $result -ne [Math]::Floor($result)){throw 'Invalid/failed server player-probe observation.'}
        if($ack -ge $duration){continue}
        $command=[string]$op.Command
        if(-not $probesByCommand.ContainsKey($command)){$probesByCommand.Add($command,[System.Collections.Generic.List[object]]::new())}
        $probesByCommand[$command].Add($op)
    }
    for($i=1;$i -le $a.PlayerCount;$i++){
        $name='TCB_Player'+$i.ToString('00')
        $commands=@(('execute if entity @a[name='+$name+',gamemode=creative]'),('data get entity '+$name+' Pos[0] 1000'),('data get entity '+$name+' Pos[2] 1000'))
        $queries=@()
        foreach($command in $commands){
            if(-not $probesByCommand.ContainsKey($command)){throw ('Insufficient server player-probe coverage: '+$name)}
            $q=$probesByCommand[$command]
            if($q.Count -lt [int]($a.RequestedSeconds*$(if($reducedProbeRate){.35}else{.65})) -or
                $q[0].AckMs -gt $(if($reducedProbeRate){3500}else{2500}) -or
                $q[-1].AckMs -lt $duration-$(if($reducedProbeRate){3500}else{2500})){throw ('Insufficient server player-probe coverage: '+$name)}
            $last=-1.0
            foreach($op in $q){
                $ack=Get-BenchFiniteNumber $op.AckMs 'player probe acknowledgment'
                [void](Get-BenchFiniteNumber $op.Result 'player probe result')
                if($ack -le $last -or ($last -ge 0 -and $ack-$last -gt $(if($reducedProbeRate){5000}else{3000})) -or ($command -ceq $commands[0] -and $op.Result -ne 1)){throw 'A server player-presence/position probe failed.'}
                $last=$ack
            }
            $queries+=,$q
        }
        $distance=0.0;$phaseDistances=@{Normal=0.0;Peak=0.0}
        foreach($axis in @(1,2)){
            $q=$queries[$axis];$last=$null;$lastPhase='';$stationaryOrigin=@{}
            $nearestIndex=0
            foreach($op in $q){
                $value=[double]$op.Result/1000.0
                $phase=Get-BenchPlayerPhase $op.AckMs $fourPhase
                if($null -ne $last){
                    $step=[Math]::Abs($value-$last);if($step -gt 20){throw 'Player position jumped instead of traversing the route.'};$distance+=$step
                    if($phase -eq $lastPhase -and $phase -in @('Normal','Peak')){$phaseDistances[$phase]+=$step}
                }
                if($phase -in @('Idle','Recovery')){
                    if(-not $stationaryOrigin.ContainsKey($phase)){$stationaryOrigin[$phase]=$value}
                    if([Math]::Abs($value-$stationaryOrigin[$phase]) -gt .5){throw 'Server observed player movement during idle/recovery.'}
                }
                $last=$value;$lastPhase=$phase
                # Corroborate client position with independent server NBT reads.
                while($nearestIndex+1 -lt $during.Count -and [Math]::Abs($during[$nearestIndex+1].AtMs-$op.AckMs) -lt [Math]::Abs($during[$nearestIndex].AtMs-$op.AckMs)){$nearestIndex++}
                $p=$samplePlayers[$nearestIndex][$name]
                $client=if($axis -eq 1){$p.x}else{$p.z}
                if([Math]::Abs($value-$client) -gt 12){throw 'Server/client player positions disagree.'}
            }
        }
        $activeSeconds=if($a.PhaseMode -ceq 'FourPhase'){780}else{$a.RequestedSeconds}
        $newChunks=$playerState[$name].chunks-$samplePlayers[0][$name].chunks
        if($distance -lt $activeSeconds*.5 -or $playerState[$name].moves -lt $activeSeconds -or
            ($reducedProbeRate -and $newChunks -lt 1) -or $playerState[$name].chunks -lt 1){
            throw 'Connected player did not produce measured movement and new chunk deliveries.'
        }
        if($fourPhase){foreach($phase in @('Normal','Peak')){
            $minimum=if($phase -eq 'Normal'){416}else{356}
            $phaseKey=$name+'/'+$phase
            if(-not $phaseStates.ContainsKey($phaseKey) -or $phaseStates[$phaseKey].Last.moves-$phaseStates[$phaseKey].First.moves -lt $minimum -or
                $phaseDistances[$phase] -lt $minimum*.5){throw ('Missing player motion in four-phase '+$phase+' interval.')}
        }}
        $serverDistance+=$distance
        $clientDistance+=$playerState[$name].distance-$samplePlayers[0][$name].distance
        $chunks+=$(if($reducedProbeRate){$newChunks}else{$playerState[$name].chunks})
    }
    $cpuSpan=($during[-1].AtMs-$during[0].AtMs)
    $cpu=100.0*($during[-1].CpuMs-$during[0].CpuMs)/$cpuSpan
    if($cpu -lt 0){throw 'Regressing player process CPU counter.'}
    $windows=@(@{Phase='Whole run';From=0;To=$duration})
    if($fourPhase){
        $windows+=@(
            @{Phase='Idle';From=0;To=240000},
            @{Phase='Normal';From=240000;To=660000},
            @{Phase='Peak';From=660000;To=1020000},
            @{Phase='Recovery';From=1020000;To=1200000}
        )
    }
    $chunkWindows=@(foreach($window in $windows){
        $within=@($during | Where-Object {$_.AtMs -ge $window.From -and $_.AtMs -lt $window.To})
        if($within.Count -lt 2){continue}
        foreach($player in $within[-1].Payload.players){
            $baseline=$within[0].Payload.players | Where-Object {$_.name -ceq $player.name}
            [pscustomobject]@{
                Phase=$window.Phase;Player=$player.name
                FirstSeconds=($within[0].AtMs/1000);LastSeconds=($within[-1].AtMs/1000)
                Deliveries=($player.chunks-$baseline.chunks)
            }
        }
    })
    return [pscustomobject]@{
        Count=$a.PlayerCount;MinecraftVersion=$plan.version;Protocol=$protocol;ServerDistanceBlocks=$serverDistance
        ServerMeanSpeedBlocksPerSecond=($serverDistance/($activeSeconds*$a.PlayerCount))
        ClientReportedDistanceBlocks=$clientDistance
        ServerToClientDistanceRatio=$(if($clientDistance -gt 0){$serverDistance/$clientDistance}else{$null})
        DamageProtectionVerified=$requiresProtection
        ChunkDeliveries=$chunks;ChunkWindows=$chunkWindows
        NodeCpuCorePct=$cpu;NodeWorkingMiB=(Get-BenchDistribution @($during | ForEach-Object {$_.WorkingMiB}))
    }
}
