# Report-only fixtures and optional verified live spike data. No Minecraft.
[CmdletBinding()]
param([string]$WorkFolder='',[string]$SpikeMatrix='',[ValidateSet('powershell.exe','pwsh.exe')][string]$ReportShell='powershell.exe')
$ErrorActionPreference='Stop'
if(-not $WorkFolder){$WorkFolder=Join-Path $PSScriptRoot ('Results\report-tests_'+[Guid]::NewGuid().ToString('N'))}
if(Test-Path -LiteralPath $WorkFolder){throw 'Choose a new report regression folder.'}
[void][IO.Directory]::CreateDirectory($WorkFolder);$WorkFolder=[IO.Path]::GetFullPath($WorkFolder)
. (Join-Path $PSScriptRoot 'BenchValidation.ps1')
$assertions=0
function Assert([bool]$Pass,[string]$Message){if(-not $Pass){throw ('REPORT TEST FAILED: '+$Message)};$script:assertions++}
function Json($Value,[string]$Path){[IO.File]::WriteAllText($Path,(ConvertTo-Json -InputObject $Value -Depth 15))}
function Dist([double]$Mean,[int]$Count=10){return @{Count=$Count;Mean=$Mean;P50=$Mean;P95=$Mean;P99=$Mean;Max=$Mean}}
foreach($arrayCase in @(@{Text='[]';Count=0},@{Text='[{"N":1}]';Count=1},@{Text='[{"N":1},{"N":2}]';Count=2})){
    $path=Join-Path $WorkFolder 'array.json';[IO.File]::WriteAllText($path,$arrayCase.Text)
    Assert (@(Read-BenchJsonArray $path).Count -eq $arrayCase.Count) 'JSON array enumeration depends on PowerShell version'
}
$path=Join-Path $WorkFolder 'array.json';[IO.File]::WriteAllText($path,'{"N":1}')
$rejected=$false;try{Read-BenchJsonArray $path | Out-Null}catch{$rejected=$true};Assert $rejected 'array reader accepted an object root'
$tool=Join-Path $WorkFolder 'format-tool';[void][IO.Directory]::CreateDirectory($tool)
foreach($name in @('Report-Performance.ps1','Analyze-Matrix.ps1')){Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination (Join-Path $tool $name)}
$stub=@'
. $env:TCB_REPORT_VALIDATION
# Formatting fixtures deliberately stub acceptance; they are not performance evidence.
function Test-BenchIndexedHashes($Row){return $true}
function Test-SavedSyntheticCase($Row,[string]$MatrixFolder){return $true}
function Test-BenchHeapEvidence([string]$CaseDir,[string]$MonitorDir){
  return [pscustomobject]@{Valid=$true;Warnings=@();Metrics=(Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'fixture-metrics.json') -Raw | ConvertFrom-Json)}
}
'@
[IO.File]::WriteAllText((Join-Path $tool 'BenchValidation.ps1'),$stub)
$metrics=@{AppResidentMiB=(Dist 100);AppPrivateMiB=(Dist 80);UiPingMs=(Dist 1);UiFailureRatePct=0;DispatcherTimeouts=0;DispatcherAttempts=10;DispatcherLatencyMs=(Dist 1);DispatcherTimeoutRatePct=0;JavaCpuCorePctWindows=20;JavaCpuCorePctJvm=20;JavaResidentMiB=(Dist 2048);JavaPrivateMiB=(Dist 2300);HeapUsedMiB=(Dist 200);HeapCommittedMiB=(Dist 2048);HeapMaxMiB=4096;HeapUsedPctMax=(Dist 5);JavaGCCollectionsPerMinute=0;JavaGCPauseMs=(Dist 0 0);AllocationEstimatedMiBPerSecond=1;TPS=(Dist 20);ObservedTickMs=(Dist 1);ObservedTickOverruns50Ms=0;LowTpsIntervals=0;TickMethod='FORMAT FIXTURE, not a real server run'}
function New-FormatCase([string]$Parent,[string]$Name,[int]$Index,[string]$Binary){
    $case=Join-Path $Parent $Name;$monitor=Join-Path $case 'monitor';[void][IO.Directory]::CreateDirectory($monitor)
    $audit=@{SchemaVersion=4;Profile='Normal';Workload='FourPhase';HeapGB=4;JavaPid=($Index+200);JavaStartUtcTicks=($Index+2000);PhaseMode='FourPhase';RequestedSeconds=1200;MeasureStartEpochMs=1000;LocalIRCPath=$false;ChatSpikeRecovery=$false;StartupMs=10;ShutdownMs=5;JavaExitCode=0;ScheduledCommands=4;AttemptedCommands=4;WrittenCommands=4;ExecutedCommands=4;FailedCommands=0;TimedOutCommands=0;AchievedCommandRate=1;AchievedChatRate=0;MaxBacklog=0;MissedDeadlines=0;TimingDriftMs=0;CommandLatencyMs=(Dist 2);DispatcherLatencyMs=(Dist 1);DispatcherProbeTimeouts=0;DispatcherDeadlineMs=2000;RequestedViewDistance=12;RequestedSimulationDistance=10;EffectiveViewDistance=12;EffectiveSimulationDistance=10;EffectiveSettingsSource='format fixture'}
    if($Index -eq 1) {
        $audit.InputPriorityProbes=@(@{QueuedMs=100;LatencyMs=2.5},@{QueuedMs=1100;LatencyMs=$null})
        $audit.RenderPriorityProbes=@(@{QueuedMs=100;LatencyMs=2})
    }
    $phases=@();$samples=@();$events=@();$beats=@();$ops=@();$ui=@()
    $names=@('Idle / baseline','Normal command workload','Peak workload','Recovery');$starts=@(0,240,660,1020)
    for($i=0;$i -lt 4;$i++){
        $start=$starts[$i]
        $phases+=@{Name=$names[$i];Samples=100;AppCpuCorePct=(Dist 10);JavaCpuCorePct=(Dist 20);JavaPrivateMB=(Dist 2300)}
        $samples+=@{EpochMs=(1100+$start*1000);HeapUsedBytes=200MB;ObservedTickMs=@(1.0)}
        $events+=@{Kind='GCPause';StartEpochMs=(1100+$start*1000);DurationMs=1}
        $beats+=@{AtMs=($start*1000+100);GameTick=($start*20)}
        $beats+=@{AtMs=($start*1000+1100);GameTick=($start*20+20)}
        $ui+=@{QueuedMs=($start*1000+100);Status='TimedOut'}
        if($i -in @(1,2)){foreach($offset in @(100,1100)){$ops+=@{Kind='Workload';ScheduledMs=($start*1000+$offset);Status='Executed';LatencyMs=2}}}
    }
    $summary=@{AppProcessId=($Index+100);AppProcessStartUtcTicks=($Index+1000);Warnings=@();Machine=@{PowerPlan='fixture';BinaryFingerprint=$Binary;CpuModel='fixture';LogicalProcessors=4;TotalRamMB=8192;OsBuild='fixture'};Phases=$phases;Metrics=@{AppCpuCorePctTimeWeighted=10;AppWorkingMB=(Dist 100);AppPrivateMB=(Dist 80);UiPingMs=(Dist 1)}}
    Json $audit (Join-Path $case 'audit.json');Json $summary (Join-Path $monitor 'summary.json');Json $metrics (Join-Path $case 'fixture-metrics.json')
    Json $ops (Join-Path $case 'operations.json');Json $beats (Join-Path $case 'heartbeats.json');Json $ui (Join-Path $case 'dispatcher-probes.json')
    $samples | ForEach-Object {ConvertTo-Json -InputObject $_ -Depth 8 -Compress} | Set-Content -LiteralPath (Join-Path $case 'jvm-samples.jsonl')
    $events | ForEach-Object {ConvertTo-Json -InputObject $_ -Depth 8 -Compress} | Set-Content -LiteralPath (Join-Path $case 'jvm-events.jsonl')
    return [pscustomobject]@{Key=('FORMAT_'+$Index);ValidRun='True';Reason='';Profile='Normal';HeapGB=4;Workload='FourPhase';Repeat=1;AuditPath=(Join-Path $case 'audit.json');MonitorFolder=$monitor}
}
$data=Join-Path $WorkFolder 'format-data';[void][IO.Directory]::CreateDirectory($data)
$a=New-FormatCase (Join-Path $data 'matrix-a') 'case-a' 1 ('a'*64)
$b=New-FormatCase (Join-Path $data 'matrix-a') 'case-b' 2 ('b'*64)
$c=New-FormatCase (Join-Path $data 'matrix-b') 'case-c' 3 ('a'*64)
@($a,$a,$b,$c) | Export-Csv -LiteralPath (Join-Path $data 'autoheap-matrix.csv') -NoTypeInformation
$saved=$env:TCB_REPORT_VALIDATION
try {
    $env:TCB_REPORT_VALIDATION=Join-Path $PSScriptRoot 'BenchValidation.ps1'
    & $ReportShell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $tool 'Report-Performance.ps1') -Folder $data
    Assert ($LASTEXITCODE -eq 0) 'Windows PowerShell report formatter failed'
    $text=[IO.File]::ReadAllText((Join-Path $data 'PERFORMANCE-REPORT.md'))
    Assert ($text -notmatch 'OPTIONAL PHASE BREAKDOWN UNAVAILABLE|INVALID/MISSING') 'four-phase JSON arrays broke formatting'
    Assert ($text.Contains('| Input | 1/2 (50%) | 2.5 / 2.5 / 2.5 / 2.5 | 1.1 to 1.1 s |')) 'Input probe timeout and completed-only distribution were lost'
    Assert ($text.Contains('| Render | 0/1 (0%) | 2 / 2 / 2 / 2 | none |')) 'single Render observation was lost'
    Assert ($text.IndexOf('has deadline misses (Input 1/2)') -lt $text.IndexOf('## FORMAT_1') -and $text.Contains('has deadline misses (Input 1/2)')) 'verified-case responsiveness alert was lost'
    $normal=[regex]::Matches($text,'(?m)^\| Normal command workload \|.+$')
    Assert ($normal.Count -eq 3) 'missing normal-phase tables'
    foreach($line in $normal){Assert ($line.Value.Split('|')[10].Trim() -ceq '2 / 2') 'normal-phase command count was lost';Assert ($line.Value.Split('|')[12].Trim() -ceq '1') 'phase dispatcher failures were lost'}
    Assert ($text.Contains('DUPLICATE FORMAT_1')) 'duplicate capture was not reported'
    $aggregates=[regex]::Matches($text,'(?m)^\| S[0-9]+ \| Normal \| 4 \|.+$')
    Assert ($aggregates.Count -eq 3) 'builds/matrix roots were pooled'
    foreach($line in $aggregates){Assert ($line.Value.Split('|')[6].Trim() -ceq '1') 'duplicate capture inflated repetition count'}
    $duplicate=Join-Path $WorkFolder 'duplicate-synthetic.csv'
    $synthetic=[pscustomobject]@{Profile='Normal';Window='Visible';Workload='Idle';RequestedSeconds=60;Repeat=1;ValidRun='True'}
    @($synthetic,$synthetic) | Export-Csv -LiteralPath $duplicate -NoTypeInformation
    $beforePreference=$ErrorActionPreference
    try {
        $ErrorActionPreference='Continue'
        $duplicateError=& $ReportShell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $tool 'Analyze-Matrix.ps1') -MatrixPath $duplicate 2>&1 | Out-String
        $duplicateExit=$LASTEXITCODE
    } finally {$ErrorActionPreference=$beforePreference}
    Assert ($duplicateExit -ne 0 -and $duplicateError.Contains('Duplicate synthetic case/repetition')) 'synthetic duplicate rows were accepted as independent repetitions'
    $syntheticRows=@();$repetition=0
    foreach($case in @(@{Build=('a'*64);Cpu=10},@{Build=('b'*64);Cpu=90},@{Build=('a'*64);Cpu=20})){
        $repetition++;$detail=Join-Path $WorkFolder ('synthetic-'+$repetition);[void][IO.Directory]::CreateDirectory($detail)
        $summary=@{Machine=@{BinaryFingerprint=$case.Build};UiFailureRatePct=0;Metrics=@{AppCpuCorePctTimeWeighted=$case.Cpu;AppWorkingMB=(Dist 100);AppPrivateMB=(Dist 80)}}
        Json $summary (Join-Path $detail 'summary.json')
        Json @{DiagnosticOperationsPerSecond=1;MaximumProducerLagSeconds=0;DiagnosticP99BatchMicroseconds=1;GcGen2=0} (Join-Path $WorkFolder ('synth_Normal_Visible_Idle_m1_r'+$repetition+'.json'))
        $syntheticRows+=[pscustomobject]@{Profile='Normal';Window='Visible';Workload='Idle';RequestedSeconds=60;Repeat=$repetition;ValidRun='True';DetailFolder=$detail}
    }
    $clean=Join-Path $WorkFolder 'mixed-build-synthetic.csv';$syntheticRows | Export-Csv -LiteralPath $clean -NoTypeInformation
    & $ReportShell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $tool 'Analyze-Matrix.ps1') -MatrixPath $clean
    Assert ($LASTEXITCODE -eq 0) 'synthetic build-context aggregation failed'
    $analysis=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $WorkFolder 'matrix-analysis.json') -Raw | ConvertFrom-Json
    Assert (@($analysis).Count -eq 2) 'different synthetic builds were averaged together'
    $buildA=@($analysis | Where-Object {$_.SourceFingerprint -ceq ('a'*64)})[0]
    Assert ($buildA.ValidRuns -eq 2 -and $buildA.CpuCorePctTimeWeighted.Mean -eq 15) 'synthetic same-build mean is wrong'
    $syntheticRows[0].ValidRun='False';@($syntheticRows[0]) | Export-Csv -LiteralPath $clean -NoTypeInformation
    & $ReportShell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $tool 'Analyze-Matrix.ps1') -MatrixPath $clean
    Assert ($LASTEXITCODE -eq 0) 'all-invalid synthetic matrix crashed source grouping'
    # Temporary review-only coverage: fixed-rate schema-5 report avoids JSON parsing.
    $fixedFolder=Join-Path $WorkFolder 'fixed-mix-fixture'
    $fixed=New-FormatCase $fixedFolder 'case-fixed' 9 ('a'*64)
    $fixed.Workload='Low'
    $auditFile=$fixed.AuditPath
    $fixedAudit=Get-Content -LiteralPath $auditFile -Raw | ConvertFrom-Json
    $fixedAudit.SchemaVersion=5
    $fixedAudit.Workload='Low'
    $fixedAudit.PhaseMode='Fixed'
    $fixedAudit.ScheduledCommands=65
    foreach($item in @(
        @{N='RealCommandHandler';V=$true},@{N='GameplayCommand';V='Mixed'},
        @{N='CommandMix';V=@('!night','!troll','!help','!playerlist','!tokens','!tokenleaderboard','!tokenrank','!anvil')},
        @{N='AnvilInterval';V=64},@{N='LocalIRCStagesMs';V=@{Handler=(Dist 2)}},
        @{N='ExpectedGameplayTokenSpend';V=100},@{N='BenchmarkViewerCount';V=32},
        @{N='GameplayNightCost';V=15},@{N='GameplayTrollCost';V=5},@{N='GameplayAnvilCost';V=5},
        @{N='EndToEndMs';V=(Dist 2)},@{N='ProfilerStoppedEarly';V=$true},
        @{N='PlayerCount';V=1},@{N='PlayerScenario';V='CreativeFlightSquare128-v6'})){
        $fixedAudit | Add-Member -NotePropertyName $item.N -NotePropertyValue $item.V
    }
    Json $fixedAudit $auditFile
    $fixedCase=Split-Path -Parent $auditFile
    $fixedMetrics=Get-Content -LiteralPath (Join-Path $fixedCase 'fixture-metrics.json') -Raw | ConvertFrom-Json
    $fixedMetrics | Add-Member -NotePropertyName Players -NotePropertyValue @{
        MinecraftVersion='26.3';ServerDistanceBlocks=200;ServerMeanSpeedBlocksPerSecond=1.5
        ClientReportedDistanceBlocks=200;ServerToClientDistanceRatio=1
        NodeCpuCorePct=10;NodeWorkingMiB=(Dist 100);DamageProtectionVerified=$false;ChunkWindows=@()
    }
    Json $fixedMetrics (Join-Path $fixedCase 'fixture-metrics.json')
    Remove-Item -LiteralPath (Join-Path $fixedCase 'operations.json') -Force
    @($fixed) | Export-Csv -LiteralPath (Join-Path $fixedFolder 'autoheap-matrix.csv') -NoTypeInformation
    & $ReportShell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $tool 'Report-Performance.ps1') -Folder $fixedFolder
    Assert ($LASTEXITCODE -eq 0) 'fixed-mix report formatter failed'
    $fixedText=[IO.File]::ReadAllText((Join-Path $fixedFolder 'PERFORMANCE-REPORT.md'))
    if($fixedText -match 'INVALID/MISSING|No valid Minecraft'){Write-Host $fixedText}
    Assert ($fixedText -notmatch 'INVALID/MISSING|No valid Minecraft') 'fixed-mix report failed without raw operations'
    Assert ($fixedText.Contains('!night: 9; !troll: 10; !help: 9; !playerlist: 9; !tokens: 9; !tokenleaderboard: 9; !tokenrank: 9; !anvil: 1')) 'fixed-mix deterministic counts incorrect'
    Assert ($fixedText.Contains('Pre-measurement Minecraft profiler early stop acknowledged: True.')) 'profiler stop reporting missing'
} finally {$env:TCB_REPORT_VALIDATION=$saved}
if($SpikeMatrix){
    $native=Join-Path $WorkFolder 'verified-spike-report';[void][IO.Directory]::CreateDirectory($native)
    Copy-Item -LiteralPath $SpikeMatrix -Destination (Join-Path $native 'chat-spike-matrix.csv')
    & $ReportShell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Report-Performance.ps1') -Folder $native
    Assert ($LASTEXITCODE -eq 0) 'verified live spike report failed on Windows PowerShell'
    $text=[IO.File]::ReadAllText((Join-Path $native 'PERFORMANCE-REPORT.md'))
    Assert ($text -notmatch 'INVALID/MISSING|No valid Minecraft') 'valid live spikes were excluded'
    $count=@(Import-Csv -LiteralPath $SpikeMatrix | Where-Object {$_.ValidRun -eq 'True'}).Count
    foreach($period in @(@{Name='Baseline 15s';Count=120},@{Name='Spike 5s';Count=160},@{Name='Recovery 10s';Count=40})){
        $pattern='(?m)^\| '+[regex]::Escape($period.Name)+' \| '+$period.Count+' \|'
        Assert ([regex]::Matches($text,$pattern).Count -eq $count) ('wrong live spike period counts: '+$period.Name)
    }
    $nativeRows=@(Import-Csv -LiteralPath $SpikeMatrix)
    (@($nativeRows)+@($nativeRows[0])) | Export-Csv -LiteralPath (Join-Path $native 'chat-spike-matrix.csv') -NoTypeInformation -Encoding UTF8
    & $ReportShell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Report-Performance.ps1') -Folder $native
    Assert ($LASTEXITCODE -eq 0) 'live duplicate-capture report failed'
    $text=[IO.File]::ReadAllText((Join-Path $native 'PERFORMANCE-REPORT.md'))
    Assert ($text.Contains('- DUPLICATE ')) 'live duplicate capture was not excluded'
    $aggregate=@([regex]::Matches($text,'(?m)^\| S[0-9]+ \| Normal \| 4 \| ChatSpike.+$'))
    Assert ($aggregate.Count -eq 1 -and $aggregate[0].Value.Split('|')[6].Trim() -ceq [string]$count) 'live duplicate capture inflated n'
}
Write-Host ('PASS: '+$assertions+' reporting assertions (format fixtures are not performance measurements).')
