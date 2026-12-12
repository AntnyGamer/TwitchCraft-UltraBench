# Offline comparison of TWO finished UltraBench matrices. Never executes workloads.
# Windows PowerShell 5.1; does not modify either source results folder.
[CmdletBinding()]
param(
    [string]$BaselinePath = '',
    [string]$CandidatePath = '',
    [string]$OutputFolder = ''
)
Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$culture = [Globalization.CultureInfo]::InvariantCulture
. (Join-Path $root 'BenchValidation.ps1')
function Ask-Csv([string]$Title) {
    $p = (Read-Host $Title).Trim([char[]]@('"', "'", ' '))
    if ([string]::IsNullOrWhiteSpace($p)) { throw 'A CSV path is required.' }
    return $p
}
function Has-Column($Row, [string]$Column) {
    return $null -ne $Row.PSObject.Properties[$Column]
}
function Parse-Number($Value) {
    if ([string]::IsNullOrWhiteSpace([string]$Value)) { return $null }
    [double]$v = 0
    if (-not [double]::TryParse([string]$Value,[Globalization.NumberStyles]::Float,$culture,[ref]$v)) { return $null }
    if ([double]::IsNaN($v) -or [double]::IsInfinity($v)) { return $null }
    return $v
}
function Stats($Numbers) {
    $v = @($Numbers | Where-Object { $null -ne $_ })
    if ($v.Count -eq 0) { return [pscustomobject]@{ Count=0;Mean=$null;StdDev=$null } }
    [double]$sum = 0
    foreach ($x in $v) { $sum += [double]$x }
    $mean = $sum / $v.Count
    [double]$sumSquares = 0
    foreach ($x in $v) { $sumSquares += ([double]$x-$mean)*([double]$x-$mean) }
    $sd = if ($v.Count -gt 1) { [Math]::Sqrt($sumSquares/($v.Count-1)) } else { $null }
    return [pscustomobject]@{ Count=$v.Count;Mean=$mean;StdDev=$sd }
}
function Format-Value($Number) {
    if ($null -eq $Number) { return 'n/a' }
    return ([double]$Number).ToString('0.###',$culture)
}
# A moved complete results folder keeps its original absolute paths in the CSV.
# Prefer those paths when present; otherwise reconstruct ONLY known in-matrix
# monitor/case names. Never use arbitrary CSV-relative paths or search elsewhere.
function Resolve-ComparisonRow($Original, [string]$Kind, [string]$MatrixDirectory) {
    $row=$Original.PSObject.Copy()
    if ($Kind -eq 'AutoHeap') {
        if (-not (Test-Path -LiteralPath ([string]$row.AuditPath) -PathType Leaf) -or
            -not (Test-Path -LiteralPath ([string]$row.MonitorFolder) -PathType Container)) {
            $caseName=Split-Path -Leaf (Split-Path -Parent ([string]$row.AuditPath))
            if ($caseName -notmatch '^case_[0-9]+_[a-fA-F0-9]{6}$' -or
                (Split-Path -Leaf ([string]$row.AuditPath)) -cne 'audit.json' -or
                (Split-Path -Leaf ([string]$row.MonitorFolder)) -cne 'monitor' -or
                (Split-Path -Leaf (Split-Path -Parent ([string]$row.MonitorFolder))) -cne $caseName) {throw 'Invalid relocated AutoHeap path identity.'}
            $caseDir=Join-Path $MatrixDirectory $caseName
            $row.AuditPath=Join-Path $caseDir 'audit.json'
            $row.MonitorFolder=Join-Path $caseDir 'monitor'
        }
    } else {
        $field=if($Kind -eq 'Synthetic'){'DetailFolder'}else{'ResultFolder'}
        if (-not (Test-Path -LiteralPath ([string]$row.$field) -PathType Container)) {
            $monitorName=Split-Path -Leaf ([string]$row.$field)
            if ($Kind -eq 'Synthetic') {
                if ($monitorName -notmatch '^monitor_[0-9]+_[a-fA-F0-9]{8}$'){throw 'Invalid relocated synthetic monitor name.'}
            } else {
                $expectedKey=[string]$row.Profile+'_'+[string]$row.DeclaredServerHeapGB+'GB_'+[string]$row.DeclaredWorkload+'_rep'+[string]$row.Repeat
                if ($monitorName -cnotmatch ('^monitor_'+[regex]::Escape($expectedKey)+'_[a-fA-F0-9]{8}$')){throw 'Invalid relocated guided monitor name.'}
            }
            $row.$field=Join-Path $MatrixDirectory $monitorName
        }
    }
    return $row
}
# Offline comparisons are only as trustworthy as their underlying evidence.
# Reject rows with missing, modified or mismatched reports instead of trusting ValidRun.
function Test-ComparisonEvidence($Row, [string]$Kind, [string]$MatrixDirectory, [int]$GuidedMinutes) {
    try {
        $heapEvidence=$null
        $a=$null
        $folder=if ($Kind -eq 'Synthetic') {[string]$Row.DetailFolder} elseif($Kind -eq 'AutoHeap'){[string]$Row.MonitorFolder} else {[string]$Row.ResultFolder}
        if ([string]::IsNullOrWhiteSpace($folder) -or -not (Test-Path -LiteralPath $folder -PathType Container)) { return $null }
        $sumPath=Join-Path $folder 'summary.json'
        $csvPath=Join-Path $folder 'samples.csv'
        if (-not (Test-Path -LiteralPath $sumPath -PathType Leaf) -or -not (Test-Path -LiteralPath $csvPath -PathType Leaf)) { return $null }
        # Each suite's OWN validator verifies the raw hashes and per-case
        # acceptance rules. Do not hash the same large files a second time.
        if($Kind -eq 'AutoHeap') {
            if(-not (Test-BenchIndexedHashes $Row)){return $null}
            $case=Split-Path -Parent $Row.AuditPath
            $heapEvidence=Test-BenchHeapEvidence $case $folder
            if(-not $heapEvidence.Valid){return $null}
        } elseif ($Kind -eq 'Synthetic') {
            if(-not (Test-SavedSyntheticCase $Row $MatrixDirectory)){return $null}
        } else {
            if($GuidedMinutes -le 0 -or -not (Test-BenchGuidedEvidence $Row $GuidedMinutes)){return $null}
        }
        $s=Get-Content -Encoding UTF8 -LiteralPath $sumPath -Raw | ConvertFrom-Json
        if ($s.Type -ne 'Monitor' -or $s.Completion -ne 'Completed duration' -or
            $s.SampleCount -le 0 -or
            $null -eq $s.Metrics.AppCpuCorePctTimeWeighted -or
            $null -eq $s.Metrics.AppCpuWeightedCoveragePct -or
            $s.Metrics.AppCpuWeightedCoveragePct -lt 90 -or
            $s.Metrics.AppWorkingMB.Count -le 0) { return $null }
        if ($Kind -eq 'Synthetic') {
            $duration=[int]$Row.RequestedSeconds
            $key='synth_'+$Row.Profile+'_'+$Row.Window+'_'+$Row.Workload+'_m'+($duration/60)+'_r'+$Row.Repeat
            $audit=Join-Path $MatrixDirectory ($key+'.json')
            $a=Get-Content -Encoding UTF8 -LiteralPath $audit -Raw | ConvertFrom-Json
            if ($a.Profile -cne $Row.Profile -or $a.Window -cne $Row.Window -or
                $a.Workload -cne $Row.Workload -or [int]$a.RequestedSeconds -ne $duration -or
                $a.StatisticsPersistenceVerified -ne $true -or $a.UiFlushVerified -ne $true -or
                -not [string]::IsNullOrWhiteSpace([string]$a.Error)) { return $null }
            if ([string]$Row.ProcessExitCode -cne '0' -or $s.Scenario -cne $key -or
                $s.WorkloadSource -ne 'Synthetic' -or [int]$s.AppProcessId -ne [int]$Row.MonitoredProcessId -or
                [string]$s.AppProcessStartUtcTicks -cne [string]$Row.MonitoredProcessStartUtcTicks -or
                $s.DurationSeconds -lt ($duration-3) -or $s.DurationSeconds -gt ($duration+10)) { return $null }
        } elseif($Kind -eq 'AutoHeap') {
            $a=Get-Content -Encoding UTF8 -LiteralPath $Row.AuditPath -Raw | ConvertFrom-Json
            if($s.Scenario -cne $Row.Key -or $a.Profile -cne $Row.Profile -or $a.HeapGB -ne [int]$Row.HeapGB -or $a.Workload -cne $Row.Workload){return $null}
        } else {
            $key=[string]$Row.Profile+'_'+[string]$Row.DeclaredServerHeapGB+'GB_'+[string]$Row.DeclaredWorkload+'_rep'+[string]$Row.Repeat
            if ([string]$Row.Key -cne $key -or $s.Scenario -cne $key -or
                $s.WorkloadSource -ne 'Manual' -or $s.Machine.BinaryFingerprint -cne $Row.BinaryFingerprint -or
                $s.Metrics.JavaWorkingMB.Count -le 0 -or $s.Metrics.JavaCpuCorePct.Count -le 0 -or
                ($s.AppProcessId.ToString()+'_'+$s.AppProcessStartUtcTicks.ToString()) -cne $Row.ProcessStamp -or
                ($s.JavaTargetPid.ToString()+'_'+$s.JavaTargetStartUtcTicks.ToString()) -cne $Row.JavaStamp) { return $null }
        }
        # The suite validators already read and count the underlying CSV data.
        # AutoHeap's JVM validator checks os.Count == summary.SampleCount, so
        # re-reading the whole file here adds I/O without validating anything new.
        # Reuse only the data from this successful evidence validation.
        return [pscustomobject]@{Summary=$s;Audit=$a;HeapMetrics=$(if($null -ne $heapEvidence){$heapEvidence.Metrics}else{$null});Warnings=$(if($null -ne $heapEvidence){@($heapEvidence.Warnings)}else{@()})}
    } catch { return $null }
}
# Matrix CSV is an index, not trusted metric evidence. A user can edit one
# numeric CSV cell without altering the hashed monitor/audit files. Populate
# numeric comparisons from the already verified underlying reports instead.
function Get-VerifiedMetrics($Row, [string]$Kind, $Evidence) {
    $summary=$Evidence.Summary
    $m=$summary.Metrics
    if ($Kind -eq 'Synthetic') {
        $audit=$Evidence.Audit
        $values=[pscustomobject]@{
            AppCpuMean=$m.AppCpuCorePctTimeWeighted
            AppRamMeanMB=$m.AppWorkingMB.Mean
            AppRamPeakMB=$m.AppWorkingMB.Max
            UiTimeoutPct=$summary.UiFailureRatePct
            DiagnosticOperationsPerSecond=$audit.DiagnosticOperationsPerSecond
        }
    } elseif($Kind -eq 'AutoHeap') {
        $audit=$Evidence.Audit
        $java=$Evidence.HeapMetrics
        $paymentVersion=if($audit.PSObject.Properties['ChargeObservationMethod']){'|TokenAudit='+[string]$audit.ChargeObservationMethod}else{'|TokenAudit=LegacyBalanceReads'}
        $values=[pscustomobject]@{
            RequestedSeconds=$audit.RequestedSeconds;BenchmarkSource=($(if($audit.LocalIRCPath){'LocalIRC'}elseif($audit.SchemaVersion -eq 5){'RegisteredIRC'}else{'Console'})+$(if($audit.SchemaVersion -eq 5){'|Players='+$audit.PlayerCount+'|'+$audit.PlayerScenario+'|Minecraft='+$java.Players.MinecraftVersion}else{'|NoPlayers'})+$paymentVersion)
            AppCpuMean=$m.AppCpuCorePctTimeWeighted;AppWorkingMeanMB=$java.AppResidentMiB.Mean
            JavaCpuMean=$java.JavaCpuCorePctWindows;JavaWorkingMeanMB=$java.JavaResidentMiB.Mean;JavaPrivateMeanMB=$java.JavaPrivateMiB.Mean
            HeapUsedMeanMB=$java.HeapUsedMiB.Mean;TickP95Ms=$java.ObservedTickMs.P95;TpsMean=$java.TPS.Mean
            CommandP95Ms=$audit.CommandLatencyMs.P95;UiFailureRatePct=$java.UiFailureRatePct
            DispatcherTimeoutRatePct=$java.DispatcherTimeoutRatePct
        }
    } else {
        $values=[pscustomobject]@{
            AppCpuMean=$m.AppCpuCorePct.Mean
            AppWorkingMeanMB=$m.AppWorkingMB.Mean
            AppWorkingPeakMB=$m.AppWorkingMB.Max
            JavaCpuMean=$m.JavaCpuCorePct.Mean
            JavaWorkingMeanMB=$m.JavaWorkingMB.Mean
            UiFailureRatePct=$summary.UiFailureRatePct
        }
    }
    $machine=$summary.Machine
    $buildFingerprint=[string]$machine.BinaryFingerprint
    if($buildFingerprint -notmatch '^[A-Fa-f0-9]{64}$'){throw 'Missing/invalid application build fingerprint.'}
    $counterRateVersion=1
    if($summary.PSObject.Properties.Name -contains 'ProcessCounterRateVersion'){
        $counterRateVersion=Get-BenchFiniteNumber $summary.ProcessCounterRateVersion 'process counter rate version'
        if($counterRateVersion -notin @(1,2)){throw 'Unknown process counter rate version.'}
    }
    $runtimeContext=''
    if($Kind -eq 'AutoHeap'){
        $identity=Get-Content -Encoding UTF8 -LiteralPath (Join-Path (Split-Path -Parent $Row.AuditPath) 'jvm-identity.json') -Raw | ConvertFrom-Json
        $runtimeContext=' / Java '+$identity.JavaVersion+' / effective view/simulation '+$audit.EffectiveViewDistance+'/'+$audit.EffectiveSimulationDistance
    }
    $environment=(@(
        [string]$machine.CpuModel,
        [string]$machine.LogicalProcessors,
        [string]$machine.TotalRamMB,
        [string]$machine.OsBuild,
        [string]$machine.PowerPlan
    ) -join ' / ')+$runtimeContext
    return [pscustomobject]@{
        Values=$values
        Environment=$environment
        ToolVersion=[string]$summary.ToolVersion
        BuildFingerprint=$buildFingerprint.ToUpperInvariant()
        CounterRateVersion=$counterRateVersion
        Warnings=$(if($Evidence.PSObject.Properties.Name -contains 'Warnings'){@($Evidence.Warnings)}else{@()})
    }
}
function Read-Matrix([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw ('Cannot find matrix: '+$Path) }
    $list = @(Import-Csv -LiteralPath $Path)
    if ($list.Count -eq 0) { throw ('Empty matrix: '+$Path) }
    $first = $list[0]
    $kind = ''
    if ((Has-Column $first 'RequestedSeconds') -and (Has-Column $first 'Window') -and
        (Has-Column $first 'Workload') -and (Has-Column $first 'AppRamMeanMB')) { $kind = 'Synthetic' }
    elseif ((Has-Column $first 'DeclaredServerHeapGB') -and (Has-Column $first 'DeclaredWorkload') -and
            (Has-Column $first 'AppWorkingMeanMB')) { $kind = 'Guided' }
    elseif((Has-Column $first 'HeapGB') -and (Has-Column $first 'EvidenceManifestSha256') -and (Has-Column $first 'MonitorFolder')) {$kind='AutoHeap'}
    if (-not $kind) { throw ('Unrecognized or unsupported matrix CSV schema: '+$Path) }
    if (-not (Has-Column $first 'ValidRun') -or -not (Has-Column $first 'Repeat') -or
        -not (Has-Column $first 'Profile')) { throw 'Matrix lacks fields required for valid-run comparisons.' }
    $groups = @{}
    $caseIds = @{}
    $environments = @{}
    $versions = @{}
    $builds = @{}
    $counterVersions = @{}
    $evidenceWarnings = @{}
    $matrixDirectory=Split-Path -Parent ([IO.Path]::GetFullPath($Path))
    $sourceHashes=$null
    if($kind -eq 'AutoHeap'){
        $sourcePlanPath=Join-Path $matrixDirectory 'autoheap-plan.json'
        if(-not (Test-Path -LiteralPath $sourcePlanPath -PathType Leaf)){throw 'AutoHeap comparison requires the original autoheap-plan.json.'}
        $sourcePlan=Get-Content -Encoding UTF8 -LiteralPath $sourcePlanPath -Raw | ConvertFrom-Json
        $sourceHashes=@{}
        foreach($field in @('JarSha256','PlayerScriptSha256','PlayerHarnessSha256','HarnessSha256','LocalPathSha256','EvidenceSha256','JvmAgentSha256','RunnerSha256','MonitorSha256','ValidationSha256','JavaSha256')){
            $value=[string]$sourcePlan.Source.$field
            if($value -notmatch '^[A-Fa-f0-9]{64}$'){throw ('AutoHeap plan has an invalid or missing source hash: '+$field)}
            $sourceHashes[$field]=$value.ToUpperInvariant()
        }
        foreach($field in @('NodeSha256','BundleSha256')){
            $value=[string]$sourcePlan.Source.PlayerRuntime.$field
            if($value -notmatch '^[A-Fa-f0-9]{64}$'){throw ('AutoHeap plan has an invalid or missing player-runtime hash: '+$field)}
            $sourceHashes[$field]=$value.ToUpperInvariant()
        }
    }
    $guidedMinutes=0
    if($kind -eq 'Guided') {
        $guidedPlanFile=Join-Path $matrixDirectory 'guided-plan.json'
        if(-not (Test-Path -LiteralPath $guidedPlanFile -PathType Leaf)){throw 'Guided comparison requires the original guided-plan.json for measured-duration validation.'}
        $guidedPlan=Get-Content -Encoding UTF8 -LiteralPath $guidedPlanFile -Raw | ConvertFrom-Json
        $guidedMinutes=[int]$guidedPlan.Minutes
        if($guidedMinutes -lt 1 -or $guidedMinutes -gt 60){throw 'Invalid guided duration in saved plan.'}
    }
    $invalid = 0; $rejectedEvidence=0
    foreach ($originalRow in $list) {
        if ([string]$originalRow.ValidRun -ine 'True') { $invalid++; continue }
        try { $row=Resolve-ComparisonRow $originalRow $kind $matrixDirectory }
        catch { $rejectedEvidence++; continue }
        $evidence=Test-ComparisonEvidence $row $kind $matrixDirectory $guidedMinutes
        if ($null -eq $evidence) {
            $rejectedEvidence++
            continue
        }
        try {
            $verified=Get-VerifiedMetrics $row $kind $evidence
            foreach ($metric in $verified.Values.PSObject.Properties) {
                # Existing CSV columns must exist, but their numeric values are
                # always replaced with numbers from the hashed raw evidence.
                if($kind -eq 'AutoHeap') {$row | Add-Member -NotePropertyName $metric.Name -NotePropertyValue $metric.Value -Force;continue}
                if (-not (Has-Column $row $metric.Name)) { throw ('Missing matrix metric column: '+$metric.Name) }
                $row.PSObject.Properties[$metric.Name].Value=$metric.Value
            }
            $environments[[string]$verified.Environment]=$true
            $versions[[string]$verified.ToolVersion]=$true
            $builds[$verified.BuildFingerprint]=$true
            $counterVersions[[string]$verified.CounterRateVersion]=$true
            foreach($warning in @($verified.Warnings)){if(-not [string]::IsNullOrWhiteSpace([string]$warning)){$evidenceWarnings[[string]$warning]=$true}}
        } catch {
            $rejectedEvidence++
            continue
        }
        $key = if ($kind -eq 'Synthetic') {
            ([string]$row.Profile)+'|'+([string]$row.Window)+'|'+([string]$row.Workload)+'|'+([string]$row.RequestedSeconds)
        } elseif($kind -eq 'AutoHeap') {
            $row.Profile+'|'+$row.HeapGB+'|'+$row.Workload+'|'+$row.RequestedSeconds+'|'+$row.BenchmarkSource
        } else {
            ([string]$row.Profile)+'|'+([string]$row.DeclaredServerHeapGB)+'|'+([string]$row.DeclaredWorkload)
        }
        $repeatId = $key+'|'+([string]$row.Repeat)
        if ($caseIds.ContainsKey($repeatId)) { throw ('Duplicate VALID case/repetition detected: '+$repeatId+' in '+$Path) }
        $caseIds[$repeatId] = $true
        if (-not $groups.ContainsKey($key)) { $groups[$key] = New-Object 'System.Collections.Generic.List[object]' }
        $groups[$key].Add($row)
    }
    if ($caseIds.Count -eq 0) { throw ('Matrix contains no valid runs: '+$Path) }
    if($builds.Count -ne 1){throw ('Matrix combines different application builds. Split results by build before comparison: '+$Path)}
    if($counterVersions.Count -ne 1){throw ('Matrix mixes process counter rate versions. Split results by counter version before comparison: '+$Path)}
    return [pscustomobject]@{ Kind=$kind;Groups=$groups;Valid=$caseIds.Count;Invalid=$invalid;RejectedEvidence=$rejectedEvidence;Path=[IO.Path]::GetFullPath($Path);Environments=@($environments.Keys | Sort-Object);ToolVersions=@($versions.Keys | Sort-Object);BuildFingerprint=@($builds.Keys)[0];CounterRateVersion=[int]@($counterVersions.Keys)[0];EvidenceWarnings=@($evidenceWarnings.Keys | Sort-Object);SourceHashes=$sourceHashes }
}
try {
    if (-not $BaselinePath) { $BaselinePath = Ask-Csv 'Baseline matrix CSV (older/build A)' }
    if (-not $CandidatePath) { $CandidatePath = Ask-Csv 'Candidate matrix CSV (newer/build B)' }
    $baseline = Read-Matrix $BaselinePath
    $candidate = Read-Matrix $CandidatePath
    if ($baseline.Kind -cne $candidate.Kind) { throw 'Do not compare a synthetic matrix with a guided Minecraft/Twitch matrix.' }
    if ($baseline.Kind -eq 'AutoHeap'){
        foreach($field in @('JarSha256','PlayerScriptSha256','PlayerHarnessSha256','HarnessSha256','LocalPathSha256','EvidenceSha256','JvmAgentSha256','RunnerSha256','MonitorSha256','ValidationSha256','NodeSha256','BundleSha256')){
            if($baseline.SourceHashes[$field] -cne $candidate.SourceHashes[$field]){
                throw ('AutoHeap source '+$field+' differs between runs; server, runtime, player and instrumented measurement code must match.')
            }
        }
    }
    if ([string]::Equals($baseline.Path,$candidate.Path,[StringComparison]::OrdinalIgnoreCase)) { throw 'Choose two different result files.' }
    if ($OutputFolder) {
        if (Test-Path -LiteralPath $OutputFolder) { throw 'Output folder already exists; refusing to overwrite results.' }
        $out = [IO.Path]::GetFullPath($OutputFolder)
    } else {
        $baseOut = Join-Path $root 'Results\comparisons'
        $out = Join-Path $baseOut ('comparison_'+(Get-Date -Format 'yyyyMMdd_HHmmss')+'_'+[Guid]::NewGuid().ToString('N').Substring(0,6))
    }
    $definitions = if ($baseline.Kind -eq 'Synthetic') {
        @(
            [pscustomobject]@{Name='TwitchCraft CPU (time-weighted core %)';Field='AppCpuMean';Direction='Lower'},
            [pscustomobject]@{Name='TwitchCraft mean resident memory (MB)';Field='AppRamMeanMB';Direction='Lower'},
            [pscustomobject]@{Name='TwitchCraft peak resident memory (MB)';Field='AppRamPeakMB';Direction='Lower'},
            [pscustomobject]@{Name='UI ping failure rate (%)';Field='UiTimeoutPct';Direction='Lower'},
            [pscustomobject]@{Name='Diagnostic operations per second (within SAME workload)';Field='DiagnosticOperationsPerSecond';Direction='Higher'}
        )
    } elseif($baseline.Kind -eq 'AutoHeap') {
        @(
            [pscustomobject]@{Name='TwitchCraft CPU (weighted core %)';Field='AppCpuMean';Direction='Lower'},
            [pscustomobject]@{Name='Java CPU (weighted core %)';Field='JavaCpuMean';Direction='Lower'},
            [pscustomobject]@{Name='Java resident MiB';Field='JavaWorkingMeanMB';Direction='Lower'},
            [pscustomobject]@{Name='Java private committed MiB';Field='JavaPrivateMeanMB';Direction='Lower'},
            [pscustomobject]@{Name='JVM heap used MiB';Field='HeapUsedMeanMB';Direction='Lower'},
            [pscustomobject]@{Name='Observed tick P95 ms';Field='TickP95Ms';Direction='Lower'},
            [pscustomobject]@{Name='TPS';Field='TpsMean';Direction='Higher'},
            [pscustomobject]@{Name='Registered command handler-completion P95 ms';Field='CommandP95Ms';Direction='Lower'},
            [pscustomobject]@{Name='WPF dispatcher probe timeout rate (%)';Field='DispatcherTimeoutRatePct';Direction='Lower'}
        )
    } else {
        @(
            [pscustomobject]@{Name='TwitchCraft CPU (mean sampled core %)';Field='AppCpuMean';Direction='Lower'},
            [pscustomobject]@{Name='TwitchCraft mean resident memory (MB)';Field='AppWorkingMeanMB';Direction='Lower'},
            [pscustomobject]@{Name='TwitchCraft peak resident memory (MB)';Field='AppWorkingPeakMB';Direction='Lower'},
            [pscustomobject]@{Name='Minecraft Java CPU (mean sampled core %)';Field='JavaCpuMean';Direction='Lower'},
            [pscustomobject]@{Name='Minecraft Java mean resident memory (MB)';Field='JavaWorkingMeanMB';Direction='Lower'},
            [pscustomobject]@{Name='UI ping failure rate (%)';Field='UiFailureRatePct';Direction='Lower'}
        )
    }
    $records = New-Object 'System.Collections.Generic.List[object]'
    $missingBaseline = New-Object 'System.Collections.Generic.List[string]'
    $missingCandidate = New-Object 'System.Collections.Generic.List[string]'
    $keys = @($baseline.Groups.Keys) + @($candidate.Groups.Keys)
    $keys = @($keys | Sort-Object -Unique)
    foreach ($key in $keys) {
        if (-not $baseline.Groups.ContainsKey($key)) { $missingBaseline.Add($key); continue }
        if (-not $candidate.Groups.ContainsKey($key)) { $missingCandidate.Add($key); continue }
        $rowsA = $baseline.Groups[$key]; $rowsB = $candidate.Groups[$key]
        foreach ($def in $definitions) {
            $numsA = @(foreach ($r in $rowsA) { if (Has-Column $r $def.Field) {Parse-Number $r.($def.Field)} })
            $numsB = @(foreach ($r in $rowsB) { if (Has-Column $r $def.Field) {Parse-Number $r.($def.Field)} })
            $a = Stats $numsA; $b = Stats $numsB
            # Missing observations are unavailable, never zero measurements.
            if ($a.Count -eq 0 -or $b.Count -eq 0) { continue }
            $diff = [double]$b.Mean-[double]$a.Mean
            $pct = if ($a.Mean -ne 0.0) { 100.0*$diff/[Math]::Abs([double]$a.Mean) } else { $null }
            $status = if ($a.Count -lt 3 -or $b.Count -lt 3) { 'Exploratory (<3 repetitions)' } else { 'Repeated data; not proof of significance' }
            $queueAttempts=$baseline.Kind -eq 'Synthetic' -and $def.Field -eq 'DiagnosticOperationsPerSecond' -and ($key.Split('|')[2] -eq 'Queue')
            $records.Add([pscustomobject]@{
                Scenario=$key;Metric=$(if($queueAttempts){'Queue submission attempts/s (includes rejections)'}else{$def.Name});Direction=$(if($queueAttempts){'Neutral'}else{$def.Direction})
                BaselineN=$a.Count;CandidateN=$b.Count
                BaselineMean=$a.Mean;BaselineRunStdDev=$a.StdDev
                CandidateMean=$b.Mean;CandidateRunStdDev=$b.StdDev
                CandidateMinusBaseline=$diff;RelativeChangePct=$pct;Evidence=$status
            })
        }
    }
    [void][IO.Directory]::CreateDirectory($out)
    $csvOut = Join-Path $out 'matrix-comparison.csv'
    $mdOut = Join-Path $out 'matrix-comparison.md'
    if ($records.Count -gt 0) { Export-BenchCsvInvariant ($records.ToArray()) $csvOut }
    else { [IO.File]::WriteAllText($csvOut,'No comparable metrics found.') }
    $lines = New-Object 'System.Collections.Generic.List[string]'
    $lines.Add('# TwitchCraft UltraBench — Offline Matrix Comparison')
    $lines.Add('')
    $lines.Add(('Type: '+$baseline.Kind))
    $lines.Add(('Baseline: '+$baseline.Path))
    $lines.Add(('Candidate: '+$candidate.Path))
    $lines.Add(('Valid rows: baseline '+$baseline.Valid+', candidate '+$candidate.Valid))
    $lines.Add(('Excluded invalid rows: baseline '+$baseline.Invalid+', candidate '+$candidate.Invalid))
    $lines.Add(('Rejected invalid/missing raw evidence: baseline '+$baseline.RejectedEvidence+', candidate '+$candidate.RejectedEvidence))
    $lines.Add(('Comparable scenario/metric rows: '+$records.Count))
    $lines.Add('**Numeric source:** All compared metric values are reloaded from SHA-256-verified summary/audit evidence, never taken from editable matrix CSV numeric columns.')
    $environmentMatch=($baseline.Environments -join ' || ') -ceq ($candidate.Environments -join ' || ')
    # Distances intentionally differ between Minimum/Normal/Maximum. Identical
    # context sets must not be mislabeled as changing hardware just for that.
    $baselinePlatforms=@($baseline.Environments | ForEach-Object {$_ -replace ' / effective view/simulation [0-9]+/[0-9]+$',''} | Sort-Object -Unique)
    $candidatePlatforms=@($candidate.Environments | ForEach-Object {$_ -replace ' / effective view/simulation [0-9]+/[0-9]+$',''} | Sort-Object -Unique)
    if (-not $environmentMatch -or $baselinePlatforms.Count -ne 1 -or $candidatePlatforms.Count -ne 1) {
        $lines.Add('**CAUTION — environment mismatch/variation:** Hardware, OS, power plan, Java runtime or applied profile contexts differ/vary; inspect the contexts below before attributing changes to TwitchCraft.')
        Write-Warning 'Compared hardware/runtime/profile contexts differ or vary. Do not attribute performance differences to TwitchCraft alone.'
    }
    $lines.Add(('Baseline environment(s): '+($baseline.Environments -join ' || ')))
    $lines.Add(('Candidate environment(s): '+($candidate.Environments -join ' || ')))
    $lines.Add(('Baseline tool version(s): '+($baseline.ToolVersions -join ', ')))
    $lines.Add(('Candidate tool version(s): '+($candidate.ToolVersions -join ', ')))
    $lines.Add(('Baseline application build: '+$baseline.BuildFingerprint))
    $lines.Add(('Candidate application build: '+$candidate.BuildFingerprint))
    if($baseline.Kind -eq 'AutoHeap'){
        $lines.Add('Matching Minecraft server JAR SHA-256: '+$baseline.SourceHashes['JarSha256'])
        $lines.Add('Matching player simulator SHA-256: '+$baseline.SourceHashes['PlayerScriptSha256'])
        $lines.Add('Matching Node.js executable SHA-256: '+$baseline.SourceHashes['NodeSha256'])
        $lines.Add('Matching player bundle manifest SHA-256: '+$baseline.SourceHashes['BundleSha256'])
        $lines.Add('Matching instrumented measurement-source hashes: verified before comparison.')
        $lines.Add('Baseline Java executable SHA-256: '+$baseline.SourceHashes['JavaSha256'])
        $lines.Add('Candidate Java executable SHA-256: '+$candidate.SourceHashes['JavaSha256'])
        if($baseline.SourceHashes['JavaSha256'] -cne $candidate.SourceHashes['JavaSha256']){
            $lines.Add('**CAUTION — Java executable binaries differ:** JVM performance changes may be due to the runtime, not TwitchCraft.')
            Write-Warning 'Java executable hashes differ between runs. Do not attribute all performance changes to TwitchCraft.'
        }
    }
    $lines.Add(('Process counter rate versions: baseline '+$baseline.CounterRateVersion+', candidate '+$candidate.CounterRateVersion))
    if($baseline.CounterRateVersion -eq 1 -or $candidate.CounterRateVersion -eq 1){
        $lines.Add('**Legacy sample precision:** Version 1 process CPU/I/O sample rates were rounded to whole numbers. Whole-run time-weighted CPU uses unrounded cumulative counters; sampled/phase CPU and I/O have lower precision.')
    }
    if($baseline.CounterRateVersion -ne $candidate.CounterRateVersion){
        $lines.Add('**CAUTION - counter rate methods differ:** Use fresh captures with matching counter versions for sampled/phase CPU or I/O comparisons.')
    }
    foreach($warning in @(@($baseline.EvidenceWarnings)+@($candidate.EvidenceWarnings) | Sort-Object -Unique)){
        $lines.Add('**Evidence note:** '+$warning)
    }
    if (($baseline.ToolVersions -join ', ') -cne ($candidate.ToolVersions -join ', ')) {
        $lines.Add('**CAUTION — benchmark versions differ:** Check for measurement-method or workload-generator changes before interpreting differences.')
        Write-Warning 'The benchmark tool versions differ. Confirm that the measurement method and workload generator are comparable.'
    }
    $lines.Add('')
    $lines.Add('**Interpretation:** Candidate minus baseline. Negative CPU/memory/UI-failure values generally favor the candidate; positive completed-work throughput generally favors the candidate (Queue submission attempts are not completed work). No threshold automatically proves an improvement.')
    $lines.Add('**Evidence limits:** Hashes and report identities are checked against raw summary/sample/audit files before comparison. Operator-declared workload, machine state, Java heap and Twitch traffic are not independently verified. A valid file hash is not proof of a correct workload.')
    $lines.Add('**Statistics:** Means are across valid runs in each scenario, and SD is *between runs*, not confidence intervals or within-run variability. Two runs per case are exploratory. Percent change is unavailable when baseline mean is zero.')
    if ($baseline.Kind -eq 'Synthetic') {
        $lines.Add('CPU values are whole-run time-weighted one-core percentages. Diagnostic throughput only compares the SAME scenario; different diagnostic workloads have different units of work. Queue rates count submission attempts, including rejections, not completed work. Consult accepted/rejected/completed counts and drain time in the audits.')
    } elseif($baseline.Kind -eq 'AutoHeap') {
        $lines.Add('Automated Java comparisons require in-JVM identity, heap/CPU cross-checks, Minecraft success acknowledgments, ticking evidence and effective settings. JMX percentiles describe observed ring slots. Focused local-IRC and regular registered-handler scenarios have separate comparison keys.')
    } else {
        $lines.Add('Guided CPU fields are means of sampled one-core CPU percentages, not time-weighted averages. Java memory is resident working set, not configured -Xmx heap.')
    }
    $lines.Add('Do not directly compare synthetic microbenchmarks from different workload-generator versions, such as the Queue test before and after 1.9.10.')
    $lines.Add('')
    if ($missingBaseline.Count -gt 0) { $lines.Add(('Scenarios only in candidate ('+$missingBaseline.Count+'): '+($missingBaseline -join ', '))) }
    if ($missingCandidate.Count -gt 0) { $lines.Add(('Scenarios only in baseline ('+$missingCandidate.Count+'): '+($missingCandidate -join ', '))) }
    $lines.Add('')
    $lines.Add('| Scenario | Metric | Baseline mean (N) | Candidate mean (N) | Difference | % change | Caution |')
    $lines.Add('| --- | --- | ---: | ---: | ---: | ---: | --- |')
    foreach ($r in $records) {
        $relative = if ($null -eq $r.RelativeChangePct) { 'n/a' } else { (Format-Value $r.RelativeChangePct)+'%' }
        $lines.Add('| '+$r.Scenario+' | '+$r.Metric+' | '+(Format-Value $r.BaselineMean)+' ('+$r.BaselineN+') | '+(Format-Value $r.CandidateMean)+' ('+$r.CandidateN+') | '+(Format-Value $r.CandidateMinusBaseline)+' | '+$relative+' | '+$r.Evidence+' |')
    }
    [IO.File]::WriteAllLines($mdOut,[string[]]$lines,(New-Object Text.UTF8Encoding($false)))
    Write-Host ('Matrix comparison: '+$mdOut) -ForegroundColor Green
    Write-Host ('Machine-readable differences: '+$csvOut) -ForegroundColor Green
    if ($records.Count -eq 0) { Write-Warning 'No matching, complete numeric metrics were available.' }
    exit 0
} catch {
    Write-Host ('Matrix comparison failed: '+$_.Exception.Message) -ForegroundColor Yellow
    exit 1
}
