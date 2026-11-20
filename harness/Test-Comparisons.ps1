# Comparator grouping regressions. Fixtures stub raw acceptance, not grouping.
# Optional matrices exercise the actual CLI against fully verified saved data.
[CmdletBinding()]
param([string]$WorkFolder='', [ValidateSet('powershell.exe','pwsh.exe')][string]$ComparisonShell='powershell.exe',
      [string]$BaselineMatrix='', [string]$CandidateMatrix='')
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'BenchValidation.ps1')
$culture=[Globalization.CultureInfo]::InvariantCulture
if([bool]$BaselineMatrix -ne [bool]$CandidateMatrix){throw 'Supply both real matrices or neither.'}
if(-not $WorkFolder){$WorkFolder=Join-Path $PSScriptRoot ('Results\comparison-tests_'+[Guid]::NewGuid().ToString('N'))}
if(Test-Path -LiteralPath $WorkFolder){throw 'Choose a new comparator test folder.'}
$WorkFolder=[IO.Path]::GetFullPath($WorkFolder);[void][IO.Directory]::CreateDirectory($WorkFolder)
$assertions=0
function Assert([bool]$Pass,[string]$Message){if(-not $Pass){throw ('COMPARISON TEST FAILED: '+$Message)};$script:assertions++}
function Reject([scriptblock]$Action,[string]$Expected){
    $rejected=$false;try{& $Action | Out-Null}catch{$rejected=$_.Exception.Message.Contains($Expected)}
    Assert $rejected ('Expected rejection: '+$Expected)
}
$tokens=$null;$errors=$null
$comparison=Join-Path $PSScriptRoot 'Compare-Matrices.ps1'
$ast=[Management.Automation.Language.Parser]::ParseFile($comparison,[ref]$tokens,[ref]$errors)
foreach($name in @('Has-Column','Resolve-ComparisonRow','Get-VerifiedMetrics','Read-Matrix')){
    $def=@($ast.FindAll({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name},$true))
    if($def.Count -ne 1){throw ('Ambiguous comparator function: '+$name)}
    . ([scriptblock]::Create($def[0].Extent.Text))
}
# The following fixtures test aggregation only. They are not measured runs and
# do not claim successful raw validation. The optional CLI below uses real data.
$script:fixtureEvidence=@{}
function Test-ComparisonEvidence($Row,[string]$Kind,[string]$MatrixDirectory,[int]$GuidedMinutes){return $script:fixtureEvidence[[string]$Row.Repeat]}
$rows=@()
foreach($rep in 1..2){
    $dir=Join-Path $WorkFolder ('monitor_1_0000000'+$rep);[void][IO.Directory]::CreateDirectory($dir)
    $script:fixtureEvidence[[string]$rep]=[pscustomobject]@{
        Summary=[pscustomobject]@{ProcessCounterRateVersion=2;Machine=[pscustomobject]@{BinaryFingerprint=('a'*64);CpuModel='fixture';LogicalProcessors=16;TotalRamMB=64000;OsBuild='fixture';PowerPlan='fixture'};ToolVersion='1.0';UiFailureRatePct=0;Metrics=[pscustomobject]@{AppCpuCorePctTimeWeighted=($rep*10);AppWorkingMB=[pscustomobject]@{Mean=100;Max=110}}}
        Audit=[pscustomobject]@{DiagnosticOperationsPerSecond=1};Warnings=@('Fixture evidence limitation')
    }
    $rows+=[pscustomobject]@{Profile='Normal';Window='Visible';Workload='Idle';RequestedSeconds=60;Repeat=$rep;DetailFolder=$dir;ValidRun='True';AppCpuMean=0;AppRamMeanMB=0;AppRamPeakMB=0;UiTimeoutPct=0;DiagnosticOperationsPerSecond=0}
}
$csv=Join-Path $WorkFolder 'fixture.csv';Export-BenchCsvInvariant $rows $csv
$matrix=Read-Matrix $csv
Assert ($matrix.Valid -eq 2 -and $matrix.Groups.Count -eq 1 -and $matrix.CounterRateVersion -eq 2 -and $matrix.EvidenceWarnings.Count -eq 1) 'same-build repetitions should aggregate and retain deduplicated evidence warnings'
$script:fixtureEvidence['2'].Summary.Machine.BinaryFingerprint='b'*64
Reject {Read-Matrix $csv} 'different application builds'
$script:fixtureEvidence['2'].Summary.Machine.BinaryFingerprint='A'*64
Assert ((Read-Matrix $csv).Valid -eq 2) 'hash casing should not create another build'
$script:fixtureEvidence['2'].Summary.ProcessCounterRateVersion=1
Reject {Read-Matrix $csv} 'counter rate versions'
foreach($item in $script:fixtureEvidence.Values){$item.Summary.PSObject.Properties.Remove('ProcessCounterRateVersion')}
Assert ((Read-Matrix $csv).CounterRateVersion -eq 1) 'homogeneous legacy captures should remain readable'
$script:fixtureEvidence['2'].Summary.Machine.BinaryFingerprint='missing'
$matrix=Read-Matrix $csv
Assert ($matrix.Valid -eq 1 -and $matrix.RejectedEvidence -eq 1) 'missing build identity should be excluded'
$script:fixtureEvidence['2'].Summary.Machine.BinaryFingerprint='a'*64
$script:fixtureEvidence['2'].Summary | Add-Member -NotePropertyName ProcessCounterRateVersion -NotePropertyValue 99
$matrix=Read-Matrix $csv
Assert ($matrix.Valid -eq 1 -and $matrix.RejectedEvidence -eq 1) 'unknown counter method should be excluded'
$script:fixtureEvidence['2'].Summary.PSObject.Properties.Remove('ProcessCounterRateVersion')
$duplicate=Join-Path $WorkFolder 'duplicate.csv';Export-BenchCsvInvariant @($rows[0],$rows[0]) $duplicate
Reject {Read-Matrix $duplicate} 'Duplicate VALID case/repetition'
if($BaselineMatrix){
    $output=Join-Path $WorkFolder 'real-comparison'
    & $ComparisonShell -NoProfile -ExecutionPolicy Bypass -File $comparison -BaselinePath $BaselineMatrix -CandidatePath $CandidateMatrix -OutputFolder $output
    Assert ($LASTEXITCODE -eq 0) 'actual comparison CLI rejected independent real captures'
    $report=[IO.File]::ReadAllText((Join-Path $output 'matrix-comparison.md'))
    $actual=@(Import-Csv -LiteralPath (Join-Path $output 'matrix-comparison.csv'))
    Assert ($actual.Count -gt 0 -and @($actual | Where-Object {$_.Scenario -like '*Players=1*'}).Count -gt 0 -and @($actual | Where-Object {$_.Scenario -like '*Players=2*'}).Count -gt 0) 'real comparison lost player-count separation'
    Assert ($report.Contains('Baseline application build: ') -and $report.Contains('Candidate application build: ')) 'comparison omitted build provenance'
    if(@($actual | Where-Object {$_.Scenario -like '*Players=*'}).Count -gt 0){Assert ($report.Contains('**Evidence note:** Allocation is a low-rate JFR sample estimate')) 'real comparison dropped independent validator limitations'}
}
Write-Host ('PASS: '+$assertions+' comparator assertions (grouping fixtures do not claim raw evidence).')
