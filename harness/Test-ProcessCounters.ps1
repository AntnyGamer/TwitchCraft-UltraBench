# Independent native-process CPU/RAM calibration; not a TwitchCraft performance measurement.
[CmdletBinding()]
param([string]$WorkFolder='')
Set-StrictMode -Version 2
$ErrorActionPreference='Stop'
if(-not $WorkFolder){$WorkFolder=Join-Path $PSScriptRoot ('Results\counter-check_'+[Guid]::NewGuid().ToString('N'))}
$WorkFolder=[IO.Path]::GetFullPath($WorkFolder)
if(Test-Path -LiteralPath $WorkFolder){throw 'Counter test directory already exists.'}
[void][IO.Directory]::CreateDirectory($WorkFolder)
$project=Join-Path $WorkFolder 'CounterProbe.csproj'
[IO.File]::WriteAllText($project,'<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><OutputType>Exe</OutputType><TargetFramework>net10.0</TargetFramework><UseAppHost>true</UseAppHost><ImplicitUsings>enable</ImplicitUsings></PropertyGroup></Project>')
[IO.File]::WriteAllText((Join-Path $WorkFolder 'Program.cs'),@'
using System.Diagnostics;
byte[] memory=GC.AllocateUninitializedArray<byte>(256*1024*1024);
for(int i=0;i<memory.Length;i+=4096) memory[i]=1;
File.WriteAllText(Environment.GetEnvironmentVariable("TCB_COUNTER_READY")!,Environment.ProcessId.ToString());
var clock=Stopwatch.StartNew();
double sink=1;
using var output=File.Create(Path.Combine(Path.GetDirectoryName(Environment.GetEnvironmentVariable("TCB_COUNTER_READY"))!,"probe-io.bin"));
byte[] block=new byte[8192];double nextWrite=0;
while(clock.Elapsed.TotalSeconds<15 && !File.Exists(Environment.GetEnvironmentVariable("TCB_COUNTER_STOP"))) {
    for(int i=0;i<10000;i++) sink=Math.Sqrt(sink+i);
    if(clock.Elapsed.TotalSeconds>=nextWrite){output.Write(block);output.Flush();nextWrite+=.1;}
}
GC.KeepAlive(memory); GC.KeepAlive(sink);
'@)
& dotnet build $project -c Release --nologo '-clp:ErrorsOnly;Summary'
if($LASTEXITCODE -ne 0){throw 'Counter calibration worker compilation failed.'}
$tokens=$null;$parse=$null
$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'TwitchCraftBench.ps1'),[ref]$tokens,[ref]$parse)
foreach($name in @('Get-ProcessById','Read-ProcessSample')){
    $definitions=@($ast.FindAll({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$true))
    if($definitions.Count -ne 1){throw ('Ambiguous sampler function: '+$name)}
    . ([scriptblock]::Create($definitions[0].Extent.Text))
}
# Load the exact shipping Win32 declaration so the fractional I/O check also
# exercises the real sampler; this is not a mock of GetProcessIoCounters.
$interop=@($ast.FindAll({param($node) $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Add-Type' -and $node.Extent.Text.Contains('public static class TCBWin32')},$true))
if($interop.Count -ne 1){throw 'Ambiguous native sampler declaration.'}
. ([scriptblock]::Create($interop[0].Extent.Text))
$script:History=@{};$script:Cores=[Environment]::ProcessorCount;$script:NativeAvailable=$true
$ready=Join-Path $WorkFolder 'ready.txt';$stop=Join-Path $WorkFolder 'stop.txt'
$oldReady=$env:TCB_COUNTER_READY;$oldStop=$env:TCB_COUNTER_STOP
$worker=$null
try {
    $env:TCB_COUNTER_READY=$ready;$env:TCB_COUNTER_STOP=$stop
    $exe=Join-Path $WorkFolder 'bin\Release\net10.0\CounterProbe.exe'
    $worker=Start-Process -FilePath $exe -WorkingDirectory $WorkFolder -WindowStyle Hidden -PassThru
    $birth=$worker.StartTime.ToUniversalTime().Ticks
    $wait=[Diagnostics.Stopwatch]::StartNew()
    while(-not (Test-Path -LiteralPath $ready) -and $wait.Elapsed.TotalSeconds -lt 10){if($worker.HasExited){throw 'Counter worker exited early.'};Start-Sleep -Milliseconds 20}
    if(-not (Test-Path -LiteralPath $ready)){throw 'Counter worker never became ready.'}
    $first=Read-ProcessSample $worker.Id 0 $birth
    Start-Sleep -Seconds 2
    $second=Read-ProcessSample $worker.Id 2 $birth
    if($null -eq $first -or $null -eq $second -or $second.PrivateBytes -lt 220MB -or $second.WorkingBytes -lt 220MB){throw 'Committed/touched 256 MiB was not reflected by the actual process memory sampler.'}
    if($null -eq $second.CpuCores -or $second.CpuCores -lt 50 -or $second.CpuCores -gt 130){throw 'One CPU-bound worker thread did not produce a plausible one-core CPU reading; check background contention.'}
    $span=($second.CpuReadMonotonicTicks-$first.CpuReadMonotonicTicks)/[double][Diagnostics.Stopwatch]::Frequency
    $exact=($second.CpuTimeTicks-$first.CpuTimeTicks)/1e7/$span*100
    if([Math]::Abs($second.CpuCores-$exact) -gt .000001){throw 'Native CPU sample rate was rounded instead of preserving its cumulative-counter precision.'}
    if($null -eq $second.WriteMBs -or $second.WriteMBs -le .01 -or $second.WriteMBs -ge .3){throw 'Native 8 KiB/100 ms file writes did not retain their fractional MiB/s rate.'}
    if($null -ne (Read-ProcessSample $worker.Id 3 ($birth+1))){throw 'Sampler accepted a mismatched process birth time.'}
    $record=[pscustomobject]@{Passed=$true;TouchedMiB=256;CpuCorePct=$second.CpuCores;CpuMachinePct=$second.CpuMachine;WriteMiBPerSecond=$second.WriteMBs;PrivateMiB=$second.PrivateMB;ResidentMiB=$second.WorkingMB;PidReuseRejected=$true;FractionalRatesVerified=$true;Note='Native sampler calibration, not a TwitchCraft performance case.'}
    [IO.File]::WriteAllText((Join-Path $WorkFolder 'counter-validation.json'),($record | ConvertTo-Json))
    $record | Format-List
} finally {
    [Environment]::SetEnvironmentVariable('TCB_COUNTER_READY',$oldReady,'Process')
    [Environment]::SetEnvironmentVariable('TCB_COUNTER_STOP',$oldStop,'Process')
    if($null -ne $worker){
        [IO.File]::WriteAllText($stop,'stop')
        $worker.WaitForExit(5000) | Out-Null
        if(-not $worker.HasExited){$live=Get-Process -Id $worker.Id -ErrorAction SilentlyContinue;if($null -ne $live -and $live.StartTime.ToUniversalTime().Ticks -eq $birth){Stop-Process -Id $worker.Id -Force}}
    }
}
