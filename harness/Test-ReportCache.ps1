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
foreach($name in @('Report-Performance.ps1','BenchPlayerValidation.ps1','BenchValidation.ps1')){Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination (Join-Path $tool $name)}
$assertions=0
function Assert([bool]$Pass,[string]$Message){if(-not $Pass){throw ('REPORT CACHE TEST FAILED: '+$Message)};$script:assertions++}
function Run-Report($Cache){
    & (Join-Path $tool 'Report-Performance.ps1') -Folder $data -ValidatedEvidenceCache $Cache | Out-Host
    return [IO.File]::ReadAllText((Join-Path $data 'PERFORMANCE-REPORT.md'))
}
$validation=Test-BenchHeapEvidence $case $row.MonitorFolder
Assert $validation.Valid 'copied real evidence did not validate'
$fingerprint=Get-BenchValidatorFingerprint $tool;$key=Get-BenchEvidenceCacheKey $row
$cache=@{};$cache[$key]=[pscustomobject]@{ValidatorFingerprint=$fingerprint;Validation=$validation}
$baseline=Run-Report $null
Assert ((Run-Report $cache) -ceq $baseline) 'cache changed report output'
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
$cache[$key]=[pscustomobject]@{ValidatorFingerprint=$fingerprint;Validation=$validation}
$repeat=$row.Repeat;$row.Repeat='30';Save-Index
$bad=Run-Report $cache;Assert ($bad.Contains('- INVALID ')) 'cached verdict bypassed indexed case identity'
$row.Repeat=$repeat;Save-Index
$beatsPath=Join-Path $case 'heartbeats.json';$beatsBytes=[IO.File]::ReadAllBytes($beatsPath)
[IO.File]::AppendAllText($beatsPath,' ')
$bad=Run-Report $cache;Assert ($bad.Contains('- INVALID ')) 'cached verdict bypassed raw evidence hashes'
$strict=& (Join-Path $tool 'Report-Performance.ps1') -Folder $data -ValidatedEvidenceCache $cache -ExpectedMatrices $expected
Assert (-not $strict[$index].Complete -and $strict[$index].Verified -eq 0) 'damaged evidence incorrectly satisfied completion'
[IO.File]::WriteAllBytes($beatsPath,$beatsBytes)
$summaryPath=Join-Path $row.MonitorFolder 'summary.json';$summaryBytes=[IO.File]::ReadAllBytes($summaryPath);$summaryHash=$row.SummarySha256
$summary=Get-Content -LiteralPath $summaryPath -Raw | ConvertFrom-Json;$summary.Metrics.AppCpuCorePctTimeWeighted=999
[IO.File]::WriteAllText($summaryPath,($summary | ConvertTo-Json -Depth 15));$row.SummarySha256=(Get-FileHash -LiteralPath $summaryPath).Hash;Save-Index
$bad=Run-Report $cache;Assert ($bad.Contains('- INVALID ')) 'changed/rehashed summary reused a previous verdict'
[IO.File]::WriteAllBytes($summaryPath,$summaryBytes);$row.SummarySha256=$summaryHash;Save-Index
$summary=Get-Content -LiteralPath $summaryPath -Raw | ConvertFrom-Json
$summary.Metrics.AppWorkingMB.Mean=98765;$summary.Metrics.UiPingMs.P95=12345
[IO.File]::WriteAllText($summaryPath,($summary | ConvertTo-Json -Depth 18));$row.SummarySha256=(Get-FileHash -LiteralPath $summaryPath).Hash;Save-Index
$recomputed=Run-Report $cache
Assert ($recomputed -ceq $baseline) 'incorrect memory or UI summary claims reached the report'
[IO.File]::WriteAllBytes($summaryPath,$summaryBytes);$row.SummarySha256=$summaryHash;Save-Index
$manifestPath=Join-Path $case 'evidence-sha256.txt';$manifestBytes=[IO.File]::ReadAllBytes($manifestPath);$manifestHash=$row.EvidenceManifestSha256
$beats=Get-Content -LiteralPath $beatsPath -Raw | ConvertFrom-Json;$beats[0].Status='Failed'
[IO.File]::WriteAllText($beatsPath,(ConvertTo-Json -InputObject $beats -Depth 10));Write-BenchEvidenceManifest $case
$row.EvidenceManifestSha256=(Get-FileHash -LiteralPath $manifestPath).Hash;Save-Index
$bad=Run-Report $cache;Assert ($bad.Contains('- INVALID ')) 'changed/rehashed raw evidence reused a previous verdict'
[IO.File]::WriteAllBytes($beatsPath,$beatsBytes);[IO.File]::WriteAllBytes($manifestPath,$manifestBytes);$row.EvidenceManifestSha256=$manifestHash;Save-Index
Write-Host ('PASS: '+$assertions+' report-cache evidence assertions.')
