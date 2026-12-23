# Offline schema-5 negative fixtures; never launches Minecraft or changes config.
[CmdletBinding()]
param([string]$WorkFolder='')
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'BenchValidation.ps1')
if(-not $WorkFolder){$WorkFolder=Join-Path $PSScriptRoot ('Results\player-regression_'+[Guid]::NewGuid().ToString('N'))}
if(Test-Path -LiteralPath $WorkFolder){throw 'Choose a new regression work folder.'}
[void][IO.Directory]::CreateDirectory($WorkFolder)
$assertions=0
function Assert([bool]$Pass,[string]$Message){if(-not $Pass){throw $Message};$script:assertions++}
function Reject([scriptblock]$Action,[string]$Label){$rejected=$false;try{& $Action | Out-Null}catch{$rejected=$true};Assert $rejected $Label}
function Write-Json($Value,[string]$Name){[IO.File]::WriteAllText((Join-Path $case $Name),(ConvertTo-Json -InputObject $Value -Depth 15))}
Add-Type -AssemblyName System.IO.Compression
function New-TestServerJar([string]$Version,[int]$Protocol,[int]$Java=25){
    $path=Join-Path $WorkFolder ("server-$Version-$Protocol-$Java.jar")
    $stream=[IO.File]::Create($path)
    try {
        $zip=[IO.Compression.ZipArchive]::new($stream,[IO.Compression.ZipArchiveMode]::Create)
        try {
            $files=@{
                'META-INF/MANIFEST.MF'='Main-Class: net.minecraft.bundler.Main'
                'META-INF/versions.list'=(('0'*64)+"`t$Version`tserver.jar")
                'META-INF/versions/server.jar'='fixture'
                'version.json'=(@{id=$Version;protocol_version=$Protocol;java_version=$Java} | ConvertTo-Json)
            }
            foreach($name in $files.Keys){
                $writer=[IO.StreamWriter]::new($zip.CreateEntry($name).Open())
                try {$writer.Write($files[$name])} finally {$writer.Dispose()}
            }
        } finally {$zip.Dispose()}
    } finally {$stream.Dispose()}
    return $path
}
foreach($target in @(@('26.3',777,'26.3.0'),@('26.4',778,'26.4.0'),@('26.4.1',779,'26.4.1'))){
    $jar=New-TestServerJar $target[0] $target[1]
    $info=Get-BenchServerJarInfo $jar
    Assert ($info.Version -ceq $target[0] -and $info.Protocol -eq $target[1] -and $info.JavaMajor -eq 25) 'Server release metadata mismatch'
    $selection=Resolve-BenchServerInputs $target[2] $jar 'java.exe' $WorkFolder
    Assert ($selection.Version -ceq $target[0]) 'Incorrect release normalization'
}
Assert ($null -eq (Get-BenchServerJarInfo (New-TestServerJar '26.4.1' 778))) '26.4.1 accepted protocol 778'
Assert ($null -eq (Get-BenchServerJarInfo (New-TestServerJar '26.4.1' 779 21))) '26.4.1 accepted Java 21'
Reject {Resolve-BenchServerInputs '26.4' $jar 'java.exe' $WorkFolder} 'Mismatched explicit release accepted'
Reject {Resolve-BenchServerInputs '26.4.2' $jar 'java.exe' $WorkFolder} 'Unverified patch accepted'
function Save-Trace([switch]$Raw){
    Write-Json $trace 'player-samples.json'
    if($Raw){
        $all=@($events | Where-Object {$_.type -ne 'sample'})+@($trace | ForEach-Object {$_.Payload})
        $all | ForEach-Object {ConvertTo-Json -InputObject $_ -Depth 15 -Compress} | Set-Content -LiteralPath (Join-Path $case 'player-events.jsonl')
    }
}
function Active-Time([double]$At){if($fourPhase){return [Math]::Max(0.0,[Math]::Min(780.0,$At-240))};return $At}
function Position([double]$Seconds,[int]$Index){
    $remaining=4*$Seconds;$x=64*$Index;$z=0
    for($edge=0;$remaining -gt .0001;$edge++){
        $step=[Math]::Min(128.0,$remaining)
        switch(($edge+$Index)%4){0{$x+=$step}1{$z+=$step}2{$x-=$step}3{$z-=$step}}
        $remaining-=$step
    }
    return @($x,$z)
}
foreach($scenario in @(@{Count=1;Seconds=60;FourPhase=$false},@{Count=2;Seconds=60;FourPhase=$false},@{Count=1;Seconds=1200;FourPhase=$true})){
    $count=$scenario.Count;$seconds=$scenario.Seconds;$fourPhase=$scenario.FourPhase
    $case=Join-Path $WorkFolder ('p'+$count+'_'+$seconds);[void][IO.Directory]::CreateDirectory($case)
    $nonce='a'*32
    $audit=[pscustomobject]@{SchemaVersion=5;PlayerSimulation=$true;ConnectedPlayer=$true;PlayerScenario='CreativeFlightSquare128-v2';PlayerCount=$count;PlayerNonce=$nonce;RequestedSeconds=$seconds;PhaseMode=$(if($fourPhase){'FourPhase'}else{'Fixed'})}
    $version=if($count -eq 2){'26.4.1'}elseif($fourPhase){'26.4'}else{'26.3'}
    $plan=@{host='127.0.0.1';port=25597;count=$count;seconds=$seconds;fourPhase=$fourPhase;nonce=$nonce;version=$version}
    $summary=[pscustomobject]@{Count=$count;Nonce=$nonce;Graceful=$true;Error=$null}
    Write-Json $plan 'player-plan.json';Write-Json @{Pid=42;StartUtcTicks=123;Nonce=$nonce} 'player-process.json';Write-Json $summary 'player-summary.json'
    $trace=@();$events=@();$ops=@()
    foreach($type in @('ready','armed','started')){$events+=@{type=$type;pid=42;nonce=$nonce;count=$count;version=$version;viewDistance=32}}
    if($count -eq 2){
        # Exercise the shipping protected-flight workload, including the
        # two-second probe cadence, alongside the legacy evidence fixtures.
        $audit.PlayerScenario='CreativeFlightSquare128-v6'
        $events[0].protocol=779
        $events[1].protectedCount=$count
    }
    for($t=0;$t -lt $seconds;$t++){
        if($t -gt 0){
            $players=@()
            $active=Active-Time $t
            for($i=0;$i -lt $count;$i++){$pos=Position $active $i;$players+=@{name=('TCB_Player'+($i+1).ToString('00'));x=$pos[0];y=320;z=$pos[1];moves=$active*20;distance=$active*4;chunks=$t+1}}
            if($count -eq 2){foreach($player in $players){$player.y=300;$player.protected=$true;$player.health=20}}
            $payload=@{type='sample';pid=42;nonce=$nonce;elapsedMs=$t*1000;players=$players}
            $trace+=[pscustomobject]@{AtMs=($t*1000+20);Payload=$payload;CpuMs=$t*10;WorkingMiB=100};$events+=$payload
        }
        if($count -eq 2 -and $t%2 -ne 0){continue}
        for($i=0;$i -lt $count;$i++){
            $name='TCB_Player'+($i+1).ToString('00');$pos=Position (Active-Time ($t+.2)) $i
            $commands=@(('execute if entity @a[name='+$name+',gamemode=creative]'),('data get entity '+$name+' Pos[0] 1000'),('data get entity '+$name+' Pos[2] 1000'))
            for($axis=0;$axis -lt 3;$axis++){
                $result=if($axis -eq 0){1}elseif($axis -eq 1){[Math]::Floor($pos[0]*1000)}else{[Math]::Floor($pos[1]*1000)}
                $ops+=[pscustomobject]@{Kind='PlayerProbe';Command=$commands[$axis];TimeBasis='Measured';Status='Executed';Result=$result;SubmittedMs=($t*1000+100);WrittenMs=($t*1000+101);AckMs=($t*1000+200)}
            }
        }
    }
    if($count -eq 2){
        for($i=0;$i -lt $count;$i++){
            $name='TCB_Player'+($i+1).ToString('00')
            foreach($command in @("tp $name $($i*64) 300 0","effect give $name minecraft:resistance $($seconds+180) 4 true","damage $name 1 minecraft:generic")){
                $ops+=[pscustomobject]@{Kind='PlayerSetup';Command=$command;TimeBasis='Startup';Status='Executed';Result=[int]($command -notlike 'damage *')}
            }
        }
    }
    Save-Trace -Raw
    $metrics=Test-BenchPlayerEvidence $case $audit $ops
    Assert ($metrics.Count -eq $count -and $metrics.ServerDistanceBlocks -gt 200*$count) ('Connected p'+$count+' fixture should pass')
    Assert ($metrics.ServerMeanSpeedBlocksPerSecond -gt 3.5 -and $metrics.ServerMeanSpeedBlocksPerSecond -lt 4.2) 'Server-observed player speed must match the fixture route'
    Assert ($metrics.ClientReportedDistanceBlocks -gt 200*$count -and $metrics.ServerToClientDistanceRatio -gt .8 -and $metrics.ServerToClientDistanceRatio -lt 1.2) 'Independent server/client travel diagnostics disagree'
    $whole=@($metrics.ChunkWindows | Where-Object {$_.Phase -eq 'Whole run'})
    Assert ($whole.Count -eq $count -and @($whole | Where-Object {$_.Deliveries -ne ($seconds-2)}).Count -eq 0) 'reported chunk deltas exclude the counter at the first sample'
    if($fourPhase){Assert (@($metrics.ChunkWindows).Count -eq 5*$count) 'chunk deltas are present for the whole case and each of the four phases'}
    # Shared validation rules need one representative negative fixture, not three.
    if($count -eq 2){
        Assert ($metrics.Protocol -eq 779) 'Wrong 26.4.1 protocol reported'
        $events[0].protocol=778;Save-Trace -Raw
        Reject {Test-BenchPlayerEvidence $case $audit $ops} 'Wrong protocol accepted on a 26.4.1 trace'
        $events[0].Remove('protocol');Save-Trace -Raw
        Reject {Test-BenchPlayerEvidence $case $audit $ops} 'Missing 779 protocol accepted'
        $events[0].protocol=779
        $events[1].type='started';$events[2].type='armed';Save-Trace -Raw
        Reject {Test-BenchPlayerEvidence $case $audit $ops} 'Out-of-order player events accepted'
        $events[1].type='armed';$events[2].type='started'
        $events[0].viewDistance=12;Save-Trace -Raw
        Reject {Test-BenchPlayerEvidence $case $audit $ops} 'Twelve-chunk client cap accepted'
        $events[0].viewDistance=32;Save-Trace -Raw
        $ops[-1].Result=1
        Reject {Test-BenchPlayerEvidence $case $audit $ops} 'Successful damage was accepted'
        $ops[-1].Result=0
        $trace[20].Payload.players[0].protected=$false;Save-Trace -Raw
        Reject {Test-BenchPlayerEvidence $case $audit $ops} 'Lost protection accepted'
        $trace[20].Payload.players[0].protected=$true;Save-Trace -Raw
        $written=$ops[0].WrittenMs;$ops[0].WrittenMs=$ops[0].AckMs+1
        $earlyAck=Test-BenchPlayerEvidence $case $audit $ops
        Assert ($earlyAck.Count -eq $count) 'A real reply racing write-completion was rejected'
        $ops[0].WrittenMs=$null
        Reject {Test-BenchPlayerEvidence $case $audit $ops} 'Missing probe write timestamp accepted'
        $ops[0].WrittenMs=$written
        $summary.Graceful=$false;Write-Json $summary 'player-summary.json'
        Reject {Test-BenchPlayerEvidence $case $audit $ops} 'Disconnected/forced player exit accepted'
        $summary.Graceful=$true;Write-Json $summary 'player-summary.json'
        $saved=$trace[20].Payload.players;$trace[20].Payload.players=@();Save-Trace -Raw
        Reject {Test-BenchPlayerEvidence $case $audit $ops} 'Missing player accepted'
        $trace[20].Payload.players=$saved;Save-Trace -Raw
        $old=$ops[31].Result;$ops[31].Result=999999
        Reject {Test-BenchPlayerEvidence $case $audit $ops} 'Server/client position disagreement accepted'
        $ops[31].Result=$old
        $trace[20].Payload.pid=999;Save-Trace -Raw
        Reject {Test-BenchPlayerEvidence $case $audit $ops} 'Mixed player process identities accepted'
        $trace[20].Payload.pid=42;Save-Trace -Raw
        $audit.PlayerSimulation=$false
        Reject {Test-BenchPlayerEvidence $case $audit $ops} 'Schema-5 simulation bypass accepted'
        $audit.PlayerSimulation=$true
        $cpu=$trace[20].CpuMs;$trace[20].CpuMs=$null;Save-Trace
        Reject {Test-BenchPlayerEvidence $case $audit $ops} 'Missing CPU measurement accepted'
        $trace[20].CpuMs=$cpu
        $trace[20].WorkingMiB=$null;Save-Trace
        Reject {Test-BenchPlayerEvidence $case $audit $ops} 'Missing resident memory accepted'
        $trace[20].WorkingMiB=100
        $trace[20].CpuMs=-1;Save-Trace
        Reject {Test-BenchPlayerEvidence $case $audit $ops} 'Regressing CPU counter accepted'
        $trace[20].CpuMs=$cpu
        foreach($sample in $trace){foreach($p in $sample.Payload.players){$p.chunks+=1000000}};Save-Trace
        Reject {Test-BenchPlayerEvidence $case $audit $ops} 'Raw/received telemetry mismatch accepted'
        foreach($sample in $trace){foreach($p in $sample.Payload.players){$p.chunks-=1000000}};Save-Trace -Raw
        foreach($sample in $trace){foreach($p in $sample.Payload.players){$p.x=0;$p.z=0}}
        foreach($op in $ops){if($op.Command -like 'data get entity *'){$op.Result=0}}
        Save-Trace -Raw
        Reject {Test-BenchPlayerEvidence $case $audit $ops} 'Stationary connected clients accepted as traversal'
    }
    if($fourPhase){
        foreach($sample in @($trace | Select-Object -Skip 20)){foreach($p in $sample.Payload.players){$p.x+=5;$p.moves+=1;$p.distance+=.2}}
        Save-Trace -Raw
        Reject {Test-BenchPlayerEvidence $case $audit $ops} 'Player motion during idle accepted'
        foreach($sample in @($trace | Select-Object -Skip 20)){foreach($p in $sample.Payload.players){$p.x-=5;$p.moves-=1;$p.distance-=.2}}
        Save-Trace -Raw
        $idleReads=@($ops | Where-Object {$_.AckMs -ge 20000 -and $_.AckMs -lt 239000 -and $_.Command -like '*Pos[[]0]*'})
        Assert ($idleReads.Count -gt 0) 'Missing server-idle negative fixture'
        foreach($op in $idleReads){$op.Result+=1000}
        Reject {Test-BenchPlayerEvidence $case $audit $ops} 'Server-observed motion during idle accepted'
        foreach($op in $idleReads){$op.Result-=1000}
        $frozen=Position 420 0
        foreach($sample in $trace){if($sample.AtMs -ge 660000){foreach($p in $sample.Payload.players){$p.x=$frozen[0];$p.z=$frozen[1];$p.moves=8400;$p.distance=1680}}}
        foreach($op in $ops){if($op.AckMs -ge 660000 -and $op.Command -like 'data get entity *'){$op.Result=$(if($op.Command -like '*Pos[[]0]*'){$frozen[0]}else{$frozen[1]})*1000}}
        Save-Trace -Raw
        Reject {Test-BenchPlayerEvidence $case $audit $ops} 'Missing peak-phase motion accepted'
    }
}
Write-Host ('PASS: '+$assertions+' player-evidence assertions (one/two players and all four phases).')
