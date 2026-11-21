# Fault injection against the shipping Java event writer and sampler methods.
# No Minecraft. Tests both writable and deliberately blocked event destinations.
[CmdletBinding()]
param([Parameter(Mandatory=$true)][string]$JdkHome,[string]$WorkFolder='')
$ErrorActionPreference='Stop'
if(-not $WorkFolder){$WorkFolder=Join-Path $PSScriptRoot ('Results\agent-tests_'+[Guid]::NewGuid().ToString('N'))}
if(Test-Path -LiteralPath $WorkFolder){throw 'Choose a new JVM agent test folder.'}
$WorkFolder=[IO.Path]::GetFullPath($WorkFolder);[void][IO.Directory]::CreateDirectory($WorkFolder)
$javac=Join-Path $JdkHome 'bin\javac.exe';$java=Join-Path $JdkHome 'bin\java.exe'
$agent=Join-Path $WorkFolder 'BenchJvmAgent.java';Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'BenchJvmAgent.java') -Destination $agent
$probe=Join-Path $WorkFolder 'EventWriteProbe.java'
[IO.File]::WriteAllText($probe,@'
import java.nio.file.*;
public class EventWriteProbe {
 public static void main(String[] args) throws Exception {
  Path root=Path.of(args[0]).toAbsolutePath().normalize();Files.createDirectories(root);
  Path events=root.resolve("jvm-events.jsonl");
  if(!events.startsWith(root))throw new Exception("Unsafe fixture path");
  if(Boolean.parseBoolean(args[1]))Files.createDirectory(events);
  var field=BenchJvmAgent.class.getDeclaredField("dir");field.setAccessible(true);field.set(null,root);
  var writer=BenchJvmAgent.class.getDeclaredMethod("event",String.class);writer.setAccessible(true);
  writer.invoke(null,"\"Kind\":\"GCPause\",\"StartEpochMs\":0,\"DurationMs\":10");
  writer.invoke(null,"\"Kind\":\"SamplerError\",\"Error\":\"injected fixture\"");
  var sampler=BenchJvmAgent.class.getDeclaredMethod("sample");sampler.setAccessible(true);sampler.invoke(null);
 }
}
'@)
& $javac --release 17 -d $WorkFolder $agent $probe
if($LASTEXITCODE -ne 0){throw 'Java agent test compilation failed.'}
$assertions=0
foreach($scenario in @(@{Name='writable';Blocked='false';Losses=0},@{Name='blocked';Blocked='true';Losses=2})){
    $folder=Join-Path $WorkFolder $scenario.Name
    & $java -cp $WorkFolder EventWriteProbe $folder $scenario.Blocked
    if($LASTEXITCODE -ne 0){throw 'Agent fault fixture failed to run.'}
    $sample=Get-Content -LiteralPath (Join-Path $folder 'jvm-samples.jsonl') -Raw | ConvertFrom-Json
    if($sample.SampleSchemaVersion -ne 2 -or $sample.EventWriteFailures -ne $scenario.Losses){throw ('Incorrect event-loss telemetry for '+$scenario.Name)}
    $assertions++
}
$events=@(Get-Content -LiteralPath (Join-Path $WorkFolder 'writable\jvm-events.jsonl') | ForEach-Object {$_ | ConvertFrom-Json})
if($events.Count -ne 2){throw 'Successful event writes were not retained.'};$assertions++
Write-Host ('PASS: '+$assertions+' Java event writer/sampler fault assertions (reflection fixtures are not live JFR measurements).')
