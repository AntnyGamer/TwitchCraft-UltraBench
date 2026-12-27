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
duplicate=new BenchConsole((line,ct)=>{
    string id=line.Split(' ')[4];
    duplicate!.OnLine("prefix"+id+" has 1 [tcb]");
    duplicate.OnLine(id+" has 1 [tcb]");
    double? first=duplicate.Operations.Last().AckMs;
    duplicate.OnLine(id+" has 0 [tcb]");
    Check(duplicate.Operations.Last().AckMs==first,"duplicate ack must not overwrite first timestamp");
    return Task.CompletedTask;
});
var duplicateResult=await duplicate.ExecuteAsync("list","Workload",0,CancellationToken.None);
Check(duplicateResult.Result==1 && duplicateResult.Status=="Executed","first complete acknowledgment is immutable");
var chatWindow=new BenchChatWindow { Second=0 };
chatWindow.Add(10,0);chatWindow.Add(510,500);
Check(chatWindow.Count==2 && chatWindow.FirstMs==10 && chatWindow.LastMs==510 && chatWindow.MaxLatenessMs==10,"chat trace captures real producer times");
using(var cancel=new CancellationTokenSource()) {
    var silent=new BenchConsole((_,ct)=>{cancel.Cancel();return Task.CompletedTask;});
    var missing=await silent.ExecuteAsync("list","Workload",0,cancel.Token);
    Check(missing.Status=="TimedOut" && missing.WrittenMs.HasValue,"written without ack is timeout");
}
console.OnLine("Server empty for 1 seconds, pausing");
Check(console.PauseLines==1,"pause detection");
string outputDir = Path.Combine(AppContext.BaseDirectory, "publication");
Directory.CreateDirectory(outputDir);
string evidence = Path.Combine(outputDir, "operations.json");
BenchStats.AtomicJson(evidence, new[]{1,2}, compact:true);
Check(File.ReadAllText(evidence)=="[1,2]", "compact trace publication");
try {
    BenchStats.AtomicJson(evidence, new[]{double.NaN}, compact:true);
    throw new Exception("Expected serialization failure");
} catch (ArgumentException) {}
Check(File.ReadAllText(evidence)=="[1,2]", "prior publication intact");
Check(!Directory.EnumerateFiles(outputDir, "*.tmp").Any(), "failed writer left a temporary file");
Environment.SetEnvironmentVariable("TCB_DATA_DIR", outputDir);
BenchStats.ReportEvidenceFailure(evidence, new IOException("simulated disk full"));
Check(File.ReadAllText(Path.Combine(outputDir,"evidence-error.txt")).Contains("simulated disk full"), "write diagnostics");
Console.WriteLine($"{assertions} C# scheduler, acknowledgment and writer assertions passed.");
'@
[IO.File]::WriteAllText((Join-Path $project 'Program.cs'),$source)
& dotnet run --project (Join-Path $project 'Tests.csproj') -c Release
if($LASTEXITCODE -ne 0){throw 'C# helper regression failed.'}
# Minimal file/index integrity fixture, not a claim of valid performance evidence.
$case=Join-Path $WorkFolder 'integrity';[void][IO.Directory]::CreateDirectory($case)
$monitor=Join-Path $case 'monitor';[void][IO.Directory]::CreateDirectory($monitor)
foreach($name in @('operations.json','heartbeats.json','jvm-identity.json','jvm-samples.jsonl','jvm-events.jsonl','java-process-tree.json','validation.json','effective-server.properties.txt','chat-windows.json','dispatcher-probes.json','player-plan.json','player-process.json','player-events.jsonl','player-samples.json','player-summary.json','player-stderr.txt')){
    [IO.File]::WriteAllText((Join-Path $case $name),'{}')
}
$audit=[pscustomobject]@{SchemaVersion=5;PlayerCount=2;Profile='Normal';HeapGB=4;Workload='Low';PhaseMode='Fixed';LocalIRCPath=$false;ChatSpikeRecovery=$false;RequestedSeconds=120;JavaPid=42;JavaStartUtcTicks=123}
$summary=[pscustomobject]@{Scenario='Normal_4GB_Low_rep1_P2';AppProcessId=41;AppProcessStartUtcTicks=122;Type='Monitor';Completion='Completed duration';WorkloadSource='Synthetic';PhaseMode='Fixed';DurationSeconds=120;Metrics=@{JavaWorkingMB=@{Count=120};JavaCpuCorePct=@{Count=120};AppCpuCorePct=@{Count=120}}}
$auditPath=Join-Path $case 'audit.json';$summaryPath=Join-Path $monitor 'summary.json';$samplesPath=Join-Path $monitor 'samples.csv'
[IO.File]::WriteAllText($auditPath,($audit | ConvertTo-Json))
[IO.File]::WriteAllText($summaryPath,($summary | ConvertTo-Json -Depth 5))
[IO.File]::WriteAllText($samplesPath,'fixture')
[IO.File]::WriteAllText((Join-Path $case 'java-process-tree.json'),'[{"CommandLine":"java -Xms2G -Xmx4G -jar fixture.jar"},{"Pid":41}]')
Write-BenchEvidenceManifest $case
$hash=(Get-FileHash (Join-Path $case 'evidence-sha256.txt')).Hash
Assert (Test-BenchEvidenceManifest $case $hash) 'intact evidence hash passes'
$row=[pscustomobject]@{Key=$summary.Scenario;Profile='Normal';HeapGB=4;Workload='Low';Repeat=1;PlayerCount=2;AppPid=41;AppStartUtcTicks=122;JavaStamp='42_123';JavaCommandlineSha256='49704fc8475d7e2116cd63f128e976eab85430288096f47482134c94f5e464e7';MonitorFolder=$monitor;AuditPath=$auditPath;SummarySha256=(Get-FileHash $summaryPath).Hash;SamplesSha256=(Get-FileHash $samplesPath).Hash;AuditSha256=(Get-FileHash $auditPath).Hash;EvidenceManifestSha256=$hash}
Assert (Test-BenchIndexedHashes $row) 'intact indexed evidence passes'
Assert (Test-BenchStagePaths $row $WorkFolder) 'local stage paths accepted'
Assert (-not (Test-BenchStagePaths $row $case)) 'foreign stage paths rejected'
$broken=$row.PSObject.Copy()
$broken.MonitorFolder=$case
Assert (-not (Test-BenchStagePaths $broken $WorkFolder)) 'different monitor rejected'
$broken=$row.PSObject.Copy()
$broken.JavaCommandlineSha256='0'*64
Assert (-not (Test-BenchIndexedHashes $broken)) 'command digest differs from process tree'
$row.PlayerCount=3
Assert (-not (Test-BenchIndexedHashes $row)) 'player-count relabeling rejected'
$row.PlayerCount=2
Add-Content -LiteralPath $samplesPath 'changed'
Assert (-not (Test-BenchIndexedHashes $row)) 'monitor tampering rejected'
Add-Content -LiteralPath (Join-Path $case 'heartbeats.json') 'changed'
Assert (-not (Test-BenchEvidenceManifest $case $hash)) 'raw evidence tampering rejected'
# A matching agent source/JAR pair passes; editing only source invalidates it.
Assert-BenchAgentPackage $PSScriptRoot
$agentFixture=Join-Path $WorkFolder 'agent-package';[void][IO.Directory]::CreateDirectory($agentFixture)
foreach($name in @('BenchJvmAgent.java','BenchJvmAgent.jar')){Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination (Join-Path $agentFixture $name)}
Add-Content (Join-Path $agentFixture 'BenchJvmAgent.java') ' '
$rejected=$false;try{Assert-BenchAgentPackage $agentFixture}catch{$rejected=$true}
Assert $rejected 'stale source/JAR pairing rejected'
$identityPath=Join-Path $case 'jvm-identity.json';$treePath=Join-Path $case 'java-process-tree.json'
$runtime=[ordered]@{JavaVersion='fixture-25.0.1';JavaHome='C:\fixture-jdk'}
[IO.File]::WriteAllText($identityPath,($runtime | ConvertTo-Json))
[IO.File]::WriteAllText($treePath,('[{"ExecutableSha256":"'+('a'*64)+'"},{"Pid":41}]'))
Assert-BenchRuntimeFingerprint $case $WorkFolder
Assert-BenchRuntimeFingerprint $case $WorkFolder
$runtime.JavaVersion='fixture-25.0.2';[IO.File]::WriteAllText($identityPath,($runtime | ConvertTo-Json))
$rejected=$false;try{Assert-BenchRuntimeFingerprint $case $WorkFolder}catch{$rejected=$true}
Assert $rejected 'runtime drift rejected'
# Evaluate the real master startup-validator function without launching the suite.
$startupTokens=$null;$startupParseErrors=$null
$masterAst=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'Run-Everything.ps1'),[ref]$startupTokens,[ref]$startupParseErrors)
$startupFunction=@($masterAst.FindAll({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Test-StartupRows'},$true))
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
$d=Get-BenchDistribution @(1,2,3,4);Assert ($d.P50 -eq 2 -and $d.P95 -eq 4 -and $d.P99 -eq 4 -and $d.Mean -eq 2.5) 'nearest-rank percentiles'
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
[IO.File]::AppendAllText($guidedSamplesPath, ('"extra","1"'+"`n"))
$guidedRecord.SamplesSha256=(Get-FileHash -LiteralPath $guidedSamplesPath).Hash
Assert (-not (Test-BenchGuidedEvidence $guidedRecord 2)) 'extra indexed guided CSV row is rejected'
SaveGuidedFixture
$guidedRecord.SamplesSha256=(Get-FileHash -LiteralPath $guidedSamplesPath).Hash
for($i=115;$i -lt 120;$i++){$guidedSamples[$i].JavaCount=0}
SaveGuidedFixture;$guidedRecord.SamplesSha256=(Get-FileHash -LiteralPath $guidedSamplesPath).Hash
Assert (-not (Test-BenchGuidedEvidence $guidedRecord 2)) 'missing JVM during final five samples is rejected'
for($i=115;$i -lt 120;$i++){$guidedSamples[$i].JavaCount=1}
SaveGuidedFixture;$guidedRecord.SamplesSha256=(Get-FileHash -LiteralPath $guidedSamplesPath).Hash
$guidedSummary.DurationSeconds=140;SaveGuidedFixture;$guidedRecord.SummarySha256=(Get-FileHash -LiteralPath $guidedSummaryPath).Hash
$guidedRecord.SamplesSha256=(Get-FileHash -LiteralPath $guidedSamplesPath).Hash
Assert (-not (Test-BenchGuidedEvidence $guidedRecord 2)) 'guided run exceeding intended duration is rejected'

Write-Host ($testCount.ToString()+' PowerShell validation assertions passed.') -ForegroundColor Green
