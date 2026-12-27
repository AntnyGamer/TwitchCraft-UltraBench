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
# Exercise the actual volume API and deterministic capacity boundaries without
# filling the host. Scope the simulated free-space reader to this block.
Assert ((Get-BenchFreeBytes $WorkFolder) -gt 0) 'could not read results volume'
$oldReserve=$env:TCB_MIN_FREE_MIB
try {
    $env:TCB_MIN_FREE_MIB='128'
    & {
        function Get-BenchFreeBytes([string]$Folder){return 129MB}
        Assert ((Assert-BenchSpace $WorkFolder 1MB) -eq 129MB) 'exact space boundary rejected'
        $paused=$false
        try {[void](Assert-BenchSpace $WorkFolder (1MB+1))}
        catch {$paused=(Test-BenchStorageError $_.Exception) -and $_.Exception.Message.Contains('Low space')}
        Assert $paused 'insufficient capacity did not request a pause'
    }
} finally {$env:TCB_MIN_FREE_MIB=$oldReserve}
$paused=$false
try {Assert-BenchEvidenceExit 74 $WorkFolder} catch {$paused=Test-BenchStorageError $_.Exception}
Assert $paused 'missing diagnostics prevented an evidence write pause'
Assert (-not (Test-BenchStorageError ([Exception]::new('workload failed')))) 'ordinary failure misclassified as disk failure'

$beats=@(@{AtMs=50;GameTick=100},@{AtMs=1550;GameTick=115},@{AtMs=2050;GameTick=125})
Assert ((Get-BenchMeanTps $beats) -eq 12.5) 'Uneven 1.5s and 0.5s intervals must be weighted by elapsed time'
Assert ($null -eq (Get-BenchMeanTps @($beats[0]))) 'One heartbeat cannot establish TPS'
$queries=@(foreach($beat in $beats){[pscustomobject]@{Kind='Heartbeat';Command='time query gametime';Status='Executed';TimeBasis='Measured';AckMs=$beat.AtMs;Result=$beat.GameTick}})
$queries[-1].Kind='Boundary'
Assert-BenchHeartbeatEvidence $beats $queries
$queries[1].Result++
$rejected=$false
try {Assert-BenchHeartbeatEvidence $beats $queries} catch {$rejected=$true}
Assert $rejected 'A changed game-time command result was accepted'
function Json($Value,[string]$Path){[IO.File]::WriteAllText($Path,(ConvertTo-Json -InputObject $Value -Depth 15))}
function Dist([double]$Mean,[int]$Count=10){return @{Count=$Count;Mean=$Mean;P50=$Mean;P95=$Mean;P99=$Mean;Max=$Mean}}
$tool=Join-Path $WorkFolder 'format-tool';[void][IO.Directory]::CreateDirectory($tool)
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Analyze-Matrix.ps1') -Destination $tool
$stub=@'
. $env:TCB_REPORT_VALIDATION
# Synthetic grouping fixtures stub acceptance; they are not performance evidence.
function Test-SavedSyntheticCase($Row,[string]$MatrixFolder){return $true}
'@
[IO.File]::WriteAllText((Join-Path $tool 'BenchValidation.ps1'),$stub)
# Exercise the real report entry point: invalid and duplicate rows must not satisfy a plan.
$data=Join-Path $WorkFolder 'report-data';[void][IO.Directory]::CreateDirectory($data)
$matrix=Join-Path $data 'autoheap-matrix.csv'
$row=[pscustomobject]@{Key='failed-case';ValidRun='False';Reason='fixture failure';AuditPath=''}
Export-BenchCsvInvariant @($row,$row) $matrix
$expected=@{};$expected[$matrix]=@{Keys=@('failed-case','missing-case');Seconds=60}
$status=& (Join-Path $PSScriptRoot 'Report-Performance.ps1') -Folder $data -ExpectedMatrices $expected
Assert (-not $status[$matrix].Complete -and $status[$matrix].Verified -eq 0 -and $status[$matrix].Duplicate -eq 1) 'invalid or duplicate evidence satisfied completion'
Assert (Test-Path -LiteralPath (Join-Path $data 'PERFORMANCE-REPORT.md')) 'report not written'
$saved=$env:TCB_REPORT_VALIDATION
try {
    $env:TCB_REPORT_VALIDATION=Join-Path $PSScriptRoot 'BenchValidation.ps1'
    $duplicate=Join-Path $WorkFolder 'duplicate-synthetic.csv'
    $synthetic=[pscustomobject]@{Profile='Normal';Window='Visible';Workload='Idle';RequestedSeconds=60;Repeat=1;ValidRun='True'}
    @($synthetic,$synthetic) | Export-Csv -LiteralPath $duplicate -NoTypeInformation
    $beforePreference=$ErrorActionPreference
    try {
        $ErrorActionPreference='Continue'
        & $ReportShell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $tool 'Analyze-Matrix.ps1') -MatrixPath $duplicate 2>&1 | Out-Null
        $duplicateExit=$LASTEXITCODE
    } finally {$ErrorActionPreference=$beforePreference}
    Assert ($duplicateExit -ne 0) 'synthetic duplicate rows were accepted as independent repetitions'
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
} finally {$env:TCB_REPORT_VALIDATION=$saved}
if($SpikeMatrix){
    $native=Join-Path $WorkFolder 'verified-spike-report';[void][IO.Directory]::CreateDirectory($native)
    Copy-Item -LiteralPath $SpikeMatrix -Destination (Join-Path $native 'chat-spike-matrix.csv')
    & $ReportShell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Report-Performance.ps1') -Folder $native
    Assert ($LASTEXITCODE -eq 0) 'verified live spike report failed on Windows PowerShell'
    $text=[IO.File]::ReadAllText((Join-Path $native 'PERFORMANCE-REPORT.md'))
    Assert ($text -notmatch 'INVALID/MISSING|No valid Minecraft') 'valid live spikes were excluded'
}
Write-Host ('PASS: '+$assertions+' reporting assertions (synthetic fixtures are not performance measurements).')
