# One entry point for every distinct UltraBench scenario. Windows PowerShell 5.1.
# Unattended executes 92 synthetic, 7 startup, 288 real isolated Minecraft heap cases,
# plus four-phase, local IRC and three chat spike/recovery measurements.
[CmdletBinding()]
param([switch]$New, [switch]$Unattended, [switch]$PreflightOnly, [string]$Source = '',
      [ValidateCount(1,8)][ValidateRange(1,8)][int[]]$PlayerCounts=@(1,2), [string]$BenchmarkVersion='', [string]$BenchmarkServerJar='',
      [string]$BenchmarkJavaExe='', [string]$BenchmarkServerDirectory='', [switch]$NewIfSourceChanged,
      [ValidateSet('BuildOnly','Targeted','AllAffected','Retention','Scheduling','RegisteredCommand')][string]$LogTrial='',
      [string]$LogResultsFolder='')
Set-StrictMode -Version 2
$ErrorActionPreference='Stop'
$root=Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $root 'BenchValidation.ps1')
. (Join-Path $root 'Setup-Players.ps1')
if([bool]$BenchmarkVersion -ne [bool]$BenchmarkServerJar){throw 'Supply both -BenchmarkVersion and -BenchmarkServerJar, or neither.'}
if(@($PlayerCounts | Select-Object -Unique).Count -ne $PlayerCounts.Count){throw 'PlayerCounts must be unique.'}
if($PreflightOnly -and -not $Unattended){throw '-PreflightOnly requires -Unattended.'}
if($NewIfSourceChanged -and (-not $Unattended -or -not $Source)){throw '-NewIfSourceChanged requires an explicit unattended source.'}
if($LogTrial -and $PreflightOnly){throw 'Use --full with -LogTrial to select only the requested log experiment.'}
if($LogResultsFolder -and -not $LogTrial){throw '-LogResultsFolder requires -LogTrial.'}
if($BenchmarkServerJar){$BenchmarkServerJar=[IO.Path]::GetFullPath($BenchmarkServerJar)}
if($BenchmarkJavaExe){$BenchmarkJavaExe=[IO.Path]::GetFullPath($BenchmarkJavaExe)}
if($BenchmarkServerDirectory){$BenchmarkServerDirectory=[IO.Path]::GetFullPath($BenchmarkServerDirectory)}
$resultsRoot=Join-Path $root 'Results'
[void][IO.Directory]::CreateDirectory($resultsRoot)
$lastPointer=Join-Path $resultsRoot 'LAST-EVERYTHING.txt'
$masterLock=Enter-BenchRunLock (Join-Path $resultsRoot 'everything-running.lock') 'Another all-in-one benchmark is already running from this toolkit. No progress state was changed.'
try {$machineLock=Enter-BenchMachineLock} catch {$masterLock.Dispose();throw}
# Make unattended runs inspectable even if Windows closes the .cmd window.
$script:transcriptStarted=$false
$script:powerRequestSet=$false
$script:resolvedBenchmarkInputs=$null
if ($Unattended) {
    try {
        Start-Transcript -Path (Join-Path $resultsRoot 'UNATTENDED-LATEST.log') -Append -ErrorAction Stop | Out-Null
        $script:transcriptStarted=$true
    } catch { Write-Warning ('Could not start unattended console log: '+$_.Exception.Message) }
    # Temporarily prevent automatic system sleep without modifying the user's
    # permanent power-plan settings. Do not force the display to stay on.
    try {
        Add-Type -Namespace TCB -Name StayAwake -MemberDefinition '[System.Runtime.InteropServices.DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint flags);' -ErrorAction Stop
        $flag=[uint32]::Parse('80000001',[Globalization.NumberStyles]::HexNumber)
        $script:powerRequestSet=([TCB.StayAwake]::SetThreadExecutionState($flag) -ne 0)
        if (-not $script:powerRequestSet) { Write-Warning 'Windows declined the no-sleep request; check your power plan.' }
    } catch { Write-Warning ('Could not prevent automatic system sleep: '+$_.Exception.Message) }
}

