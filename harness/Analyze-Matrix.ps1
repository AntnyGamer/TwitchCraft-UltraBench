# Offline aggregate review; does not modify results, launch applications, or contact any service.
[CmdletBinding()]
param([Parameter(Mandatory=$true)][string]$MatrixPath)
Set-StrictMode -Version 2
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'BenchValidation.ps1')
if (-not (Test-Path -LiteralPath $MatrixPath -PathType Leaf)) { throw 'Matrix CSV not found.' }
$rows = @(Import-Csv -LiteralPath $MatrixPath)
if ($rows.Count -eq 0) { throw 'Matrix has no rows.' }
$seenCases=@{}
foreach($row in $rows){
    $identity=[string]$row.Profile+'|'+$row.Window+'|'+$row.Workload+'|'+$row.RequestedSeconds+'|'+$row.Repeat
    if($seenCases.ContainsKey($identity)){throw ('Duplicate synthetic case/repetition in matrix; aggregation refused: '+$identity)}
    $seenCases[$identity]=$true
}
$matrixFolder=Split-Path -Parent ([IO.Path]::GetFullPath($MatrixPath))
foreach($row in $rows){
    $row | Add-Member -NotePropertyName SourceFingerprint -NotePropertyValue 'unverified' -Force
    if($row.ValidRun -ne 'True'){continue}
    if(-not (Test-SavedSyntheticCase $row $matrixFolder)){$row.ValidRun='False';continue}
    # CSV values are an index; use only the hashed source reports for means.
    $s=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $row.DetailFolder 'summary.json') -Raw | ConvertFrom-Json
    $source='unknown/'+[string]$row.DetailFolder
    if($s.PSObject.Properties['Machine'] -and $null -ne $s.Machine -and $s.Machine.PSObject.Properties['BinaryFingerprint'] -and
        -not [string]::IsNullOrWhiteSpace([string]$s.Machine.BinaryFingerprint)){$source=[string]$s.Machine.BinaryFingerprint}
    $row | Add-Member -NotePropertyName SourceFingerprint -NotePropertyValue $source -Force
    $key='synth_'+$row.Profile+'_'+$row.Window+'_'+$row.Workload+'_m'+([int]$row.RequestedSeconds/60)+'_r'+$row.Repeat
    $a=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $matrixFolder ($key+'.json')) -Raw | ConvertFrom-Json
    $verified=@{AppCpuMean=$s.Metrics.AppCpuCorePctTimeWeighted;AppRamMeanMB=$s.Metrics.AppWorkingMB.Mean;AppRamPeakMB=$s.Metrics.AppWorkingMB.Max;
        UiTimeoutPct=$s.UiFailureRatePct;DiagnosticOperationsPerSecond=$a.DiagnosticOperationsPerSecond;MaximumProducerLagSeconds=$a.MaximumProducerLagSeconds;
        DiagnosticP99BatchMicroseconds=$a.DiagnosticP99BatchMicroseconds;GcGen2=$a.GcGen2}
    foreach($name in $verified.Keys){$row | Add-Member -NotePropertyName $name -NotePropertyValue $verified[$name] -Force}
}
function N($value) {
    if ([string]::IsNullOrWhiteSpace([string]$value)) { return $null }
    [double]$num=0
    if ([double]::TryParse([string]$value,[Globalization.NumberStyles]::Float,[Globalization.CultureInfo]::InvariantCulture,[ref]$num)) { if(-not [double]::IsNaN($num) -and -not [double]::IsInfinity($num)){return $num} }
    return $null
}
function Stat($values) {
    $v=@($values | Where-Object { $null -ne $_ })
    if ($v.Count -eq 0) { return [pscustomobject]@{N=0;Mean=$null;StdDev=$null;Min=$null;Max=$null} }
    [double]$sum=0
    foreach($i in $v){$sum += [double]$i}
    $avg=$sum/$v.Count;[double]$sq=0
    foreach($i in $v){$sq += ([double]$i-$avg)*([double]$i-$avg)}
    return [pscustomobject]@{N=$v.Count;Mean=$avg;StdDev=$(if($v.Count -gt 1){[math]::Sqrt($sq/($v.Count-1))}else{$null});Min=($v|Measure-Object -Minimum).Minimum;Max=($v|Measure-Object -Maximum).Maximum}
}
$summary=New-Object 'System.Collections.Generic.List[object]'
$grouped=@($rows | Group-Object SourceFingerprint,Profile,Window,Workload,RequestedSeconds)
foreach($g in $grouped) {
    $valid=@($g.Group | Where-Object {$_.ValidRun -eq 'True'})
    $first=$g.Group[0]
    $summary.Add([pscustomobject]@{
        SourceFingerprint=$first.SourceFingerprint;Profile=$first.Profile;Window=$first.Window;Workload=$first.Workload;RequestedSeconds=$first.RequestedSeconds
        TotalRuns=$g.Count;ValidRuns=$valid.Count;InvalidRuns=($g.Count-$valid.Count)
        CpuCorePctTimeWeighted=(Stat @($valid | ForEach-Object {N $_.AppCpuMean}))
        RamMB=(Stat @($valid | ForEach-Object {N $_.AppRamMeanMB}))
        PeakRamMB=(Stat @($valid | ForEach-Object {N $_.AppRamPeakMB}))
        OperationsPerSecond=(Stat @($valid | ForEach-Object {N $_.DiagnosticOperationsPerSecond}))
        UiFailureRatePct=(Stat @($valid | ForEach-Object {N $_.UiTimeoutPct}))
        WorstProducerLagSeconds=(Stat @($valid | ForEach-Object {N $_.MaximumProducerLagSeconds}))
        DiagnosticP99BatchMicroseconds=(Stat @($valid | ForEach-Object {N $_.DiagnosticP99BatchMicroseconds}))
        GcGen2Collections=(Stat @($valid | ForEach-Object {N $_.GcGen2}))
        Note=$(if($valid.Count -eq 0){'NO VALID RUNS'}elseif($valid.Count -lt 3){'Exploratory: fewer than 3 valid repetitions'}else{'Repeated measurements; examine variability'})
    })
}
$path=Split-Path -Parent $MatrixPath
$summary | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $path 'matrix-analysis.json') -Encoding UTF8
$lines=New-Object 'System.Collections.Generic.List[string]'
$lines.Add('TwitchCraft UltraBench: aggregated matrix analysis')
$lines.Add(('Raw cases: {0}; valid: {1}; invalid: {2}' -f $rows.Count,@($rows|Where-Object {$_.ValidRun -eq 'True'}).Count,@($rows|Where-Object {$_.ValidRun -ne 'True'}).Count))
$lines.Add('CPU numbers are one-logical-core percentages, not whole-machine percentages.')
$lines.Add('Runs with invalid workload or incomplete monitoring are excluded from all means.')
$lines.Add('Repetitions below 3 cannot establish a statistically reliable small difference.')
$lines.Add('Scenario workload differs among Protocol/Tokens/Dispatcher/Queue/Stress/Burst/Roster. DO NOT compare their operations/sec as the same unit. Queue operations/s counts submission attempts, including expected rejections; it is not completed-work throughput.')
$lines.Add('Grouped by duration as well as workload: 2-minute stress and 30-minute soak are NOT averaged together.')
$lines.Add('Different application fingerprints are separate groups; missing build identity is never pooled across captures.')
$lines.Add('Peak RAM is the mean of run-level peaks; individual absolute maxima are in the JSON statistics.')
$lines.Add('UI failures are measured timeouts, while missing UI probes are excluded and verified in the original reports.')
$lines.Add('Diagnostic P99 is a percentile of batch means, not single-command latency; see each audit for batch count.')
$lines.Add('')
foreach($entry in $summary) {
    $cpu=$(if($null -ne $entry.CpuCorePctTimeWeighted.Mean){$entry.CpuCorePctTimeWeighted.Mean.ToString('G17',[Globalization.CultureInfo]::InvariantCulture)}else{'n/a'})
    $ram=$(if($null -ne $entry.RamMB.Mean){$entry.RamMB.Mean.ToString('G17',[Globalization.CultureInfo]::InvariantCulture)}else{'n/a'})
    $ui=$(if($null -ne $entry.UiFailureRatePct.Mean){$entry.UiFailureRatePct.Mean.ToString('G17',[Globalization.CultureInfo]::InvariantCulture)}else{'n/a'})
    $rate=$(if($null -ne $entry.OperationsPerSecond.Mean){$entry.OperationsPerSecond.Mean.ToString('G17',[Globalization.CultureInfo]::InvariantCulture)}else{'n/a'})
    $lines.Add(('{0} / {1} / {2} / {8}s: valid {3}/{4} | CPU {5} core% | resident RAM {6} MB | UI failures {9}% | diagnostic ops/s {10} | source {11} | {7}' -f $entry.Profile,$entry.Window,$entry.Workload,$entry.ValidRuns,$entry.TotalRuns,$cpu,$ram,$entry.Note,$entry.RequestedSeconds,$ui,$rate,$entry.SourceFingerprint))
}
$lines | Set-Content -LiteralPath (Join-Path $path 'matrix-analysis.txt') -Encoding UTF8
Write-Host ('Aggregated analysis: '+(Join-Path $path 'matrix-analysis.txt')) -ForegroundColor Green
