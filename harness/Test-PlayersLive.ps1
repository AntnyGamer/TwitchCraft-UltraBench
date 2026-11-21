# Short real-server check of BOTH default player conditions, outside the full suite.
[CmdletBinding()]
param([string]$Source='', [string]$BenchmarkVersion='', [string]$BenchmarkServerJar='', [string]$BenchmarkJavaExe='', [string]$OutputFolder='')
$ErrorActionPreference='Stop'
if(-not $Source){$Source=Join-Path $env:USERPROFILE 'Downloads\TwitchCraft-main\TwitchCraft-main'}
if(-not $OutputFolder){$OutputFolder=Join-Path $PSScriptRoot ('Results\players-live_'+[Guid]::NewGuid().ToString('N'))}
if(Test-Path -LiteralPath $OutputFolder){throw 'Choose a NEW output folder for the live player check.'}
$OutputFolder=[IO.Path]::GetFullPath($OutputFolder)
& (Join-Path $PSScriptRoot 'Run-SyntheticBench.ps1') -Source $Source -OutputFolder (Join-Path $OutputFolder 'synthetic') -Suite AllUnique -Minutes 2 -DiagnosticMinutes 1 -SoakMinutes 30 -BuildOnly
if($LASTEXITCODE -ne 0){throw 'Instrumented build failed.'}
$failed=$false
foreach($count in @(1,2)){
    & (Join-Path $PSScriptRoot 'Run-AutoHeap.ps1') -SyntheticFolder (Join-Path $OutputFolder 'synthetic') -OutputFolder (Join-Path $OutputFolder 'autoheap') -Minutes 1 -Repeats 1 -OnlyCase ('Normal_4GB_Low_rep1_P'+$count) -BenchmarkVersion $BenchmarkVersion -BenchmarkServerJar $BenchmarkServerJar -BenchmarkJavaExe $BenchmarkJavaExe
    if($LASTEXITCODE -ne 0){$failed=$true}
}
if($failed){throw 'One or both live-player checks failed. Inspect the saved audits and player traces.'}
Write-Host ('PASS: one minute with one player, one minute with two players. Evidence: '+$OutputFolder)