$state=$null
$folder=''
$stateFile=''
function Resolve-UnattendedSource([string]$Specified) {
    # No Read-Host: use an explicit path, an environment override, or common
    # download/extracted repository locations. Never download or run unknown code.
    $candidates = New-Object 'System.Collections.Generic.List[string]'
    if (-not [string]::IsNullOrWhiteSpace($Specified)) {return (Resolve-BenchSourceRoot $Specified)}
    if (-not [string]::IsNullOrWhiteSpace($env:TCB_SOURCE)) {return (Resolve-BenchSourceRoot $env:TCB_SOURCE)}
    $downloads = Join-Path $env:USERPROFILE 'Downloads'
    foreach ($candidate in @(
        (Join-Path $downloads 'TwitchCraft-main\TwitchCraft-main'),
        (Join-Path $downloads 'TwitchCraft-main'),
        (Join-Path $downloads 'TwitchCraft'),
        (Join-Path $root '..\TwitchCraft-main\TwitchCraft-main'),
        (Join-Path $root '..\..\TwitchCraft-main\TwitchCraft-main'),
        (Join-Path $root '..\TwitchCraft-main'),
        (Join-Path $root '..\..\TwitchCraft-main'),
        (Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'GitHub\TwitchCraft'),
        (Join-Path $env:USERPROFILE 'source\repos\TwitchCraft')
    )) { $candidates.Add($candidate) }
    foreach ($candidate in $candidates) {
        if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
        $candidate=$candidate.Trim([char[]]@('"',' '))
        if (Test-Path -LiteralPath (Join-Path $candidate 'TwitchCraft.csproj') -PathType Leaf) {
            $candidate=Split-Path -Parent $candidate
        }
        if (Test-Path -LiteralPath (Join-Path $candidate 'TwitchCraft_SOURCE\TwitchCraft.csproj') -PathType Leaf) {
            Write-Host ('Found TwitchCraft source: '+[IO.Path]::GetFullPath($candidate)) -ForegroundColor Cyan
            return [IO.Path]::GetFullPath($candidate)
        }
    }
    foreach($zipRoot in @($env:TCB_LAUNCHER_DIRECTORY,$downloads) | Where-Object {$_} | Select-Object -Unique){
        $zip=Join-Path $zipRoot 'TwitchCraft-main.zip'
        if([IO.File]::Exists($zip)){return (Import-BenchSourceZip $zip)}
    }
    throw 'TwitchCraft source was not found. Pick a benchmark from the EXE menu, then type Z and select TwitchCraft-main.zip from your repository''s Code > Download ZIP. An extracted source folder containing TwitchCraft.csproj also works. No tests started.'
}
function Resolve-BenchSourceRoot([string]$Path) {
    $candidate=[IO.Path]::GetFullPath($Path.Trim([char[]]@('"',' ')))
    if([IO.Path]::GetExtension($candidate) -ieq '.zip' -and [IO.File]::Exists($candidate)) {return Import-BenchSourceZip $candidate}
    if(Test-Path -LiteralPath (Join-Path $candidate 'TwitchCraft.csproj') -PathType Leaf){$candidate=Split-Path -Parent $candidate}
    if(-not (Test-Path -LiteralPath (Join-Path $candidate 'TwitchCraft_SOURCE\TwitchCraft.csproj') -PathType Leaf)){
        throw ('Explicit TwitchCraft source folder is invalid: '+$Path+'. No fallback source was selected.')
    }
    return $candidate
}
function Import-BenchSourceZip([string]$Path) {
    Add-Type -AssemblyName System.IO.Compression
    $sourceCache=Join-Path $root 'source-cache'
    $stream=[IO.File]::OpenRead($Path)
    $zip=$null;$temporary=$null
    try {
        $sha=[Security.Cryptography.SHA256]::Create()
        try {$digest=([BitConverter]::ToString($sha.ComputeHash($stream))).Replace('-','')} finally {$sha.Dispose()}
        $cache=Join-Path $sourceCache $digest
        $project='TwitchCraft_SOURCE\TwitchCraft.csproj'
        if([IO.File]::Exists((Join-Path $cache $project)) -and [IO.File]::Exists((Join-Path $cache '.archive-sha256')) -and
            [IO.File]::ReadAllText((Join-Path $cache '.archive-sha256')) -ceq $digest){return $cache}
        if(Test-Path -LiteralPath $cache){throw 'The imported ZIP cache is incomplete. Use a different launcher cache to import it again.'}
        $stream.Position=0
        $zip=[IO.Compression.ZipArchive]::new($stream,[IO.Compression.ZipArchiveMode]::Read,$true)
        $entries=[Collections.Generic.Dictionary[string,IO.Compression.ZipArchiveEntry]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach($entry in $zip.Entries){
            $name=$entry.FullName.Replace('\','/') -creplace '^(\./)+',''
            if(-not $name -or $name.EndsWith('/')){continue}
            if($name -match '(^/|(^|/)\.\.?(/|$)|[<>:"|?*\x00-\x1F]|[ .](?:/|$)|//|(?:^|/)(?:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:[./]|$))' -or $entries.ContainsKey($name)){
                throw 'The ZIP contains an unsafe or duplicate file path.'
            }
            $entries.Add($name,$entry)
        }
        $projects=@(foreach($name in $entries.Keys){
            if($name -notmatch '(^|/)TwitchCraft\.csproj$'){continue}
            $prefix=$name.Substring(0,$name.Length-'TwitchCraft.csproj'.Length)
            if($entries.ContainsKey($prefix+'App.xaml.cs') -and $entries.ContainsKey($prefix+'TwitchCraft.xaml.cs')){$prefix}
        })
        if($projects.Count -ne 1){throw 'Select a TwitchCraft source ZIP containing one TwitchCraft.csproj with App.xaml.cs and TwitchCraft.xaml.cs.'}
        $projectPrefix=$projects[0]
        $repoPrefix=$projectPrefix -replace '(^|/)TwitchCraft_SOURCE/$','$1'
        $temporary=Join-Path $sourceCache ('.import-'+[guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory($temporary)
        foreach($item in $entries.GetEnumerator()){
            if($item.Key -ieq ($repoPrefix+'LICENSE') -or $item.Key -ieq ($repoPrefix+'THIRD-PARTY-NOTICES.txt')){
                $relative=$item.Value.Name
            } elseif($item.Key.StartsWith($projectPrefix,[StringComparison]::OrdinalIgnoreCase)){
                $relative=$item.Key.Substring($projectPrefix.Length)
                if($relative -match '(^|/)(bin|obj|\.vs|\.git)(/|$)'){continue}
                $relative='TwitchCraft_SOURCE/'+$relative
            } else {continue}
            $target=[IO.Path]::GetFullPath((Join-Path $temporary $relative))
            if(-not $target.StartsWith($temporary+'\',[StringComparison]::OrdinalIgnoreCase)){throw 'ZIP file path leaves the import folder.'}
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
            $inputEntry=$item.Value.Open()
            try {
                $outputEntry=[IO.File]::Open($target,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
                try {$inputEntry.CopyTo($outputEntry)} finally {$outputEntry.Dispose()}
            } finally {$inputEntry.Dispose()}
        }
        [IO.File]::WriteAllText((Join-Path $temporary '.archive-sha256'),$digest)
        [IO.Directory]::Move($temporary,$cache)
        Write-Host ('Imported TwitchCraft source ZIP: '+$Path) -ForegroundColor Cyan
        return $cache
    } finally {
        if($null -ne $zip){$zip.Dispose()}
        $stream.Dispose()
        if($temporary -and [IO.Directory]::Exists($temporary) -and [IO.Path]::GetDirectoryName($temporary) -eq $sourceCache){
            try {[IO.Directory]::Delete($temporary,$true)} catch {Write-Warning ('Could not clean the incomplete ZIP import at '+$temporary)}
        }
    }
}
function Assert-UnattendedMinecraftPreflight {
    # Run BEFORE the multi-hour synthetic stage. The autoheap runner repeats
    # deeper checks after compiling and before starting each Java process.
    $selection=Get-BenchConfigField $state 'ResolvedMinecraft'
    if($selection){
        $inputs=Resolve-BenchServerInputs $selection.Version $selection.Jar $selection.Java $selection.Directory -VerifyRuntime
    } else {
        $inputs=Resolve-BenchServerInputs $BenchmarkVersion $BenchmarkServerJar $BenchmarkJavaExe $BenchmarkServerDirectory -VerifyRuntime
    }
    $java=$inputs.Java
    $dir=$inputs.Directory
    $sourceAncestor=[IO.Path]::GetFullPath($dir)
    while(-not [string]::IsNullOrWhiteSpace($sourceAncestor)) {
        if((Test-Path -LiteralPath $sourceAncestor) -and (((Get-Item -LiteralPath $sourceAncestor -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
            throw 'Unattended preflight: linked original server path makes world isolation ambiguous. Use a physical server path.'
        }
        $parent=Split-Path -Parent $sourceAncestor
        if ([string]::IsNullOrWhiteSpace($parent) -or $parent -eq $sourceAncestor) { break }
        $sourceAncestor=$parent
    }
    # The full package check has already hashed the player runtime.
    [void](Get-BenchPlayerProtocol $inputs.Version)
    $jar=$inputs.Jar
    if(-not (Test-Path -LiteralPath $java -PathType Leaf)){throw 'Unattended Minecraft preflight: Java executable is missing.'}
    if (-not (Test-Path -LiteralPath $jar -PathType Leaf)) {
        throw 'Unattended Minecraft preflight: the configured server JAR cannot be found.'
    }
    $jarBytes=(Get-Item -LiteralPath $jar).Length
    $availableBytes=Assert-BenchSpace $folder $jarBytes
    Write-Host ('Results volume free space: {0:N1} GiB.' -f ($availableBytes/1GB))
    # Advisory only. World growth, tool output and a dynamically sized pagefile
    # vary. The early maximum case tests whether this machine actually keeps up.
    if($availableBytes -lt (2GB + 12*$jarBytes)){
        Write-Warning 'Limited results-volume headroom for four stage worlds, the instrumented build and all case evidence.'
    }
    try {
        $memory=Get-CimInstance -ClassName Win32_PerfFormattedData_PerfOS_Memory -ErrorAction Stop
        $commitHeadroom=$memory.CommitLimit-$memory.CommittedBytes
        Write-Host ('Available physical RAM: {0:N1} GiB. Commit headroom: {1:N1} GiB.' -f ($memory.AvailableMBytes/1024),($commitHeadroom/1GB))
        if($memory.AvailableMBytes -lt 4096 -or $commitHeadroom -lt 4GB){Write-Warning 'Limited memory headroom for Java, TwitchCraft and the player clients.'}
    } catch {Write-Warning 'Windows memory headroom counters are unavailable. The early maximum case still runs.'}
    # Check original world/JAR separation NOW, not after hours of synthetic
    # tests. These disposable folders will be recursively replaced per case.
    $sourceRoot=[IO.Path]::GetFullPath($dir).TrimEnd([char[]]@('\','/'))
    $sourceJarFull=[IO.Path]::GetFullPath($jar)
    foreach($stageName in @('autoheap','auto-fourphase')) {
        $benchRoot=[IO.Path]::GetFullPath((Join-Path $folder ($stageName+'\server-work'))).TrimEnd([char[]]@('\','/'))
        if ($sourceRoot.Equals($benchRoot,[StringComparison]::OrdinalIgnoreCase) -or
            $sourceRoot.StartsWith($benchRoot+'\',[StringComparison]::OrdinalIgnoreCase) -or
            $benchRoot.StartsWith($sourceRoot+'\',[StringComparison]::OrdinalIgnoreCase) -or
            $sourceJarFull.StartsWith($benchRoot+'\',[StringComparison]::OrdinalIgnoreCase)) {
            throw 'Unattended Minecraft preflight: disposable world overlaps the original Minecraft directory/JAR. No test started.'
        }
    }
    $eula=Join-Path $dir 'eula.txt'
    if (-not (Test-BenchAcceptedEula $dir)) {
        throw (Get-BenchServerSetupHelp "An accepted Minecraft EULA is required at $eula.")
    }
    foreach ($port in @(25597,25598)) {
        $probe=$null
        $client=$null
        try {
            $probe=[Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,$port)
            try {$probe.Start()} catch {
                throw ('Unattended Minecraft preflight: cannot listen on benchmark port '+$port+'. '+$_.Exception.Message)
            }
            $client=[Net.Sockets.TcpClient]::new()
            try {
                $connection=$client.ConnectAsync([Net.IPAddress]::Loopback,$port)
                if(-not $connection.Wait(2000)){throw 'Local connect timed out.'}
            } catch {
                throw ('Unattended Minecraft preflight: localhost connection failed on port '+$port+'. '+$_.Exception.Message)
            }
        } finally {
            if ($null -ne $client) {$client.Dispose()}
            if ($null -ne $probe) {$probe.Stop()}
        }
    }
    # Catch a mismatched/missing JVM agent now rather than after several hours
    # of synthetic runs. The real Java process is still verified per case.
    Assert-BenchAgentPackage $root
    $script:resolvedBenchmarkInputs=$inputs
    Write-Host 'PASS: Minecraft/Java/JAR/EULA/ports and JVM-agent source preflight (no world or credentials changed).' -ForegroundColor Green
}
function Save-State {
    $state.UpdatedUtc=[DateTime]::UtcNow.ToString('o')
    $json=ConvertTo-Json -InputObject $state -Depth 10
    $tmp=$stateFile+'.tmp'
    [IO.File]::WriteAllText($tmp,$json,(New-Object Text.UTF8Encoding($false)))
    Publish-BenchCheckpoint $tmp $stateFile
}
function Write-MasterSummary {
    $synCsv=Join-Path $folder 'synthetic\synthetic-matrix.csv'
    $guidedCsv=Join-Path $folder 'guided72\guided-matrix.csv'
    $autoHeapCsv=Join-Path $folder 'autoheap\autoheap-matrix.csv'
    $autoPhaseCsv=Join-Path $folder 'auto-fourphase\auto-fourphase-matrix.csv'
    $localPathCsv=Join-Path $folder 'auto-local-path\local-irc-path.csv'
    $spikeCsv=Join-Path $folder 'auto-chat-spike\chat-spike-matrix.csv'
    $spikeDone=0
    if(Test-Path -LiteralPath $spikeCsv -PathType Leaf){$spikeDone=@(Import-Csv -LiteralPath $spikeCsv | Where-Object {$_.ValidRun -eq 'True'}).Count}
    $localPathDone=0
    if (Test-Path -LiteralPath $localPathCsv -PathType Leaf) {
        $localPathDone=@(Import-Csv -LiteralPath $localPathCsv | Where-Object {$_.ValidRun -eq 'True'}).Count
    }
    $autoPhaseDone=0
    if (Test-Path -LiteralPath $autoPhaseCsv -PathType Leaf) {
        $autoPhaseDone=@(Import-Csv -LiteralPath $autoPhaseCsv | Where-Object {$_.ValidRun -eq 'True'}).Count
    }
    $autoHeapDone=0
    if (Test-Path -LiteralPath $autoHeapCsv -PathType Leaf) {
        $autoHeapDone=@(Import-Csv -LiteralPath $autoHeapCsv | Where-Object {$_.ValidRun -eq 'True'}).Count
    }
    $synDone=0; $guidedDone=0
    if (Test-Path -LiteralPath $synCsv -PathType Leaf) {
        $synDone=@(Import-Csv -LiteralPath $synCsv | Where-Object { $_.ValidRun -eq 'True' }).Count
    }
    if (Test-Path -LiteralPath $guidedCsv -PathType Leaf) {
        $guidedDone=@(Import-Csv -LiteralPath $guidedCsv | Where-Object { $_.ValidRun -eq 'True' }).Count
    }
    $lines=@(
      '# TwitchCraft UltraBench - All Unique Benchmarks',
      '',
      ('Created UTC: '+$state.CreatedUtc),
      ('Updated UTC: '+$state.UpdatedUtc),
      ('Run status: '+$state.RunStatus),
      ('Final verified cases: '+$state.VerifiedCases),
      '',
      '| Stage | Status | Unique coverage |',
      '| --- | --- | --- |',
      ('| Early Minecraft performance cases | '+$state.Stages.Preflight+' | Normal / 4 GiB / Low, Maximum / 16 GiB / Heavy, and local IRC chat spike; reused in the measured matrices |'),
      ('| Synthetic | '+$state.Stages.Synthetic+' | 72 extended + 16 diagnostic-only + 4 long soaks = 92 distinct cases |'),
      ('| Startup | '+$state.Stages.Startup+' | 7 measured launches plus one warm-up |'),
      ('| Automated real Minecraft Java heap tests | '+$state.Stages.HeapAuto+' | '+(144*$PlayerCounts.Count)+' real isolated server cases, all four TwitchCraft profiles, generated local commands + synthetic Twitch UI |'),
      ('| Automated local IRC path performance | '+$state.Stages.LocalPathAuto+' | One 2-minute local IRC test per player count; real Minecraft, no Twitch network |'),
      ('| Automated chat spike and recovery | '+$state.Stages.ChatSpikeAuto+' | Three 2-minute changing-rate repetitions per player count |'),
      ('| Automated 20-minute four-phase real Minecraft test | '+$state.Stages.AutoFourPhase+' | 4 min idle / 7 min normal / 6 min peak / 3 min recovery; Normal profile, 4 GB max heap |'),
      ('| Four-phase live monitor | '+$state.Stages.FourPhase+' | 20-minute changing-workload session |'),
      ('| Guided Minecraft/Twitch matrix | '+$state.Stages.Guided+' | 96 distinct manually verified cells |'),
      '',
      ('Synthetic rows marked valid: {0}/92' -f $synDone),
      ('Automated Java heap rows marked valid: {0}/{1}' -f $autoHeapDone,(144*$PlayerCounts.Count)),
      ('Automated Java heap CSV: '+$autoHeapCsv),
      ('Automated four-phase validated rows: {0}/{1}' -f $autoPhaseDone,$PlayerCounts.Count),
      ('Automated local IRC path validated rows: {0}/{1}' -f $localPathDone,$PlayerCounts.Count),
      ('Automated local IRC path CSV: '+$localPathCsv),
      ('Automated chat spike validated rows: {0}/{1}' -f $spikeDone,(3*$PlayerCounts.Count)),
      ('Automated chat spike CSV: '+$spikeCsv),
      ('Automated four-phase CSV: '+$autoPhaseCsv),
      ('Guided rows marked valid: {0}/96' -f $guidedDone),
      ('Synthetic CSV: '+$synCsv),
      ('Synthetic aggregate: '+(Join-Path $folder 'synthetic\matrix-analysis.txt')),
      ('Guided CSV: '+$guidedCsv),
      'Compare this run against another: double-click START-COMPARE-MATRICES.cmd and select two matrix CSVs of the same type.',
      ('Startup report: '+$state.StartupResult),
      ('Four-phase report: '+$state.FourPhaseResult),
      '',
      'Completed synthetic cases are not repeated on resume. Invalid cases are retried.',
      'Four-phase monitoring has different traffic phases from the fixed-load matrix.',
      'The guided matrix is NOT an automatic traffic generator. The user must create a real workload.',
      ('Unattended mode: 92 synthetic + 7 startup + {0} isolated Minecraft + {1} four-phase + {1} local IRC + {2} chat spike/recovery = {3} measurements, if all valid. All {4} automated Minecraft cases include connected simulated players.' -f (144*$PlayerCounts.Count),$PlayerCounts.Count,(3*$PlayerCounts.Count),(99+149*$PlayerCounts.Count),(149*$PlayerCounts.Count)),
      ('The isolated '+(144*$PlayerCounts.Count)+'-case server matrix does NOT measure live Twitch IRC, human client rendering, or replace the manual 96-cell matrix.'),
      'The original LIVE Twitch four-phase gameplay test and manually validated guided Twitch matrix remain NOT TESTED; automated phase is a distinct synthetic-Twitch substitute.',
      'Server view/simulation distances: Minimum 2/2; Normal and LowResource 12/10; Maximum 32/32.',
      ('Selected player counts: '+($PlayerCounts -join ', ')+'. Selected measured-case total: '+(99+149*$PlayerCounts.Count)+'.'),
      'Minecraft TPS uses acknowledged game-time deltas; tick durations use native JMX observations. Connected creative-flight players are measured; Twitch network latency, combat and mining are not.',
      'Important: this file is a progress index, not a measurement report.',
      'A successful operator declaration is NOT verification of actual Twitch traffic, heap allocations or settings.'
    )
    $summaryPath=Join-Path $folder 'ALL-RESULTS-SUMMARY.md'
    [IO.File]::WriteAllLines($summaryPath+'.tmp', [string[]]$lines)
    Publish-BenchCheckpoint ($summaryPath+'.tmp') $summaryPath
}
function Test-BuildUsedByOtherStages {
    if ($state.StartupResult -or $state.Stages.Preflight -eq 'done') {return $true}
    foreach($stageDirectory in @('autoheap','auto-fourphase','auto-local-path','auto-chat-spike')){
        if(Test-Path -LiteralPath (Join-Path $folder ($stageDirectory+'\java-runtime-fingerprint.json')) -PathType Leaf){return $true}
    }
    return $false
}
# Validate the exact seven independently measured launches. This accepts the
# existing invariant-culture CSV format and rejects duplicate/missing runs or
# nonfinite timings without rereading the file.
function Test-StartupRows($Rows,[int]$Count=7) {
    if (@($Rows).Count -ne $Count) { return $false }
    $seen=@{}
    foreach ($row in @($Rows)) {
        if ($row.Status -cne 'OK') { return $false }
        $run=0
        if (-not [int]::TryParse([string]$row.Run,[ref]$run) -or
            $run -lt 1 -or $run -gt $Count -or $seen.ContainsKey($run)) { return $false }
        $seen[$run]=$true
        foreach ($field in @('StableResponsiveMs','CloseMs')) {
            try {
                if ((Get-BenchFiniteNumber $row.$field $field) -le 0) { return $false }
            } catch { return $false }
        }
    }
    return $seen.Count -eq $Count
}
function Test-SavedStartup {
    try {
        $summaryPath=Join-Path $state.StartupResult 'summary.json'
        $csvPath=Join-Path $state.StartupResult 'startups.csv'
        if((Get-FileHash -LiteralPath $summaryPath).Hash -ine $state.StartupSummarySha256 -or
           (Get-FileHash -LiteralPath $csvPath).Hash -ine $state.StartupCsvSha256){return $false}
        $summary=Get-Content -Encoding UTF8 -LiteralPath $summaryPath -Raw | ConvertFrom-Json
        return ($summary.Type -ceq 'Startup' -and $summary.Completion -ceq 'Completed' -and $summary.SampleCount -eq 7 -and
                (Test-StartupRows @(Import-Csv -LiteralPath $csvPath)))
    } catch {return $false}
}
# Exactly 92 valid rows is not enough: verify every expected scenario exists
# once, including diagnostic-only cases and the different-duration soaks.
function Test-CompleteSyntheticMatrix([string]$MatrixFile) {
    try {
        if (-not (Test-Path -LiteralPath $MatrixFile -PathType Leaf)) { return $false }
        $rows=@(Import-Csv -LiteralPath $MatrixFile)
        if ($rows.Count -ne 92) { return $false }
        $expected=@{}
        foreach ($profile in @('Normal','LowResource','Minimum','Maximum')) {
            foreach ($w in @('Visible','Minimized')) {
                foreach ($load in @('Idle','Stress','Cycle')) {
                    foreach ($rep in @(1,2,3)) {
                        $expected[$profile+'|'+$w+'|'+$load+'|'+$rep+'|120']=$true
                    }
                }
            }
        }
        foreach ($profile in @('Normal','LowResource')) {
            foreach ($load in @('Burst','Roster','Protocol','Tokens','LargeTokens','Dispatcher','Queue','Rendering')) {
                $expected[$profile+'|Visible|'+$load+'|1|60']=$true
            }
            foreach ($rep in @(1,2)) {
                $expected[$profile+'|Minimized|Stress|'+$rep+'|1800']=$true
            }
        }
        if ($expected.Count -ne 92) { return $false }
        foreach ($r in $rows) {
            $key=[string]$r.Profile+'|'+$r.Window+'|'+$r.Workload+'|'+$r.Repeat+'|'+$r.RequestedSeconds
            if ($r.ValidRun -ne 'True' -or -not $expected.ContainsKey($key) -or -not $expected[$key]) {
                return $false
            }
            $expected[$key]=$false
        }
        return @($expected.Values | Where-Object { $_ }).Count -eq 0
    } catch {
        Write-Warning ('Synthetic matrix completeness check failed: '+$_.Exception.Message)
        return $false
    }
}
# A saved 96-row flag is not a completed guided matrix: independently verify
# every expected cell, its raw report, and the process/build identity.
function Test-CompleteGuidedMatrix([string]$GuidedFolder) {
    try {
        $matrixFile=Join-Path $GuidedFolder 'guided-matrix.csv'
        $planFile=Join-Path $GuidedFolder 'guided-plan.json'
        if (-not (Test-Path -LiteralPath $matrixFile -PathType Leaf) -or
            -not (Test-Path -LiteralPath $planFile -PathType Leaf)) { return $false }
        $plan=Get-Content -Encoding UTF8 -LiteralPath $planFile -Raw | ConvertFrom-Json
        if ([int]$plan.SchemaVersion -ne 2 -or [int]$plan.Minutes -ne 2 -or [int]$plan.Repeats -ne 2 -or
            ($plan.HeapGB -join ',') -cne '2,4,8,16') { return $false }
        $rows=@(Import-Csv -LiteralPath $matrixFile)
        if ($rows.Count -ne 96) { return $false }
        $expected=@{}
        foreach($profile in @('Minimum','LowResource','Normal','Maximum')) {
            foreach($gb in @(2,4,8,16)) {
                foreach($load in @('Low','Normal','Heavy')) {
                    foreach($rep in @(1,2)) {
                        $expected[$profile+'_'+$gb+'GB_'+$load+'_rep'+$rep]=$true
                    }
                }
            }
        }
        $stamps=@{}
        $javaHeapByStamp=@{}
        $referenceFingerprint=''
        foreach($entry in $rows) {
            $key=[string]$entry.Key
            $expectedKey=[string]$entry.Profile+'_'+[string]$entry.DeclaredServerHeapGB+'GB_'+[string]$entry.DeclaredWorkload+'_rep'+[string]$entry.Repeat
            if ($key -cne $expectedKey) { return $false }
            $stamp=[string]$entry.ProcessStamp
            if ($entry.ValidRun -ne 'True' -or -not $expected.ContainsKey($key) -or
                -not $expected[$key] -or $stamps.ContainsKey($stamp) -or
                $stamp -notmatch '^[0-9]+_[0-9]+$' -or
                [string]$entry.BinaryFingerprint -notmatch '^[A-Fa-f0-9]{64}$') { return $false }
            $javaStamp=[string]$entry.JavaStamp
            $declaredHeap=[string]$entry.DeclaredServerHeapGB
            if ($javaStamp -ne '0_0') {
                if ($javaHeapByStamp.ContainsKey($javaStamp) -and
                    $javaHeapByStamp[$javaStamp] -cne $declaredHeap) { return $false }
                $javaHeapByStamp[$javaStamp]=$declaredHeap
            }
            $expected[$key]=$false
            $stamps[$stamp]=$true
            if ($referenceFingerprint -eq '') { $referenceFingerprint=[string]$entry.BinaryFingerprint }
            if ($referenceFingerprint -cne [string]$entry.BinaryFingerprint) { return $false }
            # The owning guided runner and offline matrix comparison use this
            # shared validator. It verifies raw hashes, duration, all required
            # sample counts and final JVM presence in ONE streaming CSV pass.
            # Avoid reopening the entire CSV just to select its final ten rows.
            if (-not (Test-BenchGuidedEvidence $entry 2)) { return $false }
        }
        return @($expected.Values | Where-Object { $_ }).Count -eq 0
    } catch {
        Write-Warning ('Guided evidence check failed: '+$_.Exception.Message)
        return $false
    }
}

function Set-Stage([string]$Stage,[string]$Value) {
    $state.Stages.$Stage=$Value
    Save-State
    Write-MasterSummary
}
function Stop-IfBenchPaused([int]$ExitCode,[string]$Stage){
    if($ExitCode -eq 3){
        $state.RunStatus='paused'
        Set-Stage $Stage 'paused'
        Write-Host 'Run paused. Resume from the last saved checkpoint.' -ForegroundColor Cyan
        exit 3
    }
}
function Check-Quit([string]$Message) {
    $answer=(Read-Host $Message).Trim()
    if ($answer -match '^(q|quit|stop)$') {
        Write-Host "Paused. Reopen START-EVERYTHING.cmd to resume from the saved progress." -ForegroundColor Yellow
        exit 0
    }
    if ($answer -cne 'READY') { throw 'Type READY to continue, or Q to pause without losing completed results.' }
}
function Require-Complete-Monitor([string]$ResultDir) {
    # The duration alone does not establish a usable real-world measurement.
    # Require enough app, Java and UI data to support the promised comparison.
    $path=Join-Path $ResultDir 'summary.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw 'Monitor did not save a summary.' }
    $samplePath=Join-Path $ResultDir 'samples.csv'
    if (-not (Test-Path -LiteralPath $samplePath -PathType Leaf)) { throw 'Four-phase monitor raw samples.csv is missing.' }
    $s=Get-Content -Encoding UTF8 -LiteralPath $path -Raw | ConvertFrom-Json
    $m=$s.Metrics
    if ($s.Type -ne 'Monitor' -or $s.Completion -ne 'Completed duration' -or
        $s.PhaseMode -ne 'FourPhase' -or $s.WorkloadSource -ne 'Manual' -or
        $s.AppProcessId -le 0 -or $s.AppProcessStartUtcTicks -le 0 -or
        [string]::IsNullOrWhiteSpace([string]$s.Machine.Sha256) -or
        $s.SampleCount -lt 1080 -or $s.DurationSeconds -lt 1180 -or
        $null -eq $m -or
        $m.AppCpuCorePct.Count -lt 960 -or
        $m.AppWorkingMB.Count -lt 1080 -or
        $null -eq $m.AppCpuCorePctTimeWeighted -or
        $null -eq $m.AppCpuWeightedCoveragePct -or
        $m.AppCpuWeightedCoveragePct -lt 90 -or
        $s.ObservedPings -lt 960 -or
        $m.JavaCpuCorePct.Count -lt 900 -or
        $m.JavaPrivateMB.Count -lt 900) {
        throw 'Four-phase monitor lacks enough complete TwitchCraft/Java CPU, RAM or UI samples. Report saved; stage NOT marked finished. Use a locally launched Minecraft Java server and check the report.'
    }
    # A run can have >=90% overall samples but lose most observations within
    # ONE phase, biasing its workload comparison. Require >=90% in each 1-Hz
    # 20-minute phase and independent Java CPU/RAM coverage within that phase.
    $phaseExpected=@{'Idle / baseline'=240;'Normal gameplay'=420;'Peak workload'=360;'Recovery'=180}
    if (@($s.Phases).Count -ne $phaseExpected.Count) {
        throw 'Four-phase monitor did not record all four phases.'
    }
    foreach ($phase in @($s.Phases)) {
        if (-not $phaseExpected.ContainsKey([string]$phase.Name)) {
            throw ('Unexpected four-phase section: '+[string]$phase.Name)
        }
        $expected=[int]$phaseExpected[[string]$phase.Name]
        $minSamples=[int][Math]::Ceiling(0.90*$expected)
        $minJava=[int][Math]::Ceiling(0.75*$expected)
        if ($phase.Samples -lt $minSamples -or
            $null -eq $phase.JavaPrivateMB -or $null -eq $phase.JavaCpuCorePct -or
            $phase.JavaPrivateMB.Count -lt $minJava -or
            $phase.JavaCpuCorePct.Count -lt $minJava -or
            $null -eq $phase.AppPrivateMB -or $null -eq $phase.AppCpuCorePct -or
            $phase.AppPrivateMB.Count -lt $minSamples -or
            $phase.AppCpuCorePct.Count -lt $minJava -or
            $phase.UiObserved -lt $minJava) {
            throw ('Four-phase data coverage is inadequate in '+[string]$phase.Name+'. Do not compare incomplete phases.')
        }
    }
    $reader=[IO.File]::OpenText($samplePath)
    try { $lines=0; while ($null -ne $reader.ReadLine()) { $lines++ } }
    finally { $reader.Dispose() }
    if ($lines -lt ([int]$s.SampleCount+1)) { throw 'Four-phase monitor raw samples.csv is incomplete.' }
}
try {
    if ($LogTrial) {
        $logSource=Resolve-UnattendedSource $Source
        if ($LogResultsFolder -and $New) {throw 'Choose -New or supply -LogResultsFolder.'}
        $logOutput=if ($LogResultsFolder) {[IO.Path]::GetFullPath($LogResultsFolder)}
            elseif ($New) {Join-Path $resultsRoot ('log-validation_'+[Guid]::NewGuid().ToString('N').Substring(0,8))}
            else {Join-Path $resultsRoot 'log-validation'}
        $serverInputs=$null
        if ($LogTrial -ine 'BuildOnly') {
            $serverInputs=Resolve-BenchServerInputs $BenchmarkVersion $BenchmarkServerJar $BenchmarkJavaExe $BenchmarkServerDirectory -VerifyRuntime
        }
        Write-Host ('Selected log experiment: '+$LogTrial+'. Results: '+$logOutput)
        & (Join-Path $root 'Run-LogCases.ps1') -Source $logSource -OutputFolder $logOutput -Trial $LogTrial -ServerInputs $serverInputs
        exit $LASTEXITCODE
    }
    Write-Host 'TWITCHCRAFT ULTRABENCH - DEDUPLICATED AUTOMATED / INTERACTIVE RUNNER' -ForegroundColor Cyan
    Write-Host 'Default plan: 92 synthetic + 7 startup + 288 Minecraft heap + two 20-minute four-phase + two local IRC + six chat spike cases = 397 performance cases; live Twitch remains manual.'
    if ($Unattended) { Write-Host 'UNATTENDED: checking Minecraft, Java and benchmark setup before measurements.' -ForegroundColor Cyan }
    else { Write-Host 'INTERACTIVE: 97 additional real-world cases require operator participation.' }
    if($Source){$Source=Resolve-BenchSourceRoot $Source}
    if (-not $New -and (Test-Path -LiteralPath $lastPointer -PathType Leaf)) {
        $candidate=(Get-Content -Encoding UTF8 -LiteralPath $lastPointer -Raw).Trim()
        $candidateState=Join-Path $candidate 'run-state.json'
        if (Test-Path -LiteralPath $candidateState -PathType Leaf) {
            $old=Get-Content -Encoding UTF8 -LiteralPath $candidateState -Raw | ConvertFrom-Json
            if (-not $old.Stages.PSObject.Properties['HeapAuto']) {
                $old.Stages | Add-Member -NotePropertyName HeapAuto -NotePropertyValue 'pending'
            }
            if (-not $old.Stages.PSObject.Properties['Preflight']) {
                $old.Stages | Add-Member -NotePropertyName Preflight -NotePropertyValue 'pending'
            }
            if (-not $old.Stages.PSObject.Properties['ChatSpikeAuto']) {$old.Stages | Add-Member -NotePropertyName ChatSpikeAuto -NotePropertyValue 'pending'}
            if (-not $old.Stages.PSObject.Properties['LocalPathAuto']) {
                $old.Stages | Add-Member -NotePropertyName LocalPathAuto -NotePropertyValue 'pending'
            }
            if (-not $old.Stages.PSObject.Properties['AutoFourPhase']) {
                $old.Stages | Add-Member -NotePropertyName AutoFourPhase -NotePropertyValue 'pending'
            }
            if ($NewIfSourceChanged -and -not [string]::Equals($Source,[string]$old.Source,[StringComparison]::OrdinalIgnoreCase)) {
                Write-Host 'Source selection changed. Starting a separate run.' -ForegroundColor Cyan
            } elseif ($Unattended) {
                $state=$old;$folder=$candidate
                Write-Host 'Continuing the saved automated run. Use -New to start a separate run.' -ForegroundColor Cyan
            } elseif ($old.Stages.Guided -ne 'done' -or $old.Stages.Synthetic -ne 'done' -or $old.Stages.Startup -ne 'done' -or $old.Stages.FourPhase -ne 'done') {
                $choice=(Read-Host 'Previous unfinished EVERYTHING run found. Resume? [Y/n]').Trim()
                if ($choice -notmatch '^(n|no)$') { $state=$old;$folder=$candidate }
            }
        }
    }
    if ($null -eq $state) {
        $folder=Join-Path $resultsRoot ('everything_'+(Get-Date -Format 'yyyyMMdd_HHmmss')+'_'+[Guid]::NewGuid().ToString('N').Substring(0,6))
        $source=if ($Unattended) { Resolve-UnattendedSource $Source }
                elseif ($Source) { $Source }
                else { (Read-Host 'Enter the extracted TwitchCraft repository folder (or TwitchCraft_SOURCE folder)').Trim([char[]]@('"',' ')) }
        $source=Resolve-BenchSourceRoot $source
        $state=[pscustomobject]@{
            PlayerPlanVersion=1;PlayerCounts=$PlayerCounts;BenchmarkVersion=$BenchmarkVersion;BenchmarkServerJar=$BenchmarkServerJar;BenchmarkJavaExe=$BenchmarkJavaExe;BenchmarkServerDirectory=$BenchmarkServerDirectory
            SchemaVersion=1;CreatedUtc=[DateTime]::UtcNow.ToString('o');UpdatedUtc='';Source=[IO.Path]::GetFullPath($source)
            RunStatus='pending';VerifiedCases=0
            Stages=[pscustomobject]@{Preflight='pending';Synthetic='pending';Startup='pending';HeapAuto='pending';AutoFourPhase='pending';LocalPathAuto='pending';ChatSpikeAuto='pending';FourPhase='pending';Guided='pending'}
            StartupResult='';FourPhaseResult=''
            StartupSummarySha256='';StartupCsvSha256='';FourPhaseSummarySha256='';FourPhaseCsvSha256=''
        }
        New-Item -ItemType Directory -Path $folder -Force | Out-Null
        $stateFile=Join-Path $folder 'run-state.json'
        Save-State
        [IO.File]::WriteAllText($lastPointer+'.tmp',$folder)
        Publish-BenchCheckpoint ($lastPointer+'.tmp') $lastPointer
    }
    if(-not $state.PSObject.Properties['PlayerPlanVersion'] -or $state.PlayerPlanVersion -ne 1){throw 'This saved run uses an unsupported player plan. Start with -New; old results are preserved.'}
    if($PSBoundParameters.ContainsKey('Source') -and -not [string]::IsNullOrWhiteSpace($Source) -and -not [string]::Equals($Source,[string]$state.Source,[StringComparison]::OrdinalIgnoreCase)){
        throw 'TwitchCraft source changed on resume. Start with -New; saved results are preserved.'
    }
    foreach($newSetting in @('BenchmarkJavaExe','BenchmarkServerDirectory')){
        if(-not $state.PSObject.Properties[$newSetting]){$state | Add-Member -NotePropertyName $newSetting -NotePropertyValue ''}
    }
    foreach($setting in @('PlayerCounts','BenchmarkVersion','BenchmarkServerJar','BenchmarkJavaExe','BenchmarkServerDirectory')) {
        if($PSBoundParameters.ContainsKey($setting) -and ((Get-Variable -Name $setting -ValueOnly) -join ',') -cne ($state.$setting -join ',')){throw 'Live-player settings changed on resume. Start a new run.'}
        Set-Variable -Name $setting -Value $state.$setting
    }
    $evidenceCache=@{}
    $playerArgs=@{PlayerCounts=$PlayerCounts;BenchmarkVersion=$BenchmarkVersion;BenchmarkServerJar=$BenchmarkServerJar;BenchmarkJavaExe=$BenchmarkJavaExe;BenchmarkServerDirectory=$BenchmarkServerDirectory;ValidatedEvidenceCache=$evidenceCache}
    if ($Unattended) { Write-Host ('SELECTED PLAN: '+(99+149*$PlayerCounts.Count)+' cases; player counts '+($PlayerCounts -join ', ')+'.') -ForegroundColor Cyan }
    $stateFile=Join-Path $folder 'run-state.json'
    $state | Add-Member -NotePropertyName RunStatus -NotePropertyValue 'running' -Force
    $state | Add-Member -NotePropertyName VerifiedCases -NotePropertyValue 0 -Force
    if (-not $state.Stages.PSObject.Properties['HeapAuto']) {
        $state.Stages | Add-Member -NotePropertyName HeapAuto -NotePropertyValue 'pending'
    }
    if (-not $state.Stages.PSObject.Properties['AutoFourPhase']) {
        $state.Stages | Add-Member -NotePropertyName AutoFourPhase -NotePropertyValue 'pending'
    }
    if (-not $state.Stages.PSObject.Properties['ChatSpikeAuto']) {$state.Stages | Add-Member -NotePropertyName ChatSpikeAuto -NotePropertyValue 'pending'}
    if (-not $state.Stages.PSObject.Properties['LocalPathAuto']) {
        $state.Stages | Add-Member -NotePropertyName LocalPathAuto -NotePropertyValue 'pending'
    }
    if (-not $state.Stages.PSObject.Properties['Preflight']) {
        $state.Stages | Add-Member -NotePropertyName Preflight -NotePropertyValue 'pending'
    }
    Save-State
    Write-MasterSummary
    Write-Host ('Master results: '+$folder) -ForegroundColor Cyan
    Write-Host 'Running self-check before running any workload...'
    & (Join-Path $root 'CHECK-TOOL.ps1')
    if ($LASTEXITCODE -ne 0) {throw 'Toolkit self-check failed.'}
    if ($Unattended) {
        if (@(Get-Process -Name TwitchCraft -ErrorAction SilentlyContinue).Count -gt 0){
            throw 'Unattended preflight requires TwitchCraft closed before the benchmark starts.'
        }
        Assert-UnattendedMinecraftPreflight
        if($script:resolvedBenchmarkInputs){
            $inputs=$script:resolvedBenchmarkInputs
            $state | Add-Member -NotePropertyName ResolvedMinecraft -NotePropertyValue $inputs -Force
            $playerArgs.BenchmarkVersion=$inputs.Version
            $playerArgs.BenchmarkServerJar=$inputs.Jar
            $playerArgs.BenchmarkJavaExe=$inputs.Java
            $playerArgs.BenchmarkServerDirectory=$inputs.Directory
        }
        # The first genuine 2-minute Minecraft PERFORMANCE case also acts as
        # an early end-to-end probe. It is part of the 288-case main matrix,
        # not a separate smoke/regression case or a discarded sample.
        # Always have the owning runner revalidate this case on resume. It
        # skips intact evidence and retries damaged evidence before hours of
        # synthetic work. A saved stage flag alone is not sufficient.
        Write-Host 'EARLY PERFORMANCE CASES: verify baseline, maximum load, and the local IRC chat-spike path. Valid cases are reused.' -ForegroundColor Cyan
        $needsStartupCheck=($state.Stages.Preflight -ne 'done' -and $state.Stages.Startup -ne 'done')
        $preserveBuild=Test-BuildUsedByOtherStages
        Set-Stage 'Preflight' 'running'
        $syntheticFolder=Join-Path $folder 'synthetic'
        if (Test-Path -LiteralPath $syntheticFolder -PathType Container) {
            & (Join-Path $root 'Run-SyntheticBench.ps1') -Suite AllUnique -Minutes 2 -DiagnosticMinutes 1 -SoakMinutes 30 -ResumeFolder $syntheticFolder -BuildOnly -PreserveBuild:$preserveBuild
        } else {
            if($preserveBuild){throw 'The isolated build folder is missing. The saved run needs its original build. Use -New for a new run.'}
            & (Join-Path $root 'Run-SyntheticBench.ps1') -Suite AllUnique -Minutes 2 -DiagnosticMinutes 1 -SoakMinutes 30 -Source $state.Source -OutputFolder $syntheticFolder -BuildOnly
        }
        Stop-IfBenchPaused $LASTEXITCODE 'Preflight'
        if ($LASTEXITCODE -ne 0) {throw 'Early performance case: instrumented .NET build failed.'}
        if($needsStartupCheck){
            $smoke=Join-Path $folder ('startup-preflight_'+[Guid]::NewGuid().ToString('N').Substring(0,8))
            $savedDataDir=$env:TCB_DATA_DIR
            try {
                $env:TCB_DATA_DIR=Join-Path $folder 'startup-preflight-data'
                [void][IO.Directory]::CreateDirectory($env:TCB_DATA_DIR)
                & (Join-Path $root 'TwitchCraftBench.ps1') -Mode Startup -Exe (Join-Path $syntheticFolder 'app\TwitchCraft.exe') -Repeats 1 -NoReportOpen -OutputFolder $smoke
                Stop-IfBenchPaused $LASTEXITCODE 'Preflight'
                if($LASTEXITCODE -ne 0 -or -not (Test-StartupRows @(Import-Csv -LiteralPath (Join-Path $smoke 'startups.csv')) 1)){
                    throw ('Early app launch and close check failed. Evidence: '+$smoke)
                }
            } finally {$env:TCB_DATA_DIR=$savedDataDir}
        }
        $maxPlayers=($PlayerCounts | Measure-Object -Maximum).Maximum
        $earlyCases=@(('Normal_4GB_Low_rep1_P'+$PlayerCounts[0]),('Maximum_16GB_Heavy_rep1_P'+$maxPlayers))
        foreach($key in $earlyCases){
            & (Join-Path $root 'Run-AutoHeap.ps1') @playerArgs -SyntheticFolder $syntheticFolder -OutputFolder (Join-Path $folder 'autoheap') -Minutes 2 -Repeats 3 -OnlyCase $key -DeferStageReport:(-not $PreflightOnly)
            Stop-IfBenchPaused $LASTEXITCODE 'Preflight'
            if ($LASTEXITCODE -ne 0) {throw ('Early Minecraft case '+$key+' failed. The long suite is paused. Check the recorded case reason and evidence.')}
        }
        $spikeKey='ChatSpike_rep1_P'+$maxPlayers
        & (Join-Path $root 'Run-AutoHeap.ps1') @playerArgs -SyntheticFolder $syntheticFolder -OutputFolder (Join-Path $folder 'auto-chat-spike') -Minutes 2 -Repeats 3 -ExtraMode ChatSpike -OnlyCase $spikeKey -DeferStageReport:(-not $PreflightOnly)
        Stop-IfBenchPaused $LASTEXITCODE 'Preflight'
        if ($LASTEXITCODE -ne 0) {throw ('Early local IRC chat-spike case '+$spikeKey+' failed. The long suite is paused. Check the recorded case reason and evidence.')}
        Set-Stage 'Preflight' 'done'
        if($PreflightOnly){
            $state.RunStatus='preflight passed'
            Save-State
            Write-MasterSummary
            Write-Host ('Preflight passed. Early Minecraft cases are checkpointed in '+$folder) -ForegroundColor Green
            exit 0
        }
    }

    # A saved stage flag is not enough if results were moved/deleted or corrupted.
    # Only re-run a completed stage when its evidence is no longer present/valid.
    if ($state.Stages.Synthetic -eq 'done') {
        $matrixFile=Join-Path $folder 'synthetic\synthetic-matrix.csv'
        $ok=Test-CompleteSyntheticMatrix $matrixFile
        if (-not $ok) { Write-Warning 'Saved synthetic stage is incomplete/corrupt; clearing done marker.'; Set-Stage 'Synthetic' 'pending' }
    }
    if ($state.Stages.Startup -eq 'done' -and -not (Test-SavedStartup)) {
        Write-Warning 'Saved startup stage result missing/invalid; clearing done marker.'
        Set-Stage 'Startup' 'pending'
    }
    if ($state.Stages.FourPhase -eq 'done') {
        $ok=$true
        try {
            Require-Complete-Monitor $state.FourPhaseResult
            $fourSummaryPath=Join-Path $state.FourPhaseResult 'summary.json'
            $fourSamplesPath=Join-Path $state.FourPhaseResult 'samples.csv'
            $ok=[string]$state.FourPhaseSummarySha256 -match '^[A-Fa-f0-9]{64}$' -and
                [string]$state.FourPhaseCsvSha256 -match '^[A-Fa-f0-9]{64}$' -and
                (Get-FileHash -LiteralPath $fourSummaryPath -Algorithm SHA256).Hash -ieq $state.FourPhaseSummarySha256 -and
                (Get-FileHash -LiteralPath $fourSamplesPath -Algorithm SHA256).Hash -ieq $state.FourPhaseCsvSha256
        } catch { $ok=$false }
        if (-not $ok) { Write-Warning 'Saved live stage result missing/invalid; clearing done marker.'; Set-Stage 'FourPhase' 'pending' }
    }
    if ($state.Stages.Guided -eq 'done') {
        if (-not (Test-CompleteGuidedMatrix (Join-Path $folder 'guided72'))) {
            Write-Warning 'Saved guided matrix incomplete/corrupt; clearing done marker.'
            Set-Stage 'Guided' 'pending'
        }
    }
    $syntheticBuildVerified=$false
    if ($state.Stages.Synthetic -eq 'done') {
        # A complete CSV can still reference deleted or corrupted sample/audit
        # files. Have the owning suite verify the full evidence and immutable
        # instrumented build before deciding that nothing needs rerunning.
        & (Join-Path $root 'Run-SyntheticBench.ps1') -Suite AllUnique -Minutes 2 -DiagnosticMinutes 1 -SoakMinutes 30 -ResumeFolder (Join-Path $folder 'synthetic') -VerifyBuildOnly
        if ($LASTEXITCODE -ne 0) {
            Write-Warning 'Previously completed synthetic case evidence is unavailable or the build changed. Checking resumability; no old data will be overwritten.'
            Set-Stage 'Synthetic' 'pending'
        } else {
            $syntheticBuildVerified=$true
        }
    }
    if ($state.Stages.Synthetic -ne 'done') {
        $preserveBuild=Test-BuildUsedByOtherStages
        Set-Stage 'Synthetic' 'running'
        $syntheticFolder=Join-Path $folder 'synthetic'
        if (Test-Path -LiteralPath $syntheticFolder -PathType Container) {
            & (Join-Path $root 'Run-SyntheticBench.ps1') -Suite AllUnique -Minutes 2 -DiagnosticMinutes 1 -SoakMinutes 30 -ResumeFolder $syntheticFolder -PreserveBuild:$preserveBuild
        } else {
            if($preserveBuild){throw 'The isolated build folder is missing. The saved run needs its original build. Use -New for a new run.'}
            & (Join-Path $root 'Run-SyntheticBench.ps1') -Suite AllUnique -Minutes 2 -DiagnosticMinutes 1 -SoakMinutes 30 -Source $state.Source -OutputFolder $syntheticFolder
        }
        Stop-IfBenchPaused $LASTEXITCODE 'Synthetic'
        if ($LASTEXITCODE -ne 0) { throw 'Synthetic suite stopped or had invalid cases. Resume after checking the errors.' }
        $csv=Join-Path $syntheticFolder 'synthetic-matrix.csv'
        if (-not (Test-Path -LiteralPath $csv)) {throw 'Synthetic matrix not found.'}
        if (-not (Test-CompleteSyntheticMatrix $csv)) {
            throw 'Synthetic stage lacks one or more of the 92 exact expected scenarios; not marking complete.'
        }
        Set-Stage 'Synthetic' 'done'
    } else {Write-Host 'SKIP completed synthetic stage (all unique cases already tested).' -ForegroundColor DarkGreen}

    # Confirm the exact synthetic executable + instrumentation remains unchanged.
    # Otherwise startup/live stages could accidentally mix versions on resume.
    if ($state.Stages.Synthetic -eq 'done' -and -not $syntheticBuildVerified) {
        & (Join-Path $root 'Run-SyntheticBench.ps1') -Suite AllUnique -Minutes 2 -DiagnosticMinutes 1 -SoakMinutes 30 -ResumeFolder (Join-Path $folder 'synthetic') -VerifyBuildOnly
        if ($LASTEXITCODE -ne 0) { throw 'The saved synthetic executable or benchmark harness changed. Original results preserved; start a NEW all-in-one run.' }
    }
    if ($state.Stages.Startup -ne 'done') {
        Write-Host "`nSTARTUP: requires no existing TwitchCraft windows." -ForegroundColor Cyan
        if ($Unattended) {
            if (@(Get-Process -Name TwitchCraft -ErrorAction SilentlyContinue).Count -gt 0) {
                throw 'Unattended startup requires TwitchCraft closed. Close it before starting; the benchmark will not kill your application.'
            }
        } else { Check-Quit 'Type READY when all TwitchCraft windows are closed, or Q to pause' }
        Set-Stage 'Startup' 'running'
        # Use the built test copy, with an isolated data folder and no synthetic workload.
        $env:TCB_SYNTHETIC=$null
        $env:TCB_DATA_DIR=Join-Path $folder 'startup-data'
        [void][IO.Directory]::CreateDirectory($env:TCB_DATA_DIR)
        $startupFolder=Join-Path $folder ('startup_'+[Guid]::NewGuid().ToString('N').Substring(0,8))
        & (Join-Path $root 'TwitchCraftBench.ps1') -Mode Startup -Exe (Join-Path $folder 'synthetic\app\TwitchCraft.exe') -Repeats 7 -NoReportOpen -OutputFolder $startupFolder
        Stop-IfBenchPaused $LASTEXITCODE 'Startup'
        if ($LASTEXITCODE -ne 0) {throw 'Startup benchmark returned an error.'}
        $ss=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $startupFolder 'summary.json') -Raw | ConvertFrom-Json
        $startupRows=@(Import-Csv -LiteralPath (Join-Path $startupFolder 'startups.csv'))
        if ($ss.Type -ne 'Startup' -or $ss.Completion -ne 'Completed' -or $ss.SampleCount -ne 7 -or
            -not (Test-StartupRows $startupRows)) { throw 'Startup runs were incomplete, duplicated, or missing valid responsiveness/closure timings; not marking stage done.' }
        $state.StartupResult=$startupFolder
        $state.StartupSummarySha256=(Get-FileHash -LiteralPath (Join-Path $startupFolder 'summary.json') -Algorithm SHA256).Hash
        $state.StartupCsvSha256=(Get-FileHash -LiteralPath (Join-Path $startupFolder 'startups.csv') -Algorithm SHA256).Hash
        Set-Stage 'Startup' 'done'
        $env:TCB_DATA_DIR=$null
    } else {Write-Host 'SKIP completed startup tests.' -ForegroundColor DarkGreen}

    if ($Unattended) {
        $stages=@(
            @{Name='HeapAuto';Directory='autoheap';Index='autoheap-matrix.csv';Mode='HeapMatrix';Minutes=2;Repeats=3;Options=@{}},
            @{Name='AutoFourPhase';Directory='auto-fourphase';Index='auto-fourphase-matrix.csv';Mode='FourPhase';Minutes=20;Repeats=1;Options=@{FourPhase=$true}},
            @{Name='LocalPathAuto';Directory='auto-local-path';Index='local-irc-path.csv';Mode='LocalPath';Minutes=2;Repeats=1;Options=@{LocalPath=$true}},
            @{Name='ChatSpikeAuto';Directory='auto-chat-spike';Index='chat-spike-matrix.csv';Mode='ChatSpike';Minutes=2;Repeats=3;Options=@{ExtraMode='ChatSpike'}}
        )
        $expectedMatrices=@{}
        foreach($stage in $stages) {
            $out=Join-Path $folder $stage.Directory
            $stage.IndexPath=Join-Path $out $stage.Index
            $expectedMatrices[$stage.IndexPath]=[pscustomobject]@{
                Keys=@(Get-BenchMinecraftCases $PlayerCounts $stage.Repeats $stage.Mode | ForEach-Object {$_.Key})
                Seconds=$stage.Minutes*60
            }
            $options=$stage.Options
            Set-Stage $stage.Name 'running'
            & (Join-Path $root 'Run-AutoHeap.ps1') @playerArgs @options -SyntheticFolder (Join-Path $folder 'synthetic') -OutputFolder $out -Minutes $stage.Minutes -Repeats $stage.Repeats
            $stageExit=$LASTEXITCODE
            Stop-IfBenchPaused $stageExit $stage.Name
            if($stageExit -eq 0){
                Set-Stage $stage.Name 'captured'
            } else {
                Set-Stage $stage.Name 'incomplete'
                if($stageExit -ne 2){throw ('Minecraft stage '+$stage.Name+' could not continue. See the stage log and checkpoint for the cause.')}
                Write-Warning ('Some cases in '+$stage.Name+' failed. Other independent stages will still run.')
            }
        }

        $coverage=& (Join-Path $root 'Report-Performance.ps1') -Folder $folder -ValidatedEvidenceCache $evidenceCache -ExpectedMatrices $expectedMatrices
        $verified=0
        $allVerified=$true
        foreach($stage in $stages) {
            $result=$coverage[$stage.IndexPath]
            $verified+=$result.Verified
            if($result.Complete){Set-Stage $stage.Name 'done'}
            else {$allVerified=$false;Set-Stage $stage.Name 'incomplete'}
        }
        $syntheticFolder=Join-Path $folder 'synthetic'
        if(Test-CompleteSyntheticMatrix (Join-Path $syntheticFolder 'synthetic-matrix.csv')){
            & (Join-Path $root 'Run-SyntheticBench.ps1') -Suite AllUnique -Minutes 2 -DiagnosticMinutes 1 -SoakMinutes 30 -ResumeFolder $syntheticFolder -VerifyBuildOnly
            if($LASTEXITCODE -eq 0){$verified+=92}
            else {$allVerified=$false;Set-Stage 'Synthetic' 'pending'}
        } else {$allVerified=$false;Set-Stage 'Synthetic' 'pending'}
        if(Test-SavedStartup){$verified+=7}
        else {$allVerified=$false;Set-Stage 'Startup' 'pending'}

        $state.VerifiedCases=$verified
        $planned=99+149*$PlayerCounts.Count
        if (-not $allVerified -or $verified -ne $planned) {
            throw ('Final verification accepted '+$verified+'/'+$planned+' planned cases. See PERFORMANCE-REPORT.md and the stage logs. Valid cases are saved for resume.')
        }
        $state.RunStatus='verified complete'
        # Do not misrepresent the scripted real-server phase as live Twitch chat.
        if ($state.Stages.FourPhase -ne 'done') {Set-Stage 'FourPhase' 'NOT-TESTED-LIVE-TWITCH'}
        if ($state.Stages.Guided -ne 'done') {Set-Stage 'Guided' 'NOT-TESTED-MANUAL-IRC'}
        Write-Host ''
        Save-State
        Write-MasterSummary
        Write-Host ('UNATTENDED FINISHED: '+$verified+' verified performance cases; connected-player counts '+($PlayerCounts -join ', ')+'.') -ForegroundColor Green
        Write-Host 'NOT TESTED: Actual live Twitch chat/gameplay traffic or the separate manual guided matrix.' -ForegroundColor Yellow
        Write-Host ('Master summary: '+(Join-Path $folder 'ALL-RESULTS-SUMMARY.md'))
        exit 0
    }
    if ($state.Stages.FourPhase -ne 'done') {
        Write-Host "`nFOUR-PHASE LIVE TEST: unique changing-workload scenario." -ForegroundColor Cyan
        Write-Host 'Start your normal TwitchCraft and a disposable Minecraft test world. Close the instrumented test window.'
        Write-Host 'During the 20 min test: 4 min idle, 7 min normal play, 6 min peak play, 3 min recovery.'
        Write-Host 'This monitoring cannot create or verify Twitch traffic itself.'
        Check-Quit 'Type READY with exactly one normal TwitchCraft running, or Q to pause'
        $liveProcesses=@(Get-Process -Name TwitchCraft -ErrorAction SilentlyContinue)
        if ($liveProcesses.Count -ne 1) {throw 'Exactly one TwitchCraft must be running for the live four-phase test.'}
        try {
            $actualPath=[IO.Path]::GetFullPath($liveProcesses[0].Path)
            $syntheticPath=[IO.Path]::GetFullPath((Join-Path $folder 'synthetic\app\TwitchCraft.exe'))
            if ([string]::Equals($actualPath,$syntheticPath,[StringComparison]::OrdinalIgnoreCase)) {
                throw 'You launched the isolated instrumented TwitchCraft copy, not your normal TwitchCraft. Start the normal app for this real-world phase.'
            }
        } catch {
            throw ('Cannot verify the live TwitchCraft executable path. Refusing an unidentifiable app binary: '+$_.Exception.Message)
        }
        $liveJavaPid=0
        $javaCandidates=@(Get-Process -Name java,javaw -ErrorAction SilentlyContinue | Sort-Object Id)
        if ($javaCandidates.Count -gt 0) {
            Write-Host 'Local Java processes (select the Minecraft server, not an unrelated Java program):'
            foreach ($candidate in $javaCandidates) {Write-Host ('  PID '+$candidate.Id+'  '+$candidate.ProcessName+'  started '+$candidate.StartTime)}
        }
        $choice=(Read-Host 'Minecraft server Java PID (recommended for separately launched server; ENTER for TwitchCraft descendants only)').Trim()
        if ($choice) {
            if (-not [int]::TryParse($choice,[ref]$liveJavaPid) -or
                $liveJavaPid -le 0 -or
                @($javaCandidates | Where-Object {$_.Id -eq $liveJavaPid}).Count -ne 1) {
                throw 'Select a listed Java server PID or leave blank to track descendants.'
            }
        }
        $liveJavaTicks=if ($liveJavaPid -gt 0) {(Get-Process -Id $liveJavaPid).StartTime.ToUniversalTime().Ticks} else {0L}
        $livePid=$liveProcesses[0].Id
        $liveStartTicks=$liveProcesses[0].StartTime.ToUniversalTime().Ticks
        Set-Stage 'FourPhase' 'running'
        $fourFolder=Join-Path $folder ('fourphase_'+[Guid]::NewGuid().ToString('N').Substring(0,8))
        & (Join-Path $root 'TwitchCraftBench.ps1') -Mode Attach -TargetPid $livePid -JavaPid $liveJavaPid -Exe $actualPath -Minutes 20 -IntervalSeconds 1 -PhaseMode FourPhase -WorkloadSource Manual -Scenario 'ALL_UNIQUE_FOUR_PHASE_REAL' -NoReportOpen -OutputFolder $fourFolder
        Stop-IfBenchPaused $LASTEXITCODE 'FourPhase'
        if ($LASTEXITCODE -ne 0) {throw 'Four-phase benchmark returned an error.'}
        Require-Complete-Monitor $fourFolder
        $liveSummary=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $fourFolder 'summary.json') -Raw | ConvertFrom-Json
        if ($liveSummary.AppProcessId -ne $livePid -or $liveSummary.AppProcessStartUtcTicks -ne $liveStartTicks -or
            $liveSummary.JavaTargetPid -ne $liveJavaPid -or $liveSummary.JavaTargetStartUtcTicks -ne $liveJavaTicks -or
            [string]::IsNullOrWhiteSpace([string]$liveSummary.Machine.Sha256) -or
            $liveSummary.Machine.Sha256 -ine (Get-FileHash -LiteralPath $actualPath -Algorithm SHA256).Hash) {
            throw 'Four-phase monitor measured a different TwitchCraft process from the one confirmed before starting. Stage NOT marked complete.'
        }
        $state.FourPhaseResult=$fourFolder
        $state.FourPhaseSummarySha256=(Get-FileHash -LiteralPath (Join-Path $fourFolder 'summary.json') -Algorithm SHA256).Hash
        $state.FourPhaseCsvSha256=(Get-FileHash -LiteralPath (Join-Path $fourFolder 'samples.csv') -Algorithm SHA256).Hash
        Set-Stage 'FourPhase' 'done'
    } else {Write-Host 'SKIP completed four-phase live test.' -ForegroundColor DarkGreen}

    if ($state.Stages.Guided -ne 'done') {
        Set-Stage 'Guided' 'running'
        $guidedFolder=Join-Path $folder 'guided72'
        if (-not (Test-Path -LiteralPath $guidedFolder -PathType Container)) {[void][IO.Directory]::CreateDirectory($guidedFolder)}
        Write-Host "`nGUIDED 96-CELL MATRIX: manually change settings/world/traffic for each run." -ForegroundColor Cyan
        Write-Host 'Type Q at any cell to stop safely. Restart this one .cmd to resume without repeating completed cells.'
        & (Join-Path $root 'Run-Guided96.ps1') -Repeats 2 -Minutes 2 -ResumeFolder $guidedFolder
        Stop-IfBenchPaused $LASTEXITCODE 'Guided'
        if ($LASTEXITCODE -ne 0) {throw 'Guided 96-run matrix returned an error.'}
        $csv=Join-Path $guidedFolder 'guided-matrix.csv'
        $valid=0
        if (Test-Path -LiteralPath $csv -PathType Leaf) {
            $valid=@(Import-Csv -LiteralPath $csv | Where-Object { $_.ValidRun -eq 'True' }).Count
        }
        if (-not (Test-CompleteGuidedMatrix $guidedFolder)) {
            Set-Stage 'Guided' 'paused'
            Write-Warning ("Guided stage is not verified complete ($valid/96 flagged valid). Check detailed reports and resume with START-EVERYTHING.cmd.")
            exit 0
        }
        Set-Stage 'Guided' 'done'
    } else {Write-Host 'SKIP completed guided 96-run matrix.' -ForegroundColor DarkGreen}

    Write-Host "`nALL DISTINCT BENCHMARKS COMPLETED!" -ForegroundColor Green
    Write-Host ('Master summary: '+(Join-Path $folder 'ALL-RESULTS-SUMMARY.md'))
    exit 0
} catch {
    $failure=$_.Exception
    if($stateFile -and $null -ne $state -and $state.PSObject.Properties['RunStatus']) {
        $state.RunStatus='paused'
        try {Save-State;Write-MasterSummary} catch {Write-Warning ('Could not update run status: '+$_.Exception.Message)}
    }
    Write-Host ('EVERYTHING halted: '+$failure.Message) -ForegroundColor Yellow
    if($env:TCB_LAUNCHER_DIRECTORY){
        Write-Host 'Reopen TwitchCraft-UltraBench.exe and choose the same benchmark to resume.'
    } else {
        Write-Host 'Run START-EVERYTHING.cmd again to resume.'
    }
    if(Test-BenchStorageError $failure){exit 3}
    exit 1
} finally {
    $env:TCB_SYNTHETIC=$null
    $env:TCB_DATA_DIR=$null
    if ($Unattended) {
        if ($script:powerRequestSet) {
            try { [void][TCB.StayAwake]::SetThreadExecutionState([uint32]::Parse('80000000',[Globalization.NumberStyles]::HexNumber)) } catch {}
        }
        if ($script:transcriptStarted) { try { Stop-Transcript | Out-Null } catch {} }
    }
    try {Exit-BenchMachineLock $machineLock} finally {$masterLock.Dispose()}
}
