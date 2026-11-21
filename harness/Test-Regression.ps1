# Targeted instrumentation/validator regressions. Does not use normal worlds,
# credentials or production source. Real Windows PowerShell and .NET required.
[CmdletBinding()]
param([string]$WorkFolder='')
Set-StrictMode -Version 2
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'BenchValidation.ps1')
if(-not $WorkFolder){$WorkFolder=Join-Path $PSScriptRoot ('Results\regression_'+[Guid]::NewGuid().ToString('N'))}
if(Test-Path -LiteralPath $WorkFolder){throw 'Regression work directory already exists.'}
[void][IO.Directory]::CreateDirectory($WorkFolder)
$testCount=0
function Assert([bool]$Condition,[string]$Message){if(-not $Condition){throw ('REGRESSION FAILED: '+$Message)};$script:testCount++}
$project=Join-Path $WorkFolder 'helper-tests'
[void][IO.Directory]::CreateDirectory($project)
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'BenchEvidence.cs.txt') -Destination (Join-Path $project 'BenchEvidence.cs')
[IO.File]::WriteAllText((Join-Path $project 'Tests.csproj'),'<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><OutputType>Exe</OutputType><TargetFramework>net10.0</TargetFramework><Nullable>enable</Nullable><ImplicitUsings>enable</ImplicitUsings></PropertyGroup></Project>')
$source=@'
using TwitchCraft_V1;
int assertions=0;
void Check(bool pass,string label) { if(!pass) throw new Exception(label); assertions++; }
foreach(int rate in new[]{1,2,8,20,100}) {
    Check(BenchSchedule.Goal(-.01,rate,120,false,false)==0,"before start");
    Check(BenchSchedule.Goal(0,rate,120,false,false)==1,"first slot");
    Check(BenchSchedule.Goal(120-1e-7,rate,120,false,false)==120*rate,"final slot before end");
    Check(BenchSchedule.Goal(120,rate,120,false,false)==120*rate,"end cap");
    for(int i=0;i<120*rate;i++) Check(BenchSchedule.Due(i,rate,false,false)<120,"all slots inside interval");
}
foreach(bool chat in new[]{false,true}) {
    int expected=chat?44400:3720,normal=chat?8400:840;
    Check(BenchSchedule.Goal(239.999,1,1200,true,chat)==0,"idle");
    Check(BenchSchedule.Goal(240,1,1200,true,chat)==1,"normal begins");
    Check(BenchSchedule.Goal(660,1,1200,true,chat)==normal+1,"peak boundary no duplicate");
    Check(BenchSchedule.Goal(1019.999999,1,1200,true,chat)==expected,"all work before recovery");
    Check(BenchSchedule.Goal(1199.999999,1,1200,true,chat)==expected,"recovery introduces no work");
    for(int i=0;i<expected;i++) Check(BenchSchedule.Due(i,1,true,chat)>=240 && BenchSchedule.Due(i,1,true,chat)<1020,"phase slots");
}
foreach(bool chat in new[]{false,true}) {
    int total=chat?3240:320;
    Check(BenchSpike.Goal(-.01,chat)==0,"spike before start");
    Check(BenchSpike.Goal(0,chat)==1,"spike first slot starts at zero");
    Check(BenchSpike.Goal(120-1e-6,chat)==total,"all spike slots released before end");
    Check(BenchSpike.Goal(120,chat)==total && BenchSpike.Goal(150,chat)==total,"spike end cap");
    for(int i=0;i<total;i++) {
        double due=BenchSpike.Due(i,chat);
        Check(due>=0 && due<120,"spike due inside measured window");
        Check(BenchSpike.Goal(due,chat)==i+1,"spike slot released when due");
        Check(BenchSpike.Goal(due-1e-6,chat)==i,"spike slot not released early");
    }
}
BenchConsole? console=null;
console=new BenchConsole((line,ct)=> {
    string id=line.Split(' ')[4];
    console!.OnLine("[Server thread/INFO]: "+id+" has "+(line.Contains("invalid")?"0":"1")+" [tcb]");
    return Task.CompletedTask;
});
var good=await console.ExecuteAsync("list","Workload",0,CancellationToken.None);
Check(good.Status=="Executed" && good.Result==1 && good.LatencyMs>=0,"success must be acknowledged");
var bad=await console.ExecuteAsync("invalid","Workload",0,CancellationToken.None);
Check(bad.Status=="Failed","Minecraft failure cannot be success");
BenchConsole? duplicate=null;
duplicate=new BenchConsole(async (line,ct)=>{
    string id=line.Split(' ')[4];
    duplicate!.OnLine("prefix"+id+" has 1 [tcb]");
    duplicate.OnLine(id+" has 1 [tcb]");
    double? first=duplicate.Operations.Last().AckMs;
    await Task.Delay(5,ct);
    duplicate.OnLine(id+" has 0 [tcb]");
    Check(duplicate.Operations.Last().AckMs==first,"duplicate ack must not overwrite first timestamp");
});
var duplicateResult=await duplicate.ExecuteAsync("list","Workload",0,CancellationToken.None);
Check(duplicateResult.Result==1 && duplicateResult.Status=="Executed","first complete acknowledgment is immutable");
var chatWindow=new BenchChatWindow { Second=0 };
chatWindow.Add(10,0);chatWindow.Add(510,500);
Check(chatWindow.Count==2 && chatWindow.FirstMs==10 && chatWindow.LastMs==510 && chatWindow.MaxLatenessMs==10,"chat trace captures real producer times");
var silent=new BenchConsole((_,ct)=>Task.CompletedTask);
using(var cancel=new CancellationTokenSource(30)) {
    var missing=await silent.ExecuteAsync("list","Workload",0,cancel.Token);
    Check(missing.Status=="TimedOut" && missing.WrittenMs.HasValue,"written without ack is timeout");
}
console.OnLine("Server empty for 1 seconds, pausing");
Check(console.PauseLines==1,"pause detection");
Console.WriteLine($"{assertions} C# scheduler/ack assertions passed.");
'@
[IO.File]::WriteAllText((Join-Path $project 'Program.cs'),$source)
& dotnet run --project (Join-Path $project 'Tests.csproj') -c Release
if($LASTEXITCODE -ne 0){throw 'C# helper regression failed.'}
$case=Join-Path $WorkFolder 'fixture';[void][IO.Directory]::CreateDirectory($case)
$monitor=Join-Path $case 'monitor';[void][IO.Directory]::CreateDirectory($monitor)
$base=1793190000000L
$ops=@();$beats=@();$jvm=@();$os=@();$chatWindows=@();$uiTrace=@()
$fixtureCommands=@('time set day','weather clear','execute in minecraft:overworld run summon minecraft:zombie 0 80 0 {Tags:["tcb"],NoAI:1b,PersistenceRequired:1b}','kill @e[type=minecraft:zombie,tag=tcb]','list')
for($i=0;$i -lt 120;$i++){
    $ops+=[pscustomobject]@{ID=('tcb'+($i+1));Kind='Workload';Command=$fixtureCommands[$i%5];TimeBasis='Measured';AttemptMs=($i*1000+5);Status='Executed';Result=1;ScheduledMs=($i*1000);SubmittedMs=($i*1000+10);WrittenMs=($i*1000+11);AckMs=($i*1000+40);LatencyMs=30}
    $beats+=[pscustomobject]@{AtMs=($i*1000+50);GameTick=($i*20);Status='Executed'}
    $jvm+=[pscustomobject]@{SampleSchemaVersion=2;EventWriteFailures=0;EpochMs=($base+$i*1000+100);Pid=42;MonotonicNs=($i*1000000000L+100);HeapUsedBytes=200MB;HeapCommittedBytes=2GB;HeapMaxBytes=4GB;ProcessCpuNs=($i*100000000L);GcCount=1;GcCollectionMs=10;JfrReady=$true;JfrClosed=$false;JfrFlushes=($i+1);ObservedTickMs=@(1.0)*20}
    $os+=[pscustomobject]@{AppPid=41;AppCpuTimeTicks=($i*500000L);AppCpuReadMonotonicTicks=($i*[Diagnostics.Stopwatch]::Frequency+100);AppCpuCorePct=$(if($i -eq 0){$null}else{5});AppWorkingBytes=100MB;AppPrivateBytes=120MB;JavaPid=42;JavaStartUtcTicks=123;ElapsedS=$i;UiResponsive=$true;UiPingMs=2;JavaCount=1;JavaMetricsComplete=$true;JavaCpuTimeTicks=($i*1000000L);JavaCpuReadMonotonicTicks=($i*[Diagnostics.Stopwatch]::Frequency+100);JavaPrivateMB=2300;JavaWorkingMB=1800}
    $chatWindows+=[pscustomobject]@{Second=$i;Count=1;FirstMs=($i*1000+10);LastMs=($i*1000+10);MinLatenessMs=10;MaxLatenessMs=10;LateCount=0}
    $uiTrace+=[pscustomobject]@{QueuedMs=($i*1000+20);LatencyMs=1;Status='Completed'}
}
$beats+=[pscustomobject]@{AtMs=120050;GameTick=2400;Status='Executed'}
$audit=[ordered]@{SchemaVersion=4;ChatSpikeRecovery=$false;Profile='Normal';RequestedMinHeapGB=2;RequestedLowResourceMode=$false;LocalIRCPath=$false;MeasureStartTimestamp=100;MonotonicFrequency=[Diagnostics.Stopwatch]::Frequency;ServerReady=$true;ShutdownGraceful=$true;JavaExitCode=0;DispatcherLatencyMs=@{Count=120;Mean=1;P50=1;P95=1;P99=1;Max=1};DispatcherProbeAttempts=120;DispatcherDeadlineMs=2000;DispatcherProbeTimeouts=0;CommandLatencyMs=@{Count=120;Mean=30;P50=30;P95=30;P99=30;Max=30};Failures=0;Error=$null;ActualSeconds=120.01;RequestedSeconds=120;PhaseMode='Fixed';Workload='Low';ExpectedConsoleCommands=120;ExpectedSyntheticChatLines=120;SyntheticChatLines=120;ScheduledCommands=120;AttemptedCommands=120;WrittenCommands=120;ExecutedCommands=120;ConsoleCommands=120;FailedCommands=0;TimedOutCommands=0;PendingCommands=0;MissedDeadlines=0;MissedChatDeadlines=0;PauseLines=0;ForcedChunkVerified=$true;MeasureStartEpochMs=$base;MeasureEndEpochMs=($base+120010);JavaPid=42;HeapGB=4;JavaStartUtcTicks=123;StartupPropertiesVerified=$true;EffectiveViewDistance=12;EffectiveSimulationDistance=10;RequestedViewDistance=12;RequestedSimulationDistance=10}
function SaveFixture {
    [IO.File]::WriteAllText((Join-Path $case 'audit.json'),(ConvertTo-Json -InputObject $audit -Depth 8))
    [IO.File]::WriteAllText((Join-Path $monitor 'summary.json'),(ConvertTo-Json -InputObject $fixtureSummary -Depth 8))
    [IO.File]::WriteAllText((Join-Path $case 'operations.json'),(ConvertTo-Json -InputObject $ops -Depth 8))
    [IO.File]::WriteAllText((Join-Path $case 'heartbeats.json'),(ConvertTo-Json -InputObject $beats -Depth 8))
    $jvm | ForEach-Object {ConvertTo-Json -InputObject $_ -Depth 8 -Compress} | Set-Content -LiteralPath (Join-Path $case 'jvm-samples.jsonl')
    [IO.File]::WriteAllText((Join-Path $case 'chat-windows.json'),(ConvertTo-Json -InputObject $chatWindows -Depth 8))
    [IO.File]::WriteAllText((Join-Path $case 'dispatcher-probes.json'),(ConvertTo-Json -InputObject $uiTrace -Depth 8))
    [IO.File]::WriteAllText((Join-Path $case 'effective-server.properties.txt'),('view-distance='+$audit.EffectiveViewDistance+"`n"+'simulation-distance='+$audit.EffectiveSimulationDistance+"`n"))
    $os | Export-Csv -LiteralPath (Join-Path $monitor 'samples.csv') -NoTypeInformation
}
[IO.File]::WriteAllText((Join-Path $case 'jvm-events.jsonl'),('{"EpochMs":0,"Pid":42,"Kind":"Capability","Jfr":true}'+"`n"+'{"EpochMs":0,"Pid":42,"Kind":"RecordingReady","GcPauseEvent":true,"AllocationEvent":true}'))
[IO.File]::WriteAllText((Join-Path $case 'jvm-identity.json'),'{"Pid":42,"InputArguments":["-Xms2G","-Xmx4G"]}')
[IO.File]::WriteAllText((Join-Path $case 'java-process-tree.json'),'[{"Pid":42,"StartUtcTicks":123},{"Pid":41,"StartUtcTicks":122}]')
$fixtureSummary=@{ProcessCounterRateVersion=2;Type='Monitor';Completion='Completed duration';WorkloadSource='Synthetic';PhaseMode='Fixed';DurationSeconds=120;AppProcessId=41;AppProcessStartUtcTicks=122;ObservedPings=120;JavaTargetPid=42;JavaTargetStartUtcTicks=123;SampleCount=120;MeasureStartTimestamp=100;MeasureStartEpochMs=$base;MonotonicFrequency=[Diagnostics.Stopwatch]::Frequency;Metrics=@{AppCpuCorePct=@{Count=119};AppCpuCorePctTimeWeighted=5;AppCpuWeightedCoveragePct=(11900.0/120);AppCpuWeightedCoverageSeconds=119;AppCpuWeightedCounterPairs=120;JavaWorkingMB=@{Count=119};JavaCpuCorePct=@{Count=119}}}
[IO.File]::WriteAllText((Join-Path $monitor 'summary.json'),($fixtureSummary | ConvertTo-Json -Depth 8))
SaveFixture
$v=Test-BenchHeapEvidence $case $monitor
Assert $v.Valid ('complete fixture should pass: '+($v.Issues -join '; '))
Assert ($v.Metrics.AppResidentMiB.Mean -eq 100 -and $v.Metrics.AppPrivateMiB.Mean -eq 120 -and $v.Metrics.UiPingMs.P95 -eq 2) 'reported app memory and UI values derive from raw counters'
$os[60].AppWorkingBytes='NaN';SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'unusable raw app memory rejected';$os[60].AppWorkingBytes=100MB
$os[60].UiResponsive=$false;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'timeout cannot have a successful response time';$os[60].UiResponsive=$true
$jvm[60].EventWriteFailures=1;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'lost JVM events invalidate otherwise live JFR evidence';$jvm[60].EventWriteFailures=0
$jvm[60].EventWriteFailures=$null;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'new JVM samples require the loss counter';$jvm[60].EventWriteFailures=0
$jvm[60].SampleSchemaVersion=99;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'unknown JVM sample schema rejected';$jvm[60].SampleSchemaVersion=2
$drain=$jvm[-1].PSObject.Copy();$drain.EpochMs=$base+121000;$drain.EventWriteFailures=1;$jvm+=@($drain)
SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'post-window event loss is checked during the JFR drain';$jvm=@($jvm | Select-Object -First 120)
foreach($sample in $jvm){$sample.PSObject.Properties.Remove('SampleSchemaVersion');$sample.PSObject.Properties.Remove('EventWriteFailures')}
SaveFixture;$legacyJvm=Test-BenchHeapEvidence $case $monitor
Assert ($legacyJvm.Valid -and @($legacyJvm.Warnings | Where-Object {$_ -like 'Legacy JVM*'}).Count -eq 1) 'legacy JVM evidence remains readable with a loss-detection warning'
foreach($sample in $jvm){$sample | Add-Member -NotePropertyName SampleSchemaVersion -NotePropertyValue 2;$sample | Add-Member -NotePropertyName EventWriteFailures -NotePropertyValue 0}
# Previously accepted corrupt traces: correct totals are not time coverage.
$beats[0].Status='Failed';SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'failed first heartbeat rejected';$beats[0].Status='Executed'
$beats[60].GameTick='NaN';SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'nonfinite game tick rejected';$beats[60].GameTick=1200
$beats[60].AtMs=$null;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'missing heartbeat acknowledgment rejected';$beats[60].AtMs=60050
$beats[0].AtMs=-1;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'negative heartbeat timestamp rejected';$beats[0].AtMs=50
$beats[0].GameTick=-1;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'negative game tick rejected';$beats[0].GameTick=0
$beats[60].GameTick=1200.5;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'fractional game tick rejected';$beats[60].GameTick=1200
foreach($spacing in @(1,500)){
    for($i=0;$i -lt $uiTrace.Count;$i++){$uiTrace[$i].QueuedMs=$i*$spacing+20}
    SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'front-loaded dispatcher probes rejected despite matching count'
}
for($i=0;$i -lt $uiTrace.Count;$i++){$uiTrace[$i].QueuedMs=$i*1000+20}
$uiTrace[0].QueuedMs=1600;$uiTrace[1].QueuedMs=1700;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'missing dispatcher startup coverage rejected';$uiTrace[0].QueuedMs=20;$uiTrace[1].QueuedMs=1020
$uiTrace[60].QueuedMs=63010;$uiTrace[61].QueuedMs=63011;$uiTrace[62].QueuedMs=63012;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'dispatcher interior coverage gap rejected'
for($i=0;$i -lt $uiTrace.Count;$i++){$uiTrace[$i].QueuedMs=$i*1000+20}
for($i=0;$i -lt $jvm.Count;$i++){$jvm[$i].MonotonicNs=$i*1010000000L+100;$jvm[$i].ProcessCpuNs=$i*101000000L}
SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'gradual positive clock drift rejected'
for($i=0;$i -lt $jvm.Count;$i++){$jvm[$i].MonotonicNs=$i*990000000L+100;$jvm[$i].ProcessCpuNs=$i*99000000L}
SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'gradual negative clock drift rejected'
for($i=0;$i -lt $jvm.Count;$i++){$jvm[$i].MonotonicNs=$i*1002000000L+100;$jvm[$i].ProcessCpuNs=$i*100200000L}
SaveFixture;Assert (Test-BenchHeapEvidence $case $monitor).Valid 'bounded cumulative clock jitter accepted'
for($i=0;$i -lt $jvm.Count;$i++){$jvm[$i].MonotonicNs=$i*1000000000L+100;$jvm[$i].ProcessCpuNs=$i*100000000L}
$fixtureSummary.Metrics.AppCpuCorePctTimeWeighted=999;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'fabricated app CPU average rejected';$fixtureSummary.Metrics.AppCpuCorePctTimeWeighted=5
$fixtureSummary.Metrics.AppCpuWeightedCoveragePct=100;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'fabricated app CPU coverage rejected';$fixtureSummary.Metrics.AppCpuWeightedCoveragePct=11900.0/120
$fixtureSummary.Metrics.AppCpuWeightedCounterPairs=121;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'fabricated app CPU pair count rejected';$fixtureSummary.Metrics.AppCpuWeightedCounterPairs=120
$os[60].AppCpuTimeTicks=$null;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'missing raw app CPU counter rejected';$os[60].AppCpuTimeTicks=30000000
$os[60].AppCpuTimeTicks=-1;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'regressing app CPU counter rejected';$os[60].AppCpuTimeTicks=30000000
$os[60].AppCpuReadMonotonicTicks=$os[59].AppCpuReadMonotonicTicks;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'duplicate app CPU timestamp rejected';$os[60].AppCpuReadMonotonicTicks=60*[Diagnostics.Stopwatch]::Frequency+100
$os[60].AppCpuCorePct=999;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'fabricated per-sample app CPU rate rejected';$os[60].AppCpuCorePct=5
$os[60].AppCpuReadMonotonicTicks='NaN';SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'nonfinite app CPU timestamp rejected';$os[60].AppCpuReadMonotonicTicks=60*[Diagnostics.Stopwatch]::Frequency+100
$os[60].AppCpuTimeTicks=30040000;$fixtureSummary.Remove('ProcessCounterRateVersion');SaveFixture
$legacy=Test-BenchHeapEvidence $case $monitor;Assert ($legacy.Valid -and @($legacy.Warnings | Where-Object {$_ -like 'Legacy process*'}).Count -eq 1) 'legacy sample rounding is tolerated with an explicit warning'
$fixtureSummary.ProcessCounterRateVersion=2;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'new counter version cannot claim legacy rate rounding';$os[60].AppCpuTimeTicks=30000000
$fixtureSummary.ProcessCounterRateVersion=99;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'unknown process counter version rejected';$fixtureSummary.ProcessCounterRateVersion=2
SaveFixture;Assert (Test-BenchHeapEvidence $case $monitor).Valid 'restored raw timing and app CPU fixture passes'
$originalOps=$ops | ConvertTo-Json -Depth 8
foreach($op in $ops){$op.SubmittedMs=10;$op.WrittenMs=11;$op.AckMs=40;$op.LatencyMs=30}
SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'front-loaded workload cannot pass a correct total count'
$decoded=$originalOps | ConvertFrom-Json;$ops=@();foreach($item in $decoded){$ops+=$item}
$audit.EffectiveViewDistance=-9;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'impossible runtime setting rejected';$audit.EffectiveViewDistance=12
$audit.LocalIRCPath=$true;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'IRC claim requires actual IRC stages';$audit.LocalIRCPath=$false
$originalOs=$os | ConvertTo-Json -Depth 8
for($i=0;$i -lt $os.Count;$i++){$os[$i].JavaCpuReadMonotonicTicks=[long]($i*.001*[Diagnostics.Stopwatch]::Frequency+100);$os[$i].JavaCpuTimeTicks=$i*1000;$os[$i].ElapsedS=$i*.001}
SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'compressed CPU sample span rejected despite matching average'
$decoded=$originalOs | ConvertFrom-Json;$os=@();foreach($item in $decoded){$os+=$item}
$chatWindows[60].FirstMs=10;$chatWindows[60].LastMs=10;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'front-loaded chat window rejected';$chatWindows[60].FirstMs=60010;$chatWindows[60].LastMs=60010
$uiTrace[60].LatencyMs=99;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'raw dispatcher latency must match claimed distribution';$uiTrace[60].LatencyMs=1
$jvm[60].JfrReady=$false;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'JFR capability alone is not recording readiness';$jvm[60].JfrReady=$true
$os[60].JavaPid=43;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'mixed PID samples rejected';$os[60].JavaPid=42
$ops[60].LatencyMs=999;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'fabricated command latency rejected';$ops[60].LatencyMs=30

