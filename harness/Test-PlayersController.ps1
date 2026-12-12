# Real controller/pipe failure paths using a local fake sidecar; no Minecraft.
[CmdletBinding()]
param([string]$WorkFolder='')
$ErrorActionPreference='Stop'
if(-not $WorkFolder){$WorkFolder=Join-Path $PSScriptRoot ('Results\controller-regression_'+[Guid]::NewGuid().ToString('N'))}
if(Test-Path -LiteralPath $WorkFolder){throw 'Choose a new controller regression folder.'}
[void][IO.Directory]::CreateDirectory($WorkFolder)
$WorkFolder=[IO.Path]::GetFullPath($WorkFolder)
foreach($name in @('BenchPlayers','BenchEvidence')){Copy-Item -LiteralPath (Join-Path $PSScriptRoot ($name+'.cs.txt')) -Destination (Join-Path $WorkFolder ($name+'.cs'))}
$fakeScript=Join-Path $WorkFolder 'sidecar.cjs'
[IO.File]::WriteAllText($fakeScript,@'
const fs=require('fs'),readline=require('readline');
const plan=JSON.parse(fs.readFileSync(process.argv[3],'utf8'));
const send=(type,more={})=>console.log(JSON.stringify({type,nonce:plan.nonce,pid:process.pid,...more}));
send('ready',{count:plan.count,version:plan.version,viewDistance:32});
readline.createInterface({input:process.stdin}).on('line',line=>{
  const c=JSON.parse(line);
  if(c.type==='arm')send('armed',{count:plan.count,protectedCount:plan.count});
  if(c.type==='stop')process.exit(0);
});
process.stdin.on('end',()=>process.exit(1));
'@)
[IO.File]::WriteAllText((Join-Path $WorkFolder 'Controller.csproj'),'<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><OutputType>Exe</OutputType><TargetFramework>net10.0</TargetFramework><Nullable>enable</Nullable><ImplicitUsings>enable</ImplicitUsings></PropertyGroup></Project>')
[IO.File]::WriteAllText((Join-Path $WorkFolder 'Program.cs'),@'
using TwitchCraft_V1;
using System.Diagnostics;
using System.Text.Json;
int assertions=0;
void Check(bool value,string message){if(!value)throw new Exception(message);assertions++;}
string root=Environment.GetEnvironmentVariable("TCB_CONTROLLER_TEST_ROOT")!;
BenchConsole? console=null;
console=new BenchConsole((command,ct)=>{
    string id=command.Split(' ')[4];
    int result=command.Contains(" run damage ",StringComparison.Ordinal)?0:1;
    console!.OnLine(id+" has "+result+" [tcb]");
    return Task.CompletedTask;
});
string nonce=new('a',32);
string eventFailure=Path.Combine(root,"event-failure");Directory.CreateDirectory(eventFailure);
Directory.CreateDirectory(Path.Combine(eventFailure,"player-events.jsonl"));
var broken=new BenchPlayers(console,eventFailure,1,nonce);
bool failedPromptly=false;
using(var timeout=new CancellationTokenSource(TimeSpan.FromSeconds(3))){
    try {await broken.StartAsync("26.3",60,false,timeout.Token);}
    catch(IOException ex){failedPromptly=ex.Message.Contains("Player event reader");}
    catch(OperationCanceledException){}
}
await broken.DisposeAsync();
Check(failedPromptly,"event writer failure was hidden until startup timeout");
Check(!broken.Graceful,"failed event writer was marked graceful");
string stderrFailure=Path.Combine(root,"stderr-failure");Directory.CreateDirectory(stderrFailure);
Directory.CreateDirectory(Path.Combine(stderrFailure,"player-stderr.txt"));
var late=new BenchPlayers(console,stderrFailure,1,nonce);
using(var timeout=new CancellationTokenSource(TimeSpan.FromSeconds(5)))await late.StartAsync("26.3",60,false,timeout.Token);
await late.DisposeAsync();
Check(!late.Graceful,"late stderr writer failure was hidden by an early success verdict");
using var summary=JsonDocument.Parse(File.ReadAllText(Path.Combine(stderrFailure,"player-summary.json")));
Check(summary.RootElement.GetProperty("Error").GetString()!.Contains("Player error reader"),"missing late stderr error evidence");
Console.WriteLine($"PASS: {assertions} real controller/pipe failure assertions.");
'@)
$names=@('TCB_PLAYER_NODE','TCB_PLAYER_SCRIPT','TCB_CONTROLLER_TEST_ROOT')
$saved=@{};foreach($name in $names){$saved[$name]=[Environment]::GetEnvironmentVariable($name,'Process')}
try {
    $env:TCB_PLAYER_NODE=(Get-Command node -ErrorAction Stop).Source
    $env:TCB_PLAYER_SCRIPT=$fakeScript
    $env:TCB_CONTROLLER_TEST_ROOT=$WorkFolder
    & dotnet run --project (Join-Path $WorkFolder 'Controller.csproj') -c Release
    if($LASTEXITCODE -ne 0){throw 'Controller failure regression did not pass.'}
} finally {foreach($name in $names){[Environment]::SetEnvironmentVariable($name,$saved[$name],'Process')}}
