# Optional real crash + checkpoint retry test; deliberately invalidates the first
# attempt, then retries the unchanged two-minute case. Never a default case.
[CmdletBinding()]
param([Parameter(Mandatory=$true)][string]$SyntheticFolder,[string]$WorkFolder='',[switch]$GuardsOnly,[string]$BenchmarkVersion='',[string]$BenchmarkServerJar='')
Set-StrictMode -Version 2
$ErrorActionPreference='Stop'
if(-not $WorkFolder){$WorkFolder=Join-Path $PSScriptRoot ('Results\failure-check_'+[Guid]::NewGuid().ToString('N'))}
$WorkFolder=[IO.Path]::GetFullPath($WorkFolder)
if(Test-Path -LiteralPath $WorkFolder){throw 'Failure test folder already exists.'}
[void][IO.Directory]::CreateDirectory($WorkFolder)
$tokens=$null;$parse=$null
$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'Run-AutoHeap.ps1'),[ref]$tokens,[ref]$parse)
foreach($name in @('Assert-NoLinkedAncestor','New-ServerFolder')){
    $definitions=@($ast.FindAll({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$true))
    if($definitions.Count -ne 1){throw ('Ambiguous safety function: '+$name)}
    . ([scriptblock]::Create($definitions[0].Extent.Text))
}
$mock=Join-Path $WorkFolder 'path-guards';[void][IO.Directory]::CreateDirectory($mock)
$protected=Join-Path $mock 'protected';[void][IO.Directory]::CreateDirectory($protected)
$sentinel=Join-Path $protected 'keep.txt';[IO.File]::WriteAllText($sentinel,'This mock normal world must survive.')
$before=(Get-FileHash -LiteralPath $sentinel).Hash
$linkType=if([IO.Path]::DirectorySeparatorChar -eq '\'){'Junction'}else{'SymbolicLink'}
$alias=Join-Path $mock 'alias'
New-Item -ItemType $linkType -Path $alias -Target $protected -ErrorAction Stop | Out-Null
$rejected=$false;try{Assert-NoLinkedAncestor (Join-Path $alias 'server-work')}catch{$rejected=$true}
if(-not $rejected){throw 'Linked path ancestor was accepted.'}
$serverWork=Join-Path $mock 'unmarked';[void][IO.Directory]::CreateDirectory($serverWork)
[IO.File]::WriteAllText((Join-Path $serverWork 'keep.txt'),'Unmarked directory must survive.')
$rejected=$false;try{New-ServerFolder 'Normal'}catch{$rejected=$true}
if(-not $rejected -or -not (Test-Path -LiteralPath (Join-Path $serverWork 'keep.txt'))){throw 'Unmarked world cleanup guard failed.'}
$serverWork=Join-Path $mock 'marked';[void][IO.Directory]::CreateDirectory($serverWork)
[IO.File]::WriteAllText((Join-Path $serverWork '.ultrabench-private-server'),'mock private marker')
New-Item -ItemType $linkType -Path (Join-Path $serverWork 'escape') -Target $protected -ErrorAction Stop | Out-Null
$rejected=$false;try{New-ServerFolder 'Normal'}catch{$rejected=$true}
if(-not $rejected -or (Get-FileHash -LiteralPath $sentinel).Hash -cne $before){throw 'Linked child world cleanup guard failed.'}
$serverWork=Join-Path $mock 'changed-jar'
$script:sourceJar=Join-Path $mock 'source.jar';[IO.File]::WriteAllText($script:sourceJar,'original')
$script:jarHash=(Get-FileHash -LiteralPath $script:sourceJar).Hash
[IO.File]::WriteAllText($script:sourceJar,'changed')
$rejected=$false;try{New-ServerFolder 'Normal'}catch{$rejected=$_.Exception.Message.Contains('server JAR changed')}
if(-not $rejected){throw 'Changed/corrupted copied server JAR was accepted.'}
# Confirm JAR reuse, a new world, and safe replacement of a damaged private copy.
$serverWork=Join-Path $mock 'reuse'
$script:eula=Join-Path $mock 'fixture.txt'
[IO.File]::WriteAllText($script:eula,'offline fixture')
[IO.File]::WriteAllText($script:sourceJar,'original')
$PlayerCount=1
New-ServerFolder 'Normal'
$copy=Join-Path $serverWork 'server.jar'
[IO.File]::SetLastWriteTimeUtc($copy,[DateTime]::UtcNow.AddDays(-1))
$stamp=[IO.File]::GetLastWriteTimeUtc($copy)
$world=Join-Path $serverWork 'world'
[void][IO.Directory]::CreateDirectory($world)
[IO.File]::WriteAllText((Join-Path $world 'old.txt'),'disposable fixture')
New-ServerFolder 'Maximum'
if((Test-Path -LiteralPath $world) -or [IO.File]::GetLastWriteTimeUtc($copy) -ne $stamp){
    throw 'Previous world survived or unchanged private JAR was recopied.'
}
[IO.File]::WriteAllText($copy,'corrupt')
New-ServerFolder 'Minimum'
if((Get-FileHash -LiteralPath $copy).Hash -ine $script:jarHash){throw 'Damaged private JAR reused.'}
[IO.File]::WriteAllText($script:sourceJar,'different')
$rejected=$false
try {New-ServerFolder 'Normal'} catch {$rejected=$_.Exception.Message.Contains('server JAR changed')}
if(-not $rejected){throw 'A reused private JAR masked a changed source.'}
[IO.File]::WriteAllText((Join-Path $WorkFolder 'path-guard-validation.json'),(@{Passed=$true;LinkedAncestorRejected=$true;LinkedChildRejected=$true;UnmarkedWorldPreserved=$true;ChangedJarRejected=$true;ProtectedSentinelUnchanged=$true} | ConvertTo-Json))
# Test the source-build cleanup separately: it must not erase an original
# repository through a linked staging directory or accept overlapping paths.
$sourceTokens=$null;$sourceParse=$null
$sourceAst=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'Run-SyntheticBench.ps1'),[ref]$sourceTokens,[ref]$sourceParse)
$guardDefs=@($sourceAst.FindAll({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Assert-SyntheticDestinationSafe'},$true))
if($guardDefs.Count -ne 1){throw 'Missing or ambiguous synthetic build path guard.'}
. ([scriptblock]::Create($guardDefs[0].Extent.Text))
$safeDestination=Join-Path $mock 'safe-synthetic-build'
Assert-SyntheticDestinationSafe $safeDestination $protected
$rejected=$false;try{Assert-SyntheticDestinationSafe (Join-Path $protected 'source_copy') $protected}catch{$rejected=$true}
if(-not $rejected){throw 'Synthetic build destination within original source was accepted.'}
$rejected=$false;try{Assert-SyntheticDestinationSafe (Join-Path $alias 'source_copy') $protected}catch{$rejected=$true}
if(-not $rejected){throw 'Linked synthetic build ancestor was accepted.'}
$linkChildFolder=Join-Path $mock 'synthetic-with-link'
[void][IO.Directory]::CreateDirectory($linkChildFolder)
New-Item -ItemType $linkType -Path (Join-Path $linkChildFolder 'linked-child') -Target $protected -ErrorAction Stop | Out-Null
$rejected=$false;try{Assert-SyntheticDestinationSafe $linkChildFolder $protected -CheckChildren}catch{$rejected=$true}
if(-not $rejected -or (Get-FileHash -LiteralPath $sentinel).Hash -cne $before){throw 'Linked synthetic child cleanup guard failed.'}
if($GuardsOnly){Write-Host 'PASS: linked/unmarked world, source-copy, JAR reuse and changed JAR guards.';exit 0}
$caseFolder=Join-Path $WorkFolder 'case-run'
$runner=Join-Path $PSScriptRoot 'Run-AutoHeap.ps1'
$stdout=Join-Path $WorkFolder 'runner.log';$stderr=Join-Path $WorkFolder 'runner-errors.log'
$arguments=@('-NoProfile','-ExecutionPolicy','Bypass','-File',('"'+$runner+'"'),'-SyntheticFolder',('"'+[IO.Path]::GetFullPath($SyntheticFolder)+'"'),'-OutputFolder',('"'+$caseFolder+'"'),'-OnlyCase','Normal_4GB_Low_rep1_P1')
if($BenchmarkVersion){$arguments+=@('-BenchmarkVersion',$BenchmarkVersion,'-BenchmarkServerJar',('"'+[IO.Path]::GetFullPath($BenchmarkServerJar)+'"'))}
$driver=$null;$victim=$null;$victimBirth=0L
try {
    $driver=Start-Process -FilePath 'powershell.exe' -ArgumentList $arguments -WindowStyle Hidden -PassThru -RedirectStandardOutput $stdout -RedirectStandardError $stderr
    $wait=[Diagnostics.Stopwatch]::StartNew();$go=$null
    # The owning runner allows ten minutes for Minecraft/player setup.
    while($wait.Elapsed.TotalSeconds -lt 660){
        if($driver.HasExited){throw 'Crash-test runner exited before measurement. Check port/build prerequisites.'}
        if(Test-Path -LiteralPath $caseFolder){$go=Get-ChildItem -LiteralPath $caseFolder -Recurse -File -Filter go.flag | Select-Object -First 1;if($null -ne $go){break}}
        Start-Sleep -Milliseconds 100
    }
    if($null -eq $go){throw 'Disposable crash-test server did not reach measurement.'}
    Start-Sleep -Seconds 3
    $identity=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $go.DirectoryName 'jvm-identity.json') -Raw | ConvertFrom-Json
    $ready=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $go.DirectoryName 'ready.json') -Raw | ConvertFrom-Json
    $victim=Get-Process -Id ([int]$identity.Pid) -ErrorAction Stop
    $victimBirth=$victim.StartTime.ToUniversalTime().Ticks
    $process=Get-CimInstance Win32_Process -Filter ('ProcessId='+$victim.Id) -ErrorAction Stop
    $privateJar=Join-Path $caseFolder 'server-work\server.jar'
    if($identity.Pid -ne $ready.JavaPid -or $victimBirth -ne $ready.JavaStartUtcTicks -or
        [string]$process.CommandLine -notmatch ('(?i)(?:^|[\s"])'+[regex]::Escape($privateJar)+'(?=$|[\s"])')){throw 'Crash victim was not independently verified as this private test JVM.'}
    Stop-Process -Id $victim.Id -Force -ErrorAction Stop
    $driver.WaitForExit(60000) | Out-Null
    if(-not $driver.HasExited -or $driver.ExitCode -eq 0){throw 'Server crash did not produce an unsuccessful unattended exit.'}
    $row=Import-Csv -LiteralPath (Join-Path $caseFolder 'autoheap-matrix.csv') | Select-Object -First 1
    $failed=Get-Content -Encoding UTF8 -LiteralPath $row.AuditPath -Raw | ConvertFrom-Json
    if($row.ValidRun -ne 'False' -or $failed.ActualSeconds -le 0 -or $failed.ActualSeconds -ge 120){throw 'Crash was not recorded as an invalid partial measured interval.'}
    Copy-Item -LiteralPath (Join-Path $caseFolder 'autoheap-matrix.csv') -Destination (Join-Path $WorkFolder 'crashed-attempt.csv')
    & $runner -SyntheticFolder $SyntheticFolder -OutputFolder $caseFolder -OnlyCase Normal_4GB_Low_rep1_P1 -BenchmarkVersion $BenchmarkVersion -BenchmarkServerJar $BenchmarkServerJar
    if($LASTEXITCODE -ne 0){throw 'Checkpoint retry did not complete successfully.'}
    $rows=@(Import-Csv -LiteralPath (Join-Path $caseFolder 'autoheap-matrix.csv'))
    if($rows.Count -ne 1 -or $rows[0].ValidRun -ne 'True'){throw 'Retry produced duplicate or invalid matrix rows.'}
    [IO.File]::WriteAllText((Join-Path $WorkFolder 'failure-recovery-validation.json'),(@{Passed=$true;CrashRejected=$true;PartialSeconds=$failed.ActualSeconds;FullTwoMinuteRetryPassed=$true;MatrixRows=1} | ConvertTo-Json))
    Write-Host 'PASS: crash invalidated, partial time preserved, full two-minute checkpoint retry passed without duplicate rows.' -ForegroundColor Green
} finally {
    if($null -ne $driver -and -not $driver.HasExited){
        # Stop the exact driver tree created above, never a process-name match.
        $live=Get-Process -Id $driver.Id -ErrorAction SilentlyContinue
        if($null -ne $live -and $live.StartTime.ToUniversalTime().Ticks -eq $driver.StartTime.ToUniversalTime().Ticks){
            & taskkill.exe /PID $driver.Id /T /F | Out-Null
        }
    }
}
