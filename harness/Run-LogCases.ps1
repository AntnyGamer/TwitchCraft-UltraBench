# Runs the selected experiment against the installed harness, with its own build and results.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Source,
    [Parameter(Mandatory)][string]$OutputFolder,
    [Parameter(Mandatory)][ValidateSet('BuildOnly','Targeted','AllAffected','Retention','Scheduling','RegisteredCommand')][string]$Trial,
    $ServerInputs
)

Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'
$instrumented = Join-Path $OutputFolder 'instrumented'
$build = Join-Path $PSScriptRoot 'Run-SyntheticBench.ps1'
if (Test-Path -LiteralPath $instrumented) {
    $plan = Get-Content -LiteralPath (Join-Path $instrumented 'matrix-plan.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    if (-not [string]::Equals($plan.Source,$Source,[StringComparison]::OrdinalIgnoreCase)) {
        throw 'Use a new log results folder when changing the TwitchCraft source.'
    }
    & $build -ResumeFolder $instrumented -BuildOnly -PreserveBuild
} else {
    & $build -Source $Source -OutputFolder $instrumented -BuildOnly
}
if ($LASTEXITCODE -or $Trial -ieq 'BuildOnly') { exit $LASTEXITCODE }
if ($null -eq $ServerInputs) { throw 'Minecraft and Java inputs are required for this experiment.' }

$run = Join-Path $PSScriptRoot 'Run-AutoHeap.ps1'
$common = @{
    SyntheticFolder = $instrumented
    Repeats = 3
    Minutes = 2
    PlayerCounts = @(1,2)
    BenchmarkVersion = $ServerInputs.Version
    BenchmarkServerJar = $ServerInputs.Jar
    BenchmarkJavaExe = $ServerInputs.Java
    BenchmarkServerDirectory = $ServerInputs.Directory
}
switch ($Trial) {
    { $_ -in 'Targeted','AllAffected' } {
        $heaps = if ($Trial -eq 'Targeted') { @(4) } else { @(2,4,8,16) }
        $keys = @(foreach ($heap in $heaps) {
            foreach ($players in 1,2) {
                foreach ($repeat in 1..3) { "Maximum_${heap}GB_Heavy_rep${repeat}_P$players" }
            }
        })
        & $run @common -OnlyCase $keys -OutputFolder (Join-Path $OutputFolder 'maximum-heavy')
    }
    'Retention' {
        foreach ($lines in 250,5000) {
            & $run @common -OnlyCase 'Maximum_4GB_Heavy_rep1_P1' -TwitchLogLines $lines -OutputFolder (Join-Path $OutputFolder "retention-$lines")
            if ($LASTEXITCODE) { exit $LASTEXITCODE }
        }
    }
    'Scheduling' {
        & $run @common -OnlyCase 'Normal_4GB_Low_rep3_P2' -OutputFolder (Join-Path $OutputFolder 'scheduling')
    }
    'RegisteredCommand' {
        & $run @common -OnlyCase 'Normal_4GB_Low_rep1_P1' -RegisteredCommandSmoke -OutputFolder (Join-Path $OutputFolder 'registered-command')
    }
}
exit $LASTEXITCODE