$jvm[60].HeapUsedBytes=$null;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'null JVM heap is missing data';$jvm[60].HeapUsedBytes=200MB
$jvm[60].HeapCommittedBytes='NaN';SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'nonfinite heap rejected';$jvm[60].HeapCommittedBytes=2GB
$jvm[60].JfrClosed=$true;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'closed JFR stream rejected';$jvm[60].JfrClosed=$false
$ops[60].Command='stop';SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'wrong command payload rejected';$ops[60].Command=$fixtureCommands[60%5]
$os[60].JavaCpuReadMonotonicTicks=$os[59].JavaCpuReadMonotonicTicks;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'duplicate OS timestamp rejected';$os[60].JavaCpuReadMonotonicTicks=60*[Diagnostics.Stopwatch]::Frequency+100
# Positive local-path fixture, followed by tampering only a claimed stage statistic.
$audit.LocalIRCPath=$true
foreach($op in $ops){
    $op.Kind='LocalIRC';$op.Command='time set day'
    foreach($field in @{ReceivedMs=6;ParsedMs=7;QueuedMs=8;DispatchedMs=9;EndToEndMs=34}.GetEnumerator()){
        $op | Add-Member -NotePropertyName $field.Key -NotePropertyValue $(if($field.Key -eq 'EndToEndMs'){34}else{$op.ScheduledMs+$field.Value}) -Force
    }
}
$audit.EndToEndMs=Get-BenchDistribution (@(34)*120)
$audit.LocalIRCStagesMs=@{ReceiveToParse=(Get-BenchDistribution (@(1)*120));ParseToQueue=(Get-BenchDistribution (@(1)*120));QueueToDispatch=(Get-BenchDistribution (@(1)*120));DispatchToSubmit=(Get-BenchDistribution (@(1)*120));SubmitToWrite=(Get-BenchDistribution (@(1)*120));SubmitToAck=(Get-BenchDistribution (@(30)*120))}
SaveFixture;$v=Test-BenchHeapEvidence $case $monitor;Assert $v.Valid ('complete local IRC fixture passes: '+($v.Issues -join '; '))
$audit.LocalIRCStagesMs.QueueToDispatch.P95=999;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'fabricated local IRC stage percentile rejected'
$audit.LocalIRCPath=$false;$decoded=$originalOps | ConvertFrom-Json;$ops=@();foreach($item in $decoded){$ops+=$item}
SaveFixture
$audit.ExecutedCommands=119;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'one-command shortfall rejected';$audit.ExecutedCommands=120
$audit.PauseLines=1;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'paused server rejected';$audit.PauseLines=0
$ops[0].Status='TimedOut';SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'unacknowledged operation rejected';$ops[0].Status='Executed'
$ops[0].AckMs=120500;SaveFixture;$v=Test-BenchHeapEvidence $case $monitor;Assert ($v.WorkloadDelivered -and -not $v.MinecraftProcessed -and -not $v.Valid) 'late acknowledgment distinguished from on-time submission';$ops[0].AckMs=40
$cleanUiTrace=$uiTrace
$uiTrace=@([pscustomobject]@{QueuedMs=20;LatencyMs=$null;Status='TimedOut'})+@($cleanUiTrace | Select-Object -Skip 3)
$audit.DispatcherProbeAttempts=$uiTrace.Count
$audit.DispatcherProbeTimeouts=1;$audit.DispatcherLatencyMs.Count=$uiTrace.Count-1
SaveFixture
$v=Test-BenchHeapEvidence $case $monitor
Assert ($v.Valid -and $v.Metrics.DispatcherTimeouts -eq 1 -and $v.Metrics.DispatcherAttempts -eq 118 -and $null -eq $v.Metrics.DispatcherLatencyMs) 'verified dispatcher overload is recorded without a censored latency percentile'
$uiTrace[1]=$cleanUiTrace[1];SaveFixture
Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'a new probe cannot begin before a timeout completes'
$uiTrace=$cleanUiTrace
$audit.DispatcherProbeTimeouts=0;$audit.DispatcherProbeAttempts=120;$audit.DispatcherLatencyMs.Count=120
$audit.ShutdownGraceful=$false;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'forced shutdown rejected';$audit.ShutdownGraceful=$true
$audit.MissedChatDeadlines=1;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'late chat delivery rejected';$audit.MissedChatDeadlines=0
$ops[0].SubmittedMs=120000;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'out-of-interval operation rejected';$ops[0].SubmittedMs=10
$beats[20].GameTick=$beats[19].GameTick;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'non-ticking interval rejected';$beats[20].GameTick=400
$audit.EffectiveSimulationDistance=$null;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'unverified effective configuration rejected';$audit.EffectiveSimulationDistance=10
$jvm[50].Pid=99;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'wrong telemetry PID rejected';$jvm[50].Pid=42
$jvm[50].GcCount=-1;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'undefined GC counter is not zero';$jvm[50].GcCount=1
$jvm[50].ProcessCpuNs=0;SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'regressing cumulative CPU counter rejected';$jvm[50].ProcessCpuNs=5000000000L
$os | ForEach-Object {$_.JavaPrivateMB=1.682;$_.JavaWorkingMB=9.625};SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'October 28 implausible memory rejected'
$os | ForEach-Object {$_.JavaPrivateMB=2300;$_.JavaWorkingMB=1800;$_.JavaCpuTimeTicks*=5};SaveFixture;Assert (-not (Test-BenchHeapEvidence $case $monitor).Valid) 'CPU source disagreement rejected'
$os | ForEach-Object {$_.JavaCpuTimeTicks/=5};SaveFixture
$audit.Profile='Minimum';$audit.RequestedLowResourceMode=$true;$audit.RequestedViewDistance=2;$audit.RequestedSimulationDistance=2;$audit.EffectiveViewDistance=3;$audit.EffectiveSimulationDistance=3;SaveFixture
$v=Test-BenchHeapEvidence $case $monitor;Assert ($v.Valid -and $v.Warnings.Count -gt 0) 'verified Minecraft clamping recorded without silently replacing request'
[IO.File]::WriteAllText((Join-Path $case 'validation.json'),($v | ConvertTo-Json -Depth 10))
Write-BenchEvidenceManifest $case
$hash=(Get-FileHash -LiteralPath (Join-Path $case 'evidence-sha256.txt')).Hash
Assert (Test-BenchEvidenceManifest $case $hash) 'intact evidence hash passes'
Add-Content -LiteralPath (Join-Path $case 'heartbeats.json') -Value ' '
Assert (-not (Test-BenchEvidenceManifest $case $hash)) 'resume rejects modified evidence'

