# Reuses real completed evidence in a private copy. Never launches Minecraft.
[CmdletBinding()]
param([Parameter(Mandatory=$true)][string]$MatrixCsv,[string]$WorkFolder='')
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'BenchValidation.ps1')
if(-not $WorkFolder){$WorkFolder=Join-Path $PSScriptRoot ('Results\report-cache_'+[Guid]::NewGuid().ToString('N'))}
if(Test-Path -LiteralPath $WorkFolder){throw 'Choose a new report-cache work folder.'}
$WorkFolder=[IO.Path]::GetFullPath($WorkFolder)
$sourceRow=Import-Csv -LiteralPath $MatrixCsv | Where-Object {$_.ValidRun -eq 'True'} | Select-Object -First 1
if($null -eq $sourceRow){throw 'A valid source row is required.'}
$sourceCase=[IO.Path]::GetFullPath((Split-Path -Parent $sourceRow.AuditPath)).TrimEnd([char[]]@('\','/'))
if($WorkFolder.Equals($sourceCase,[StringComparison]::OrdinalIgnoreCase) -or $WorkFolder.StartsWith($sourceCase+'\',[StringComparison]::OrdinalIgnoreCase)){throw 'Report-cache work folder must be outside the original evidence case.'}
$ancestor=$WorkFolder
while($ancestor){
    if((Test-Path -LiteralPath $ancestor) -and ((Get-Item -LiteralPath $ancestor -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0){throw 'Report-cache work folder has a linked ancestor.'}
    $parent=Split-Path -Parent $ancestor;if($parent -eq $ancestor){break};$ancestor=$parent
}
[void][IO.Directory]::CreateDirectory($WorkFolder)
$data=Join-Path $WorkFolder 'data';$tool=Join-Path $WorkFolder 'report-tool'
[void][IO.Directory]::CreateDirectory($data);[void][IO.Directory]::CreateDirectory($tool)
$case=Join-Path $data (Split-Path -Leaf (Split-Path -Parent $sourceRow.AuditPath))
Copy-Item -LiteralPath $sourceCase -Destination $case -Recurse
$row=$sourceRow.PSObject.Copy();$row.AuditPath=Join-Path $case 'audit.json';$row.MonitorFolder=Join-Path $case 'monitor'
$index=Join-Path $data 'autoheap-matrix.csv'
function Save-Index {Export-BenchCsvInvariant @($row) $index}
Save-Index
foreach($name in @('Report-Performance.ps1','BenchPlayerValidation.ps1')){Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination (Join-Path $tool $name)}
# Wrap only the expensive validation call to count actual cache misses. Hash
# verification and all real evidence acceptance rules remain active.
$proxy=Join-Path $tool 'BenchValidation.ps1'
$proxyText=@'
. $env:TCB_CACHE_REAL_VALIDATION
$script:CacheOriginalValidation=${function:Test-BenchHeapEvidence}
function Test-BenchHeapEvidence([string]$CaseDir,[string]$MonitorDir){
    [IO.File]::AppendAllText($env:TCB_CACHE_TRACE,"validated`n")
    & $script:CacheOriginalValidation $CaseDir $MonitorDir
}
'@
[IO.File]::WriteAllText($proxy,$proxyText)
$trace=Join-Path $WorkFolder 'validation-calls.txt';$assertions=0
function Assert([bool]$Pass,[string]$Message){if(-not $Pass){throw ('REPORT CACHE TEST FAILED: '+$Message)};$script:assertions++}
function Run-Report($Cache){
    if(Test-Path -LiteralPath $trace){Remove-Item -LiteralPath $trace}
    $clock=[Diagnostics.Stopwatch]::StartNew()
    & (Join-Path $tool 'Report-Performance.ps1') -Folder $data -ValidatedEvidenceCache $Cache | Out-Host
    $clock.Stop()
    $count=if(Test-Path -LiteralPath $trace){[IO.File]::ReadAllLines($trace).Count}else{0}
    return [pscustomobject]@{Calls=$count;Seconds=$clock.Elapsed.TotalSeconds;Text=[IO.File]::ReadAllText((Join-Path $data 'PERFORMANCE-REPORT.md'))}
}
$savedValidation=$env:TCB_CACHE_REAL_VALIDATION;$savedTrace=$env:TCB_CACHE_TRACE
try {
    $env:TCB_CACHE_REAL_VALIDATION=Join-Path $PSScriptRoot 'BenchValidation.ps1';$env:TCB_CACHE_TRACE=$trace
    $validation=Test-BenchHeapEvidence $case $row.MonitorFolder
    Assert $validation.Valid 'copied real evidence did not validate'
    $fingerprint=Get-BenchValidatorFingerprint $tool;$key=Get-BenchEvidenceCacheKey $row
    $cache=@{};$cache[$key]=[pscustomobject]@{ValidatorFingerprint=$fingerprint;Validation=$validation}
    $baseline=Run-Report $null;Assert ($baseline.Calls -eq 1) 'standalone report skipped independent validation'
    $hit=Run-Report $cache;Assert ($hit.Calls -eq 0 -and $hit.Text -ceq $baseline.Text) 'cache changed report bytes or failed to avoid the duplicate parse'
    $expected=@{};$expected[$index]=[pscustomobject]@{
        Keys=@($row.Key)
        Seconds=(Get-Content -LiteralPath $row.AuditPath -Raw | ConvertFrom-Json).RequestedSeconds
    }
    $strict=& (Join-Path $tool 'Report-Performance.ps1') -Folder $data -ValidatedEvidenceCache $cache -ExpectedMatrices $expected
    Assert ($strict[$index].Complete -and $strict[$index].Verified -eq 1) 'verified case did not satisfy exact completion coverage'
    Export-BenchCsvInvariant @($row,$row) $index
    $strict=& (Join-Path $tool 'Report-Performance.ps1') -Folder $data -ValidatedEvidenceCache $cache -ExpectedMatrices $expected
    Assert (-not $strict[$index].Complete -and $strict[$index].Duplicate -eq 1) 'duplicate row incorrectly satisfied completion'
    Save-Index
    $expected[$index].Keys=@($row.Key,'Uncaptured case')
    $strict=& (Join-Path $tool 'Report-Performance.ps1') -Folder $data -ValidatedEvidenceCache $cache -ExpectedMatrices $expected
    Assert (-not $strict[$index].Complete -and $strict[$index].Missing -contains 'Uncaptured case') 'missing planned case incorrectly satisfied completion'
    $expected[$index].Keys=@($row.Key)
    $expected[$index].Seconds+=60
    $strict=& (Join-Path $tool 'Report-Performance.ps1') -Folder $data -ValidatedEvidenceCache $cache -ExpectedMatrices $expected
    Assert (-not $strict[$index].Complete -and $strict[$index].Verified -eq 0) 'another measurement duration incorrectly satisfied completion'
    $expected[$index].Seconds-=60
    $empty=Run-Report @{};Assert ($empty.Calls -eq 1 -and $empty.Text -ceq $baseline.Text) 'empty/resumed cache bypassed validation'
    $cache[$key].ValidatorFingerprint='stale'
    $miss=Run-Report $cache;Assert ($miss.Calls -eq 1 -and $miss.Text -ceq $baseline.Text) 'stale validator fingerprint was reused'
    $cache[$key].ValidatorFingerprint=$fingerprint
    [IO.File]::WriteAllText($proxy,$proxyText+"`n# changed validator implementation`n")
    $miss=Run-Report $cache;Assert ($miss.Calls -eq 1) 'changed validator file was reused'
    [IO.File]::WriteAllText($proxy,$proxyText)
    $cache[$key]=[pscustomobject]@{ValidatorFingerprint=$fingerprint}
    $miss=Run-Report $cache;Assert ($miss.Calls -eq 1 -and $miss.Text -ceq $baseline.Text) 'malformed cache invalidated passing evidence instead of revalidating'
    $cache[$key]=[pscustomobject]@{ValidatorFingerprint=$fingerprint;Validation=$validation}
    $repeat=$row.Repeat;$row.Repeat='30';Save-Index
    $bad=Run-Report $cache;Assert ($bad.Calls -eq 0 -and $bad.Text.Contains('- INVALID ')) 'cached verdict bypassed indexed case identity'
    $row.Repeat=$repeat;Save-Index
    $beatsPath=Join-Path $case 'heartbeats.json';$beatsBytes=[IO.File]::ReadAllBytes($beatsPath)
    [IO.File]::AppendAllText($beatsPath,' ')
    $bad=Run-Report $cache;Assert ($bad.Calls -eq 0 -and $bad.Text.Contains('- INVALID ')) 'cached verdict bypassed raw evidence hashes'
    $strict=& (Join-Path $tool 'Report-Performance.ps1') -Folder $data -ValidatedEvidenceCache $cache -ExpectedMatrices $expected
    Assert (-not $strict[$index].Complete -and $strict[$index].Verified -eq 0) 'damaged evidence incorrectly satisfied completion'
    [IO.File]::WriteAllBytes($beatsPath,$beatsBytes)
    $summaryPath=Join-Path $row.MonitorFolder 'summary.json';$summaryBytes=[IO.File]::ReadAllBytes($summaryPath);$summaryHash=$row.SummarySha256
    $summary=Get-Content -LiteralPath $summaryPath -Raw | ConvertFrom-Json;$summary.Metrics.AppCpuCorePctTimeWeighted=999
    [IO.File]::WriteAllText($summaryPath,($summary | ConvertTo-Json -Depth 15));$row.SummarySha256=(Get-FileHash -LiteralPath $summaryPath).Hash;Save-Index
    $bad=Run-Report $cache;Assert ($bad.Calls -eq 1 -and $bad.Text.Contains('- INVALID ')) 'changed/rehashed summary reused a previous verdict'
    [IO.File]::WriteAllBytes($summaryPath,$summaryBytes);$row.SummarySha256=$summaryHash;Save-Index
    $summary=Get-Content -LiteralPath $summaryPath -Raw | ConvertFrom-Json
    $summary.Metrics.AppWorkingMB.Mean=98765;$summary.Metrics.UiPingMs.P95=12345
    [IO.File]::WriteAllText($summaryPath,($summary | ConvertTo-Json -Depth 18));$row.SummarySha256=(Get-FileHash -LiteralPath $summaryPath).Hash;Save-Index
    $recomputed=Run-Report $cache
    Assert ($recomputed.Calls -eq 1 -and $recomputed.Text -ceq $baseline.Text) 'incorrect memory or UI summary claims reached the report'
    [IO.File]::WriteAllBytes($summaryPath,$summaryBytes);$row.SummarySha256=$summaryHash;Save-Index
    $manifestPath=Join-Path $case 'evidence-sha256.txt';$manifestBytes=[IO.File]::ReadAllBytes($manifestPath);$manifestHash=$row.EvidenceManifestSha256
    $beats=Get-Content -LiteralPath $beatsPath -Raw | ConvertFrom-Json;$beats[0].Status='Failed'
    [IO.File]::WriteAllText($beatsPath,(ConvertTo-Json -InputObject $beats -Depth 10));Write-BenchEvidenceManifest $case
    $row.EvidenceManifestSha256=(Get-FileHash -LiteralPath $manifestPath).Hash;Save-Index
    $bad=Run-Report $cache;Assert ($bad.Calls -eq 1 -and $bad.Text.Contains('- INVALID ')) 'changed/rehashed raw evidence reused a previous verdict'
    [IO.File]::WriteAllBytes($beatsPath,$beatsBytes);[IO.File]::WriteAllBytes($manifestPath,$manifestBytes);$row.EvidenceManifestSha256=$manifestHash;Save-Index
    $cold=@();$warm=@()
    foreach($i in 1..3){$a=Run-Report $null;$b=Run-Report $cache;Assert ($a.Text -ceq $b.Text) 'timing run report mismatch';$cold+=$a.Seconds;$warm+=$b.Seconds}
    $coldMedian=@($cold | Sort-Object)[1];$warmMedian=@($warm | Sort-Object)[1]
    $result=[pscustomobject]@{Assertions=$assertions;Engine=$PSVersionTable.PSVersion.ToString();UncachedMedianSeconds=$coldMedian;CachedMedianSeconds=$warmMedian;SavedSecondsPerCase=($coldMedian-$warmMedian);ReportBytesIdentical=$true;AllHashesStillChecked=$true}
    [IO.File]::WriteAllText((Join-Path $WorkFolder 'cache-verification.json'),($result | ConvertTo-Json))
    $result | Format-List
} finally {$env:TCB_CACHE_REAL_VALIDATION=$savedValidation;$env:TCB_CACHE_TRACE=$savedTrace}
