# Isolated source-level benchmark: compiles a temporary instrumented copy of TwitchCraft.
# Requires Windows + .NET 10 SDK + a local TwitchCraft repository checkout/extracted ZIP.
[CmdletBinding()]
param(
    [string]$Source = '',
    [ValidateSet('Quick','Complete','Extended','Micro','Diagnostics','Traffic','Soak','AllUnique')][string]$Suite = 'Quick',
    [ValidateRange(1,5)][int]$Repeats = 2,
    [ValidateRange(1,60)][int]$Minutes = 2,
    [ValidateRange(1,60)][int]$DiagnosticMinutes = 1,
    [ValidateRange(1,60)][int]$SoakMinutes = 30,
    [string]$OutputFolder = '',
    [string]$ResumeFolder = '',
    [switch]$VerifyBuildOnly,
    [switch]$BuildOnly,
    [switch]$PreserveBuild
)
Set-StrictMode -Version 2
. (Join-Path $PSScriptRoot 'BenchValidation.ps1')
$ErrorActionPreference='Stop'
$toolRoot=Split-Path -Parent $MyInvocation.MyCommand.Path
$activeInstrumentedProcess=$null
# When resuming a partial matrix, never erase valid later rows just because
# this invocation has not reached them yet. Persist the completed prefix plus
# the untouched previous rows, keyed by exact scenario/repetition/duration.
# The final completed matrix is still emitted in the planned order below.
function Save-SyntheticCheckpoint($Completed, $Previous, [string]$CsvFile, [string]$JsonFile) {
    $seen=@{}
    $checkpoint=New-Object 'System.Collections.Generic.List[object]'
    foreach ($row in $Completed) {
        $key=[string]$row.Profile+'|'+$row.Window+'|'+$row.Workload+'|'+$row.Repeat+'|'+$row.RequestedSeconds
        if ($seen.ContainsKey($key)) { throw ('Duplicate scenario while saving synthetic checkpoint: '+$key) }
        $checkpoint.Add($row)
        $seen[$key]=$true
    }
    foreach ($key in $Previous.Keys) {
        if (-not $seen.ContainsKey($key)) { $checkpoint.Add($Previous[$key]) }
    }
    if ($checkpoint.Count -eq 0) { return }
    # Write to temporary files, then replace the checkpoints. An interruption
    # must not leave a partially written CSV or JSON mistaken for good results.
    $csvTemp=$CsvFile+'.tmp'
    $jsonTemp=$JsonFile+'.tmp'
    Export-BenchCsvInvariant ($checkpoint.ToArray()) $csvTemp
    ConvertTo-Json -InputObject $checkpoint.ToArray() -Depth 8 | Set-Content -LiteralPath $jsonTemp -Encoding UTF8
    Publish-BenchCheckpoint $csvTemp $CsvFile
    Publish-BenchCheckpoint $jsonTemp $JsonFile
}
# Enforce the same no-junction principle as the disposable Minecraft world.
# An interrupted build may recursively remove source_copy/app; never let a
# linked staging directory or a destination inside the original repository
# turn this into deletion/modification of real TwitchCraft files.
function Find-BenchDotnetSdk {
    $candidates=@(
        foreach($path in @($env:ProgramW6432,$env:ProgramFiles)){
            if($path){Join-Path $path 'dotnet\dotnet.exe'}
        }
        Get-Command dotnet.exe -CommandType Application -ErrorAction SilentlyContinue |
            ForEach-Object {$_.Source}
    )
    foreach($path in $candidates | Select-Object -Unique) {
        if(-not [IO.File]::Exists($path)){continue}
        $sdk=@(& $path --list-sdks 2>$null)
        if($LASTEXITCODE -eq 0 -and ($sdk -match '^10\.')){return $path}
    }
    throw @'
The source build needs the .NET 10 SDK.
Open https://dotnet.microsoft.com/en-us/download/dotnet/10.0
Under Build apps - SDK, choose the Windows x64 Installer. Run it, then reopen UltraBench and continue your run.
'@
}
function Assert-SyntheticDestinationSafe([string]$Destination,[string]$OriginalSource,[switch]$CheckChildren) {
    $dest=[IO.Path]::GetFullPath($Destination).TrimEnd([char[]]@('\','/'))
    $source=[IO.Path]::GetFullPath($OriginalSource).TrimEnd([char[]]@('\','/'))
    if ($dest.Equals($source,[StringComparison]::OrdinalIgnoreCase) -or
        $dest.StartsWith($source+'\',[StringComparison]::OrdinalIgnoreCase) -or
        $source.StartsWith($dest+'\',[StringComparison]::OrdinalIgnoreCase)) {
        throw 'Refusing synthetic build: benchmark destination overlaps the original TwitchCraft source.'
    }
    $part=[IO.Path]::GetFullPath($Destination)
    while (-not [string]::IsNullOrWhiteSpace($part)) {
        if (Test-Path -LiteralPath $part) {
            $item=Get-Item -LiteralPath $part -Force -ErrorAction Stop
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw 'Refusing synthetic build/cleanup through a linked or reparse-point directory.'
            }
        }
        $parent=Split-Path -Parent $part
        if ([string]::IsNullOrWhiteSpace($parent) -or $parent -eq $part) {break}
        $part=$parent
    }
    if ($CheckChildren -and (Test-Path -LiteralPath $Destination -PathType Container)) {
        # Detect nested junctions before Remove-Item -Recurse, not after it.
        foreach ($item in @(Get-ChildItem -LiteralPath $Destination -Recurse -Force -ErrorAction Stop)) {
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw 'Refusing synthetic build/cleanup: staging directory contains a linked child.'
            }
        }
    }
}
function Ask-Source {
    if ($Source) { return $Source }
    return (Read-Host 'Full folder path of extracted TwitchCraft repository (contains TwitchCraft_SOURCE)').Trim([char[]]@('"',' '))
}
function New-SyntheticPlanFolder([string]$Destination,[string]$OriginalSource,$Plan) {
    $Destination=[IO.Path]::GetFullPath($Destination)
    if($Destination.TrimEnd([char[]]@('\','/')) -ceq ([IO.Path]::GetPathRoot($Destination)).TrimEnd([char[]]@('\','/'))){throw 'A benchmark result folder cannot be a filesystem root.'}
    $Destination=$Destination.TrimEnd([char[]]@('\','/'))
    Assert-SyntheticDestinationSafe $Destination $OriginalSource
    if(Test-Path -LiteralPath $Destination){throw 'New benchmark output folder already exists.'}
    $stage=$Destination+'.initializing-'+[Guid]::NewGuid().ToString('N')
    Assert-SyntheticDestinationSafe $stage $OriginalSource
    if(-not [string]::Equals((Split-Path -Parent $stage),(Split-Path -Parent $Destination),[StringComparison]::OrdinalIgnoreCase)){
        throw 'Initial benchmark plan must be published within the same parent directory.'
    }
    [void][IO.Directory]::CreateDirectory($stage)
    [IO.File]::WriteAllText((Join-Path $stage 'matrix-plan.json'),($Plan | ConvertTo-Json -Depth 8),(New-Object Text.UTF8Encoding($false)))
    # Publish the directory only after its immutable resume plan exists. An
    # interrupted initializer leaves a staging sibling, never a broken result.
    [IO.Directory]::Move($stage,$Destination)
}
# Fingerprint the instrumented application AND the benchmark harness. A resume
# must never silently combine measurements from different binaries or runners.
function Get-InstrumentFingerprint([string]$Published) {
    if (-not (Test-Path -LiteralPath $Published -PathType Container)) { throw 'Instrumented application folder is missing.' }
    $files=@(Get-ChildItem -LiteralPath $Published -Recurse -File -ErrorAction Stop | Sort-Object FullName)
    if ($files.Count -eq 0) { throw 'Instrumented application folder is empty.' }
    $entries=New-Object 'System.Collections.Generic.List[string]'
    $prefix=[IO.Path]::GetFullPath($Published).TrimEnd([char[]]@('\','/'))
    foreach($file in $files) {
        $relative=$file.FullName.Substring($prefix.Length).TrimStart([char[]]@('\','/')).Replace('\','/').ToLowerInvariant()
        $entries.Add($relative+'|'+(Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash)
    }
    foreach($fileName in @('Run-SyntheticBench.ps1','TwitchCraftBench.ps1','BenchInjection.cs.txt','BenchDiagnostics.cs.txt','BenchAutoHeap.cs.txt','BenchUi.cs.txt','BenchEvidence.cs.txt','BenchLocalPath.cs.txt','BenchPlayers.cs.txt','BenchPlayers.cjs','package.json','package-lock.json','BenchPlayerValidation.ps1','Setup-Players.ps1','BenchJvmAgent.jar','BenchValidation.ps1','PLAYER-RUNTIME.sha256','PLAYER-RUNTIME-SOURCES.json')) {
        $inputFile=Join-Path $toolRoot $fileName
        $entries.Add('harness/'+$fileName.ToLowerInvariant()+'|'+(Get-FileHash -LiteralPath $inputFile -Algorithm SHA256).Hash)
    }
    return [string[]]$entries.ToArray()
}
function Write-InstrumentFingerprint([string]$Published,[string]$File) {
    $entries=Get-InstrumentFingerprint $Published
    $record=[pscustomobject]@{SchemaVersion=1;Files=$entries}
    $temp=$File+'.tmp'
    [IO.File]::WriteAllText($temp,($record | ConvertTo-Json -Depth 5),(New-Object Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $temp -Destination $File -Force
}
function Assert-InstrumentFingerprint([string]$Published,[string]$File) {
    if (-not (Test-Path -LiteralPath $File -PathType Leaf)) { throw 'Missing compiled-build fingerprint; cannot safely resume.' }
    $record=Get-Content -Encoding UTF8 -LiteralPath $File -Raw | ConvertFrom-Json
    if ($record.SchemaVersion -ne 1) { throw 'Unknown compiled-build fingerprint format.' }
    $expected=[string[]]@($record.Files)
    $actual=Get-InstrumentFingerprint $Published
    if ($expected.Count -ne $actual.Count) { throw 'Instrumented build/harness file set changed since the last run. Start a new suite; results cannot be mixed.' }
    for($i=0;$i -lt $expected.Count;$i++) {
        if ($expected[$i] -cne $actual[$i]) { throw 'Instrumented build or harness changed since the last run. Start a new suite; existing measurements are preserved.' }
    }
}
$machineLock=$null
try {
    $machineLock=Enter-BenchMachineLock
    # Presets have fixed repetition counts. Preserve their defaults but never
    # silently ignore an explicit -Repeats override or save a misleading plan.
    $presetRepeats=if ($Suite -in @('Quick','Traffic','Micro','Diagnostics')) {1} elseif($Suite -eq 'AllUnique') {3} elseif($Suite -eq 'Soak') {2} else {$null}
    if ($null -ne $presetRepeats) {
        if ($PSBoundParameters.ContainsKey('Repeats') -and $Repeats -ne $presetRepeats) {
            throw ($Suite+' has a fixed '+$presetRepeats+'-repetition plan. Omit -Repeats or use -Repeats '+$presetRepeats+'.')
        }
        $Repeats=$presetRepeats
    }
    if ($ResumeFolder -and $OutputFolder) { throw 'Use either ResumeFolder or OutputFolder, not both.' }
    $resuming = -not [string]::IsNullOrWhiteSpace($ResumeFolder)
    if ($resuming) {
        if (-not (Test-Path -LiteralPath $ResumeFolder -PathType Container)) { throw 'ResumeFolder does not exist.' }
        $folder=(Resolve-Path -LiteralPath $ResumeFolder).Path
        $manifestPath=Join-Path $folder 'matrix-plan.json'
        if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { throw 'Cannot resume: matrix plan is missing.' }
        $plan=Get-Content -Encoding UTF8 -LiteralPath $manifestPath -Raw | ConvertFrom-Json
        if ($plan.Suite -cne $Suite -or [int]$plan.BaseMinutes -ne $Minutes -or
            [int]$plan.DiagnosticMinutes -ne $DiagnosticMinutes -or [int]$plan.SoakMinutes -ne $SoakMinutes -or
            ($plan.PSObject.Properties['Repeats'] -and [int]$plan.Repeats -ne $Repeats)) {
            throw 'Cannot resume: suite or durations do not match the saved plan.'
        }
        $Source=[string]$plan.Source
    } else {
        $Source=Ask-Source
    }
    if ($VerifyBuildOnly -and -not $resuming) { throw 'VerifyBuildOnly requires ResumeFolder.' }
    if ($PreserveBuild -and -not $resuming) { throw 'PreserveBuild requires ResumeFolder.' }
    if ([string]::IsNullOrWhiteSpace($Source)) { throw 'No TwitchCraft source folder specified.' }
    if (-not $resuming) {
        # Validate before creating a new matrix folder, so an invalid source/SDK
        # cannot leave behind an unresumable, half-initialized master stage.
        if (Test-Path -LiteralPath (Join-Path $Source 'TwitchCraft.csproj') -PathType Leaf) {
            $Source=Split-Path -Parent $Source
            Write-Host 'Detected TwitchCraft_SOURCE; using its parent repository folder.' -ForegroundColor Cyan
        }
        if (-not (Test-Path -LiteralPath (Join-Path $Source 'TwitchCraft_SOURCE\TwitchCraft.csproj') -PathType Leaf)) {
            throw 'Select the folder containing TwitchCraft_SOURCE, or TwitchCraft_SOURCE itself.'
        }
        $dotnet=Find-BenchDotnetSdk
        if (@(Get-Process -Name TwitchCraft -ErrorAction SilentlyContinue).Count -gt 0) {
            throw 'Close your normal TwitchCraft before building the isolated test copy.'
        }
        $tag=(Get-Date -Format 'yyyyMMdd_HHmmss')+'_'+[Guid]::NewGuid().ToString('N').Substring(0,6)
        if ($OutputFolder) { $folder=[IO.Path]::GetFullPath($OutputFolder) }
        else { $folder=Join-Path $toolRoot ('Results\synthetic_'+$tag) }
        if (Test-Path -LiteralPath $folder) { throw 'New benchmark output folder already exists. Use ResumeFolder to continue.' }
        # The safety check must precede creation: refusing an overlapping
        # destination AFTER New-Item would still modify the source tree.
        Assert-SyntheticDestinationSafe $folder $Source
        $initialPlan=@{Suite=$Suite;Repeats=$Repeats;BaseMinutes=$Minutes;DiagnosticMinutes=$DiagnosticMinutes;SoakMinutes=$SoakMinutes;Source=$Source;CreatedUtc=[DateTime]::UtcNow.ToString('o')}
        New-SyntheticPlanFolder $folder $Source $initialPlan
    }
    $working=Join-Path $folder 'source_copy'
    $publish=Join-Path $folder 'app'
    $exe=Join-Path $publish 'TwitchCraft.exe'
    $buildFingerprint=Join-Path $folder 'instrumented-build-fingerprint.json'
    # Validate normal and resumed destination paths before any copy, rebuild,
    # recursive cleanup, or published-app execution.
    Assert-SyntheticDestinationSafe $folder $Source
    Assert-SyntheticDestinationSafe $working $Source
    Assert-SyntheticDestinationSafe $publish $Source
    # Read checkpoints just once and reject duplicate identities BEFORE any
    # recovery cleanup/rebuild can touch previous test artifacts.
    $existingRows=@{}
    $validSaved=0
    if ($resuming) {
        $savedCsv=Join-Path $folder 'synthetic-matrix.csv'
        if (Test-Path -LiteralPath $savedCsv -PathType Leaf) {
            foreach ($row in @(Import-Csv -LiteralPath $savedCsv)) {
                $savedKey=[string]$row.Profile+'|'+$row.Window+'|'+$row.Workload+'|'+$row.Repeat+'|'+$row.RequestedSeconds
                if ($existingRows.ContainsKey($savedKey)) {
                    throw ('Duplicate synthetic checkpoint case: '+$savedKey+'. Original data preserved; repair the CSV before resuming.')
                }
                $existingRows[$savedKey]=$row
                if ($row.ValidRun -eq 'True') {$validSaved++}
            }
        }
    }
    $needsBuild=-not $resuming
    if ($resuming -and (-not (Test-Path -LiteralPath $exe -PathType Leaf) -or
                       -not (Test-Path -LiteralPath $buildFingerprint -PathType Leaf))) {
        if ($validSaved -gt 0 -or $VerifyBuildOnly -or $PreserveBuild) {
            throw 'Cannot resume: the compiled build or fingerprint is missing. The saved run needs its original build. Restore the build or use -New for a new suite.'
        }
        $needsBuild=$true
        Write-Host 'Recovering interrupted initial source build (no valid benchmark cases need repeating).' -ForegroundColor Cyan
    }
    if ($resuming -and -not $needsBuild) {
        Assert-SyntheticDestinationSafe $publish $Source -CheckChildren
        try { Assert-InstrumentFingerprint $publish $buildFingerprint }
        catch {
            if ($validSaved -gt 0 -or $VerifyBuildOnly -or $PreserveBuild) { throw }
            Write-Warning 'Incomplete/corrupt initial build and no valid cases: regenerating the isolated build before measuring anything.'
            $needsBuild=$true
        }
    }
    # Allow either the repository root or TwitchCraft_SOURCE itself.
    if ($resuming -and $needsBuild -and (Test-Path -LiteralPath (Join-Path $Source 'TwitchCraft.csproj') -PathType Leaf)) {
        $Source=Split-Path -Parent $Source
        Write-Host 'Detected TwitchCraft_SOURCE; using its parent repository folder.' -ForegroundColor Cyan
    }
    if ($resuming -and $needsBuild -and -not (Test-Path -LiteralPath (Join-Path $Source 'TwitchCraft_SOURCE\TwitchCraft.csproj') -PathType Leaf)) {
        throw 'Select the folder containing TwitchCraft_SOURCE, or TwitchCraft_SOURCE itself.'
    }
    if ($resuming -and $needsBuild) {
        $dotnet=Find-BenchDotnetSdk
    }
    if ($resuming -and -not $VerifyBuildOnly -and @(Get-Process -Name TwitchCraft -ErrorAction SilentlyContinue).Count -gt 0) {
        throw 'Close your normal TwitchCraft first so the isolated build can be identified unambiguously.'
    }
    if ($needsBuild) {
    # Do not copy into pre-existing linked source or app trees, even if there
    # are no saved measurements and no cleanup was needed on this invocation.
    Assert-SyntheticDestinationSafe $working $Source -CheckChildren
    Assert-SyntheticDestinationSafe $publish $Source -CheckChildren
    # A failed initial copy/build can be retried; nothing has been measured yet.
    # Never delete or rebuild a published app that has valid saved benchmark cases.
    if ($resuming -and $validSaved -eq 0) {
        foreach($staging in @($working,$publish)) {
            Assert-SyntheticDestinationSafe $staging $Source -CheckChildren
            if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
        }
    }
    New-Item -ItemType Directory -Path $working -Force | Out-Null
    # The repository may already have huge bin/obj trees. Copying them and then
    # deleting them wastes I/O, space and setup time without changing the build.
    # Robocopy excludes precisely the build/IDE directories that were removed
    # AFTER Copy-Item in older versions. It runs before ALL measured workloads.
    $sourceTree=Join-Path $Source 'TwitchCraft_SOURCE'
    $destinationTree=Join-Path $working 'TwitchCraft_SOURCE'
    [void][IO.Directory]::CreateDirectory($destinationTree)
    Write-Host 'Copying TwitchCraft source (excluding old build output)...' -ForegroundColor Cyan
    & robocopy.exe $sourceTree $destinationTree /E /XD bin obj .vs .git /XJ /R:1 /W:0 /MT:8 /NFL /NDL /NJH /NJS /NP
    $copyExit=$LASTEXITCODE
    # Robocopy codes 0..7 are success, >=8 means an incomplete or failed copy.
    if ($copyExit -ge 8) {
        throw ('TwitchCraft source copy failed (robocopy exit code '+$copyExit+'). No tests started.')
    }
    if (-not (Test-Path -LiteralPath (Join-Path $destinationTree 'TwitchCraft.csproj') -PathType Leaf) -or
        -not (Test-Path -LiteralPath (Join-Path $destinationTree 'App.xaml.cs') -PathType Leaf) -or
        -not (Test-Path -LiteralPath (Join-Path $destinationTree 'TwitchCraft.xaml.cs') -PathType Leaf)) {
        throw 'TwitchCraft source copy is incomplete; no tests started.'
    }
    foreach($name in @('LICENSE','THIRD-PARTY-NOTICES.txt')) {
        $p=Join-Path $Source $name
        if (Test-Path -LiteralPath $p -PathType Leaf) { Copy-Item -LiteralPath $p -Destination $working -Force }
    }
    $project=Join-Path $working 'TwitchCraft_SOURCE\TwitchCraft.csproj'
    $playerParsing=Join-Path $destinationTree 'Runtime\Players\PlayerParsing.cs'
    if(Test-Path -LiteralPath $playerParsing -PathType Leaf){
        $parserSource=[IO.File]::ReadAllText($playerParsing)
        if($parserSource.Contains('internal static List<string> ParseHeartModifierIDs(') -and
           -not $parserSource.Contains('using System.Collections.Generic;')){
            # Some checkouts omitted the namespace for this List<string>.
            # Apply the compile-only correction to the isolated source copy.
            [IO.File]::WriteAllText($playerParsing,('using System.Collections.Generic;'+[Environment]::NewLine+$parserSource),[Text.Encoding]::UTF8)
            Write-Host 'Added the missing collection import to the isolated player parser.'
        }
    }
    $app=Join-Path $working 'TwitchCraft_SOURCE\App.xaml.cs'
    $window=Join-Path $working 'TwitchCraft_SOURCE\TwitchCraft.xaml.cs'
    $appText=[IO.File]::ReadAllText($app)
    if (-not $appText.Contains('        ErrorHandling.Initialize(this);')) { throw 'TwitchCraft App.xaml.cs changed. Refusing to inject an unverified entrypoint.' }
    $appText=$appText.Replace('        ErrorHandling.Initialize(this);', '        var dataPath = System.Environment.GetEnvironmentVariable("TCB_DATA_DIR");' + "`r`n" + '        if (!string.IsNullOrWhiteSpace(dataPath)) System.AppContext.SetData("TwitchCraft.DataDirectory", dataPath);' + "`r`n" + '        ErrorHandling.Initialize(this);')
    [IO.File]::WriteAllText($app,$appText,[Text.Encoding]::UTF8)
    $windowText=[IO.File]::ReadAllText($window)
    $needle='        ApplyPageState(initialConfig);'
    if ($windowText.IndexOf($needle,[StringComparison]::Ordinal) -lt 0) { throw 'TwitchCraft window startup changed. Refusing to inject an unverified entrypoint.' }
    $windowText=$windowText.Replace($needle,$needle+"`r`n"+'        if (System.Environment.GetEnvironmentVariable("TCB_SYNTHETIC") == "1")' + "`r`n" +'            Dispatcher.BeginInvoke(new Action(BeginBenchSynthetic), DispatcherPriority.Background);' + "`r`n" + '        if (System.Environment.GetEnvironmentVariable("TCB_HEAP_MODE") == "1")' + "`r`n" + '            Dispatcher.BeginInvoke(new Action(BeginBenchHeap), DispatcherPriority.Background);')
    [IO.File]::WriteAllText($window,$windowText,[Text.Encoding]::UTF8)
    Copy-Item -LiteralPath (Join-Path $toolRoot 'BenchInjection.cs.txt') -Destination (Join-Path $working 'TwitchCraft_SOURCE\TwitchCraft.Bench.cs')
    Copy-Item -LiteralPath (Join-Path $toolRoot 'BenchAutoHeap.cs.txt') -Destination (Join-Path $working 'TwitchCraft_SOURCE\TwitchCraft.BenchAutoHeap.cs')
    $lifecycle=[IO.File]::ReadAllText((Join-Path $destinationTree 'Runtime\MainHandlerLifecycle.cs'))
    if(-not $lifecycle.Contains('Task VerifyServerProcessAsync(') -and $lifecycle.Contains('Task StartServerIfNeededAsync(CancellationToken cancellationToken)')){
        # This checkout exposes the same local-process startup check under its older name.
        $heapSource=Join-Path $destinationTree 'TwitchCraft.BenchAutoHeap.cs'
        $heapText=[IO.File]::ReadAllText($heapSource).Replace('await VerifyServerProcessAsync(ct)', 'await StartServerIfNeededAsync(ct)')
        [IO.File]::WriteAllText($heapSource,$heapText,[Text.Encoding]::UTF8)
    }
    Copy-Item -LiteralPath (Join-Path $toolRoot 'BenchDiagnostics.cs.txt') -Destination (Join-Path $working 'TwitchCraft_SOURCE\TwitchCraft.BenchDiagnostics.cs')
    Copy-Item -LiteralPath (Join-Path $toolRoot 'BenchUi.cs.txt') -Destination (Join-Path $working 'TwitchCraft_SOURCE\Frames\Main.Bench.cs')
    foreach($helper in @('BenchEvidence','BenchLocalPath','BenchPlayers')) {
        Copy-Item -LiteralPath (Join-Path $toolRoot ($helper+'.cs.txt')) -Destination (Join-Path $working ('TwitchCraft_SOURCE\TwitchCraft.'+$helper+'.cs'))
    }
    # Guard every source insertion; never silently inject at an incompatible location.
    $injections=@(
        @{File='Runtime\Minecraft\MinecraftRuntime.cs';Needle='        AddJavaArgs(process.StartInfo, config, jarPath);';Replacement='        BenchConfigureJava(process.StartInfo);'+"`r`n"+'        AddJavaArgs(process.StartInfo, config, jarPath);'},
        @{File='Runtime\Players\PlayerOutput.cs';Needle='                string? line = await process.StandardOutput.ReadLineAsync(cancellationToken).ConfigureAwait(false);';Replacement='                string? line = await process.StandardOutput.ReadLineAsync(cancellationToken).ConfigureAwait(false);'+"`n"+'                if (line != null) BenchObserveServerLine(line);'},
        @{File='Runtime\Twitch\TwitchQueues.cs';Needle='            Commands.EndCommand();';Replacement='            BenchObserveCommandResult(parsed.Name, Commands.CommandSucceeded);'+"`n"+'            Commands.EndCommand();'},
        @{File='Commands\CommandRegistrationCore.cs';Needle='                    runtime.Statistics.RecordCommand(runtime.Commands.CurrentCommandName, sender, amount);';Replacement='                    runtime.Statistics.RecordCommand(runtime.Commands.CurrentCommandName, sender, amount);'+"`n"+'                    runtime.BenchObservePaidCommandCharge(sender, amount);'}
    )
    foreach($injection in $injections) {
        $file=Join-Path $destinationTree $injection.File
        $content=[IO.File]::ReadAllText($file).Replace("`r`n","`n")
        $find=$injection.Needle.Replace("`r`n","`n")
        if (($content.Split([string[]]@($find),[StringSplitOptions]::None).Count-1) -ne 1) {
            throw ('Source insertion is ambiguous or missing: '+$injection.File)
        }
        [IO.File]::WriteAllText($file,$content.Replace($find,$injection.Replacement),[Text.Encoding]::UTF8)
    }
    Write-Host 'Compiling temporary instrumented TwitchCraft copy (source repository untouched)...' -ForegroundColor Cyan
    # Preserve the full compiler output in the results folder. In PowerShell
    # 5.1 the default concise .NET output can hide the actual error lines in a
    # transcript, making a failed unattended run difficult to diagnose.
    $compilerLog=Join-Path $folder 'dotnet-publish.log'
    # MSBuild's file logger captures all diagnostics independently of the
    # PowerShell host; avoid a 2>&1 pipe, which can promote native stderr into
    # a terminating error in Windows PowerShell 5.1 with ErrorActionPreference Stop.
    $fileLoggerArgument='-flp:LogFile='+$compilerLog+';Verbosity=normal'
    & $dotnet publish $project -c Release -p:UseAppHost=true -o $publish '-clp:ErrorsOnly;Summary' $fileLoggerArgument
    $publishExit=$LASTEXITCODE
    if ($publishExit -ne 0) {
        Write-Host ('Compiler diagnostics saved to: '+$compilerLog) -ForegroundColor Red
        throw ('Build failed (exit code '+$publishExit+'). See '+$compilerLog+'. No benchmark results were generated.')
    }
    Write-InstrumentFingerprint $publish $buildFingerprint
    }
    if ($BuildOnly) { Write-Host 'Isolated instrumented build completed; no measurements executed.'; exit 0 }
    if ($VerifyBuildOnly) {
        $existingCsv=Join-Path $folder 'synthetic-matrix.csv'
        if (Test-Path -LiteralPath $existingCsv -PathType Leaf) {
            foreach ($r in @(Import-Csv -LiteralPath $existingCsv)) {
                if ($r.ValidRun -eq 'True' -and -not (Test-SavedSyntheticCase $r $folder)) {
                    throw ('Saved synthetic report evidence missing or inconsistent: '+$r.Profile+'/'+$r.Window+'/'+$r.Workload+' r'+$r.Repeat+'. Re-run this case with the same instrumented build.')
                }
            }
        }
        Write-Host 'Saved build fingerprint and all completed-case evidence verified.' -ForegroundColor Green
        exit 0
    }
    $exe=Join-Path $publish 'TwitchCraft.exe'
    if (-not (Test-Path -LiteralPath $exe)) { throw 'Instrumented executable missing from the saved or built app.' }
    $cases=New-Object 'System.Collections.Generic.List[object]'
    if ($Suite -eq 'AllUnique') {
        # Deduplicated union of Extended + diagnostics-only + long soak.
        # Quick/Complete/Micro/Diagnostics/Traffic overlap and are NOT rerun.
        # Include distinct 30-minute soak runs because duration is part of the test.
        foreach ($r in 1..$Repeats) {
            foreach ($w in @('Visible','Minimized')) {
                foreach ($load in @('Idle','Stress','Cycle')) {
                    foreach ($profile in @('Normal','LowResource','Minimum','Maximum')) {
                        $cases.Add([pscustomobject]@{Profile=$profile;Window=$w;Load=$load;Repeat=$r;Minutes=$Minutes;Category='Extended'})
                    }
                }
            }
        }
        foreach ($profile in @('Normal','LowResource')) {
            foreach ($load in @('Burst','Roster','Protocol','Tokens','LargeTokens','Dispatcher','Queue','Rendering')) {
                $cases.Add([pscustomobject]@{Profile=$profile;Window='Visible';Load=$load;Repeat=1;Minutes=$DiagnosticMinutes;Category='Diagnostics-only'})
            }
        }
        foreach ($r in 1..2) {
            foreach ($profile in @('Normal','LowResource')) {
                $cases.Add([pscustomobject]@{Profile=$profile;Window='Minimized';Load='Stress';Repeat=$r;Minutes=$SoakMinutes;Category='Soak'})
            }
        }
    } else {
        $profiles=@('Normal','LowResource','Minimum','Maximum')
        $windows=@('Visible','Minimized')
        $loads=@('Idle','Stress')
        if ($Suite -eq 'Extended') { $loads=@('Idle','Stress','Cycle') }
        if ($Suite -eq 'Traffic') { $profiles=@('Normal','LowResource');$windows=@('Visible');$loads=@('Burst','Roster') }
        if ($Suite -eq 'Soak') { $profiles=@('Normal','LowResource');$windows=@('Minimized');$loads=@('Stress') }
        if ($Suite -eq 'Micro') { $profiles=@('Normal');$windows=@('Visible');$loads=@('Protocol','Tokens','LargeTokens','Dispatcher','Queue','Rendering') }
        if ($Suite -eq 'Diagnostics') { $profiles=@('Normal','LowResource');$windows=@('Visible');$loads=@('Stress','Burst','Roster','Protocol','Tokens','LargeTokens','Dispatcher','Queue','Rendering') }
        if ($Suite -eq 'Quick') { $profiles=@('Normal','LowResource');$windows=@('Visible','Minimized');$loads=@('Idle','Stress') }
        for($r=1;$r -le $Repeats;$r++) {
          foreach($w in $windows) {foreach($load in $loads) {foreach($profile in $profiles) {
            $cases.Add([pscustomobject]@{Profile=$profile;Window=$w;Load=$load;Repeat=$r;Minutes=$Minutes;Category=$Suite})
          }}}
        }
    }
    # Fail fast if a scenario identity is duplicated in our union.
    $keys=@{}
    foreach($case in $cases) {
        $key='{0}|{1}|{2}|{3}|{4}' -f $case.Profile,$case.Window,$case.Load,$case.Repeat,$case.Minutes
        if ($keys.ContainsKey($key)) { throw ('Duplicate synthetic scenario in plan: '+$key) }
        $keys[$key]=$true
    }
    # $existingRows was checked and loaded before any potential source rebuild.
    $results=New-Object 'System.Collections.Generic.List[object]'
    $count=0
    $seed=20261027
    $rng=New-Object System.Random($seed)
    # Keep the 30-minute soak tests last to avoid contaminating short runs
    # with a long, temperature-changing load. Shuffle short and soak separately.
    if ($Suite -eq 'AllUnique') {
        $ordered=New-Object 'System.Collections.Generic.List[object]'
        foreach($candidate in $cases) {if ($candidate.Category -ne 'Soak') {$ordered.Add($candidate)}}
        $soaks=New-Object 'System.Collections.Generic.List[object]'
        foreach($candidate in $cases) {if ($candidate.Category -eq 'Soak') {$soaks.Add($candidate)}}
        $cases=$ordered
    }
    for($i=$cases.Count-1;$i -gt 0;$i--) {
        $j=$rng.Next($i+1)
        $temp=$cases[$i];$cases[$i]=$cases[$j];$cases[$j]=$temp
    }
    if ($Suite -eq 'AllUnique') {
        for($i=$soaks.Count-1;$i -gt 0;$i--) {
            $j=$rng.Next($i+1)
            $temp=$soaks[$i];$soaks[$i]=$soaks[$j];$soaks[$j]=$temp
        }
        foreach($soak in $soaks) {$cases.Add($soak)}
    }
    $total=$cases.Count
    foreach($case in $cases) {
            $profile=$case.Profile
            $windowState=$case.Window
            $load=$case.Load
            $repeat=[int]$case.Repeat
            $count++
            $caseMinutes=[int]$case.Minutes
            $resumeKey=$profile+'|'+$windowState+'|'+$load+'|'+$repeat+'|'+($caseMinutes*60)
            if ($existingRows.ContainsKey($resumeKey) -and (Test-SavedSyntheticCase $existingRows[$resumeKey] $folder)) {
                $results.Add($existingRows[$resumeKey]);
                Write-Host ("SKIP already valid [$count/$total]: "+$profile+'/'+$windowState+'/'+$load+' r'+$repeat+' '+$caseMinutes+'m') -ForegroundColor DarkGreen
                continue
            }
            $name='synth_'+$profile+'_'+$windowState+'_'+$load+'_m'+$caseMinutes+'_r'+$repeat
            $auditPath=Join-Path $folder ($name+'.json')
            $readyFlag=Join-Path $folder ($name+'.ready')
            $startFlag=Join-Path $folder ($name+'.go')
            # Each retry uses a fresh database and flags, keeping previous audits intact.
            if (Test-Path -LiteralPath $auditPath -PathType Leaf) {
                $oldAudit=Join-Path $folder ($name+'.prior_'+[Guid]::NewGuid().ToString('N').Substring(0,8)+'.json')
                Move-Item -LiteralPath $auditPath -Destination $oldAudit
            }
            foreach ($flag in @($readyFlag,$startFlag)) {
                if (Test-Path -LiteralPath $flag -PathType Leaf) {Remove-Item -LiteralPath $flag -Force}
            }
            $isolatedData=Join-Path $folder ('data_'+$count+'_'+[Guid]::NewGuid().ToString('N').Substring(0,8))
            New-Item -ItemType Directory -Path $isolatedData -Force | Out-Null
            $finishFlag=Join-Path $isolatedData 'monitor-finished.flag'
            $env:TCB_DATA_DIR=$isolatedData
            $env:TCB_SYNTHETIC='1'
            $env:TCB_PROFILE=$profile
            $env:TCB_WORKLOAD=$load
            $env:TCB_WINDOW=$windowState
            $env:TCB_SECONDS=[string]($caseMinutes*60)
            $env:TCB_READY_FLAG=$readyFlag
            $env:TCB_START_FLAG=$startFlag
            $env:TCB_FINISH_FLAG=$finishFlag
            $env:TCB_AUDIT=$auditPath
            Write-Host "Run $count/$total`: $name" -ForegroundColor Cyan
            $process=Start-Process -FilePath $exe -WorkingDirectory $publish -PassThru
            $activeInstrumentedProcess=$process
            $processStartTicks=$process.StartTime.ToUniversalTime().Ticks
            # Wait for the app's explicit READY flag, not an arbitrary launch delay.
            $readyClock=[Diagnostics.Stopwatch]::StartNew()
            while (-not (Test-Path -LiteralPath $readyFlag -PathType Leaf) -and $readyClock.Elapsed.TotalSeconds -lt 120) {
                if ($process.HasExited) { throw ('Instrumented TwitchCraft exited before ready: '+$name) }
                Start-Sleep -Milliseconds 100
            }
            if (-not (Test-Path -LiteralPath $readyFlag -PathType Leaf)) { throw ('Timed out waiting for instrumented TwitchCraft readiness: '+$name) }
            $runFolder=Join-Path $folder ('monitor_'+$count+'_'+[Guid]::NewGuid().ToString('N').Substring(0,8))
            $pauseAfterCase=Join-Path $isolatedData 'pause-after-case.flag'
            & (Join-Path $toolRoot 'TwitchCraftBench.ps1') -Mode Attach -TargetPid $process.Id -Exe $exe -Minutes $caseMinutes -IntervalSeconds 1 -Scenario $name -WorkloadSource Synthetic -PhaseMode Fixed -NoReportOpen -StartSignalFile $startFlag -FinishSignalFile $finishFlag -PauseAfterCaseFile $pauseAfterCase -OutputFolder $runFolder
            if ($LASTEXITCODE -ne 0) { throw ('Monitor failed for '+$name) }
            $summary=$null
            $sumPath=Join-Path $runFolder 'summary.json'
            if (Test-Path -LiteralPath $sumPath -PathType Leaf) {
                $summary=Get-Content -LiteralPath $sumPath -Raw | ConvertFrom-Json
            }
            $exited=$process.WaitForExit(45000)
            if (-not $exited) {
                Write-Warning 'Isolated app did not close gracefully. Leaving it running; stop the suite to investigate.'
                throw 'Aborted matrix because instrumented TwitchCraft did not shut down.'
            }
            $audit=$null
            if (Test-Path -LiteralPath $auditPath) { $audit=Get-Content -LiteralPath $auditPath -Raw | ConvertFrom-Json }
            $results.Add([pscustomobject]@{
                Profile=$profile; Window=$windowState; Workload=$load; Repeat=$repeat
                RunOrder=$count;ShuffleSeed=$seed;Category=[string]$case.Category
                RequestedSeconds=$caseMinutes*60; Completed=$(if($null -ne $summary){$summary.Completion}else{'NO SUMMARY'})
                ProcessExitCode=$process.ExitCode
                MonitoredProcessId=$process.Id
                MonitoredProcessStartUtcTicks=$processStartTicks
                CpuWeightedCoveragePct=$(if($summary){$summary.Metrics.AppCpuWeightedCoveragePct}else{$null})
                SummarySha256=$(if(Test-Path -LiteralPath $sumPath -PathType Leaf){(Get-FileHash -LiteralPath $sumPath -Algorithm SHA256).Hash}else{''})
                SamplesSha256=$(if(Test-Path -LiteralPath (Join-Path $runFolder 'samples.csv') -PathType Leaf){(Get-FileHash -LiteralPath (Join-Path $runFolder 'samples.csv') -Algorithm SHA256).Hash}else{''})
                AuditSha256=$(if(Test-Path -LiteralPath $auditPath -PathType Leaf){(Get-FileHash -LiteralPath $auditPath -Algorithm SHA256).Hash}else{''})
                AppCpuMean=$(if($summary){$summary.Metrics.AppCpuCorePctTimeWeighted}else{$null})
                AppRamMeanMB=$(if($summary){$summary.Metrics.AppWorkingMB.Mean}else{$null})
                AppRamPeakMB=$(if($summary){$summary.Metrics.AppWorkingMB.Max}else{$null})
                UiTimeoutPct=$(if($summary){$summary.UiFailureRatePct}else{$null})
                MinecraftLogs=$(if($audit){$audit.MinecraftLogs}else{$null})
                TwitchLogs=$(if($audit){$audit.TwitchLogs}else{$null})
                ViewerUpdates=$(if($audit){$audit.ViewerRosterUpdates}else{$null})
                StatisticsCalls=$(if($audit){$audit.StatisticsCalls}else{$null})
                StatisticsExceptions=$(if($audit){$audit.StatisticsExceptions}else{$null})
                StatisticsEnabled=$(if($audit){$audit.StatisticsEnabled}else{$null})
                VerifiedPersistedEffectsDelta=$(if($audit){$audit.VerifiedPersistedEffectsDelta}else{$null})
                StatisticsPersistenceVerified=$(if($audit){$audit.StatisticsPersistenceVerified}else{$null})
                WindowTransitions=$(if($audit){$audit.CompletedWindowTransitions}else{$null})
                MaximumProducerLagSeconds=$(if($audit){$audit.MaximumProducerLagSeconds}else{$null})
                MissedMinecraftLogs=$(if($audit){$audit.MissedMinecraftLogs}else{$null})
                MissedTwitchLogs=$(if($audit){$audit.MissedTwitchLogs}else{$null})
                MissedStatisticsCalls=$(if($audit){$audit.MissedStatisticsCalls}else{$null})
                UiPendingBeforeRestore=$(if($audit){$audit.UiPendingBeforeRestore}else{$null})
                UiPendingAfterRestore=$(if($audit){$audit.UiPendingAfterRestore}else{$null})
                UiRecoveryMilliseconds=$(if($audit){$audit.UiRecoveryMilliseconds}else{$null})
                UiFlushVerified=$(if($audit){$audit.UiFlushVerified}else{$null})
                AllocatedBytesDelta=$(if($audit){$audit.AllocatedBytesDelta}else{$null})
                GcGen0=$(if($audit){$audit.GcGen0}else{$null})
                GcGen1=$(if($audit){$audit.GcGen1}else{$null})
                GcGen2=$(if($audit){$audit.GcGen2}else{$null})
                DiagnosticOperations=$(if($audit){$audit.DiagnosticOperations}else{$null})
                DiagnosticOperationsPerSecond=$(if($audit){$audit.DiagnosticOperationsPerSecond}else{$null})
                DiagnosticMeanMicroseconds=$(if($audit){$audit.DiagnosticMeanMicroseconds}else{$null})
                DiagnosticP95BatchMicroseconds=$(if($audit){$audit.DiagnosticP95BatchMicroseconds}else{$null})
                DiagnosticP99BatchMicroseconds=$(if($audit){$audit.DiagnosticP99BatchMicroseconds}else{$null})
                DiagnosticTimedBatchCount=$(if($audit){$audit.DiagnosticTimedBatchCount}else{$null})
                DiagnosticSampledBatchCount=$(if($audit){$audit.DiagnosticSampledBatchCount}else{$null})
                DiagnosticFailures=$(if($audit){$audit.DiagnosticFailures}else{$null})
                DiagnosticSeededViewerAccounts=$(if($audit){$audit.DiagnosticSeededViewerAccounts}else{$null})
                DiagnosticWpfRenderingCallbacks=$(if($audit){$audit.DiagnosticWpfRenderingCallbacks}else{$null})
                QueueAccepted=$(if($audit){$audit.QueueAccepted}else{$null})
                QueueRejected=$(if($audit){$audit.QueueRejected}else{$null})
                QueueCompleted=$(if($audit){$audit.QueueCompleted}else{$null})
                QueueDrainMilliseconds=$(if($audit){$audit.QueueDrainMilliseconds}else{$null})
                AuditError=$(if($audit){$audit.Error}else{'MISSING AUDIT FILE'})
                ValidRun=$([bool]($null -ne $summary -and $null -ne $audit -and
                    $summary.Completion -eq 'Completed duration' -and $process.ExitCode -eq 0 -and
                    $summary.Scenario -cne $null -and $summary.Scenario -ceq $name -and
                    $summary.WorkloadSource -eq 'Synthetic' -and $summary.PhaseMode -eq 'Fixed' -and
                    $summary.AppProcessId -eq $process.Id -and
                    $summary.AppProcessStartUtcTicks -eq $processStartTicks -and
                    $audit.Profile -ceq $profile -and $audit.Window -ceq $windowState -and $audit.Workload -ceq $load -and
                    $summary.SampleCount -ge $caseMinutes*50 -and
                    $summary.Metrics.AppCpuCorePct.Count -ge $caseMinutes*40 -and
                    $summary.Metrics.AppWorkingMB.Count -ge $caseMinutes*50 -and
                    $summary.ObservedPings -ge $caseMinutes*40 -and
                    $null -ne $summary.Metrics.AppCpuCorePctTimeWeighted -and
                    $null -ne $summary.Metrics.AppCpuWeightedCoveragePct -and
                    $summary.Metrics.AppCpuWeightedCoveragePct -ge 90 -and
                    $audit.ActualSeconds -ge ($caseMinutes*60-0.5) -and
                    $audit.ActualSeconds -le ($caseMinutes*60+1.5) -and
                    ($load -notin @('Stress','Cycle','Burst','Roster') -or (
                        $audit.MinecraftLogs -ge (400*$caseMinutes*60*0.985) -and
                        $audit.TwitchLogs -ge (200*$caseMinutes*60*0.985) -and
                        $audit.StatisticsCalls -ge (5*$caseMinutes*60*0.985) -and
                        $audit.ViewerRosterUpdates -ge ($caseMinutes*60-2)
                    )) -and
                    $audit.StatisticsPersistenceVerified -eq $true -and
                    $audit.UiFlushVerified -eq $true -and
                    ($load -notin @('Stress','Cycle','Burst','Roster') -or $audit.MaximumProducerLagSeconds -le 0.75) -and
                    ($load -notin @('Protocol','Tokens','LargeTokens','Dispatcher','Queue','Rendering') -or
                       ($audit.DiagnosticOperations -gt 0 -and $null -ne $audit.DiagnosticFailures -and $audit.DiagnosticFailures -eq 0 -and
                        $audit.DiagnosticTimedBatchCount -gt 0 -and $audit.DiagnosticSampledBatchCount -gt 0 -and
                        ($load -eq 'Rendering' -or $audit.DiagnosticSampledBatchCount -le 8192) -and
                        $audit.DiagnosticSampledBatchCount -le $audit.DiagnosticTimedBatchCount -and
                        ($load -ne 'LargeTokens' -or $audit.DiagnosticSeededViewerAccounts -eq 5000) -and
                        ($load -ne 'Rendering' -or ($audit.DiagnosticWpfRenderingCallbacks -ge 30 -and $audit.DiagnosticWpfRenderingCallbacks -eq $audit.DiagnosticOperations -and $audit.DiagnosticSampledBatchCount -eq $audit.DiagnosticTimedBatchCount -and $audit.DiagnosticTimedBatchCount -eq $audit.DiagnosticOperations)) -and
                        ($load -ne 'Queue' -or ($audit.QueueAccepted -gt 0 -and $audit.QueueRejected -gt 0 -and $audit.QueueAccepted -eq $audit.QueueCompleted -and $null -ne $audit.QueueDrainMilliseconds)))) -and
                    ($load -ne 'Cycle' -or $audit.CompletedWindowTransitions -ge ([Math]::Floor($caseMinutes*60/10.0)-1)) -and
                    $audit.StatisticsExceptions -eq 0 -and
                    $audit.MissedMinecraftLogs -eq 0 -and
                    $audit.MissedTwitchLogs -eq 0 -and
                    $audit.MissedStatisticsCalls -eq 0 -and
                    -not $audit.Error))
                DetailFolder=$runFolder
            })
            $current=$results[$results.Count-1]
            # Apply the SAME evidence validator used by resume immediately.
            # Otherwise a truncated raw sample CSV can be marked valid until
            # the next launch, after the user has spent hours benchmarking.
            if ($current.ValidRun -and -not (Test-SavedSyntheticCase $current $folder)) {
                $current.ValidRun=$false
                Write-Warning ('Detailed evidence check failed immediately for '+$name+'. The report was preserved.')
            }
            if ($current.ValidRun) { Write-Host ('VALID: '+$name) -ForegroundColor Green }
            else { Write-Warning ('INVALID benchmark case: '+$name+'. Inspect '+$auditPath+' and synthetic-matrix.csv. Do NOT treat this run as a passing benchmark.') }
            if ($audit -and $load -in @('Queue','Tokens','Protocol','Dispatcher')) {
                Write-Host ('  Diagnostics: '+$audit.DiagnosticOperations+' operations; '+
                    $audit.DiagnosticFailures+' failures; '+([double]$audit.DiagnosticOperationsPerSecond).ToString('G17',[Globalization.CultureInfo]::InvariantCulture)+' ops/s')
            }
            Save-SyntheticCheckpoint $results $existingRows (Join-Path $folder 'synthetic-matrix.csv') (Join-Path $folder 'synthetic-matrix.json')
            $process.Dispose()
            $activeInstrumentedProcess=$null
            if(Test-Path -LiteralPath $pauseAfterCase -PathType Leaf){
                Write-Host ('Paused after saving '+$name+'. Results: '+$folder) -ForegroundColor Cyan
                exit 3
            }
            # Preserve the two-second inter-case settling interval. There is
            # nothing to settle *between* tests after the final case, so do
            # not delay the next stage unnecessarily.
            if ($count -lt $total) {Start-Sleep -Seconds 2}
    }
    Save-SyntheticCheckpoint $results @{} (Join-Path $folder 'synthetic-matrix.csv') (Join-Path $folder 'synthetic-matrix.json')
    $invalid=@($results | Where-Object { -not $_.ValidRun }).Count
    Write-Host "Saved synthetic matrix results: $folder" -ForegroundColor Green
    try {
        & (Join-Path $toolRoot 'Analyze-Matrix.ps1') -MatrixPath (Join-Path $folder 'synthetic-matrix.csv')
    } catch { Write-Warning ('Aggregate matrix analysis failed (raw data preserved): '+$_.Exception.Message) }
    if ($invalid -gt 0) { Write-Warning "$invalid/$($results.Count) cases FAILED validity checks. Review the matrix; do not compare those cases as successful runs."; exit 2 }
    exit 0
} catch {
    Write-Host ('Source benchmark failed: '+$_.Exception.Message) -ForegroundColor Yellow
    # An interrupted monitor can leave the isolated app open. Request a
    # normal WPF close only; never forcibly terminate a process or hide failure.
    if ($null -ne $activeInstrumentedProcess) {
        try {
            if (-not $activeInstrumentedProcess.HasExited) {
                Write-Warning 'Requesting graceful close of the isolated test process after a failed run.'
                $requested=$activeInstrumentedProcess.CloseMainWindow()
                if (-not $requested -or -not $activeInstrumentedProcess.WaitForExit(10000)) {
                    Write-Warning ('The isolated TwitchCraft test process (PID '+$activeInstrumentedProcess.Id+') is still running. Close it manually before resuming.')
                }
            }
        } catch { Write-Warning 'Could not close the isolated test process; check Task Manager before resuming.' }
        finally { $activeInstrumentedProcess.Dispose() }
    }
    exit 1
} finally {
    foreach($name in @('TCB_DATA_DIR','TCB_SYNTHETIC','TCB_PROFILE','TCB_WORKLOAD','TCB_WINDOW','TCB_SECONDS','TCB_AUDIT','TCB_READY_FLAG','TCB_START_FLAG','TCB_FINISH_FLAG')) {
        [Environment]::SetEnvironmentVariable($name,$null,'Process')
    }
    Exit-BenchMachineLock $machineLock
}