# Independently verify the index hashes, not only the case manifest.
SaveFixture
$fixtureSummary.Scenario='Minimum_4GB_Low_rep1'
[IO.File]::WriteAllText((Join-Path $monitor 'summary.json'),($fixtureSummary | ConvertTo-Json -Depth 8))
Write-BenchEvidenceManifest $case
$indexed=[pscustomobject]@{Key='Minimum_4GB_Low_rep1';Profile='Minimum';HeapGB=4;Workload='Low';Repeat=1;AppPid=41;AppStartUtcTicks=122;JavaStamp='42_123';MonitorFolder=$monitor;AuditPath=(Join-Path $case 'audit.json');SummarySha256=(Get-FileHash (Join-Path $monitor 'summary.json')).Hash;SamplesSha256=(Get-FileHash (Join-Path $monitor 'samples.csv')).Hash;AuditSha256=(Get-FileHash (Join-Path $case 'audit.json')).Hash;EvidenceManifestSha256=(Get-FileHash (Join-Path $case 'evidence-sha256.txt')).Hash}
Assert (Test-BenchIndexedHashes $indexed) 'complete indexed files match hashes and case identity'
$indexed.Repeat=2;Assert (-not (Test-BenchIndexedHashes $indexed)) 'repetition metadata cannot disagree with the case key';$indexed.Repeat=1
$indexed.HeapGB='4.1';Assert (-not (Test-BenchIndexedHashes $indexed)) 'fractional heap metadata cannot round into a valid heap';$indexed.HeapGB=4
$rowAudit=Get-Content (Join-Path $case 'audit.json') -Raw | ConvertFrom-Json
$rowSummary=Get-Content (Join-Path $monitor 'summary.json') -Raw | ConvertFrom-Json
$rowAudit.SchemaVersion=5;$rowAudit | Add-Member -NotePropertyName PlayerCount -NotePropertyValue 2
$indexed | Add-Member -NotePropertyName PlayerCount -NotePropertyValue 2
$indexed.Key+='_P2';$rowSummary.Scenario=$indexed.Key
Assert (Test-BenchHeapRowIdentity $indexed $rowAudit $rowSummary) 'canonical player row identity passes'
foreach($bad in @('99','2.1','02')){$indexed.PlayerCount=$bad;Assert (-not (Test-BenchHeapRowIdentity $indexed $rowAudit $rowSummary)) 'edited player-count metadata rejected'}
$indexed.PlayerCount=2;$indexed.Repeat='1.5';Assert (-not (Test-BenchHeapRowIdentity $indexed $rowAudit $rowSummary)) 'fractional repetition metadata rejected';$indexed.Repeat=1
$rowAudit.LocalIRCPath=$true;$rowSummary.Scenario='LOCAL_SYNTHETIC_IRC_PATH_P2';$indexed.Key=$rowSummary.Scenario
Assert (Test-BenchHeapRowIdentity $indexed $rowAudit $rowSummary) 'single local-path repetition identity passes'
$indexed.Repeat=2;Assert (-not (Test-BenchHeapRowIdentity $indexed $rowAudit $rowSummary)) 'local-path case cannot pretend to be repetition two'
$indexed.Repeat=1;$indexed.Key='Minimum_4GB_Low_rep1'
$indexed.Profile='Normal';Assert (-not (Test-BenchIndexedHashes $indexed)) 'index metadata cannot relabel profile';$indexed.Profile='Minimum'
Add-Content (Join-Path $monitor 'samples.csv') ' '
Assert (-not (Test-BenchIndexedHashes $indexed)) 'monitor CSV tampering rejected separately from case manifest'
SaveFixture
# A matching agent source/JAR pair passes; editing only source invalidates it.
Assert-BenchAgentPackage $PSScriptRoot
Assert $true 'packaged agent/source fingerprint matches'
$agentFixture=Join-Path $WorkFolder 'agent-package';[void][IO.Directory]::CreateDirectory($agentFixture)
foreach($name in @('BenchJvmAgent.java','BenchJvmAgent.jar')){Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination (Join-Path $agentFixture $name)}
Add-Content (Join-Path $agentFixture 'BenchJvmAgent.java') ' '
$rejected=$false;try{Assert-BenchAgentPackage $agentFixture}catch{$rejected=$true}
Assert $rejected 'stale source/JAR pairing rejected'
$identityPath=Join-Path $case 'jvm-identity.json';$treePath=Join-Path $case 'java-process-tree.json'
$oldIdentity=[IO.File]::ReadAllText($identityPath);$oldTree=[IO.File]::ReadAllText($treePath)
$runtime=[ordered]@{JavaVersion='fixture-17';JavaHome='C:\fixture-jdk'}
[IO.File]::WriteAllText($identityPath,($runtime | ConvertTo-Json))
[IO.File]::WriteAllText($treePath,('[{"ExecutableSha256":"'+('a'*64)+'"},{"Pid":41}]'))
Assert-BenchRuntimeFingerprint $case $WorkFolder
Assert-BenchRuntimeFingerprint $case $WorkFolder
Assert $true 'unchanged runtime accepted across cases'
$runtime.JavaVersion='fixture-21';[IO.File]::WriteAllText($identityPath,($runtime | ConvertTo-Json))
$rejected=$false;try{Assert-BenchRuntimeFingerprint $case $WorkFolder}catch{$rejected=$true}
Assert $rejected 'runtime drift rejected'
[IO.File]::WriteAllText($identityPath,$oldIdentity);[IO.File]::WriteAllText($treePath,$oldTree)
# Verify the full three-repetition performance schedule and unique keys.
$keys=@{};foreach($rep in 1..3){foreach($profile in @('Minimum','LowResource','Normal','Maximum')){foreach($heap in @(2,4,8,16)){foreach($load in @('Low','Normal','Heavy')){$key=$profile+'_'+$heap+'GB_'+$load+'_rep'+$rep;Assert (-not $keys.ContainsKey($key)) 'duplicate Minecraft case';$keys[$key]=$true}}}}
Assert ($keys.Count -eq 144 -and (72+16+4+7+2*($keys.Count+1+1+3)) -eq 397) '397 default performance measurements with one and two players'
# Execute the actual plan-construction blocks, independently of any launches.
# This catches accidental edits to scenario loops rather than just restating
# the expected combinatorics in a separate test.
function Read-ActualPlan([string]$Name,[bool]$Synthetic,[bool]$Phase=$false,[hashtable]$Saved=@{},[string]$ExtraMode='Standard') {
    $source=[IO.File]::ReadAllText((Join-Path $PSScriptRoot $Name))
    $start=if($Synthetic){$source.IndexOf("    `$cases=New-Object 'System.Collections.Generic.List[object]'")}else{$source.IndexOf('    $mode=if($LocalPath)')}
    if($start -lt 0){throw 'Actual plan block start could not be identified.'}
    $stop=if($Synthetic){$source.IndexOf('    # Fail fast if a scenario identity',$start)}else{$source.IndexOf('    $rng=New-Object',$start)}
    if($start -lt 0 -or $stop -le $start){throw 'Actual plan block could not be identified.'}
    $setup='$PlayerCounts=@(1,2);$Repeats=3;$OnlyCase="";$LocalPath=$false;$Suite="AllUnique";$Minutes=2;$DiagnosticMinutes=1;$SoakMinutes=30'
    $setup+='; $plan=@{Mode=$(if($FourPhase){"FourPhase"}elseif($ExtraMode -eq "ChatSpike"){"ChatSpike"}else{"HeapMatrix"})}'
    $output=if($Synthetic){'$cases.ToArray()'}else{'$cases'}
    $code='param($FourPhase,$existing,$ExtraMode)'+"`n"+$setup+"`n"+$source.Substring($start,$stop-$start)+"`n"+$output
    & ([scriptblock]::Create($code)) $Phase $Saved $ExtraMode
}
# A bad new results destination must be rejected BEFORE creating it,
# including an accidentally selected path inside the original source tree.
$syntheticLauncher=[IO.File]::ReadAllText((Join-Path $PSScriptRoot 'Run-SyntheticBench.ps1'))
$createNeedle='New-SyntheticPlanFolder $folder $Source $initialPlan'
$checkNeedle='Assert-SyntheticDestinationSafe $folder $Source'
$createAt=$syntheticLauncher.IndexOf($createNeedle,[StringComparison]::Ordinal)
$checkAt=$syntheticLauncher.IndexOf($checkNeedle,[StringComparison]::Ordinal)
Assert ($checkAt -ge 0 -and $checkAt -lt $createAt) 'new synthetic output is checked for source overlap before any directory is created'

