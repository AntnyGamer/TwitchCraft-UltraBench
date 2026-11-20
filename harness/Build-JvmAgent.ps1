# Optional reproducible agent rebuild. The ZIP already includes the Java 17 JAR.
[CmdletBinding()]
param([Parameter(Mandatory=$true)][string]$JdkHome,[string]$OutputJar='')
$ErrorActionPreference='Stop'
if(-not $OutputJar){$OutputJar=Join-Path $PSScriptRoot 'BenchJvmAgent.jar'}
$javac=Join-Path $JdkHome 'bin\javac.exe';$jar=Join-Path $JdkHome 'bin\jar.exe'
if(-not (Test-Path -LiteralPath $javac -PathType Leaf) -or -not (Test-Path -LiteralPath $jar -PathType Leaf)){throw 'A full Java 17+ JDK is required to rebuild the agent.'}
$work=Join-Path $PSScriptRoot ('work\agent-build_'+[Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($work)
[IO.File]::WriteAllText((Join-Path $work 'manifest.mf'),"Premain-Class: BenchJvmAgent`n`n",[Text.Encoding]::ASCII)
& $javac --release 17 -d $work (Join-Path $PSScriptRoot 'BenchJvmAgent.java')
if($LASTEXITCODE -ne 0){throw 'JVM agent compilation failed.'}
[IO.File]::WriteAllText((Join-Path $work 'bench-agent-source.sha256'),(Get-FileHash -LiteralPath (Join-Path $PSScriptRoot 'BenchJvmAgent.java') -Algorithm SHA256).Hash,[Text.Encoding]::ASCII)
$staged=Join-Path $work 'BenchJvmAgent.jar'
& $jar --create --file $staged --manifest (Join-Path $work 'manifest.mf') -C $work BenchJvmAgent.class -C $work bench-agent-source.sha256
if($LASTEXITCODE -ne 0){throw 'JVM agent JAR creation failed.'}
Copy-Item -LiteralPath $staged -Destination $OutputJar -Force
Write-Host 'Agent rebuilt. Regenerate SHA256SUMS.txt before running CHECK-TOOL or the suite.'
