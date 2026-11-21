# Master concurrency/source/resume tests with local stage stubs. No Minecraft.
[CmdletBinding()]
param([string]$WorkFolder='',[string]$MatrixCsv='')
$ErrorActionPreference='Stop'
if(-not $WorkFolder){$WorkFolder=Join-Path $PSScriptRoot ('Results\run-recovery_'+[Guid]::NewGuid().ToString('N'))}
if(Test-Path -LiteralPath $WorkFolder){throw 'Choose a new recovery regression directory.'}
[void][IO.Directory]::CreateDirectory($WorkFolder)
$WorkFolder=[IO.Path]::GetFullPath($WorkFolder)
. (Join-Path $PSScriptRoot 'BenchValidation.ps1')
$assertions=0
function Assert([bool]$Condition,[string]$Message){if(-not $Condition){throw ('RECOVERY TEST FAILED: '+$Message)};$script:assertions++}
$tokens=$null;$errors=$null
$masterPath=Join-Path $PSScriptRoot 'Run-Everything.ps1'
$masterAst=[Management.Automation.Language.Parser]::ParseFile($masterPath,[ref]$tokens,[ref]$errors)
foreach($name in @('Resolve-BenchSourceRoot','Resolve-UnattendedSource')){
    $def=@($masterAst.FindAll({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name},$true))
    Assert ($def.Count -eq 1) ('Missing/ambiguous source resolver: '+$name)
    . ([scriptblock]::Create($def[0].Extent.Text))
}
$fake=Join-Path $WorkFolder 'master';[void][IO.Directory]::CreateDirectory($fake)
$sourceA=Join-Path $WorkFolder 'source-a';$sourceB=Join-Path $WorkFolder 'source-b'
foreach($source in @($sourceA,$sourceB)){
    [void][IO.Directory]::CreateDirectory((Join-Path $source 'TwitchCraft_SOURCE'))
    [IO.File]::WriteAllText((Join-Path $source 'TwitchCraft_SOURCE\TwitchCraft.csproj'),'<Project />')
}
Assert ((Resolve-BenchSourceRoot (Join-Path $sourceA 'TwitchCraft_SOURCE')) -ceq $sourceA) 'source subfolder resolves to the same repository'
$rejected=$false;try{Resolve-UnattendedSource (Join-Path $WorkFolder 'missing-source') | Out-Null}catch{$rejected=$true}
Assert $rejected 'invalid explicit source silently selected a fallback'
$savedSourceOverride=$env:TCB_SOURCE
try {
    $env:TCB_SOURCE=Join-Path $WorkFolder 'missing-env-source'
    $rejected=$false;try{Resolve-UnattendedSource '' | Out-Null}catch{$rejected=$true}
    Assert $rejected 'invalid environment source silently selected a fallback'
} finally {$env:TCB_SOURCE=$savedSourceOverride}
$preflight=@($masterAst.FindAll({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Assert-UnattendedMinecraftPreflight'},$true))[0]
$master=[IO.File]::ReadAllText($masterPath).Replace($preflight.Extent.Text,'function Assert-UnattendedMinecraftPreflight {}')
[IO.File]::WriteAllText((Join-Path $fake 'Run-Everything.ps1'),$master)
foreach($name in @('BenchValidation.ps1','BenchPlayerValidation.ps1','Setup-Players.ps1')){Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination (Join-Path $fake $name)}
[IO.File]::WriteAllText((Join-Path $fake 'CHECK-TOOL.ps1'),'exit 0')
[IO.File]::WriteAllText((Join-Path $fake 'Run-SyntheticBench.ps1'),@'
param($Suite,$Minutes,$DiagnosticMinutes,$SoakMinutes,$Source,$OutputFolder,$ResumeFolder,[switch]$BuildOnly,[switch]$PreserveBuild)
. (Join-Path $PSScriptRoot 'BenchValidation.ps1')
$stageLock=Enter-BenchMachineLock
try {
    if($OutputFolder){[void][IO.Directory]::CreateDirectory($OutputFolder)}
    [IO.File]::AppendAllText($env:TCB_RECOVERY_TRACE,((@{Pid=$PID;BuildOnly=[bool]$BuildOnly;PreserveBuild=[bool]$PreserveBuild}|ConvertTo-Json -Compress)+[Environment]::NewLine))
    Start-Sleep -Seconds 3
} finally {Exit-BenchMachineLock $stageLock}
exit 1
'@)
$other=Join-Path $WorkFolder 'different-toolkit';[void][IO.Directory]::CreateDirectory($other)
Get-ChildItem -LiteralPath $fake -File | ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $other }
$trace=Join-Path $WorkFolder 'stage-trace.jsonl'
function Start-Master([string]$Label,[string]$Source,[switch]$New,[string]$Toolkit=$fake){
    $masterArguments=@('-NoProfile','-ExecutionPolicy','Bypass','-File',('"'+(Join-Path $Toolkit 'Run-Everything.ps1')+'"'),'-Unattended','-Source',('"'+$Source+'"'))
    if($New){$masterArguments+='-New'}
    return Start-Process -FilePath 'powershell.exe' -ArgumentList $masterArguments -WindowStyle Hidden -WorkingDirectory $fake -PassThru -RedirectStandardOutput (Join-Path $WorkFolder ($Label+'.out')) -RedirectStandardError (Join-Path $WorkFolder ($Label+'.err'))
}
$originalTrace=$env:TCB_RECOVERY_TRACE;$drivers=New-Object 'System.Collections.Generic.List[object]'
try {
    $env:TCB_RECOVERY_TRACE=$trace
    $first=Start-Master 'first' $sourceA -New;$drivers.Add($first)
    $wait=[Diagnostics.Stopwatch]::StartNew()
    while(-not (Test-Path -LiteralPath $trace) -and $wait.Elapsed.TotalSeconds -lt 15){if($first.HasExited){throw 'First master exited before stage stub'};Start-Sleep -Milliseconds 50}
    Assert (Test-Path -LiteralPath $trace) 'first master did not reach the stage stub'
    $second=Start-Master 'second' $sourceA -New;$drivers.Add($second)
    $separate=Start-Master 'different-toolkit' $sourceA -New -Toolkit $other;$drivers.Add($separate)
    $separate.WaitForExit(15000) | Out-Null
    $separateLog=([IO.File]::ReadAllText((Join-Path $WorkFolder 'different-toolkit.out'))+[IO.File]::ReadAllText((Join-Path $WorkFolder 'different-toolkit.err')))
    Assert ($separate.HasExited -and $separate.ExitCode -ne 0 -and $separateLog.Contains('run is active on this PC')) 'an independent toolkit entered a benchmark on the same PC'
    Assert (-not (Test-Path -LiteralPath (Join-Path $other 'Results\LAST-EVERYTHING.txt'))) 'a blocked toolkit published a run pointer'
    $second.WaitForExit(15000) | Out-Null;$first.WaitForExit(15000) | Out-Null
    Assert ($first.HasExited -and $second.HasExited) 'test masters failed to exit'
    $secondLog=([IO.File]::ReadAllText((Join-Path $WorkFolder 'second.out'))+[IO.File]::ReadAllText((Join-Path $WorkFolder 'second.err')))
    Assert ($second.ExitCode -ne 0 -and $secondLog.Contains('Another all-in-one benchmark')) 'concurrent master was not rejected'
    $records=@(Read-BenchJsonLines $trace)
    Assert ($records.Count -eq 1) 'two masters entered a measured stage'
    $pointer=Join-Path $fake 'Results\LAST-EVERYTHING.txt'
    $run=[IO.File]::ReadAllText($pointer).Trim();$statePath=Join-Path $run 'run-state.json'
    $summary=[IO.File]::ReadAllText((Join-Path $run 'ALL-RESULTS-SUMMARY.md'))
    Assert ($summary.Contains('288 real isolated server cases') -and $summary.Contains('= 397 measurements')) 'default master summary lost the two-player-count plan'
    $before=(Get-FileHash -LiteralPath $statePath).Hash
    $third=Start-Master 'changed-source' $sourceB;$drivers.Add($third);$third.WaitForExit(15000) | Out-Null
    $log=[IO.File]::ReadAllText((Join-Path $WorkFolder 'changed-source.out'))
    Assert ($third.HasExited -and $third.ExitCode -ne 0 -and $log.Contains('source changed on resume')) 'resume silently ignored a different source'
    Assert ((Get-FileHash -LiteralPath $statePath).Hash -ceq $before) 'rejected source change modified saved progress'
    $state=Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json;$state.Stages.Preflight='done'
    [IO.File]::WriteAllText($statePath,($state | ConvertTo-Json -Depth 10))
    $fourth=Start-Master 'completed-preflight' $sourceA;$drivers.Add($fourth);$fourth.WaitForExit(15000) | Out-Null
    $records=@(Read-BenchJsonLines $trace)
    Assert ($fourth.HasExited -and $records.Count -eq 2 -and $records[-1].BuildOnly) 'completed early stage skipped build/case revalidation'
    Assert $records[-1].PreserveBuild 'build-only revalidation did not protect a build referenced by saved results'
    $state=Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json;$state.PlayerPlanVersion=99
    [IO.File]::WriteAllText($statePath,($state | ConvertTo-Json -Depth 10));$before=(Get-FileHash -LiteralPath $statePath).Hash
    $fifth=Start-Master 'unknown-plan' $sourceA;$drivers.Add($fifth);$fifth.WaitForExit(15000) | Out-Null
    $log=[IO.File]::ReadAllText((Join-Path $WorkFolder 'unknown-plan.out'))
    Assert ($fifth.HasExited -and $fifth.ExitCode -ne 0 -and $log.Contains('unsupported player plan')) 'unknown player-plan version was accepted'
    Assert ((Get-FileHash -LiteralPath $statePath).Hash -ceq $before) 'unknown plan rejection modified saved progress'
    $state.PlayerPlanVersion=1;$state.PlayerCounts=@(1)
    [IO.File]::WriteAllText($statePath,($state | ConvertTo-Json -Depth 10))
    $sixth=Start-Master 'single-count-resume' $sourceA;$drivers.Add($sixth);$sixth.WaitForExit(15000) | Out-Null
    $log=[IO.File]::ReadAllText((Join-Path $WorkFolder 'single-count-resume.out'))
    Assert ($sixth.HasExited -and $log.Contains('SELECTED PLAN: 248 cases; player counts 1.')) 'resume progress banner ignored saved player counts'
    $summary=[IO.File]::ReadAllText((Join-Path $run 'ALL-RESULTS-SUMMARY.md'))
    Assert ($summary.Contains('144 real isolated server cases') -and $summary.Contains('= 248 measurements') -and -not $summary.Contains('288-case')) 'custom-count master summary retained default counts'
} finally {
    foreach($driver in $drivers){if(-not $driver.HasExited){Stop-Process -Id $driver.Id -Force}}
    $env:TCB_RECOVERY_TRACE=$originalTrace
}
if($MatrixCsv){
    $autoAst=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'Run-AutoHeap.ps1'),[ref]$tokens,[ref]$errors)
    $definition=@($autoAst.FindAll({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Test-SavedRow'},$true))[0]
    . ([scriptblock]::Create($definition.Extent.Text))
    $row=Import-Csv -LiteralPath $MatrixCsv | Where-Object {$_.ValidRun -eq 'True' -and $_.Workload -eq 'Low'} | Select-Object -First 1
    $a=Get-Content -LiteralPath $row.AuditPath -Raw | ConvertFrom-Json
    $Minutes=[int]($a.RequestedSeconds/60);$PlayerCount=[int]$a.PlayerCount;$FourPhase=$false
    $verdict=Test-BenchHeapEvidence (Split-Path -Parent $row.AuditPath) $row.MonitorFolder
    Assert (Test-SavedRow $row $verdict) 'valid saved live row failed resume checks'
    $repeat=$row.Repeat;$row.Repeat='30'
    Assert (-not (Test-SavedRow $row $verdict)) 'changed repetition was accepted on resume';$row.Repeat=$repeat
    $count=$row.PlayerCount;$row.PlayerCount='99'
    Assert (-not (Test-SavedRow $row $verdict)) 'changed player count was accepted on resume';$row.PlayerCount=$count
}
Write-Host ('PASS: '+$assertions+' source/concurrency/resume assertions (stage stubs perform no measurements).')
