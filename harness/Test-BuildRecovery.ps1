# Atomic plan publication tests; optional real SDK rebuild check.
[CmdletBinding()]
param([string]$WorkFolder='',[string]$Source='')
$ErrorActionPreference='Stop'
if(-not $WorkFolder){$WorkFolder=Join-Path $PSScriptRoot ('Results\build-recovery_'+[Guid]::NewGuid().ToString('N'))}
if(Test-Path -LiteralPath $WorkFolder){throw 'Choose a new build recovery directory.'}
[void][IO.Directory]::CreateDirectory($WorkFolder);$WorkFolder=[IO.Path]::GetFullPath($WorkFolder)
$tokens=$null;$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'Run-SyntheticBench.ps1'),[ref]$tokens,[ref]$errors)
foreach($name in @('Assert-SyntheticDestinationSafe','New-SyntheticPlanFolder')){
    $def=@($ast.FindAll({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name},$true))[0]
    . ([scriptblock]::Create($def.Extent.Text))
}
$assertions=0
function Assert([bool]$Condition,[string]$Message){if(-not $Condition){throw ('BUILD RECOVERY FAILED: '+$Message)};$script:assertions++}
$original=Join-Path $WorkFolder ('source-'+[char]0x00e9);[void][IO.Directory]::CreateDirectory($original)
$plan=@{Suite='AllUnique';Repeats=3;BaseMinutes=2;DiagnosticMinutes=1;SoakMinutes=30;Source=$original;CreatedUtc=[DateTime]::UtcNow.ToString('o')}
$first=Join-Path $WorkFolder 'published'
New-SyntheticPlanFolder $first $original $plan
$decoded=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $first 'matrix-plan.json') -Raw | ConvertFrom-Json
Assert ($decoded.Source -ceq $original) 'published plan lost Unicode source characters'
$before=(Get-FileHash -LiteralPath (Join-Path $first 'matrix-plan.json')).Hash
$rejected=$false;try{New-SyntheticPlanFolder $first $original $plan}catch{$rejected=$true}
Assert ($rejected -and (Get-FileHash -LiteralPath (Join-Path $first 'matrix-plan.json')).Hash -ceq $before) 'existing plan was overwritten'
$trailing=(Join-Path $WorkFolder 'trailing')+[IO.Path]::DirectorySeparatorChar
New-SyntheticPlanFolder $trailing $original $plan
Assert (Test-Path -LiteralPath (Join-Path $trailing 'matrix-plan.json')) 'trailing path separator broke atomic publication'
$rejected=$false;try{New-SyntheticPlanFolder ([IO.Path]::GetPathRoot($WorkFolder)) $original $plan}catch{$rejected=$true}
Assert $rejected 'filesystem root was accepted as a benchmark result'
if($Source){
    $build=Join-Path $WorkFolder 'real-build'
    & (Join-Path $PSScriptRoot 'Run-SyntheticBench.ps1') -Source $Source -Suite AllUnique -Minutes 2 -DiagnosticMinutes 1 -SoakMinutes 30 -OutputFolder $build -BuildOnly
    Assert ($LASTEXITCODE -eq 0) 'initial isolated build failed'
    $planHash=(Get-FileHash -LiteralPath (Join-Path $build 'matrix-plan.json')).Hash
    $app=Join-Path $build 'app\TwitchCraft.exe'
    $appHash=(Get-FileHash -LiteralPath $app).Hash
    Move-Item -LiteralPath (Join-Path $build 'instrumented-build-fingerprint.json') -Destination (Join-Path $build 'interrupted-fingerprint.json')
    & (Join-Path $PSScriptRoot 'Run-SyntheticBench.ps1') -Suite AllUnique -Minutes 2 -DiagnosticMinutes 1 -SoakMinutes 30 -ResumeFolder $build -BuildOnly -PreserveBuild
    Assert ($LASTEXITCODE -ne 0 -and (Get-FileHash -LiteralPath $app).Hash -ceq $appHash) 'a protected build was replaced after its fingerprint went missing'
    & (Join-Path $PSScriptRoot 'Run-SyntheticBench.ps1') -Suite AllUnique -Minutes 2 -DiagnosticMinutes 1 -SoakMinutes 30 -ResumeFolder $build -BuildOnly
    Assert ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath (Join-Path $build 'instrumented-build-fingerprint.json'))) 'interrupted initial build could not recover'
    Assert ((Get-FileHash -LiteralPath (Join-Path $build 'matrix-plan.json')).Hash -ceq $planHash) 'rebuild changed immutable plan'
    Assert (-not (Test-Path -LiteralPath (Join-Path $build 'synthetic-matrix.csv'))) 'build-only recovery unexpectedly ran performance cases'
}
Write-Host ('PASS: '+$assertions+' atomic initialization/build recovery assertions.')
