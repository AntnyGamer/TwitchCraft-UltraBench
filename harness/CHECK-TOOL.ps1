# Offline structural check for Windows PowerShell. Does not launch TwitchCraft.
Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $root 'Setup-Players.ps1')
$required = @(
    'Analyze-Matrix.ps1', 'BenchAutoHeap.cs.txt', 'BenchDiagnostics.cs.txt', 'BenchInjection.cs.txt', 'BenchUi.cs.txt',
    'CHECK-TOOL.cmd', 'CHECK-TOOL.ps1', 'Compare-Matrices.ps1', 'PROFILE-GUIDE.md',
    'READ-ME-FIRST.txt', 'Run-AutoHeap.ps1', 'Run-Everything.ps1', 'Run-Guided96.ps1', 'Run-LogCases.ps1', 'Run-SyntheticBench.ps1',
    'START-BENCHMARK.cmd', 'START-COMPARE-MATRICES.cmd', 'START-EVERYTHING.cmd', 'START-MICRO.cmd',
    'START-SYNTHETIC-QUICK.cmd', 'START-FULL-REAL-WORLD.cmd', 'TEST-PLAN.txt', 'TwitchCraftBench.ps1',
    'BenchEvidence.cs.txt','BenchLocalPath.cs.txt','BenchValidation.ps1','BenchJvmAgent.java','BenchJvmAgent.jar',
    'Build-JvmAgent.ps1','Report-Performance.ps1','Test-Regression.ps1','Test-JvmAgent.ps1','Test-ProcessCounters.ps1','Test-FailureRecovery.ps1',
    'INSTRUMENTATION.md','BenchPlayers.cs.txt','BenchPlayers.cjs','BenchPlayerValidation.ps1','Setup-Players.ps1',
    'package.json','package-lock.json','package-26.4.json','package-26.4-lock.json','Test-Players.cjs','Test-Players.ps1','Test-PlayersLive.ps1','Test-PlayersController.ps1','Test-RunRecovery.ps1','Test-Reports.ps1','Test-ReportCache.ps1','Test-Comparisons.ps1','Test-BuildRecovery.ps1','PLAYER-SIMULATION-TEST-RESULTS.txt',
    'PLAYER-RUNTIME.sha256','PLAYER-RUNTIME-SOURCES.json','START-PREFLIGHT.cmd'
)
foreach ($name in @($required | Where-Object { $_ -match '\.ps1$' })) {
    $tokens = $null
    $parseErrors = $null
    $path=Join-Path $root $name
    [void][System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors.Count -gt 0) {
        foreach ($issue in $parseErrors) { Write-Host ('PARSE ERROR in '+$name+': ' + $issue.ToString()) -ForegroundColor Red }
        throw ('PowerShell script has syntax errors: '+$name)
    }
    Write-Host ('PASS: '+$name+' parses.') -ForegroundColor Green
}
$manifest=Join-Path $root 'SHA256SUMS.txt'
if (-not (Test-Path -LiteralPath $manifest -PathType Leaf)) { throw 'Missing SHA256SUMS.txt.' }
# The old AUDIT-AND-CHANGES.md document is intentionally excluded.
if (Test-Path -LiteralPath (Join-Path $root 'AUDIT-AND-CHANGES.md') -PathType Leaf) {
    throw 'The retired audit document must not be included in the benchmark toolkit.'
}
$lines=@(Get-Content -LiteralPath $manifest)
if ($lines.Count -ne $required.Count) { throw 'Incorrect number of entries in checksum manifest.' }
$seen=@{}
foreach ($line in $lines) {
    if ($line -cnotmatch '^([0-9a-fA-F]{64})  ([^\\/]+)$') { throw ('Invalid checksum entry: '+$line) }
    $hash=$Matches[1]; $name=$Matches[2]
    if (@($required | Where-Object {$_ -ceq $name}).Count -ne 1 -or $seen.ContainsKey($name)) { throw ('Unexpected/duplicate file in checksums: '+$name) }
    $seen[$name]=$true
    $path=Join-Path $root $name
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw ('Missing file: '+$name) }
    $actual=(Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
    if ($actual -ine $hash) { throw ('SHA-256 mismatch for '+$name) }
}
# This toolkit intentionally keeps the release label at 1.0.
$monitorText=[IO.File]::ReadAllText((Join-Path $root 'TwitchCraftBench.ps1'))
if (-not $monitorText.Contains('$script:ToolVersion = ''1.0''') -or
    -not $monitorText.Contains(' TWITCHCRAFT ULTRABENCH 1.0  |')) {
    throw 'The toolkit version is fixed at 1.0; restore the version metadata.'
}
Write-Host ('PASS: '+$seen.Count+' files match their SHA-256 hashes; version fixed at 1.0.') -ForegroundColor Green
Assert-BenchPlayerBundle
Write-Host 'PASS: bundled Node.js and player modules match their SHA-256 checksums.' -ForegroundColor Green
Write-Host 'LIMIT: Syntax/hash checks do not validate a Windows run or C# compilation.' -ForegroundColor Yellow
exit 0