$actualHeap=@(Read-ActualPlan 'Run-AutoHeap.ps1' $false)
$actualSynthetic=@(Read-ActualPlan 'Run-SyntheticBench.ps1' $true)
$actualPhase=@(Read-ActualPlan 'Run-AutoHeap.ps1' $false $true)
$actualSpike=@(Read-ActualPlan 'Run-AutoHeap.ps1' $false $false @{} 'ChatSpike')
Assert ($actualHeap.Count -eq 288 -and $actualSynthetic.Count -eq 92 -and $actualPhase.Count -eq 2 -and $actualSpike.Count -eq 6) 'actual default plan blocks contain 92/288/2/6 cases'
$heapTokens=$null;$heapErrors=$null
$heapAst=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'Run-AutoHeap.ps1'),[ref]$heapTokens,[ref]$heapErrors)
$countParameter=@($heapAst.ParamBlock.Parameters | Where-Object {$_.Name.VariablePath.UserPath -eq 'PlayerCounts'})[0]
Assert ($countParameter.DefaultValue.Extent.Text -ceq '@(1,2)') 'actual runner defaults to one-player AND two-player cases'
Assert (($actualHeap.Count+$actualSynthetic.Count+$actualPhase.Count+$actualSpike.Count+2+7) -eq 397) 'actual default scenario totals equal 397'
$runnerText=[IO.File]::ReadAllText((Join-Path $PSScriptRoot 'Run-Everything.ps1'))
Assert ($runnerText.Contains("Mode='LocalPath';Minutes=2;Repeats=1;Options=@{LocalPath=")) 'automatic local IRC path performance case is included'
Assert ($runnerText.Contains("Mode='ChatSpike';Minutes=2;Repeats=3;Options=@{ExtraMode='ChatSpike'}")) 'chat spike/recovery performance is in default unattended runner'
Assert (@($actualSpike | Where-Object {$_.Load -eq 'ChatSpike' -and $_.Profile -eq 'Normal' -and $_.HeapGB -eq 4 -and $_.Repeat -in @(1,2,3)}).Count -eq 6) 'three spike/recovery repeats for each of one and two players'
Assert (@($actualHeap | Where-Object {$_.Key -ceq 'Normal_4GB_Low_rep1_P1'}).Count -eq 1 -and $runnerText.Contains("'Normal_4GB_Low_rep1_P'")) 'early measured Minecraft case is included exactly once in full matrix'
Assert (@($actualHeap | Where-Object {$_.Key -ceq 'Maximum_16GB_Heavy_rep1_P2'}).Count -eq 1 -and $runnerText.Contains("'Maximum_16GB_Heavy_rep1_P'")) 'early maximum live case is included exactly once in full matrix'
$reportText=[IO.File]::ReadAllText((Join-Path $PSScriptRoot 'Report-Performance.ps1'))
Assert ($reportText.Contains("-Filter '*.csv'") -and $reportText.Contains("'local-irc-path.csv'") -and $reportText.Contains("'chat-spike-matrix.csv'")) 'master report discovers local IRC and chat spike evidence'
Assert (@($actualHeap | Group-Object Profile,HeapGB,Load,Repeat,PlayerCount | Where-Object {$_.Count -ne 1}).Count -eq 0) 'actual Minecraft plan has no duplicates'
Assert (@($actualSynthetic | Group-Object Profile,Window,Load,Minutes,Repeat | Where-Object {$_.Count -ne 1}).Count -eq 0) 'actual synthetic plan has no duplicates'
$rejectedUnknown=$false
try {Read-ActualPlan 'Run-AutoHeap.ps1' $false $false @{rogue='unexpected'} | Out-Null} catch {$rejectedUnknown=$_.Exception.Message.Contains('outside the saved full plan')}
Assert $rejectedUnknown 'resume rejects cases outside the actual plan'
Assert (@($actualSynthetic | Where-Object {$_.Category -eq 'Extended' -and $_.Minutes -eq 2}).Count -eq 72) '72 actual two-minute synthetic cases'
Assert (@($actualSynthetic | Where-Object {$_.Category -eq 'Diagnostics-only' -and $_.Minutes -eq 1}).Count -eq 16) '16 actual one-minute diagnostic cases'
Assert (@($actualSynthetic | Where-Object {$_.Category -eq 'Diagnostics-only' -and $_.Load -in @('LargeTokens','Rendering')}).Count -eq 4) 'real SQLite population and WPF rendering cases included per profile'
Assert (@($actualSynthetic | Where-Object {$_.Category -eq 'Soak' -and $_.Minutes -eq 30}).Count -eq 4) 'four actual 30-minute soaks'
$master=[IO.File]::ReadAllText((Join-Path $PSScriptRoot 'Run-Everything.ps1'))
# Evaluate the real master startup-validator function without launching the suite.
$startupTokens=$null;$startupParseErrors=$null
$masterAst=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'Run-Everything.ps1'),[ref]$startupTokens,[ref]$startupParseErrors)
Assert ($null -eq $startupParseErrors -or $startupParseErrors.Count -eq 0) 'master PowerShell syntax is valid'
$startupFunction=@($masterAst.FindAll({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Test-StartupRows'},$true))
Assert ($startupFunction.Count -eq 1) 'master provides exactly one startup row validator'
. ([scriptblock]::Create($startupFunction[0].Extent.Text))
$startupFixture=@(1..7 | ForEach-Object {[pscustomobject]@{Run=$_;Status='OK';StableResponsiveMs='312.5';CloseMs='23.125'}})
Assert (Test-StartupRows $startupFixture) 'startup validator accepts exactly seven valid measured launches'
$startupDuplicates=@(1..7 | ForEach-Object {[pscustomobject]@{Run=$_;Status='OK';StableResponsiveMs='312.5';CloseMs='23.125'}})
$startupDuplicates[6].Run=1
Assert (-not (Test-StartupRows $startupDuplicates)) 'startup validator rejects duplicate launch numbers'
$startupInvalid=@(1..7 | ForEach-Object {[pscustomobject]@{Run=$_;Status='OK';StableResponsiveMs='312.5';CloseMs='23.125'}})
$startupInvalid[2].StableResponsiveMs='NaN'
Assert (-not (Test-StartupRows $startupInvalid)) 'startup validator rejects nonfinite timing data'
Assert (-not (Test-StartupRows @($startupFixture | Select-Object -First 6))) 'startup validator rejects missing launches'
Assert ($master.Contains('-Mode Startup -Exe') -and $master.Contains('-Repeats 7 -NoReportOpen') -and $master.Contains("Mode='FourPhase';Minutes=20;Repeats=1;Options=@{FourPhase=")) 'master keeps seven startups and unshortened 20-minute phase'
Assert ($master.Contains('Test-BenchGuidedEvidence $entry 2')) 'main resume uses same guided evidence validator as comparison/runner'
Assert ($master.Contains('$parent -eq $sourceAncestor')) 'preflight ancestor walk stops at filesystem root'
$d=Get-BenchDistribution @(1,2,3,4);Assert ($d.P50 -eq 2 -and $d.P95 -eq 4 -and $d.P99 -eq 4 -and $d.Mean -eq 2.5) 'nearest-rank percentiles'
$tokens=$null;$parse=$null
$monitorAst=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'TwitchCraftBench.ps1'),[ref]$tokens,[ref]$parse)
$phaseFunction=@($monitorAst.FindAll({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-Phase'},$true))
. ([scriptblock]::Create($phaseFunction[0].Extent.Text))
$WorkloadSource='Synthetic';Assert ((Get-Phase 240 1200) -ceq 'Normal command workload') 'automatic phase does not claim player gameplay'
$WorkloadSource='Manual';Assert ((Get-Phase 240 1200) -ceq 'Normal gameplay') 'manual phase label preserved'
$previousCulture=[Threading.Thread]::CurrentThread.CurrentCulture
try {
    [Threading.Thread]::CurrentThread.CurrentCulture=[Globalization.CultureInfo]::GetCultureInfo('fr-FR')
    Assert ((Get-BenchFiniteNumber ([double]1.25) 'localized number') -eq 1.25) 'typed numeric validation remains invariant under decimal-comma locale'
    $cultureCsv=Join-Path $WorkFolder 'culture-invariant.csv'
    Export-BenchCsvInvariant @([pscustomobject]@{Number=1.25;Bytes=2147483648L}) $cultureCsv
    $cultureRow=Import-Csv -LiteralPath $cultureCsv
    Assert ($cultureRow.Number -ceq '1.25') 'CSV numeric fields remain invariant under decimal-comma locale'
    Assert ([Threading.Thread]::CurrentThread.CurrentCulture.Name -ceq 'fr-FR') 'CSV export restores caller culture'
} finally {[Threading.Thread]::CurrentThread.CurrentCulture=$previousCulture}
# Streaming JSON-lines reader must keep every nonblank record in order and
# fail rather than silently accepting corrupt evidence.
$jsonl=Join-Path $WorkFolder 'streaming-reader.jsonl'
[IO.File]::WriteAllText($jsonl,("{`"id`":1}"+"`n`n"+"{`"id`":2}"+"`n"))
$parsedLines=@(Read-BenchJsonLines $jsonl)
Assert ($parsedLines.Count -eq 2 -and $parsedLines[0].id -eq 1 -and $parsedLines[1].id -eq 2) 'streamed JVM JSON lines preserve order and ignore blanks'
[IO.File]::AppendAllText($jsonl,'not valid json'+"`n")
$badJsonRejected=$false
try { @(Read-BenchJsonLines $jsonl) | Out-Null } catch { $badJsonRejected=$true }
Assert $badJsonRejected 'streamed JVM JSON lines reject corrupt records'
# Guided evidence needs a complete duration AND JVM presence at the tail.
$guidedDir=Join-Path $WorkFolder 'guided-fixture';[void][IO.Directory]::CreateDirectory($guidedDir)
$guidedSummaryPath=Join-Path $guidedDir 'summary.json'
$guidedSamplesPath=Join-Path $guidedDir 'samples.csv'
$guidedFingerprint='a'*64
$guidedSummary=[ordered]@{
    Type='Monitor';Completion='Completed duration';Scenario='Normal_4GB_Low_rep1';PhaseMode='Fixed';WorkloadSource='Manual'
    Machine=@{Sha256=$guidedFingerprint;BinaryFingerprint=$guidedFingerprint}
    AppProcessId=41;AppProcessStartUtcTicks=122;JavaTargetPid=42;JavaTargetStartUtcTicks=123
    SampleCount=120;DurationSeconds=120;ObservedPings=120
    Metrics=@{AppWorkingMB=@{Count=120};AppCpuCorePct=@{Count=120};JavaWorkingMB=@{Count=120};JavaCpuCorePct=@{Count=120};AppCpuCorePctTimeWeighted=5;AppCpuWeightedCoveragePct=98}
}
$guidedSamples=@(for($i=0;$i -lt 120;$i++){[pscustomobject]@{Time=$i;JavaCount=1}})
function SaveGuidedFixture {
    [IO.File]::WriteAllText($guidedSummaryPath,(ConvertTo-Json -InputObject $guidedSummary -Depth 8))
    Export-BenchCsvInvariant $guidedSamples $guidedSamplesPath
}
SaveGuidedFixture
$guidedRecord=[pscustomobject]@{ValidRun='True';ResultFolder=$guidedDir;Key='Normal_4GB_Low_rep1';Profile='Normal';DeclaredServerHeapGB=4;DeclaredWorkload='Low';Repeat=1;ProcessStamp='41_122';JavaStamp='42_123';BinaryFingerprint=$guidedFingerprint;SummarySha256=(Get-FileHash -LiteralPath $guidedSummaryPath).Hash;SamplesSha256=(Get-FileHash -LiteralPath $guidedSamplesPath).Hash}
Assert (Test-BenchGuidedEvidence $guidedRecord 2) 'complete guided fixture and final JVM samples pass'
# Even a correctly hashed CSV must have exactly the stated sample count.
# Rechecking the count avoids silently including an extra, unreported tail row.
[IO.File]::AppendAllText($guidedSamplesPath, ('"extra","1"'+"`n"))
$guidedRecord.SamplesSha256=(Get-FileHash -LiteralPath $guidedSamplesPath).Hash
Assert (-not (Test-BenchGuidedEvidence $guidedRecord 2)) 'extra indexed guided CSV row is rejected'
SaveGuidedFixture
$guidedRecord.SamplesSha256=(Get-FileHash -LiteralPath $guidedSamplesPath).Hash
Assert (Test-BenchGuidedEvidence $guidedRecord 2) 'restored guided sample count passes'
for($i=115;$i -lt 120;$i++){$guidedSamples[$i].JavaCount=0}
SaveGuidedFixture;$guidedRecord.SamplesSha256=(Get-FileHash -LiteralPath $guidedSamplesPath).Hash
Assert (-not (Test-BenchGuidedEvidence $guidedRecord 2)) 'missing JVM during final five samples is rejected'
for($i=115;$i -lt 120;$i++){$guidedSamples[$i].JavaCount=1}
SaveGuidedFixture;$guidedRecord.SamplesSha256=(Get-FileHash -LiteralPath $guidedSamplesPath).Hash
Assert (Test-BenchGuidedEvidence $guidedRecord 2) 'restored final JVM presence passes'
$guidedSummary.DurationSeconds=140;SaveGuidedFixture;$guidedRecord.SummarySha256=(Get-FileHash -LiteralPath $guidedSummaryPath).Hash
$guidedRecord.SamplesSha256=(Get-FileHash -LiteralPath $guidedSamplesPath).Hash
Assert (-not (Test-BenchGuidedEvidence $guidedRecord 2)) 'guided run exceeding intended duration is rejected'
$guidedSummary.DurationSeconds=120
for($i=110;$i -lt 120;$i++){$guidedSamples[$i].JavaCount=0}
SaveGuidedFixture;$guidedRecord.SummarySha256=(Get-FileHash -LiteralPath $guidedSummaryPath).Hash
$guidedRecord.SamplesSha256=(Get-FileHash -LiteralPath $guidedSamplesPath).Hash
Assert (-not (Test-BenchGuidedEvidence $guidedRecord 2)) 'guided run missing final JVM samples is rejected'


# Schedule sanity checks for changing synthetic IRC and console command traffic.
# The runtime and validator must agree on 30s cycles across all three replications.
$serverCode=[IO.File]::ReadAllText((Join-Path $PSScriptRoot 'BenchAutoHeap.cs.txt'))
$validatorCode=[IO.File]::ReadAllText((Join-Path $PSScriptRoot 'BenchValidation.ps1'))
Assert ($serverCode.Contains('ChatSpikeRecovery=spike') -and $serverCode.Contains('BenchSpike.Due') -and $serverCode.Contains('BenchSpike.Goal')) 'spike workloads use shared schedule and measurable audit fields'
Assert ($validatorCode.Contains('$a.ChatSpikeRecovery') -and $validatorCode.Contains('3240') -and $validatorCode.Contains('320')) 'validator requires spike workload volume and schedule'
Assert (-not $serverCode.Contains('WorldTraversal') -and -not $runnerText.Contains('WorldTraversal')) 'no player or substitute traversal scenario'

Write-Host ($testCount.ToString()+' PowerShell validator/plan assertions passed.') -ForegroundColor Green
