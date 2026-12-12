# Shared read-only evidence validation. Windows PowerShell 5.1 and PowerShell 7.
Set-StrictMode -Version 2
. (Join-Path $PSScriptRoot 'BenchPlayerValidation.ps1')
function Resolve-BenchJavaExecutable([string]$Configured) {
    if([string]::IsNullOrWhiteSpace($Configured)){return ''}
    $launcher=$Configured
    if($launcher -match '[\\/]Oracle[\\/]Java[\\/]javapath[\\/]javaw?\.exe$'){
        $registry='HKLM:\SOFTWARE\JavaSoft\JDK'
        $current=Get-ItemProperty -LiteralPath $registry -ErrorAction SilentlyContinue
        if($null -ne $current -and $current.PSObject.Properties['CurrentVersion']){
            $jdk=Get-ItemProperty -LiteralPath (Join-Path $registry $current.CurrentVersion) -ErrorAction SilentlyContinue
            if($null -ne $jdk -and $jdk.PSObject.Properties['JavaHome'] -and $jdk.JavaHome){
                $console=Join-Path $jdk.JavaHome 'bin\java.exe'
                if(Test-Path -LiteralPath $console -PathType Leaf){return $console}
            }
        }
    }
    if([IO.Path]::GetFileName($launcher) -ieq 'javaw.exe'){
        $directory=Split-Path -Parent $launcher
        if($directory){
            $console=Join-Path $directory 'java.exe'
            if(Test-Path -LiteralPath $console -PathType Leaf){return $console}
        }
    }
    return $launcher
}
function Enter-BenchRunLock([string]$Path,[string]$Message) {
    try {return [IO.File]::Open($Path,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)}
    catch {throw $Message}
}
function Enter-BenchMachineLock {
    # A master and its in-process stages may acquire the mutex recursively.
    # Independent launches from other copies would contend for shared resources.
    $mutex=[Threading.Mutex]::new($false,'Global\TwitchCraft.UltraBench.Measurement')
    try {
        try {$acquired=$mutex.WaitOne(0)}
        catch [Threading.AbandonedMutexException] {$acquired=$true}
        if(-not $acquired){throw 'Another TwitchCraft UltraBench run is active on this PC. No measurements started.'}
        return $mutex
    } catch {$mutex.Dispose();throw}
}
function Exit-BenchMachineLock([Threading.Mutex]$Mutex) {
    if($null -eq $Mutex){return}
    try {$Mutex.ReleaseMutex()} finally {$Mutex.Dispose()}
}
function Publish-BenchCheckpoint([string]$Temporary,[string]$Destination) {
    if([IO.File]::Exists($Destination)){
        [IO.File]::Replace($Temporary,$Destination,[NullString]::Value)
    } else {
        [IO.File]::Move($Temporary,$Destination)
    }
}
function Get-BenchConfigField($Object,[string]$Name) {
    if($null -ne $Object -and $Object.PSObject.Properties[$Name]){return $Object.$Name}
}
function Get-BenchLocalPath([string]$Path) {
    if(-not $Path){return}
    $Path=[Environment]::ExpandEnvironmentVariables($Path.Trim().Trim('"'))
    if($Path -match '^[a-zA-Z]:[\\/]'){
        try {return [IO.Path]::GetFullPath($Path)} catch {}
    }
}
function Get-BenchJavaCandidates([string]$Configured) {
    if($Configured){$Configured}
    foreach($scope in @('Process','User','Machine')){
        $homePath=Get-BenchLocalPath ([Environment]::GetEnvironmentVariable('JAVA_HOME',$scope))
        if($homePath){Join-Path $homePath 'bin\java.exe'}
        foreach($part in ([Environment]::GetEnvironmentVariable('Path',$scope) -split ';')){
            $pathRoot=Get-BenchLocalPath $part
            if($pathRoot){Join-Path $pathRoot 'java.exe'}
        }
    }
    foreach($basePath in @($env:ProgramW6432,$env:ProgramFiles,($env:LOCALAPPDATA+'\Programs'))){
        if(-not $basePath){continue}
        foreach($vendor in @('Java','Eclipse Adoptium','Microsoft','BellSoft','Zulu','Amazon Corretto','Semeru','Oracle','AdoptOpenJDK')){
            $vendorPath=Join-Path $basePath $vendor
            Join-Path $vendorPath 'bin\java.exe'
            foreach($install in @(Get-ChildItem -LiteralPath $vendorPath -Directory -ErrorAction SilentlyContinue)){
                Join-Path $install.FullName 'bin\java.exe'
            }
        }
    }
    foreach($registry in @('HKLM:\SOFTWARE\JavaSoft\JDK','HKCU:\SOFTWARE\JavaSoft\JDK')){
        foreach($key in @(Get-ChildItem -LiteralPath $registry -ErrorAction SilentlyContinue)){
            $install=Get-ItemProperty -LiteralPath $key.PSPath -Name JavaHome -ErrorAction SilentlyContinue
            if($install -and $install.JavaHome){Join-Path $install.JavaHome 'bin\java.exe'}
        }
    }
}
function Test-BenchJavaRuntime([string]$Path,[int]$Major) {
    $start=[Diagnostics.ProcessStartInfo]::new($Path,'-XshowSettings:properties -version')
    $start.UseShellExecute=$false
    $start.CreateNoWindow=$true
    $start.RedirectStandardOutput=$true
    $start.RedirectStandardError=$true
    $probe=$null
    try {
        $probe=[Diagnostics.Process]::Start($start)
        $stdout=$probe.StandardOutput.ReadToEndAsync()
        $stderr=$probe.StandardError.ReadToEndAsync()
        if(-not $probe.WaitForExit(5000)){$probe.Kill();return $false}
        if(-not $stdout.Wait(1000) -or -not $stderr.Wait(1000)){return $false}
        $properties=$stderr.Result+"`n"+$stdout.Result
        return ($probe.ExitCode -eq 0 -and $properties -match "(?m)^\s*java\.version\s*=\s*$Major(?:[.+\s-]|$)" -and
            $properties -match '(?m)^\s*os\.arch\s*=\s*(?:amd64|x86_64)\s*$')
    } catch {return $false}
    finally {if($null -ne $probe){$probe.Dispose()}}
}
function Find-BenchJava([string]$Configured,[int]$Major,[switch]$Explicit) {
    $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    return (& {
        if($Explicit){$Configured}
        else {Get-BenchJavaCandidates $Configured}
    } | ForEach-Object {
        $path=Get-BenchLocalPath $_
        if(-not $path){return}
        $path=Resolve-BenchJavaExecutable $path
        if(-not $seen.Add($path) -or -not [IO.File]::Exists($path) -or [IO.Path]::GetFileName($path) -ine 'java.exe'){return}
        # Most installed JDKs advertise their version without starting a JVM.
        $bin=[IO.Path]::GetDirectoryName($path)
        if([IO.Path]::GetFileName($bin) -ieq 'bin'){
            $release=Join-Path ([IO.Path]::GetDirectoryName($bin)) 'release'
            try {
                if([IO.File]::Exists($release) -and [IO.File]::ReadAllText($release) -match '(?m)^JAVA_VERSION="(\d+)\.' -and [int]$Matches[1] -ne $Major){return}
            } catch {}
        }
        if(Test-BenchJavaRuntime $path $Major){$path}
    } | Select-Object -First 1)
}
function Read-BenchJarMetadata($Archive,[string]$Name) {
    $entry=$Archive.GetEntry($Name)
    if($null -eq $entry -or $entry.Length -gt 16KB){return}
    $reader=[IO.StreamReader]::new($entry.Open())
    try {return $reader.ReadToEnd()} finally {$reader.Dispose()}
}
function Get-BenchServerJarInfo([string]$Path) {
    $file=$null;$archive=$null
    try {
        $file=[IO.File]::OpenRead($Path)
        $archive=[IO.Compression.ZipArchive]::new($file,[IO.Compression.ZipArchiveMode]::Read,$true)
        if((Read-BenchJarMetadata $archive 'META-INF/MANIFEST.MF') -notmatch '(?m)^Main-Class: net\.minecraft\.bundler\.Main\r?$'){return}
        $versions=Read-BenchJarMetadata $archive 'META-INF/versions.list'
        if($versions -notmatch '^\s*[0-9a-f]{64}\t((?:1|26)\.\d+(?:\.\d+)?)\t([^\s]+)\s*$'){return}
        $version=$Matches[1]
        $nestedJar=$archive.GetEntry('META-INF/versions/'+$Matches[2])
        if($null -eq $nestedJar -or $nestedJar.Length -le 0){return}
        $metadata=Read-BenchJarMetadata $archive 'version.json' | ConvertFrom-Json
        if((Get-BenchConfigField $metadata 'id') -cne $version){return}
        $major=Get-BenchConfigField $metadata 'java_version'
        if(-not $major){
            $major=if($version -match '^26\.'){25}
                elseif([version]$version -ge [version]'1.20.5'){21}
                else {17}
        }
        if([string]$major -notmatch '^(17|21|25)$'){return}
        return [pscustomobject]@{Version=$version;JavaMajor=[int]$major}
    } catch {}
    finally {
        if($null -ne $archive){$archive.Dispose()}
        if($null -ne $file){$file.Dispose()}
    }
}
function Test-BenchAcceptedEula([string]$Directory) {
    $eula=Join-Path $Directory 'eula.txt'
    try {
        if(-not [IO.File]::Exists($eula) -or ([IO.FileInfo]::new($eula)).Length -gt 64KB){return $false}
        $document=[IO.File]::ReadAllText($eula)
        $entries=[regex]::Matches($document,'(?im)^[ \t]*eula(?:[ \t]*[=:][ \t]*|[ \t]+)(.*)\r?$')
        return ($entries.Count -eq 1 -and $entries[0].Groups[1].Value.Trim() -ieq 'true')
    } catch {return $false}
}
function Get-BenchServerSearchFolders([string]$ConfiguredDirectory,[string]$ConfiguredJar,[string]$DefaultDirectory) {
    if($ConfiguredDirectory){$ConfiguredDirectory}
    if($ConfiguredJar){[IO.Path]::GetDirectoryName($ConfiguredJar)}
    $DefaultDirectory
    if($env:APPDATA){Join-Path $env:APPDATA '.minecraft\server'}
    $roots=@($env:TCB_LAUNCHER_DIRECTORY)
    if($env:USERPROFILE){
        $roots+=@('Downloads','Desktop','Documents') | ForEach-Object {Join-Path $env:USERPROFILE $_}
    }
    foreach($searchRoot in $roots | Where-Object {$_} | Select-Object -Unique){
        $searchRoot
        Join-Path $searchRoot 'MCServer'
        foreach($child in @(Get-ChildItem -LiteralPath $searchRoot -Directory -ErrorAction SilentlyContinue)){
            if(($child.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0){continue}
            if($child.Name -match '(?i)twitchcraft|minecraft|^(mc|java)[ _-]*server|^server$'){
                $child.FullName
                Join-Path $child.FullName 'MCServer'
            }
        }
    }
}
function Get-BenchServerSetupHelp([string]$Reason) {
    return @"
$Reason

Set up Minecraft in the regular TwitchCraft app
1. Install the Windows x64 JDK for the version you want. TwitchCraft uses JDK 21 for Minecraft 1.20.5 through 1.21.11 and JDK 25 for Minecraft 26.3 and 26.4 in UltraBench.
   Oracle Windows x64 Installer: https://www.oracle.com/java/technologies/downloads/
2. Extract the TwitchCraft app release ZIP, keeping the files together, and open TwitchCraft.exe from the extracted folder.
3. In Setup, choose your Minecraft version and enter your Twitch channel. Leave the bind IP at its default. Click Authorize Twitch and finish approval in your browser using the bot account.
4. Click Start on the Setup screen. If Verification asks to verify the selected server JAR, click Yes. TwitchCraft prepares the JAR and EULA in its MCServer folder during this step.
5. Wait for the Start screen, close TwitchCraft, then reopen UltraBench and choose your benchmark again.

If you already have a server in a custom folder, give UltraBench its folder in PowerShell:
  & '.\TwitchCraft-UltraBench.exe' --full -BenchmarkServerDirectory 'C:\path\to\server'
Keep that server's JAR and its already accepted eula.txt together. UltraBench checks the EULA acceptance already on disk.
"@
}
function Resolve-BenchServerInputs([string]$Version,[string]$ServerJar,[string]$JavaExe,[string]$Directory,[switch]$VerifyRuntime) {
    if($Version -match '^26\.1(?:\.0)?
    if($ServerJar){$ServerJar=[IO.Path]::GetFullPath($ServerJar)}
    if($Directory){$Directory=[IO.Path]::GetFullPath($Directory)}
    if($JavaExe){$JavaExe=[IO.Path]::GetFullPath($JavaExe)}
    # In-process stages receive the complete selection verified by the master.
    # They still check EULA, isolation, hashes and the actual JVM independently.
    if($Version -and $ServerJar -and $JavaExe -and $Directory -and -not $VerifyRuntime){
        return [pscustomobject]@{Directory=$Directory;Version=$Version;Jar=$ServerJar;Java=$JavaExe}
    }
    $defaultDirectory=''
    $server=$null
    if($env:APPDATA){
        $appFolder=Join-Path $env:APPDATA 'TwitchCraft'
        $defaultDirectory=Join-Path $appFolder 'MCServer'
        $configFile=Join-Path $appFolder 'config.json'
        if([IO.File]::Exists($configFile)){
            try {$server=Get-BenchConfigField ([IO.File]::ReadAllText($configFile) | ConvertFrom-Json) 'Server'}
            catch {Write-Warning 'TwitchCraft saved settings could not be read. Searching for an existing local server.'}
        }
    }
    $savedDirectory=Get-BenchLocalPath (Get-BenchConfigField $server 'ServerDirectory')
    $savedJar=Get-BenchLocalPath (Get-BenchConfigField $server 'JarPath')
    $preferredVersion=$Version
    if(-not $preferredVersion -and -not $Directory){$preferredVersion=Get-BenchConfigField $server 'MinecraftVersion'}
    $preferredVersion=$preferredVersion -replace '^(26\.\d+)\.0
    $configuredJava=Get-BenchConfigField (Get-BenchConfigField $server 'Java') 'ExecutablePath'
    Add-Type -AssemblyName System.IO.Compression
    $folders=if($Directory){@($Directory)}
        elseif($ServerJar){@([IO.Path]::GetDirectoryName($ServerJar),$savedDirectory,$defaultDirectory)}
        else {Get-BenchServerSearchFolders $savedDirectory $savedJar $defaultDirectory}
    $retiredVersionFound=$false
    $eulaMissing=$null
    $jdkMissing=$null
    $javaByMajor=@{}
    foreach($folder in $folders | Where-Object {$_} | Select-Object -Unique){
        if(-not [IO.Directory]::Exists($folder)){continue}
        $jars=if($ServerJar){@($ServerJar)}
            else {
                if($savedJar -and [IO.Path]::GetDirectoryName($savedJar) -ieq $folder){$savedJar}
                Get-ChildItem -LiteralPath $folder -Filter '*.jar' -File -ErrorAction SilentlyContinue |
                    Where-Object {$_.Name -match '^(?:twitchcraft-server|minecraft[_-]server|server)(?:[-_.][\d.]+)?\.jar$'} |
                    Sort-Object Name | ForEach-Object {$_.FullName}
            }
        foreach($jar in $jars | Select-Object -Unique){
            if(-not [IO.File]::Exists($jar)){continue}
            $info=Get-BenchServerJarInfo $jar
            if(-not $info -or ($preferredVersion -and $info.Version -cne $preferredVersion)){continue}
            if($info.Version -match '^26\.1(?:\.0)?
            if(-not (Test-BenchAcceptedEula $folder)){
                if(-not $eulaMissing){$eulaMissing=Join-Path $folder 'eula.txt'}
                continue
            }
            if(-not $javaByMajor.ContainsKey($info.JavaMajor)){
                $javaByMajor[$info.JavaMajor]=if($JavaExe){Find-BenchJava $JavaExe $info.JavaMajor -Explicit}
                    else {Find-BenchJava $configuredJava $info.JavaMajor}
            }
            $java=$javaByMajor[$info.JavaMajor]
            if(-not $java){
                if(-not $jdkMissing){
                    $jdkMissing="Minecraft $($info.Version) at $jar needs the Windows x64 JDK $($info.JavaMajor)."
                    if($JavaExe){$jdkMissing+=" The selected Java executable did not pass its version and architecture check: $JavaExe"}
                    $jdkMissing+="`nThe server JAR and accepted EULA were found. Install JDK $($info.JavaMajor) using Oracle's Windows x64 Installer, then reopen UltraBench."
                }
                continue
            }
            Write-Host ("Minecraft $($info.Version) JAR: $jar") -ForegroundColor Cyan
            Write-Host ("Accepted EULA: "+(Join-Path $folder 'eula.txt')) -ForegroundColor Cyan
            Write-Host ("Java $($info.JavaMajor) x64: $java") -ForegroundColor Cyan
            return [pscustomobject]@{Directory=$folder;Version=$info.Version;Jar=$jar;Java=$java}
        }
    }
    if($retiredVersionFound -and -not $jdkMissing -and -not $eulaMissing){throw 'Minecraft 26.1 is no longer supported by UltraBench. Select Minecraft 26.3 or 26.4.'}
    if($jdkMissing){throw ($jdkMissing+"`nhttps://www.oracle.com/java/technologies/downloads/")}
    $reason=if($eulaMissing){"Minecraft server JAR found. An accepted Minecraft EULA is needed at $eulaMissing."}
        elseif($ServerJar){"The selected JAR could not be read as a Minecraft $Version server: $ServerJar"}
        elseif($preferredVersion){"No matching Minecraft $preferredVersion server JAR was found for the saved TwitchCraft version."}
        else {'No usable Minecraft server JAR was found in the setup locations.'}
    throw (Get-BenchServerSetupHelp $reason)
}
function Test-BenchHeapRowIdentity($Row,$audit,$summary) {
    try {
        if([string]$Row.Repeat -cnotmatch '^(?:[1-9]|[12][0-9]|30)$'){return $false}
        if(($audit.PhaseMode -ceq 'FourPhase' -or ($audit.LocalIRCPath -and -not $audit.ChatSpikeRecovery)) -and [string]$Row.Repeat -cne '1'){return $false}
        $key=if($audit.ChatSpikeRecovery){'ChatSpike_rep'+$Row.Repeat}elseif($audit.LocalIRCPath){'LOCAL_SYNTHETIC_IRC_PATH'}elseif($audit.PhaseMode -eq 'FourPhase'){'AUTOMATED_FOUR_PHASE_MINECRAFT'}else{$audit.Profile+'_'+$audit.HeapGB+'GB_'+$audit.Workload+'_rep'+$Row.Repeat}
        if($audit.SchemaVersion -eq 5){$key+='_P'+$audit.PlayerCount;if([string]$Row.PlayerCount -cne [string]$audit.PlayerCount){return $false}}
        return ($Row.Key -ceq $key -and $summary.Scenario -ceq $key -and $Row.Profile -ceq $audit.Profile -and
            [string]$Row.HeapGB -ceq [string]$audit.HeapGB -and $Row.Workload -ceq $audit.Workload -and
            [string]$Row.AppPid -ceq [string]$summary.AppProcessId -and [string]$Row.AppStartUtcTicks -ceq [string]$summary.AppProcessStartUtcTicks -and
            $Row.JavaStamp -ceq ([string]$audit.JavaPid+'_'+[string]$audit.JavaStartUtcTicks))
    } catch {return $false}
}
function Export-BenchCsvInvariant($Objects,[string]$Path) {
    $previous=[Threading.Thread]::CurrentThread.CurrentCulture
    try {
        [Threading.Thread]::CurrentThread.CurrentCulture=[Globalization.CultureInfo]::InvariantCulture
        $Objects | Export-Csv -LiteralPath $Path -NoTypeInformation -Encoding UTF8
    } finally {[Threading.Thread]::CurrentThread.CurrentCulture=$previous}
}
function Get-BenchMinecraftCases([int[]]$Counts,[int]$Repeats,[string]$Mode) {
    foreach($count in $Counts) {
        switch($Mode) {
            'FourPhase' {
                [pscustomobject]@{Key="AUTOMATED_FOUR_PHASE_MINECRAFT_P$count";Profile='Normal';HeapGB=4;Load='FourPhase';Repeat=1;PlayerCount=$count}
            }
            'LocalPath' {
                [pscustomobject]@{Key="LOCAL_SYNTHETIC_IRC_PATH_P$count";Profile='Normal';HeapGB=4;Load='Low';Repeat=1;PlayerCount=$count}
            }
            'ChatSpike' {
                foreach($repeat in 1..$Repeats) {
                    [pscustomobject]@{Key="ChatSpike_rep${repeat}_P$count";Profile='Normal';HeapGB=4;Load='ChatSpike';Repeat=$repeat;PlayerCount=$count}
                }
            }
            'HeapMatrix' {
                foreach($repeat in 1..$Repeats) {
                    foreach($profile in @('Minimum','LowResource','Normal','Maximum')) {
                        foreach($heap in @(2,4,8,16)) {
                            foreach($load in @('Low','Normal','Heavy')) {
                                [pscustomobject]@{Key="${profile}_${heap}GB_${load}_rep${repeat}_P$count";Profile=$profile;HeapGB=$heap;Load=$load;Repeat=$repeat;PlayerCount=$count}
                            }
                        }
                    }
                }
            }
            default {throw "Unknown Minecraft benchmark mode: $Mode"}
        }
    }
}

function Get-BenchAppMonitorMetrics($Samples) {
    $resident=New-Object 'System.Collections.Generic.List[double]'
    $private=New-Object 'System.Collections.Generic.List[double]'
    $ui=New-Object 'System.Collections.Generic.List[double]'
    $observed=0
    $unresponsive=0
    foreach($sample in $Samples) {
        foreach($counter in @(@{Name='AppWorkingBytes';Values=$resident},@{Name='AppPrivateBytes';Values=$private})) {
            $bytes=Get-BenchFiniteNumber $sample.($counter.Name) $counter.Name
            if($bytes -le 0 -or $bytes -ne [Math]::Floor($bytes)){throw 'Invalid raw TwitchCraft memory counter.'}
            $counter.Values.Add($bytes/1MB)
        }
        switch -CaseSensitive ([string]$sample.UiResponsive) {
            'True' {
                $observed++
                $ms=Get-BenchFiniteNumber $sample.UiPingMs 'WM_NULL response time'
                if($ms -lt 0){throw 'Negative WM_NULL response time.'}
                $ui.Add($ms)
            }
            'False' {$observed++;$unresponsive++}
            '' {}
            default {throw 'Unknown WM_NULL observation status.'}
        }
        if($sample.UiResponsive -cne 'True' -and -not [string]::IsNullOrWhiteSpace($sample.UiPingMs)){
            throw 'A timed-out or unavailable WM_NULL probe has a reported latency.'
        }
    }
    return [pscustomobject]@{
        AppResidentMiB=(Get-BenchDistribution $resident.ToArray())
        AppPrivateMiB=(Get-BenchDistribution $private.ToArray())
        UiPingMs=(Get-BenchDistribution $ui.ToArray())
        UiObserved=$observed;UiUnresponsive=$unresponsive
        UiFailureRatePct=$(if($observed){100.0*$unresponsive/$observed}else{$null})
    }
}

function Get-BenchDistribution($Values) {
    $v=[System.Collections.Generic.List[double]]::new()
    foreach($value in $Values){
        if($null -eq $value){continue}
        $number=[double]$value
        if(-not [double]::IsNaN($number) -and -not [double]::IsInfinity($number)){$v.Add($number)}
    }
    if ($v.Count -eq 0) {return [pscustomobject]@{Count=0;Mean=$null;P50=$null;P95=$null;P99=$null;Max=$null}}
    $v.Sort()
    $sum=0.0
    foreach($number in $v){$sum+=$number}
    return [pscustomobject]@{Count=$v.Count;Mean=($sum/$v.Count);P50=$v[[Math]::Max(0,[int][Math]::Ceiling($v.Count*.5)-1)];P95=$v[[Math]::Max(0,[int][Math]::Ceiling($v.Count*.95)-1)];P99=$v[[Math]::Max(0,[int][Math]::Ceiling($v.Count*.99)-1)];Max=$v[-1]}
}

function Get-BenchFiniteNumber($Value,[string]$Name) {
    if($Value -is [int] -or $Value -is [long]){return [double]$Value}
    if($Value -is [double]){
        if([double]::IsNaN($Value) -or [double]::IsInfinity($Value)){throw ('Non-finite '+$Name)}
        return $Value
    }
    if($null -eq $Value -or $Value -is [bool] -or $Value -is [array]){throw ('Missing/non-numeric '+$Name)}
    $number=0.0
    $numericText=if($Value -is [IFormattable]){$Value.ToString($null,[Globalization.CultureInfo]::InvariantCulture)}else{[string]$Value}
    if(-not [double]::TryParse($numericText,[Globalization.NumberStyles]::Float,[Globalization.CultureInfo]::InvariantCulture,[ref]$number) -or [double]::IsNaN($number) -or [double]::IsInfinity($number)){throw ('Non-finite '+$Name)}
    return $number
}
function Test-BenchDistributionEqual($Claim,$Values) {
    $actual=Get-BenchDistribution $Values
    if($Claim.Count -ne $actual.Count){return $false}
    foreach($field in @('Mean','P50','P95','P99','Max')) {
        if($null -eq $actual.$field){if($null -ne $Claim.$field){return $false};continue}
        if([Math]::Abs((Get-BenchFiniteNumber $Claim.$field $field)-$actual.$field) -gt 0.000001){return $false}
    }
    return $true
}
function Test-BenchIndexedHashes($Row) {
    try {
        foreach($part in @(@{Name='summary.json';Hash='SummarySha256';Path=(Join-Path $Row.MonitorFolder 'summary.json')},@{Name='samples.csv';Hash='SamplesSha256';Path=(Join-Path $Row.MonitorFolder 'samples.csv')},@{Name='audit.json';Hash='AuditSha256';Path=$Row.AuditPath})){
            $expected=[string]$Row.($part.Hash)
            if($expected -notmatch '^[0-9A-Fa-f]{64}$' -or (Get-FileHash -LiteralPath $part.Path -Algorithm SHA256).Hash -ine $expected){return $false}
        }
        if(-not (Test-BenchEvidenceManifest (Split-Path -Parent $Row.AuditPath) ([string]$Row.EvidenceManifestSha256))){return $false}
        $audit=Get-Content -Encoding UTF8 -LiteralPath $Row.AuditPath -Raw | ConvertFrom-Json
        $summary=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $Row.MonitorFolder 'summary.json') -Raw | ConvertFrom-Json
        $minutes=([double]$audit.RequestedSeconds)/60.0
        # Also enforce the original autoheap runner's monitor completeness rules.
        # Reporters and comparisons must not accept a row that the runner would
        # have rejected, even if its CSV index and hashed raw files agree.
        return ((Test-BenchHeapRowIdentity $Row $audit $summary) -and
            $minutes -ge 1 -and $minutes -le 30 -and
            $summary.Type -eq 'Monitor' -and $summary.Completion -eq 'Completed duration' -and
            $summary.WorkloadSource -eq 'Synthetic' -and $summary.PhaseMode -ceq $audit.PhaseMode -and
            $summary.DurationSeconds -ge ([double]$audit.RequestedSeconds-1) -and
            $summary.DurationSeconds -le ([double]$audit.RequestedSeconds+10) -and
            $summary.Metrics.JavaWorkingMB.Count -ge $minutes*50 -and
            $summary.Metrics.JavaCpuCorePct.Count -ge $minutes*45 -and
            $summary.Metrics.AppCpuCorePct.Count -ge $minutes*45)
    } catch {return $false}
}

# Report-only reuse within one runner invocation. Cached entries contain the
# small verdict/aggregate object, never raw traces. Every lookup still checks
# the indexed hashes and the complete raw evidence manifest.
function Get-BenchValidatorFingerprint([string]$ToolRoot) {
    return ((Get-FileHash -LiteralPath (Join-Path $ToolRoot 'BenchValidation.ps1') -Algorithm SHA256).Hash+'|'+
        (Get-FileHash -LiteralPath (Join-Path $ToolRoot 'BenchPlayerValidation.ps1') -Algorithm SHA256).Hash+'|'+
        $PSVersionTable.PSVersion.ToString()+'|'+[Environment]::Version.ToString()+'|'+[Diagnostics.Stopwatch]::Frequency)
}
function Get-BenchEvidenceCacheKey($Row) {
    return (([IO.Path]::GetFullPath([string]$Row.AuditPath))+'|'+([IO.Path]::GetFullPath([string]$Row.MonitorFolder))+'|'+
        [string]$Row.EvidenceManifestSha256+'|'+[string]$Row.SummarySha256+'|'+[string]$Row.SamplesSha256+'|'+[string]$Row.AuditSha256)
}
function Get-BenchReportEvidence($Row,$Cache,[string]$ValidatorFingerprint) {
    if(-not (Test-BenchIndexedHashes $Row)){return [pscustomobject]@{HashesValid=$false;Validation=$null;FromCache=$false}}
    $validation=$null;$cached=$false
    if($null -ne $Cache -and -not [string]::IsNullOrWhiteSpace($ValidatorFingerprint)){
        try {
            $key=Get-BenchEvidenceCacheKey $Row
            if($Cache.ContainsKey($key)){
                $entry=$Cache[$key]
                if($entry.ValidatorFingerprint -ceq $ValidatorFingerprint -and $entry.Validation.Valid -eq $true){
                    $validation=$entry.Validation;$cached=$true
                }
            }
        } catch { # A malformed/stale cache is only a miss, never failed evidence.
            $validation=$null;$cached=$false
        }
    }
    if($null -eq $validation){$validation=Test-BenchHeapEvidence (Split-Path -Parent $Row.AuditPath) $Row.MonitorFolder}
    return [pscustomobject]@{HashesValid=$true;Validation=$validation;FromCache=$cached}
}

function Read-BenchJsonLines([string]$Path) {
    # Stream long JVM trace files instead of materializing every raw line.
    # All nonblank JSON records are still parsed and validated by callers.
    $reader=[IO.File]::OpenText($Path)
    try {
        while ($null -ne ($line=$reader.ReadLine())) {
            if (-not [string]::IsNullOrWhiteSpace($line)) { ConvertFrom-Json -InputObject $line -ErrorAction Stop }
        }
    } finally { $reader.Dispose() }
}
function Read-BenchJsonArray([string]$Path) {
    $json=[IO.File]::ReadAllText($Path)
    if(-not $json.TrimStart().StartsWith('[')){throw ('Expected a JSON array: '+$Path)}
    $records=ConvertFrom-Json -InputObject $json -ErrorAction Stop
    # Windows PowerShell 5.1 emits the array as one pipeline object. Explicit
    # enumeration also handles PowerShell 7, singleton arrays and empty arrays.
    foreach($record in $records){$record}
}
function Confirm-BenchJvm([string]$CaseDir,[string]$Nonce,[int]$AppPid,[long]$AppStart,[string]$Jar,[int]$HeapGB) {
    $identity=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'jvm-identity.json') -Raw | ConvertFrom-Json
    if ($identity.Nonce -cne $Nonce -or $identity.SchemaVersion -ne 1) {throw 'JVM identity nonce/schema mismatch.'}
    $actual=Get-Process -Id ([int]$identity.Pid) -ErrorAction Stop
    $stamp=$actual.StartTime.ToUniversalTime().Ticks
    $createdMs=([DateTimeOffset]$actual.StartTime.ToUniversalTime()).ToUnixTimeMilliseconds()
    if ([Math]::Abs($createdMs-[long]$identity.StartEpochMs) -gt 10000) {throw 'JVM runtime start disagrees with Windows process creation.'}
    $all=@(Get-CimInstance Win32_Process -ErrorAction Stop)
    $byId=@{};foreach($item in $all) {$byId[[int]$item.ProcessId]=$item}
    $tree=New-Object 'System.Collections.Generic.List[object]'
    $id=[int]$identity.Pid; $found=$false; $childStart=[long]::MaxValue
    for($depth=0;$depth -lt 12;$depth++) {
        if (-not $byId.ContainsKey($id)) {throw 'JVM ancestor disappeared during identity verification.'}
        $item=$byId[$id];$p=Get-Process -Id $id -ErrorAction Stop
        $start=$p.StartTime.ToUniversalTime().Ticks
        if ($start -gt $childStart) {throw 'JVM ancestor PID was reused.'}
        $childStart=$start
        $imageHash=if($depth -eq 0){(Get-FileHash -LiteralPath ([string]$item.ExecutablePath) -Algorithm SHA256).Hash}else{''}
        $tree.Add([pscustomobject]@{Pid=$id;ParentPid=[int]$item.ParentProcessId;StartUtcTicks=$start;ExecutablePath=$item.ExecutablePath;ExecutableSha256=$imageHash;CommandLine=$item.CommandLine})
        if ($id -eq $AppPid) {if($start -ne $AppStart){throw 'Application PID was reused.'};$found=$true;break}
        $id=[int]$item.ParentProcessId
    }
    if (-not $found) {throw 'Actual JVM is not descended from this isolated TwitchCraft process.'}
    $cmd=[string]$byId[[int]$identity.Pid].CommandLine
    $args=@($identity.InputArguments)
    if ($args -cnotcontains '-Xms2G' -or $args -cnotcontains ('-Xmx'+$HeapGB+'G') -or
        $cmd -notmatch ('(?i)(?:^|[\s"])\-Xmx'+$HeapGB+'G(?:$|[\s"])') -or
        $cmd -notmatch '(?i)(?:^|[\s"])\-Xms2G(?:$|[\s"])' -or
        $cmd.IndexOf([IO.Path]::GetFullPath($Jar),[StringComparison]::OrdinalIgnoreCase) -lt 0 -or
        ([string]$identity.Command).IndexOf([IO.Path]::GetFullPath($Jar),[StringComparison]::OrdinalIgnoreCase) -lt 0) {
        throw 'Actual in-JVM arguments/Windows command line do not identify the requested disposable Minecraft JVM.'
    }
    $image=[string]$byId[[int]$identity.Pid].ExecutablePath
    $javaBin=Join-Path ([string]$identity.JavaHome) 'bin'
    if (-not ([string]::Equals($image,(Join-Path $javaBin 'java.exe'),[StringComparison]::OrdinalIgnoreCase) -or
        [string]::Equals($image,(Join-Path $javaBin 'javaw.exe'),[StringComparison]::OrdinalIgnoreCase))) {throw 'JVM executable does not agree with java.home.'}
    [IO.File]::WriteAllText((Join-Path $CaseDir 'java-process-tree.json'),(ConvertTo-Json -InputObject $tree.ToArray() -Depth 6))
    return [pscustomobject]@{Pid=[int]$identity.Pid;StartTicks=$stamp;CommandLine=$cmd}
}
function Test-BenchHeapEvidence([string]$CaseDir,[string]$MonitorDir) {
    $issues=New-Object 'System.Collections.Generic.List[string]'
    $warnings=New-Object 'System.Collections.Generic.List[string]'
    $execution=$false;$delivered=$false;$processed=$false;$configuration=$false;$measurements=$false
    $metrics=$null
    try {
        $a=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'audit.json') -Raw | ConvertFrom-Json
        $s=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $MonitorDir 'summary.json') -Raw | ConvertFrom-Json
        $identity=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'jvm-identity.json') -Raw | ConvertFrom-Json
        $tree=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'java-process-tree.json') -Raw | ConvertFrom-Json
        $allOps=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'operations.json') -Raw | ConvertFrom-Json
        $ops=@($allOps | Where-Object {$_.Kind -in @('Workload','LocalIRC')})
        $beats=@(Read-BenchJsonArray (Join-Path $CaseDir 'heartbeats.json') | Sort-Object AtMs)
        $allSamples=@(Read-BenchJsonLines (Join-Path $CaseDir 'jvm-samples.jsonl'))
        $samples=@($allSamples | Where-Object {$_.EpochMs -ge $a.MeasureStartEpochMs -and $_.EpochMs -le $a.MeasureEndEpochMs})
        $events=@(Read-BenchJsonLines (Join-Path $CaseDir 'jvm-events.jsonl'))
        $during=@($events | Where-Object {$_.EpochMs -ge $a.MeasureStartEpochMs -and $_.EpochMs -le $a.MeasureEndEpochMs})
        $os=@(Import-Csv -LiteralPath (Join-Path $MonitorDir 'samples.csv'))
        $registeredMix=@('!night','!troll','!help','!playerlist','!tokens','!tokenleaderboard','!tokenrank','!anvil')
        if($a.SchemaVersion -ne 5 -or $a.RealCommandHandler -ne $true -or $a.GameplayCommand -cne 'Mixed' -or
            $a.GameplayNightCost -le 0 -or $a.GameplayTrollCost -le 0 -or $a.GameplayAnvilCost -le 0 -or
            $a.AnvilInterval -ne 64 -or $a.BenchmarkViewerCount -ne 32 -or
            $a.DaytimeQuery -cnotin @('time query daytime','time query minecraft:day') -or
            @($a.CommandMix).Count -ne $registeredMix.Count){
            throw 'Only the documented real mixed-command workload is accepted; start a fresh run.'
        }
        for($mixIndex=0;$mixIndex -lt $registeredMix.Count;$mixIndex++){
            if($a.CommandMix[$mixIndex] -cne $registeredMix[$mixIndex]){
                throw 'Recorded command mix differs from the actual workload contract.'
            }
        }
        $sampleSchemas=@{}
        foreach($sample in $allSamples){
            $sampleSchema=1
            if($sample.PSObject.Properties.Name -contains 'SampleSchemaVersion'){
                $sampleSchema=Get-BenchFiniteNumber $sample.SampleSchemaVersion 'JVM sample schema'
                if($sampleSchema -ne 2){throw 'Unknown JVM sample schema.'}
                # JFR can deliver measured events during the post-window drain.
                # Check the entire trace, including startup and drain samples.
                if((Get-BenchFiniteNumber $sample.EventWriteFailures 'JVM event write failures') -ne 0){throw 'JVM diagnostic event writes failed; missing GC/JFR events cannot be treated as zero.'}
            }
            $sampleSchemas[[string]$sampleSchema]=$true
        }
        if($sampleSchemas.Count -ne 1){throw 'JVM sample schema changed or telemetry is missing.'}
        if($sampleSchemas.ContainsKey('1')){$warnings.Add('Legacy JVM telemetry has no event-write loss counter. JFR readiness is checked, but file-specific event write loss cannot be independently excluded. Use fresh captures for stronger GC/JFR evidence.')}
        if($a.Profile -cnotin @('Minimum','LowResource','Normal','Maximum') -or $a.HeapGB -notin @(2,4,8,16) -or
            $a.PhaseMode -cnotin @('Fixed','FourPhase') -or $a.LocalIRCPath -isnot [bool] -or $a.ChatSpikeRecovery -isnot [bool]){throw 'Invalid profile/heap/workload schema.'}
        $duration=Get-BenchFiniteNumber $a.RequestedSeconds 'requested duration'
        if($duration -lt 60 -or $duration -gt 1800 -or $duration -ne [Math]::Floor($duration)){throw 'Unsupported measured duration.'}
        if($a.PhaseMode -eq 'FourPhase'){
            if($duration -ne 1200 -or $a.Workload -cne 'FourPhase' -or $a.Profile -cne 'Normal' -or $a.HeapGB -ne 4 -or $a.LocalIRCPath){throw 'Invalid four-phase configuration.'}
        } elseif($a.Workload -cnotin @('Low','Normal','Heavy','ChatSpike')){throw 'Unknown fixed workload.'}
        if ($a.ChatSpikeRecovery -ne ($a.Workload -ceq 'ChatSpike')) {throw 'Chat spike workload flag does not match the experiment.'}
        if ($a.ChatSpikeRecovery -and ($a.Profile -cne 'Normal' -or $a.HeapGB -ne 4 -or $duration -ne 120 -or -not $a.LocalIRCPath)) {throw 'Invalid chat spike experiment configuration.'}
        if($a.LocalIRCPath -and -not $a.ChatSpikeRecovery -and ($a.Profile -cne 'Normal' -or $a.HeapGB -ne 4 -or $a.Workload -cne 'Low')){throw 'Local IRC test is not the specified separate scenario.'}
        if(-not $a.LocalIRCPath -and -not $a.ChatSpikeRecovery -and $a.Workload -ceq 'Low' -and $a.Profile -cnotin @('Minimum','LowResource','Normal','Maximum')){throw 'Unexpected profile.'}
        $frequency=Get-BenchFiniteNumber $a.MonotonicFrequency 'clock frequency'
        $anchor=Get-BenchFiniteNumber $a.MeasureStartTimestamp 'measurement start clock'
        if($frequency -ne [Diagnostics.Stopwatch]::Frequency -or $s.MonotonicFrequency -ne $frequency -or $anchor -le 0 -or
            $s.MeasureStartTimestamp -ne $a.MeasureStartTimestamp -or $s.MeasureStartEpochMs -ne $a.MeasureStartEpochMs){throw 'Workload/monitor measurement clocks do not agree.'}
        if([Math]::Abs(($a.MeasureEndEpochMs-$a.MeasureStartEpochMs)-1000*(Get-BenchFiniteNumber $a.ActualSeconds 'actual duration')) -gt 2){throw 'Measured wall-clock window does not match monotonic duration.'}
        $chatTrace=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'chat-windows.json') -Raw | ConvertFrom-Json
        $uiTrace=@(Read-BenchJsonArray (Join-Path $CaseDir 'dispatcher-probes.json'))
        $execution=($a.SchemaVersion -in @(4,5) -and $a.ServerReady -eq $true -and $a.Failures -eq 0 -and
            $a.ShutdownGraceful -eq $true -and $a.JavaExitCode -eq 0 -and
            [string]::IsNullOrWhiteSpace([string]$a.Error) -and $s.Completion -eq 'Completed duration' -and
            $a.ActualSeconds -ge $a.RequestedSeconds -and $a.ActualSeconds -le ($a.RequestedSeconds+.5))
        if (-not $execution) {$issues.Add('Execution/readiness/duration or cleanup failed.')}
        $expected=if($a.ChatSpikeRecovery){320}elseif($a.PhaseMode -eq 'FourPhase'){3720}else{[int]$a.RequestedSeconds * $(if($a.Workload -eq 'Low'){1}elseif($a.Workload -eq 'Normal'){2}else{8})}
        $expectedChat=if($a.ChatSpikeRecovery){3240}elseif($a.PhaseMode -eq 'FourPhase'){44400}else{[int]$a.RequestedSeconds * $(if($a.Workload -eq 'Low'){1}elseif($a.Workload -eq 'Normal'){20}else{100})}
        $unique=@{};$badDelivery=0;$badProcessing=0
        $rate=if($a.Workload -eq 'Low'){1}elseif($a.Workload -eq 'Normal'){2}else{8}
        $chatRate=if($a.Workload -eq 'Low'){1}elseif($a.Workload -eq 'Normal'){20}else{100}
        $ops=@($ops | Sort-Object ScheduledMs)
        $verificationOps=@($allOps | Where-Object {$_.Kind -ceq 'Verification'})
        $verificationById=@{}
        foreach($verify in $verificationOps){
            if([string]$verify.ID -cnotmatch '^tcb[1-9][0-9]*$' -or $verificationById.ContainsKey([string]$verify.ID)){$badProcessing++}
            $verificationById[[string]$verify.ID]=$verify
            if($verify.TimeBasis -cne 'Measured' -or $verify.Command -cne $a.DaytimeQuery -or $verify.Status -cne 'Executed' -or
                (Get-BenchFiniteNumber $verify.Result 'server verification') -lt 0 -or $verify.Result -ge 24000 -or
                (Get-BenchFiniteNumber $verify.SubmittedMs 'verification submitted') -gt (Get-BenchFiniteNumber $verify.WrittenMs 'verification written') -or
                $verify.AckMs -lt $verify.SubmittedMs -or $verify.AckMs -gt $duration*1000){$badProcessing++}
        }
        $linkedVerification=@{}
        $expectedVerifications=0
        $expectedTokenSpend=0
        $expectedPerViewer=[int[]]::new([int]$a.BenchmarkViewerCount)
        $chargeMethod=if($a.PSObject.Properties.Name -contains 'ChargeObservationMethod'){[string]$a.ChargeObservationMethod}else{''}
        $paidObserver=$chargeMethod -ceq 'PaidCommitObserver-v1'
        if($chargeMethod -and -not $paidObserver){throw 'Unknown token-charge measurement method.'}
        for($index=0;$index -lt $ops.Count;$index++) {
            $op=$ops[$index]
            if([string]$op.ID -cnotmatch '^tcb[1-9][0-9]*$' -or $unique.ContainsKey([string]$op.ID)){$badDelivery++};$unique[[string]$op.ID]=$true
            $due=if($a.ChatSpikeRecovery){
                $cycle=[int][Math]::Floor($index / 80);$position=$index % 80
                if($position -lt 30){(30000.0*$cycle)+($position*500.0)}
                elseif($position -lt 70){(30000.0*$cycle)+15000+(($position-30)*125.0)}
                else{(30000.0*$cycle)+20000+(($position-70)*1000.0)}
            }elseif($a.PhaseMode -eq 'FourPhase'){if($index -lt 840){240000+$index*500.0}else{660000+($index-840)*125.0}}else{$index*1000.0/$rate}
            $scheduled=Get-BenchFiniteNumber $op.ScheduledMs 'scheduled command time'
            $attempt=Get-BenchFiniteNumber $op.AttemptMs 'command attempt time'
            $submitted=Get-BenchFiniteNumber $op.SubmittedMs 'command submission time'
            $written=Get-BenchFiniteNumber $op.WrittenMs 'handler completion/write time'
            $handler=Get-BenchFiniteNumber $op.HandlerCompletedMs 'handler completion time'
            $latency=Get-BenchFiniteNumber $op.LatencyMs 'registered handler latency'
            $expectedKind=if($a.LocalIRCPath){'LocalIRC'}else{'Workload'}
            $expectedCommand=if($index%$a.AnvilInterval -eq ($a.AnvilInterval-1)){'!anvil'}else{$registeredMix[$index%($registeredMix.Count-1)]}
            $expectedCharge=if($expectedCommand -ceq '!night'){$a.GameplayNightCost}elseif($expectedCommand -ceq '!troll'){$a.GameplayTrollCost}elseif($expectedCommand -ceq '!anvil'){$a.GameplayAnvilCost}else{0}
            $expectedViewer='benchviewer'+(($index%$a.BenchmarkViewerCount)+1).ToString('00')
            $expectedTokenSpend+=$expectedCharge
            $expectedPerViewer[$index%$a.BenchmarkViewerCount]+=$expectedCharge
            if($paidObserver -and $op.TokenChargeEvents -ne $(if($expectedCharge -gt 0){1}else{0})){$badProcessing++}
            if($op.TimeBasis -cne 'Measured' -or $op.Kind -cne $expectedKind -or $op.Command -cne $expectedCommand -or
                $op.Viewer -cne $expectedViewer -or $op.HandlerSucceeded -isnot [bool] -or $op.HandlerSucceeded -ne $true -or
                [Math]::Abs($scheduled-$due) -gt .001 -or $attempt -lt $due-.001 -or $submitted -lt $attempt -or
                $written -ne $handler -or $written -lt $submitted -or
                $written-$due -gt 250 -or $written -ge $duration*1000 -or $written -lt 0){$badDelivery++}
            if($a.PhaseMode -eq 'FourPhase' -and (($index -lt 840 -and $written -ge 660000) -or $written -ge 1020000)){$badDelivery++}
            if ($op.Status -cne 'Executed' -or $op.Result -ne 1 -or
                [Math]::Abs($latency-($handler-$submitted)) -gt .000001 -or
                (Get-BenchFiniteNumber $op.TokensCharged 'paid tokens') -ne $expectedCharge){$badProcessing++}
            $verificationId=[string]$op.VerificationId
            if($expectedCommand -ceq '!night'){
                $expectedVerifications++
                $ack=Get-BenchFiniteNumber $op.AckMs 'night verification acknowledgment'
                if(-not $verificationById.ContainsKey($verificationId) -or $linkedVerification.ContainsKey($verificationId)){$badProcessing++}
                else {
                    $linkedVerification[$verificationId]=$true
                    $verification=$verificationById[$verificationId]
                    if($ack -ne (Get-BenchFiniteNumber $verification.AckMs 'verification ack') -or
                        (Get-BenchFiniteNumber $verification.SubmittedMs 'verification submitted') -lt $handler -or
                        $ack -lt $handler -or $ack -gt $duration*1000 -or
                        [Math]::Abs((Get-BenchFiniteNumber $op.VerificationLatencyMs 'night verification latency')-($ack-$handler)) -gt .000001 -or
                        $verification.Result -lt 13000 -or $verification.Result -ge 14000){$badProcessing++}
                }
            } elseif ($verificationId.Length -ne 0 -or $null -ne $op.AckMs -or $null -ne $op.VerificationLatencyMs){$badProcessing++}
            if($a.RealCommandHandler){
                $stages=@($attempt,(Get-BenchFiniteNumber $op.ReceivedMs 'IRC receive time'),(Get-BenchFiniteNumber $op.ParsedMs 'IRC parse time'),(Get-BenchFiniteNumber $op.QueuedMs 'IRC queue time'),(Get-BenchFiniteNumber $op.DispatchedMs 'IRC dispatch time'),$submitted,$handler)
                for($stage=1;$stage -lt $stages.Count;$stage++){if($stages[$stage] -lt $stages[$stage-1]){$badProcessing++}}
                if([Math]::Abs((Get-BenchFiniteNumber $op.EndToEndMs 'IRC-to-handler latency')-($handler-$stages[1])) -gt .000001){$badProcessing++}
            }
        }
        if(@($allOps | Where-Object {$_.Kind -cnotin @('Setup','Heartbeat','Boundary','Workload','LocalIRC','Verification','PlayerSetup','PlayerProbe')}).Count){$badDelivery++}
        if($verificationOps.Count -ne $expectedVerifications -or $linkedVerification.Count -ne $expectedVerifications -or
            $a.ExpectedGameplayTokenSpend -ne $expectedTokenSpend -or
            (Get-BenchFiniteNumber $a.InitialGameplayTokens 'initial gameplay tokens') -
            (Get-BenchFiniteNumber $a.FinalGameplayTokens 'final gameplay tokens') -ne $expectedTokenSpend){$badProcessing++}
        if($paidObserver){
            $initialViewer=@($a.InitialViewerBalances)
            $finalViewer=@($a.FinalViewerBalances)
            if($initialViewer.Count -ne $a.BenchmarkViewerCount -or $finalViewer.Count -ne $a.BenchmarkViewerCount){
                throw 'Native observer lacks complete per-viewer token evidence.'
            }
            $startTotal=0.0;$endTotal=0.0
            for($viewerIndex=0;$viewerIndex -lt $a.BenchmarkViewerCount;$viewerIndex++){
                $before=Get-BenchFiniteNumber $initialViewer[$viewerIndex] 'initial viewer tokens'
                $after=Get-BenchFiniteNumber $finalViewer[$viewerIndex] 'final viewer tokens'
                if($before -lt 0 -or $after -lt 0 -or $before-$after -ne $expectedPerViewer[$viewerIndex]){$badProcessing++}
                $startTotal+=$before;$endTotal+=$after
            }
            if($startTotal -ne $a.InitialGameplayTokens -or $endTotal -ne $a.FinalGameplayTokens){$badProcessing++}
        }
        if(@($chatTrace).Count -ne $duration){$badDelivery++}
        $chatTotal=0;$chatLate=0
        for($second=0;$second -lt @($chatTrace).Count;$second++){
            $window=$chatTrace[$second]
            $needed=if($a.ChatSpikeRecovery){$part=$second % 30;if($part -lt 15){20}elseif($part -lt 20){100}else{1}}elseif($a.PhaseMode -eq 'FourPhase'){if($second -lt 240 -or $second -ge 1020){0}elseif($second -lt 660){20}else{100}}else{$chatRate}
            if($window.Second -ne $second -or $window.Count -ne $needed){$badDelivery++}
            $chatTotal+=$window.Count;$chatLate+=$window.LateCount
            if($needed -eq 0){if($null -ne $window.FirstMs -or $null -ne $window.LastMs -or $window.LateCount -ne 0){$badDelivery++};continue}
            $first=Get-BenchFiniteNumber $window.FirstMs 'first chat time';$last=Get-BenchFiniteNumber $window.LastMs 'last chat time'
            $minimum=Get-BenchFiniteNumber $window.MinLatenessMs 'minimum chat lateness';$maximum=Get-BenchFiniteNumber $window.MaxLatenessMs 'maximum chat lateness'
            if($a.PhaseMode -eq 'FourPhase' -and (($second -lt 660 -and $last -ge 660000) -or $last -ge 1020000)){$badDelivery++}
            if($minimum -lt -.001 -or $maximum -lt $minimum -or $maximum -gt 250 -or $first -lt $second*1000-.001 -or
                $last -lt ($second*1000+($needed-1)*1000.0/$needed)-.001 -or $last -lt $first -or
                $last -gt ($second+1)*1000+250 -or $last -ge $duration*1000 -or $window.LateCount -ne 0){$badDelivery++}
        }
        if($chatTotal -ne $expectedChat -or $chatLate -ne $a.MissedChatDeadlines){$badDelivery++}
        $delivered=($ops.Count -eq $expected -and $badDelivery -eq 0 -and $a.ExpectedConsoleCommands -eq $expected -and
            $a.ExpectedSyntheticChatLines -eq $expectedChat -and $a.SyntheticChatLines -eq $expectedChat -and
            $a.ScheduledCommands -eq $expected -and $a.AttemptedCommands -eq $expected -and $a.WrittenCommands -eq $expected -and
            $a.MissedDeadlines -eq 0 -and $a.MissedChatDeadlines -eq 0)
        if(-not $delivered){$issues.Add('Workload scheduling/write/chat count, interval or deadline check failed.')}
        $tickRates=New-Object 'System.Collections.Generic.List[double]';$tickGaps=0
        foreach($beat in $beats){
            $at=Get-BenchFiniteNumber $beat.AtMs 'heartbeat acknowledgment time'
            $gameTick=Get-BenchFiniteNumber $beat.GameTick 'heartbeat game tick'
            if($beat.Status -cne 'Executed' -or $at -lt 0 -or $at -gt $duration*1000+2500 -or
                $gameTick -lt 0 -or $gameTick -ne [Math]::Floor($gameTick)){$tickGaps++}
        }
        for($i=1;$i -lt $beats.Count;$i++) {
            $dt=([double]$beats[$i].AtMs-[double]$beats[$i-1].AtMs)/1000
            $ticks=[double]$beats[$i].GameTick-[double]$beats[$i-1].GameTick
            if($dt -le 0 -or $dt -gt 2.5 -or $ticks -le 0 -or $beats[$i].Status -ne 'Executed') {$tickGaps++;continue}
            $tickRates.Add($ticks/$dt)
        }
        $processed=($delivered -and $badProcessing -eq 0 -and $a.ExecutedCommands -eq $expected -and $a.ConsoleCommands -eq $expected -and
            $a.FailedCommands -eq 0 -and $a.TimedOutCommands -eq 0 -and $a.PendingCommands -eq 0 -and
            $a.PauseLines -eq 0 -and $a.ForcedChunkVerified -eq $true -and
            $beats.Count -ge [int]($a.RequestedSeconds*.8) -and $tickGaps -eq 0 -and
            $beats[0].AtMs -le 1500 -and $beats[-1].AtMs -ge ($a.RequestedSeconds-1)*1000)
        if(-not $processed){$issues.Add('Minecraft acknowledgment/ticking/forced-chunk coverage failed or a pause was detected.')}
        $heapValid=$true
        foreach($j in $samples) {
            foreach($field in @('EpochMs','MonotonicNs','ProcessCpuNs','GcCount','GcCollectionMs','HeapUsedBytes','HeapCommittedBytes','HeapMaxBytes','JfrFlushes')){
                if((Get-BenchFiniteNumber $j.$field ('JVM '+$field)) -lt 0){throw ('Negative JVM '+$field)}
            }
            if($j.GcCount -lt 0 -or $j.GcCollectionMs -lt 0 -or $j.ProcessCpuNs -lt 0){throw 'Required JVM CPU/GC counters are undefined; missing data is not zero.'}
            if ($j.Pid -ne $a.JavaPid -or $j.HeapUsedBytes -lt 0 -or $j.HeapUsedBytes -gt $j.HeapCommittedBytes -or
                $j.HeapCommittedBytes -gt $j.HeapMaxBytes -or $j.HeapMaxBytes -lt ($a.HeapGB*1GB*.98) -or
                $j.HeapMaxBytes -gt ($a.HeapGB*1GB*1.02) -or $j.HeapCommittedBytes -lt (2GB*.98)) {$heapValid=$false}
        }
        $requestedView=if($a.Profile -eq 'Minimum'){2}elseif($a.Profile -eq 'Maximum'){32}else{12}
        $requestedSim=if($a.Profile -eq 'Minimum'){2}elseif($a.Profile -eq 'Maximum'){32}else{10}
        $effective=@{}
        foreach($line in [IO.File]::ReadAllLines((Join-Path $CaseDir 'effective-server.properties.txt'))){
            if($line -match '^(view-distance|simulation-distance)=([0-9]+)$'){
                if($effective.ContainsKey($Matches[1])){throw 'Duplicate effective server property.'}
                $effective[$Matches[1]]=[int]$Matches[2]
            }
        }
        $configProof=($a.RequestedMinHeapGB -eq 2 -and $a.RequestedViewDistance -eq $requestedView -and $a.RequestedSimulationDistance -eq $requestedSim -and
            $a.RequestedLowResourceMode -eq ($a.Profile -in @('Minimum','LowResource')) -and
            $effective.Count -eq 2 -and $effective['view-distance'] -ge 1 -and $effective['view-distance'] -le 32 -and
            $effective['simulation-distance'] -ge 1 -and $effective['simulation-distance'] -le 32 -and
            $a.EffectiveViewDistance -eq $effective['view-distance'] -and $a.EffectiveSimulationDistance -eq $effective['simulation-distance'])
        $configuration=($configProof -and $a.StartupPropertiesVerified -eq $true -and $heapValid -and $identity.Pid -eq $a.JavaPid -and
            @($identity.InputArguments) -ccontains '-Xms2G' -and @($identity.InputArguments) -ccontains ('-Xmx'+$a.HeapGB+'G') -and
            $null -ne $a.EffectiveViewDistance -and $null -ne $a.EffectiveSimulationDistance -and
            $tree.Count -ge 2 -and $tree[0].Pid -eq $a.JavaPid -and $tree[0].StartUtcTicks -eq $a.JavaStartUtcTicks -and
            $tree[-1].Pid -eq $s.AppProcessId -and $tree[-1].StartUtcTicks -eq $s.AppProcessStartUtcTicks)
        if(-not $configuration){$issues.Add('Actual JVM heap/identity/effective server settings were not independently established.')}
        if ($a.EffectiveViewDistance -ne $a.RequestedViewDistance -or $a.EffectiveSimulationDistance -ne $a.RequestedSimulationDistance) {$warnings.Add('Minecraft clamped or changed the requested chunk distances; compare both requested and effective values.')}
        if($samples.Count -lt [int]($a.RequestedSeconds*.9)){throw 'Insufficient in-JVM telemetry coverage.'}
        if(@($samples | Where-Object {$_.Pid -ne $a.JavaPid}).Count -gt 0){throw 'JVM telemetry identity mismatch.'}
        $jFirst=$samples[0];$jLast=$samples[-1]
        $span=([double]$jLast.MonotonicNs-$jFirst.MonotonicNs)/1e9
        if($span -lt ($a.RequestedSeconds*.9)){throw 'JVM CPU/heap time coverage below 90 percent.'}
        for($i=1;$i -lt $samples.Count;$i++){
            $monoMs=([double]$samples[$i].MonotonicNs-$samples[$i-1].MonotonicNs)/1e6
            $wallMs=[double]$samples[$i].EpochMs-$samples[$i-1].EpochMs
            if($monoMs -le 0 -or $monoMs -gt 2500){throw 'In-JVM monotonic telemetry gap exceeded 2.5 seconds or regressed.'}
            if($samples[$i].ProcessCpuNs -lt $samples[$i-1].ProcessCpuNs -or $samples[$i].GcCount -lt $samples[$i-1].GcCount -or $samples[$i].GcCollectionMs -lt $samples[$i-1].GcCollectionMs){throw 'Cumulative JVM CPU/GC counters regressed.'}
            if([Math]::Abs($wallMs-$monoMs) -gt 500){throw 'Wall clock changed during measurement; event/window alignment is unreliable.'}
            $wallSpanMs=[double]$samples[$i].EpochMs-$jFirst.EpochMs
            $monoSpanMs=([double]$samples[$i].MonotonicNs-$jFirst.MonotonicNs)/1e6
            if([Math]::Abs($wallSpanMs-$monoSpanMs) -gt 500){throw 'Cumulative wall/monotonic clock drift exceeded 500 ms; event/window alignment is unreliable.'}
        }
        $jCpu=([double]$jLast.ProcessCpuNs-$jFirst.ProcessCpuNs)/1e9/$span*100
        $osValid=@($os | Where-Object { -not [string]::IsNullOrWhiteSpace($_.JavaCpuTimeTicks) -and $_.JavaCount -eq '1' -and $_.JavaMetricsComplete -eq 'True'})
        if($osValid.Count -lt [int]($a.RequestedSeconds*.9)){throw 'Windows Java counter coverage below 90 percent.'}
        if($os.Count -ne $s.SampleCount){throw 'Monitor sample count differs from its CSV.'}
        # Independently derive the app average from every raw counter, just as
        # Java CPU is checked below. A claimed summary is not counter evidence.
        $counterRateVersion=1
        if($s.PSObject.Properties.Name -contains 'ProcessCounterRateVersion'){
            $counterRateVersion=Get-BenchFiniteNumber $s.ProcessCounterRateVersion 'process counter rate version'
            if($counterRateVersion -notin @(1,2)){throw 'Unknown process counter rate version.'}
        }
        if($counterRateVersion -eq 1){$warnings.Add('Legacy process CPU and I/O sample rates were rounded to whole numbers. The app CPU time-weighted average is independently recomputed from unrounded cumulative counters; use a fresh run for precise sample/phase rates.')}
        $previousAppTime=$null;$previousAppCpu=$null;$appRateCount=0
        foreach($sample in $os){
            $time=Get-BenchFiniteNumber $sample.AppCpuReadMonotonicTicks 'app CPU timestamp'
            $cpu=Get-BenchFiniteNumber $sample.AppCpuTimeTicks 'app CPU clock'
            $elapsed=($time-$anchor)/$frequency
            if($sample.AppPid -ne $s.AppProcessId -or $cpu -lt 0 -or $time -le 0 -or
                $elapsed -lt -.05 -or $elapsed -gt $duration+.5 -or
                [Math]::Abs((Get-BenchFiniteNumber $sample.ElapsedS 'monitor elapsed time')-$elapsed) -gt .5){throw 'App CPU sample identity/window is inconsistent.'}
            if($null -ne $previousAppTime){
                $dt=($time-$previousAppTime)/$frequency
                if($dt -le .01 -or $dt -gt 2.5 -or $cpu -lt $previousAppCpu){throw 'App CPU counters regressed, duplicated or contain a coverage gap.'}
                $rate=Get-BenchFiniteNumber $sample.AppCpuCorePct 'app CPU rate'
                $expectedRate=($cpu-$previousAppCpu)/1e7/$dt*100
                if($counterRateVersion -eq 1){$expectedRate=[Math]::Round($expectedRate)}
                if([Math]::Abs($rate-$expectedRate) -gt .000001){throw 'App CPU sample rate differs from its cumulative counters.'}
                $appRateCount++
            } elseif(-not [string]::IsNullOrWhiteSpace([string]$sample.AppCpuCorePct)){throw 'First app CPU sample has no preceding counter for its claimed rate.'}
            $previousAppTime=$time;$previousAppCpu=$cpu
        }
        $appSpan=([double]$os[-1].AppCpuReadMonotonicTicks-[double]$os[0].AppCpuReadMonotonicTicks)/$frequency
        if($appSpan -lt $duration*.9){throw 'App CPU time span covers less than 90 percent of the requested interval.'}
        $appCpu=([double]$os[-1].AppCpuTimeTicks-[double]$os[0].AppCpuTimeTicks)/1e7/$appSpan*100
        $monitorDuration=Get-BenchFiniteNumber $s.DurationSeconds 'monitor duration'
        if($monitorDuration -le 0){throw 'Monitor duration must be positive.'}
        $appCoverage=[Math]::Min(100.0,100.0*$appSpan/$monitorDuration)
        if($s.Metrics.AppCpuWeightedCounterPairs -ne $os.Count -or $s.Metrics.AppCpuCorePct.Count -ne $appRateCount -or
            [Math]::Abs((Get-BenchFiniteNumber $s.Metrics.AppCpuCorePctTimeWeighted 'app CPU average')-$appCpu) -gt .000001 -or
            [Math]::Abs((Get-BenchFiniteNumber $s.Metrics.AppCpuWeightedCoverageSeconds 'app CPU coverage seconds')-$appSpan) -gt .000001 -or
            [Math]::Abs((Get-BenchFiniteNumber $s.Metrics.AppCpuWeightedCoveragePct 'app CPU coverage percent')-$appCoverage) -gt .05){throw 'Claimed app CPU average/coverage differs from raw observations.'}
        $previousTime=$null;$previousCpu=$null
        foreach($sample in $osValid){
            $time=Get-BenchFiniteNumber $sample.JavaCpuReadMonotonicTicks 'Windows CPU timestamp'
            $cpu=Get-BenchFiniteNumber $sample.JavaCpuTimeTicks 'Windows CPU clock'
            $elapsed=($time-$anchor)/$frequency
            if($sample.JavaPid -ne $a.JavaPid -or $sample.JavaStartUtcTicks -ne $a.JavaStartUtcTicks -or
                $sample.AppPid -ne $s.AppProcessId -or $elapsed -lt -.05 -or $elapsed -gt $duration+.5 -or $cpu -lt 0){throw 'Windows sample identity/window is inconsistent.'}
            if([Math]::Abs((Get-BenchFiniteNumber $sample.ElapsedS 'monitor elapsed time')-$elapsed) -gt .5){throw 'Monitor elapsed time disagrees with CPU timestamp.'}
            if($null -ne $previousTime -and ($time -le $previousTime -or ($time-$previousTime)/$frequency -gt 2.5 -or $cpu -lt $previousCpu)){throw 'Windows CPU samples regressed, duplicated or contain a coverage gap.'}
            foreach($memory in @('JavaPrivateMB','JavaWorkingMB')){if((Get-BenchFiniteNumber $sample.$memory $memory) -lt 0){throw 'Negative process memory.'}}
            $previousTime=$time;$previousCpu=$cpu
        }
        $osSpan=([double]$osValid[-1].JavaCpuReadMonotonicTicks-[double]$osValid[0].JavaCpuReadMonotonicTicks)/[Diagnostics.Stopwatch]::Frequency
        if($osSpan -lt $duration*.9){throw 'Windows CPU time span covers less than 90 percent of the requested interval.'}
        $osCpu=([double]$osValid[-1].JavaCpuTimeTicks-[double]$osValid[0].JavaCpuTimeTicks)/1e7/$osSpan*100
        $private=Get-BenchDistribution ($osValid | ForEach-Object {[double]$_.JavaPrivateMB})
        $resident=Get-BenchDistribution ($osValid | ForEach-Object {[double]$_.JavaWorkingMB})
        $committed=Get-BenchDistribution ($samples | ForEach-Object {$_.HeapCommittedBytes/1MB})
        if(-not $heapValid -or $resident.Mean -lt 64 -or $private.Mean -lt [Math]::Max(128.0,$committed.Mean*.5)) {throw 'Implausible Windows Java memory counters relative to the independently measured heap.'}
        if($jCpu -lt 0 -or $osCpu -lt 0 -or [Math]::Abs($jCpu-$osCpu) -gt [Math]::Max(3.0,.15*$jCpu)) {throw 'Windows CPU counters disagree with the JVM OS MXBean CPU clock.'}
        $tickTimes=@($samples | ForEach-Object {$_.ObservedTickMs})
        foreach($tick in $tickTimes){if((Get-BenchFiniteNumber $tick 'tick duration') -le 0){throw 'Invalid native tick duration.'}}
        foreach($sample in $samples){
            if($sample.JfrReady -isnot [bool] -or $sample.JfrClosed -isnot [bool] -or $sample.JfrReady -ne $true -or $sample.JfrClosed -ne $false){throw 'JFR recording was not live throughout measurement.'}
        }
        if($samples[-1].JfrFlushes -le $samples[0].JfrFlushes){throw 'JFR consumer never flushed during measurement.'}
        if(@($events | Where-Object {$_.Kind -eq 'RecordingReady' -and $_.GcPauseEvent -eq $true -and $_.AllocationEvent -eq $true -and $_.Pid -eq $a.JavaPid -and $_.EpochMs -le $a.MeasureStartEpochMs}).Count -ne 1){throw 'Actual JFR metadata readiness is missing.'}
        foreach($event in $events){if($event.Pid -ne $a.JavaPid){throw 'JFR/GC event belongs to another JVM.'}}
        if($tickTimes.Count -lt [int]($a.RequestedSeconds*10)){throw 'Native Minecraft JMX tick-duration coverage is missing/insufficient for this server version.'}
        $capability=@($events | Where-Object {$_.Kind -eq 'Capability' -and $_.Jfr -eq $true}).Count -gt 0
        if(-not $capability -or @($events | Where-Object {$_.Kind -eq 'JfrError'}).Count -gt 0){throw 'JVM GC pause recording was unavailable or failed.'}
        if(@($during | Where-Object {$_.Kind -eq 'SamplerError'}).Count -gt 0){throw 'JVM diagnostics reported errors during measurement.'}
        $pauses=@($events | Where-Object {$_.Kind -eq 'GCPause' -and $_.StartEpochMs -ge $a.MeasureStartEpochMs -and $_.StartEpochMs -le $a.MeasureEndEpochMs})
        $allocated=@($events | Where-Object {$_.Kind -eq 'AllocationSample' -and $_.StartEpochMs -ge $a.MeasureStartEpochMs -and $_.StartEpochMs -le $a.MeasureEndEpochMs})
        foreach($pause in $pauses){if((Get-BenchFiniteNumber $pause.DurationMs 'JFR pause duration') -lt 0){throw 'Negative JFR pause duration.'}}
        $allocationBytes=0.0;foreach($sample in $allocated){$weight=Get-BenchFiniteNumber $sample.EstimatedBytes 'JFR allocation weight';if($weight -lt 0){throw 'Negative allocation weight.'};$allocationBytes+=$weight}
        if($a.RealCommandHandler){
            if(-not (Test-BenchDistributionEqual $a.EndToEndMs @($ops | ForEach-Object {$_.HandlerCompletedMs-$_.ReceivedMs}))){throw 'IRC handler end-to-end distribution differs from raw timestamps.'}
            foreach($stage in @(
                @{Name='ReceiveToParse';From='ReceivedMs';To='ParsedMs'},@{Name='ParseToQueue';From='ParsedMs';To='QueuedMs'},
                @{Name='QueueToDispatch';From='QueuedMs';To='DispatchedMs'},@{Name='DispatchToSubmit';From='DispatchedMs';To='SubmittedMs'},
                @{Name='SubmitToHandler';From='SubmittedMs';To='HandlerCompletedMs'})){
                $observations=@($ops | ForEach-Object {$_.($stage.To)-$_.($stage.From)})
                if(-not (Test-BenchDistributionEqual $a.LocalIRCStagesMs.($stage.Name) $observations)){throw ('IRC stage distribution differs from raw timestamps: '+$stage.Name)}
            }
            $nightProbeTimes=@($ops | Where-Object {$_.Command -ceq '!night'} | ForEach-Object {$_.AckMs-$_.HandlerCompletedMs})
            if(-not (Test-BenchDistributionEqual $a.LocalIRCStagesMs.HandlerToNightProbe $nightProbeTimes)){throw 'Night verification distribution differs from raw timestamps.'}
        }
        $uiValues=New-Object 'System.Collections.Generic.List[double]';$rawTimeouts=0;$previousQueued=-1.0;$previousTimedOut=$false
        foreach($probe in @($uiTrace)){
            $queued=Get-BenchFiniteNumber $probe.QueuedMs 'dispatcher enqueue time'
            if($queued -lt 0 -or $queued -ge $duration*1000 -or $queued -le $previousQueued){throw 'Dispatcher trace timestamps are invalid.'}
            if($previousQueued -ge 0 -and $queued-$previousQueued -gt 3500){throw 'Dispatcher probe coverage gap exceeded 3.5 seconds.'}
            if($previousTimedOut -and $queued-$previousQueued -lt 1999){throw 'Dispatcher probe began before the prior deadline could expire.'}
            $previousQueued=$queued
            $previousTimedOut=$probe.Status -ceq 'TimedOut'
            if($previousTimedOut){$rawTimeouts++;if($null -ne $probe.LatencyMs){throw 'Censored UI timeout has a fabricated latency.'}}
            elseif($probe.Status -ceq 'Completed'){$delay=Get-BenchFiniteNumber $probe.LatencyMs 'dispatcher delay';if($delay -lt 0 -or $delay -gt $a.DispatcherDeadlineMs+50){throw 'Invalid dispatcher delay.'};$uiValues.Add($delay)}
            else{throw 'Unknown dispatcher probe status.'}
        }
        if($uiTrace.Count -lt 2 -or [double]$uiTrace[0].QueuedMs -gt 1500 -or
            [double]$uiTrace[-1].QueuedMs -lt $duration*1000-3500 -or
            ([double]$uiTrace[-1].QueuedMs-[double]$uiTrace[0].QueuedMs) -lt $duration*900){throw 'Dispatcher probes do not cover the measured interval.'}
        if($a.DispatcherDeadlineMs -ne 2000 -or @($uiTrace).Count -ne $a.DispatcherProbeAttempts -or $rawTimeouts -ne $a.DispatcherProbeTimeouts -or
            -not (Test-BenchDistributionEqual $a.DispatcherLatencyMs $uiValues.ToArray()) -or
            -not (Test-BenchDistributionEqual $a.CommandLatencyMs @($ops | ForEach-Object {$_.HandlerCompletedMs-$_.SubmittedMs}))){throw 'Claimed latency distributions/counts differ from raw observations.'}
        $appMetrics=Get-BenchAppMonitorMetrics $os
        if($s.ObservedPings -ne $appMetrics.UiObserved){throw 'WM_NULL summary count differs from observed samples.'}
        # A timed-out probe takes two seconds before the usual one-second delay.
        # Count that verified coverage, but do not infer latency for a timeout.
        $dispatcherCoverage=$uiTrace.Count+2*$rawTimeouts
        $measurements=($s.JavaTargetPid -eq $a.JavaPid -and $s.JavaTargetStartUtcTicks -eq $a.JavaStartUtcTicks -and
            $s.Metrics.AppCpuCorePct.Count -ge [int]($a.RequestedSeconds*.9) -and $s.Metrics.AppCpuWeightedCoveragePct -ge 90 -and
            $s.ObservedPings -ge [int]($a.RequestedSeconds*.9) -and $dispatcherCoverage -ge [int]($a.RequestedSeconds*.8))
        if(-not $measurements){$issues.Add('Required process/UI measurements did not cover the workload.')}
        $metrics=[pscustomobject]@{
            AppResidentMiB=$appMetrics.AppResidentMiB;AppPrivateMiB=$appMetrics.AppPrivateMiB
            UiPingMs=$appMetrics.UiPingMs;UiFailureRatePct=$appMetrics.UiFailureRatePct
            DispatcherTimeouts=$rawTimeouts;DispatcherAttempts=$uiTrace.Count
            DispatcherTimeoutRatePct=(100.0*$rawTimeouts/$uiTrace.Count)
            DispatcherLatencyMs=$(if($rawTimeouts -eq 0){Get-BenchDistribution $uiValues.ToArray()}else{$null})
            JavaCpuCorePctWindows=$osCpu;JavaCpuCorePctJvm=$jCpu;JavaPrivateMiB=$private;JavaResidentMiB=$resident
            HeapUsedMiB=(Get-BenchDistribution ($samples | ForEach-Object {$_.HeapUsedBytes/1MB}));HeapCommittedMiB=$committed
            HeapMaxMiB=($jLast.HeapMaxBytes/1MB);HeapUsedPctMax=(Get-BenchDistribution ($samples | ForEach-Object {100.0*$_.HeapUsedBytes/$_.HeapMaxBytes}))
            JvmSamples=$samples.Count;JvmCoverageSeconds=$span
            JavaGCCollections=($jLast.GcCount-$jFirst.GcCount);JavaGCCollectionsPerMinute=($jLast.GcCount-$jFirst.GcCount)*60/$span
            JavaGCCollectionTimeMs=($jLast.GcCollectionMs-$jFirst.GcCollectionMs)
            JavaGCPauseMs=(Get-BenchDistribution ($pauses | ForEach-Object {$_.DurationMs}));JavaLongPausesOver200Ms=@($pauses | Where-Object {$_.DurationMs -gt 200}).Count
            AllocationEstimatedMiBPerSecond=$(if($allocated.Count -gt 0){$allocationBytes/1MB/$a.ActualSeconds}else{$null})
            TPS=(Get-BenchDistribution $tickRates.ToArray());ObservedTickMs=(Get-BenchDistribution $tickTimes)
            ObservedTickOverruns50Ms=@($tickTimes | Where-Object {$_ -gt 50}).Count;LowTpsIntervals=@($tickRates | Where-Object {$_ -lt 18}).Count
            TickMethod='Minecraft JMX long[] nanoseconds; changed ring slots, not an exhaustive trace. TPS from acknowledged game-time deltas.'
        }
        $warnings.Add('Allocation is a low-rate JFR sample estimate, not exact allocated bytes. GC collection time and JFR stop-the-world pauses are separate.')
        if($a.SchemaVersion -eq 5) {
            $playerMetrics=Test-BenchPlayerEvidence $CaseDir $a $allOps
            $metrics | Add-Member -NotePropertyName Players -NotePropertyValue $playerMetrics
            $warnings.Add('Connected creative-flight player simulation was measured. No human client rendering, combat, mining or Twitch network traffic was measured. Node.js adds separate host CPU/memory load.')
        } else {$warnings.Add('Historical console-only case: no connected player or gameplay was measured.')}
    } catch {$issues.Add($_.Exception.Message);$measurements=$false}
    return [pscustomobject]@{SchemaVersion=1;Valid=($execution -and $delivered -and $processed -and $configuration -and $measurements -and $issues.Count -eq 0);
        ExecutionSucceeded=$execution;WorkloadDelivered=$delivered;MinecraftProcessed=$processed;ConfigurationApplied=$configuration;RequiredMeasurementsValid=$measurements;
        Issues=$issues.ToArray();Warnings=$warnings.ToArray();Metrics=$metrics}
}
function Write-BenchEvidenceManifest([string]$CaseDir) {
    $names=@('audit.json','operations.json','heartbeats.json','jvm-identity.json','jvm-samples.jsonl','jvm-events.jsonl','java-process-tree.json','validation.json','effective-server.properties.txt','chat-windows.json','dispatcher-probes.json')
    $a=Get-Content -LiteralPath (Join-Path $CaseDir 'audit.json') -Raw | ConvertFrom-Json
    if($a.SchemaVersion -eq 5){$names+=@('player-plan.json','player-process.json','player-events.jsonl','player-samples.json','player-summary.json','player-stderr.txt')}
    $lines=@();foreach($name in $names){$path=Join-Path $CaseDir $name;if(Test-Path -LiteralPath $path -PathType Leaf){$lines+=((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash+'  '+$name)}}
    [IO.File]::WriteAllLines((Join-Path $CaseDir 'evidence-sha256.txt'),[string[]]$lines)
}
function Test-BenchEvidenceManifest([string]$CaseDir,[string]$ExpectedHash) {
    $manifest=Join-Path $CaseDir 'evidence-sha256.txt'
    if($ExpectedHash -notmatch '^[A-Fa-f0-9]{64}$' -or (Get-FileHash -LiteralPath $manifest -Algorithm SHA256).Hash -ine $ExpectedHash){return $false}
    $seen=@{}
    foreach($line in [IO.File]::ReadAllLines($manifest)) {
        if($line -cnotmatch '^([A-Fa-f0-9]{64})  ([a-z0-9.-]+)$'){return $false}
        $hash=$Matches[1];$name=$Matches[2]
        if($seen.ContainsKey($name)){return $false};$seen[$name]=$true
        if((Get-FileHash -LiteralPath (Join-Path $CaseDir $name) -Algorithm SHA256).Hash -ine $hash){return $false}
    }
    foreach($required in @('audit.json','operations.json','heartbeats.json','jvm-identity.json','jvm-samples.jsonl','jvm-events.jsonl','java-process-tree.json','validation.json','effective-server.properties.txt','chat-windows.json','dispatcher-probes.json')){if(-not $seen.ContainsKey($required)){return $false}}
    $a=Get-Content -LiteralPath (Join-Path $CaseDir 'audit.json') -Raw | ConvertFrom-Json
    if($a.SchemaVersion -eq 5){foreach($name in @('player-plan.json','player-process.json','player-events.jsonl','player-samples.json','player-summary.json','player-stderr.txt')){if(-not $seen.ContainsKey($name)){return $false}}}
    return $true
}
function Assert-BenchBuildFingerprint([string]$SyntheticFolder,[string]$ToolRoot) {
    $published=Join-Path $SyntheticFolder 'app'
    $saved=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $SyntheticFolder 'instrumented-build-fingerprint.json') -Raw | ConvertFrom-Json
    $entries=New-Object 'System.Collections.Generic.List[string]'
    $prefix=[IO.Path]::GetFullPath($published).TrimEnd([char[]]@('\','/'))
    foreach($file in @(Get-ChildItem -LiteralPath $published -Recurse -File -ErrorAction Stop | Sort-Object FullName)) {
        $relative=$file.FullName.Substring($prefix.Length).TrimStart([char[]]@('\','/')).Replace('\','/').ToLowerInvariant()
        $entries.Add($relative+'|'+(Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash)
    }
    foreach($name in @('Run-SyntheticBench.ps1','TwitchCraftBench.ps1','BenchInjection.cs.txt','BenchDiagnostics.cs.txt','BenchAutoHeap.cs.txt','BenchUi.cs.txt','BenchEvidence.cs.txt','BenchLocalPath.cs.txt','BenchPlayers.cs.txt','BenchPlayers.cjs','package.json','package-lock.json','BenchPlayerValidation.ps1','Setup-Players.ps1','BenchJvmAgent.jar','BenchValidation.ps1','PLAYER-RUNTIME.sha256','PLAYER-RUNTIME-SOURCES.json')) {
        $entries.Add('harness/'+$name.ToLowerInvariant()+'|'+(Get-FileHash -LiteralPath (Join-Path $ToolRoot $name) -Algorithm SHA256).Hash)
    }
    if($saved.SchemaVersion -ne 1 -or ($saved.Files -join "`n") -cne ($entries.ToArray() -join "`n")) {
        throw 'Instrumented build/harness fingerprint mismatch. Rebuild a fresh isolated copy; do not mix changed instrumentation with saved results.'
    }
}
function Assert-BenchRuntimeFingerprint([string]$CaseDir,[string]$OutputFolder) {
    $identity=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'jvm-identity.json') -Raw | ConvertFrom-Json
    $tree=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'java-process-tree.json') -Raw | ConvertFrom-Json
    if([string]$tree[0].ExecutableSha256 -notmatch '^[A-Fa-f0-9]{64}$'){throw 'Actual JVM executable fingerprint is missing.'}
    $current=[ordered]@{JavaVersion=[string]$identity.JavaVersion;JavaHome=[string]$identity.JavaHome;ExecutableSha256=[string]$tree[0].ExecutableSha256}
    $path=Join-Path $OutputFolder 'java-runtime-fingerprint.json'
    if(Test-Path -LiteralPath $path){
        $old=Get-Content -Encoding UTF8 -LiteralPath $path -Raw | ConvertFrom-Json
        if($old.JavaVersion -cne $current.JavaVersion -or $old.JavaHome -ine $current.JavaHome -or $old.ExecutableSha256 -ine $current.ExecutableSha256){throw 'Actual JVM changed between cases/resume; start a fresh run rather than mix runtimes.'}
    } else {
        [IO.File]::WriteAllText($path+'.tmp',($current | ConvertTo-Json))
        [IO.File]::Move($path+'.tmp',$path)
    }
}
function Assert-BenchAgentPackage([string]$ToolRoot) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $jar=[IO.Compression.ZipFile]::OpenRead((Join-Path $ToolRoot 'BenchJvmAgent.jar'))
    try {
        $entry=$jar.GetEntry('bench-agent-source.sha256')
        if($null -eq $entry){throw 'Agent source fingerprint is missing; rebuild the JVM agent.'}
        $reader=[IO.StreamReader]::new($entry.Open())
        try{$expected=$reader.ReadToEnd().Trim()}finally{$reader.Dispose()}
        if($expected -ine (Get-FileHash -LiteralPath (Join-Path $ToolRoot 'BenchJvmAgent.java') -Algorithm SHA256).Hash){throw 'Agent JAR and Java source do not match; rebuild before running.'}
    } finally {$jar.Dispose()}
}

function Test-SavedSyntheticCase($Row, [string]$MatrixFolder) {
    # A saved ValidRun flag is NOT evidence that the underlying measurements
    # still exist and match this case. Treat damaged or missing evidence as
    # incomplete and retry this exact case with a fresh isolated process.
    try {
        if ($null -eq $Row -or $Row.ValidRun -ne 'True') { return $false }
        $duration=[int]$Row.RequestedSeconds
        if ($duration -le 0 -or $duration % 60 -ne 0) { return $false }
        $scenario='synth_'+$Row.Profile+'_'+$Row.Window+'_'+$Row.Workload+'_m'+($duration/60)+'_r'+$Row.Repeat
        $detail=[string]$Row.DetailFolder
        if ([string]::IsNullOrWhiteSpace($detail) -or -not (Test-Path -LiteralPath $detail -PathType Container)) { return $false }
        $summaryFile=Join-Path $detail 'summary.json'
        $samplesFile=Join-Path $detail 'samples.csv'
        $auditFile=Join-Path $MatrixFolder ($scenario+'.json')
        # A completed-case flag alone cannot prove that the original process
        # exited cleanly, or that detailed evidence has not changed since capture.
        # These hashes were written AFTER measurement, not during sampling.
        if ([string]$Row.ProcessExitCode -cne '0') { return $false }
        foreach ($field in @('SummarySha256','SamplesSha256','AuditSha256')) {
            $value=[string]$Row.$field
            if ($value -notmatch '^[A-Fa-f0-9]{64}$') { return $false }
        }
        if (-not (Test-Path -LiteralPath $summaryFile -PathType Leaf) -or
            -not (Test-Path -LiteralPath $samplesFile -PathType Leaf) -or
            -not (Test-Path -LiteralPath $auditFile -PathType Leaf)) { return $false }
        if ((Get-FileHash -LiteralPath $summaryFile -Algorithm SHA256).Hash -ine $Row.SummarySha256 -or
            (Get-FileHash -LiteralPath $samplesFile -Algorithm SHA256).Hash -ine $Row.SamplesSha256 -or
            (Get-FileHash -LiteralPath $auditFile -Algorithm SHA256).Hash -ine $Row.AuditSha256) { return $false }
        $s=Get-Content -LiteralPath $summaryFile -Raw | ConvertFrom-Json
        $a=Get-Content -LiteralPath $auditFile -Raw | ConvertFrom-Json
        if ($s.Type -ne 'Monitor' -or $s.Completion -ne 'Completed duration' -or
            $s.Scenario -cne $scenario -or $s.PhaseMode -ne 'Fixed' -or
            $s.WorkloadSource -ne 'Synthetic' -or
            $s.AppProcessId -le 0 -or $s.AppProcessStartUtcTicks -le 0 -or
            [int]$s.AppProcessId -ne [int]$Row.MonitoredProcessId -or
            [string]$s.AppProcessStartUtcTicks -cne [string]$Row.MonitoredProcessStartUtcTicks -or
            $s.SampleCount -lt $duration*0.83 -or
            $s.DurationSeconds -lt ($duration-2) -or
            $s.DurationSeconds -gt ($duration+10) -or
            [Math]::Abs([double]$a.ActualSeconds-$duration) -gt 1.5 -or
            $s.Metrics.AppCpuCorePct.Count -lt $duration*0.66 -or
            $s.Metrics.AppWorkingMB.Count -lt $duration*0.83 -or
            $s.ObservedPings -lt $duration*0.66 -or
            $null -eq $s.Metrics.AppCpuCorePctTimeWeighted -or
            $null -eq $s.Metrics.AppCpuWeightedCoveragePct -or
            [double]$s.Metrics.AppCpuWeightedCoveragePct -lt 90 -or
            $a.Profile -cne $Row.Profile -or $a.Workload -cne $Row.Workload -or
            $a.Window -cne $Row.Window -or [int]$a.RequestedSeconds -ne $duration -or
            $a.StatisticsPersistenceVerified -ne $true -or
            $a.UiFlushVerified -ne $true -or $a.StatisticsExceptions -ne 0 -or
            $a.MissedMinecraftLogs -ne 0 -or $a.MissedTwitchLogs -ne 0 -or
            $a.MissedStatisticsCalls -ne 0 -or
            ($Row.Workload -in @('Stress','Cycle','Burst','Roster') -and
                ($a.MinecraftLogs -lt (400*$duration*0.985) -or
                 $a.TwitchLogs -lt (200*$duration*0.985) -or
                 $a.StatisticsCalls -lt (5*$duration*0.985) -or
                 $a.ViewerRosterUpdates -lt ($duration-2) -or
                 $a.MaximumProducerLagSeconds -gt 0.75)) -or
            ($Row.Workload -in @('Protocol','Tokens','LargeTokens','Dispatcher','Queue','Rendering') -and
                ($a.DiagnosticOperations -le 0 -or $a.DiagnosticFailures -ne 0 -or
                 $a.DiagnosticTimedBatchCount -le 0 -or $a.DiagnosticSampledBatchCount -le 0 -or
                 $a.DiagnosticSampledBatchCount -gt 8192 -or
                 $a.DiagnosticSampledBatchCount -gt $a.DiagnosticTimedBatchCount)) -or
            ($Row.Workload -eq 'LargeTokens' -and $a.DiagnosticSeededViewerAccounts -ne 5000) -or
            ($Row.Workload -eq 'Rendering' -and $a.DiagnosticWpfRenderingCallbacks -lt 30) -or
            ($Row.Workload -eq 'Queue' -and
                ($a.QueueAccepted -le 0 -or $a.QueueRejected -le 0 -or
                 $a.QueueAccepted -ne $a.QueueCompleted -or
                 $null -eq $a.QueueDrainMilliseconds)) -or
            ($Row.Workload -eq 'Cycle' -and
                $a.CompletedWindowTransitions -lt ([Math]::Floor($duration/10.0)-1)) -or
            -not [string]::IsNullOrWhiteSpace([string]$a.Error)) { return $false }
        # Check that CSV still has the underlying measurement rows rather
        # than only a summary claiming that samples were captured.
        $sampleLines=0
        $reader=[IO.File]::OpenText($samplesFile)
        try {while ($null -ne $reader.ReadLine()) {$sampleLines++}}
        finally {$reader.Dispose()}
        # Monitor CSV contains one header and exactly SampleCount data rows;
        # extra unindexed samples are not evidence of the claimed run either.
        if ($sampleLines -ne ([int]$s.SampleCount+1) -or $sampleLines -lt $duration*0.83) { return $false }
        return $true
    } catch { return $false }
}

# Shared acceptance criteria for guided real-world cases and offline comparisons.
    function Test-BenchGuidedEvidence($Record, [int]$ExpectedMinutes) {
        try {
            if ($null -eq $Record -or $Record.ValidRun -ne 'True' -or
                [string]::IsNullOrWhiteSpace([string]$Record.ResultFolder)) { return $false }
            $declaredKey=[string]$Record.Profile+'_'+[string]$Record.DeclaredServerHeapGB+'GB_'+[string]$Record.DeclaredWorkload+'_rep'+[string]$Record.Repeat
            if ([string]$Record.Key -cne $declaredKey) { return $false }
            $resultDir=[string]$Record.ResultFolder
            $summaryPath=Join-Path $resultDir 'summary.json'
            $samplesPath=Join-Path $resultDir 'samples.csv'
            if (-not (Test-Path -LiteralPath $summaryPath -PathType Leaf) -or
                -not (Test-Path -LiteralPath $samplesPath -PathType Leaf)) { return $false }
            # Check cryptographic evidence, not only CSV line counts.
            if ([string]$Record.SummarySha256 -notmatch '^[A-Fa-f0-9]{64}$' -or
                [string]$Record.SamplesSha256 -notmatch '^[A-Fa-f0-9]{64}$' -or
                [string]$Record.ProcessStamp -notmatch '^[0-9]+_[0-9]+$' -or
                (Get-FileHash -LiteralPath $summaryPath -Algorithm SHA256).Hash -ine $Record.SummarySha256 -or
                (Get-FileHash -LiteralPath $samplesPath -Algorithm SHA256).Hash -ine $Record.SamplesSha256) { return $false }
            $s=Get-Content -LiteralPath $summaryPath -Raw | ConvertFrom-Json
            if ($s.Type -ne 'Monitor' -or $s.Completion -ne 'Completed duration' -or
                $s.Scenario -cne $Record.Key -or $s.PhaseMode -ne 'Fixed' -or
                $s.WorkloadSource -ne 'Manual' -or
                [string]::IsNullOrWhiteSpace([string]$s.Machine.Sha256) -or
                [string]$Record.BinaryFingerprint -notmatch '^[A-Fa-f0-9]{64}$' -or
                [string]$s.Machine.BinaryFingerprint -cne [string]$Record.BinaryFingerprint -or
                ($s.AppProcessId.ToString()+'_'+$s.AppProcessStartUtcTicks.ToString()) -cne [string]$Record.ProcessStamp -or
                ($s.JavaTargetPid.ToString()+'_'+$s.JavaTargetStartUtcTicks.ToString()) -cne [string]$Record.JavaStamp -or
                $s.SampleCount -lt $ExpectedMinutes*54 -or
                $s.DurationSeconds -lt ($ExpectedMinutes*60-3) -or
                $s.DurationSeconds -gt ($ExpectedMinutes*60+10) -or
                $s.Metrics.AppWorkingMB.Count -lt $ExpectedMinutes*54 -or
                $s.Metrics.AppCpuCorePct.Count -lt $ExpectedMinutes*48 -or
                $s.ObservedPings -lt $ExpectedMinutes*48 -or
                $s.Metrics.JavaWorkingMB.Count -lt $ExpectedMinutes*45 -or
                $s.Metrics.JavaCpuCorePct.Count -lt $ExpectedMinutes*40 -or
                $null -eq $s.Metrics.AppCpuCorePctTimeWeighted -or
                $null -eq $s.Metrics.AppCpuWeightedCoveragePct -or
                $s.Metrics.AppCpuWeightedCoveragePct -lt 90) { return $false }
            # Count every raw sample and retain only the final ten CSV records
            # in one streaming pass. Loading the entire CSV a second time for
            # the tail needlessly allocates thousands of objects on long runs.
            $tailLines=New-Object 'System.Collections.Generic.Queue[string]'
            $reader=[IO.File]::OpenText($samplesPath)
            try {
                $header=$reader.ReadLine()
                if ([string]::IsNullOrWhiteSpace($header)) { return $false }
                $lineCount=1
                while ($null -ne ($line=$reader.ReadLine())) {
                    $lineCount++
                    $tailLines.Enqueue($line)
                    if ($tailLines.Count -gt 10) { [void]$tailLines.Dequeue() }
                }
            } finally { $reader.Dispose() }
            if ($lineCount -ne ([int]$s.SampleCount+1)) { return $false }
            # A JVM that exits at the end cannot pass based only on earlier
            # readings, even when total sample coverage is high.
            $csvTail=@([string[]](@($header)+@($tailLines.ToArray())) | ConvertFrom-Csv)
            if (@($csvTail | Where-Object { [int]$_.JavaCount -gt 0 }).Count -lt 5) { return $false }
            # Five early readings are not enough if the JVM disappeared in the
            # final seconds. Allow brief sampler jitter, but require a Java
            # observation among the final three samples of the actual run.
            if (@($csvTail | Select-Object -Last 3 | Where-Object { [int]$_.JavaCount -gt 0 }).Count -eq 0) { return $false }
            return $true
        } catch { return $false }
    }
){throw 'Minecraft 26.1 is no longer supported by UltraBench. Select Minecraft 26.3 or 26.4.'}
    if($ServerJar){$ServerJar=[IO.Path]::GetFullPath($ServerJar)}
    if($Directory){$Directory=[IO.Path]::GetFullPath($Directory)}
    if($JavaExe){$JavaExe=[IO.Path]::GetFullPath($JavaExe)}
    # In-process stages receive the complete selection verified by the master.
    # They still check EULA, isolation, hashes and the actual JVM independently.
    if($Version -and $ServerJar -and $JavaExe -and $Directory -and -not $VerifyRuntime){
        return [pscustomobject]@{Directory=$Directory;Version=$Version;Jar=$ServerJar;Java=$JavaExe}
    }
    $defaultDirectory=''
    $server=$null
    if($env:APPDATA){
        $appFolder=Join-Path $env:APPDATA 'TwitchCraft'
        $defaultDirectory=Join-Path $appFolder 'MCServer'
        $configFile=Join-Path $appFolder 'config.json'
        if([IO.File]::Exists($configFile)){
            try {$server=Get-BenchConfigField ([IO.File]::ReadAllText($configFile) | ConvertFrom-Json) 'Server'}
            catch {Write-Warning 'TwitchCraft saved settings could not be read. Searching for an existing local server.'}
        }
    }
    $savedDirectory=Get-BenchLocalPath (Get-BenchConfigField $server 'ServerDirectory')
    $savedJar=Get-BenchLocalPath (Get-BenchConfigField $server 'JarPath')
    $preferredVersion=$Version
    if(-not $preferredVersion -and -not $Directory){$preferredVersion=Get-BenchConfigField $server 'MinecraftVersion'}
    $preferredVersion=$preferredVersion -replace '^(26\.\d+)\.0$','$1'
    $configuredJava=Get-BenchConfigField (Get-BenchConfigField $server 'Java') 'ExecutablePath'
    Add-Type -AssemblyName System.IO.Compression
    $folders=if($Directory){@($Directory)}
        elseif($ServerJar){@([IO.Path]::GetDirectoryName($ServerJar),$savedDirectory,$defaultDirectory)}
        else {Get-BenchServerSearchFolders $savedDirectory $savedJar $defaultDirectory}
    $eulaMissing=$null
    $jdkMissing=$null
    $javaByMajor=@{}
    foreach($folder in $folders | Where-Object {$_} | Select-Object -Unique){
        if(-not [IO.Directory]::Exists($folder)){continue}
        $jars=if($ServerJar){@($ServerJar)}
            else {
                if($savedJar -and [IO.Path]::GetDirectoryName($savedJar) -ieq $folder){$savedJar}
                Get-ChildItem -LiteralPath $folder -Filter '*.jar' -File -ErrorAction SilentlyContinue |
                    Where-Object {$_.Name -match '^(?:twitchcraft-server|minecraft[_-]server|server)(?:[-_.][\d.]+)?\.jar$'} |
                    Sort-Object Name | ForEach-Object {$_.FullName}
            }
        foreach($jar in $jars | Select-Object -Unique){
            if(-not [IO.File]::Exists($jar)){continue}
            $info=Get-BenchServerJarInfo $jar
            if(-not $info -or ($preferredVersion -and $info.Version -cne $preferredVersion)){continue}
            if(-not (Test-BenchAcceptedEula $folder)){
                if(-not $eulaMissing){$eulaMissing=Join-Path $folder 'eula.txt'}
                continue
            }
            if(-not $javaByMajor.ContainsKey($info.JavaMajor)){
                $javaByMajor[$info.JavaMajor]=if($JavaExe){Find-BenchJava $JavaExe $info.JavaMajor -Explicit}
                    else {Find-BenchJava $configuredJava $info.JavaMajor}
            }
            $java=$javaByMajor[$info.JavaMajor]
            if(-not $java){
                if(-not $jdkMissing){
                    $jdkMissing="Minecraft $($info.Version) at $jar needs the Windows x64 JDK $($info.JavaMajor)."
                    if($JavaExe){$jdkMissing+=" The selected Java executable did not pass its version and architecture check: $JavaExe"}
                    $jdkMissing+="`nThe server JAR and accepted EULA were found. Install JDK $($info.JavaMajor) using Oracle's Windows x64 Installer, then reopen UltraBench."
                }
                continue
            }
            Write-Host ("Minecraft $($info.Version) JAR: $jar") -ForegroundColor Cyan
            Write-Host ("Accepted EULA: "+(Join-Path $folder 'eula.txt')) -ForegroundColor Cyan
            Write-Host ("Java $($info.JavaMajor) x64: $java") -ForegroundColor Cyan
            return [pscustomobject]@{Directory=$folder;Version=$info.Version;Jar=$jar;Java=$java}
        }
    }
    if($jdkMissing){throw ($jdkMissing+"`nhttps://www.oracle.com/java/technologies/downloads/")}
    $reason=if($eulaMissing){"Minecraft server JAR found. An accepted Minecraft EULA is needed at $eulaMissing."}
        elseif($ServerJar){"The selected JAR could not be read as a Minecraft $Version server: $ServerJar"}
        elseif($preferredVersion){"No matching Minecraft $preferredVersion server JAR was found for the saved TwitchCraft version."}
        else {'No usable Minecraft server JAR was found in the setup locations.'}
    throw (Get-BenchServerSetupHelp $reason)
}
function Test-BenchHeapRowIdentity($Row,$audit,$summary) {
    try {
        if([string]$Row.Repeat -cnotmatch '^(?:[1-9]|[12][0-9]|30)$'){return $false}
        if(($audit.PhaseMode -ceq 'FourPhase' -or ($audit.LocalIRCPath -and -not $audit.ChatSpikeRecovery)) -and [string]$Row.Repeat -cne '1'){return $false}
        $key=if($audit.ChatSpikeRecovery){'ChatSpike_rep'+$Row.Repeat}elseif($audit.LocalIRCPath){'LOCAL_SYNTHETIC_IRC_PATH'}elseif($audit.PhaseMode -eq 'FourPhase'){'AUTOMATED_FOUR_PHASE_MINECRAFT'}else{$audit.Profile+'_'+$audit.HeapGB+'GB_'+$audit.Workload+'_rep'+$Row.Repeat}
        if($audit.SchemaVersion -eq 5){$key+='_P'+$audit.PlayerCount;if([string]$Row.PlayerCount -cne [string]$audit.PlayerCount){return $false}}
        return ($Row.Key -ceq $key -and $summary.Scenario -ceq $key -and $Row.Profile -ceq $audit.Profile -and
            [string]$Row.HeapGB -ceq [string]$audit.HeapGB -and $Row.Workload -ceq $audit.Workload -and
            [string]$Row.AppPid -ceq [string]$summary.AppProcessId -and [string]$Row.AppStartUtcTicks -ceq [string]$summary.AppProcessStartUtcTicks -and
            $Row.JavaStamp -ceq ([string]$audit.JavaPid+'_'+[string]$audit.JavaStartUtcTicks))
    } catch {return $false}
}
function Export-BenchCsvInvariant($Objects,[string]$Path) {
    $previous=[Threading.Thread]::CurrentThread.CurrentCulture
    try {
        [Threading.Thread]::CurrentThread.CurrentCulture=[Globalization.CultureInfo]::InvariantCulture
        $Objects | Export-Csv -LiteralPath $Path -NoTypeInformation -Encoding UTF8
    } finally {[Threading.Thread]::CurrentThread.CurrentCulture=$previous}
}
function Get-BenchMinecraftCases([int[]]$Counts,[int]$Repeats,[string]$Mode) {
    foreach($count in $Counts) {
        switch($Mode) {
            'FourPhase' {
                [pscustomobject]@{Key="AUTOMATED_FOUR_PHASE_MINECRAFT_P$count";Profile='Normal';HeapGB=4;Load='FourPhase';Repeat=1;PlayerCount=$count}
            }
            'LocalPath' {
                [pscustomobject]@{Key="LOCAL_SYNTHETIC_IRC_PATH_P$count";Profile='Normal';HeapGB=4;Load='Low';Repeat=1;PlayerCount=$count}
            }
            'ChatSpike' {
                foreach($repeat in 1..$Repeats) {
                    [pscustomobject]@{Key="ChatSpike_rep${repeat}_P$count";Profile='Normal';HeapGB=4;Load='ChatSpike';Repeat=$repeat;PlayerCount=$count}
                }
            }
            'HeapMatrix' {
                foreach($repeat in 1..$Repeats) {
                    foreach($profile in @('Minimum','LowResource','Normal','Maximum')) {
                        foreach($heap in @(2,4,8,16)) {
                            foreach($load in @('Low','Normal','Heavy')) {
                                [pscustomobject]@{Key="${profile}_${heap}GB_${load}_rep${repeat}_P$count";Profile=$profile;HeapGB=$heap;Load=$load;Repeat=$repeat;PlayerCount=$count}
                            }
                        }
                    }
                }
            }
            default {throw "Unknown Minecraft benchmark mode: $Mode"}
        }
    }
}

function Get-BenchAppMonitorMetrics($Samples) {
    $resident=New-Object 'System.Collections.Generic.List[double]'
    $private=New-Object 'System.Collections.Generic.List[double]'
    $ui=New-Object 'System.Collections.Generic.List[double]'
    $observed=0
    $unresponsive=0
    foreach($sample in $Samples) {
        foreach($counter in @(@{Name='AppWorkingBytes';Values=$resident},@{Name='AppPrivateBytes';Values=$private})) {
            $bytes=Get-BenchFiniteNumber $sample.($counter.Name) $counter.Name
            if($bytes -le 0 -or $bytes -ne [Math]::Floor($bytes)){throw 'Invalid raw TwitchCraft memory counter.'}
            $counter.Values.Add($bytes/1MB)
        }
        switch -CaseSensitive ([string]$sample.UiResponsive) {
            'True' {
                $observed++
                $ms=Get-BenchFiniteNumber $sample.UiPingMs 'WM_NULL response time'
                if($ms -lt 0){throw 'Negative WM_NULL response time.'}
                $ui.Add($ms)
            }
            'False' {$observed++;$unresponsive++}
            '' {}
            default {throw 'Unknown WM_NULL observation status.'}
        }
        if($sample.UiResponsive -cne 'True' -and -not [string]::IsNullOrWhiteSpace($sample.UiPingMs)){
            throw 'A timed-out or unavailable WM_NULL probe has a reported latency.'
        }
    }
    return [pscustomobject]@{
        AppResidentMiB=(Get-BenchDistribution $resident.ToArray())
        AppPrivateMiB=(Get-BenchDistribution $private.ToArray())
        UiPingMs=(Get-BenchDistribution $ui.ToArray())
        UiObserved=$observed;UiUnresponsive=$unresponsive
        UiFailureRatePct=$(if($observed){100.0*$unresponsive/$observed}else{$null})
    }
}

function Get-BenchDistribution($Values) {
    $v=[System.Collections.Generic.List[double]]::new()
    foreach($value in $Values){
        if($null -eq $value){continue}
        $number=[double]$value
        if(-not [double]::IsNaN($number) -and -not [double]::IsInfinity($number)){$v.Add($number)}
    }
    if ($v.Count -eq 0) {return [pscustomobject]@{Count=0;Mean=$null;P50=$null;P95=$null;P99=$null;Max=$null}}
    $v.Sort()
    $sum=0.0
    foreach($number in $v){$sum+=$number}
    return [pscustomobject]@{Count=$v.Count;Mean=($sum/$v.Count);P50=$v[[Math]::Max(0,[int][Math]::Ceiling($v.Count*.5)-1)];P95=$v[[Math]::Max(0,[int][Math]::Ceiling($v.Count*.95)-1)];P99=$v[[Math]::Max(0,[int][Math]::Ceiling($v.Count*.99)-1)];Max=$v[-1]}
}

function Get-BenchFiniteNumber($Value,[string]$Name) {
    if($Value -is [int] -or $Value -is [long]){return [double]$Value}
    if($Value -is [double]){
        if([double]::IsNaN($Value) -or [double]::IsInfinity($Value)){throw ('Non-finite '+$Name)}
        return $Value
    }
    if($null -eq $Value -or $Value -is [bool] -or $Value -is [array]){throw ('Missing/non-numeric '+$Name)}
    $number=0.0
    $numericText=if($Value -is [IFormattable]){$Value.ToString($null,[Globalization.CultureInfo]::InvariantCulture)}else{[string]$Value}
    if(-not [double]::TryParse($numericText,[Globalization.NumberStyles]::Float,[Globalization.CultureInfo]::InvariantCulture,[ref]$number) -or [double]::IsNaN($number) -or [double]::IsInfinity($number)){throw ('Non-finite '+$Name)}
    return $number
}
function Test-BenchDistributionEqual($Claim,$Values) {
    $actual=Get-BenchDistribution $Values
    if($Claim.Count -ne $actual.Count){return $false}
    foreach($field in @('Mean','P50','P95','P99','Max')) {
        if($null -eq $actual.$field){if($null -ne $Claim.$field){return $false};continue}
        if([Math]::Abs((Get-BenchFiniteNumber $Claim.$field $field)-$actual.$field) -gt 0.000001){return $false}
    }
    return $true
}
function Test-BenchIndexedHashes($Row) {
    try {
        foreach($part in @(@{Name='summary.json';Hash='SummarySha256';Path=(Join-Path $Row.MonitorFolder 'summary.json')},@{Name='samples.csv';Hash='SamplesSha256';Path=(Join-Path $Row.MonitorFolder 'samples.csv')},@{Name='audit.json';Hash='AuditSha256';Path=$Row.AuditPath})){
            $expected=[string]$Row.($part.Hash)
            if($expected -notmatch '^[0-9A-Fa-f]{64}$' -or (Get-FileHash -LiteralPath $part.Path -Algorithm SHA256).Hash -ine $expected){return $false}
        }
        if(-not (Test-BenchEvidenceManifest (Split-Path -Parent $Row.AuditPath) ([string]$Row.EvidenceManifestSha256))){return $false}
        $audit=Get-Content -Encoding UTF8 -LiteralPath $Row.AuditPath -Raw | ConvertFrom-Json
        $summary=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $Row.MonitorFolder 'summary.json') -Raw | ConvertFrom-Json
        $minutes=([double]$audit.RequestedSeconds)/60.0
        # Also enforce the original autoheap runner's monitor completeness rules.
        # Reporters and comparisons must not accept a row that the runner would
        # have rejected, even if its CSV index and hashed raw files agree.
        return ((Test-BenchHeapRowIdentity $Row $audit $summary) -and
            $minutes -ge 1 -and $minutes -le 30 -and
            $summary.Type -eq 'Monitor' -and $summary.Completion -eq 'Completed duration' -and
            $summary.WorkloadSource -eq 'Synthetic' -and $summary.PhaseMode -ceq $audit.PhaseMode -and
            $summary.DurationSeconds -ge ([double]$audit.RequestedSeconds-1) -and
            $summary.DurationSeconds -le ([double]$audit.RequestedSeconds+10) -and
            $summary.Metrics.JavaWorkingMB.Count -ge $minutes*50 -and
            $summary.Metrics.JavaCpuCorePct.Count -ge $minutes*45 -and
            $summary.Metrics.AppCpuCorePct.Count -ge $minutes*45)
    } catch {return $false}
}

# Report-only reuse within one runner invocation. Cached entries contain the
# small verdict/aggregate object, never raw traces. Every lookup still checks
# the indexed hashes and the complete raw evidence manifest.
function Get-BenchValidatorFingerprint([string]$ToolRoot) {
    return ((Get-FileHash -LiteralPath (Join-Path $ToolRoot 'BenchValidation.ps1') -Algorithm SHA256).Hash+'|'+
        (Get-FileHash -LiteralPath (Join-Path $ToolRoot 'BenchPlayerValidation.ps1') -Algorithm SHA256).Hash+'|'+
        $PSVersionTable.PSVersion.ToString()+'|'+[Environment]::Version.ToString()+'|'+[Diagnostics.Stopwatch]::Frequency)
}
function Get-BenchEvidenceCacheKey($Row) {
    return (([IO.Path]::GetFullPath([string]$Row.AuditPath))+'|'+([IO.Path]::GetFullPath([string]$Row.MonitorFolder))+'|'+
        [string]$Row.EvidenceManifestSha256+'|'+[string]$Row.SummarySha256+'|'+[string]$Row.SamplesSha256+'|'+[string]$Row.AuditSha256)
}
function Get-BenchReportEvidence($Row,$Cache,[string]$ValidatorFingerprint) {
    if(-not (Test-BenchIndexedHashes $Row)){return [pscustomobject]@{HashesValid=$false;Validation=$null;FromCache=$false}}
    $validation=$null;$cached=$false
    if($null -ne $Cache -and -not [string]::IsNullOrWhiteSpace($ValidatorFingerprint)){
        try {
            $key=Get-BenchEvidenceCacheKey $Row
            if($Cache.ContainsKey($key)){
                $entry=$Cache[$key]
                if($entry.ValidatorFingerprint -ceq $ValidatorFingerprint -and $entry.Validation.Valid -eq $true){
                    $validation=$entry.Validation;$cached=$true
                }
            }
        } catch { # A malformed/stale cache is only a miss, never failed evidence.
            $validation=$null;$cached=$false
        }
    }
    if($null -eq $validation){$validation=Test-BenchHeapEvidence (Split-Path -Parent $Row.AuditPath) $Row.MonitorFolder}
    return [pscustomobject]@{HashesValid=$true;Validation=$validation;FromCache=$cached}
}

function Read-BenchJsonLines([string]$Path) {
    # Stream long JVM trace files instead of materializing every raw line.
    # All nonblank JSON records are still parsed and validated by callers.
    $reader=[IO.File]::OpenText($Path)
    try {
        while ($null -ne ($line=$reader.ReadLine())) {
            if (-not [string]::IsNullOrWhiteSpace($line)) { ConvertFrom-Json -InputObject $line -ErrorAction Stop }
        }
    } finally { $reader.Dispose() }
}
function Read-BenchJsonArray([string]$Path) {
    $json=[IO.File]::ReadAllText($Path)
    if(-not $json.TrimStart().StartsWith('[')){throw ('Expected a JSON array: '+$Path)}
    $records=ConvertFrom-Json -InputObject $json -ErrorAction Stop
    # Windows PowerShell 5.1 emits the array as one pipeline object. Explicit
    # enumeration also handles PowerShell 7, singleton arrays and empty arrays.
    foreach($record in $records){$record}
}
function Confirm-BenchJvm([string]$CaseDir,[string]$Nonce,[int]$AppPid,[long]$AppStart,[string]$Jar,[int]$HeapGB) {
    $identity=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'jvm-identity.json') -Raw | ConvertFrom-Json
    if ($identity.Nonce -cne $Nonce -or $identity.SchemaVersion -ne 1) {throw 'JVM identity nonce/schema mismatch.'}
    $actual=Get-Process -Id ([int]$identity.Pid) -ErrorAction Stop
    $stamp=$actual.StartTime.ToUniversalTime().Ticks
    $createdMs=([DateTimeOffset]$actual.StartTime.ToUniversalTime()).ToUnixTimeMilliseconds()
    if ([Math]::Abs($createdMs-[long]$identity.StartEpochMs) -gt 10000) {throw 'JVM runtime start disagrees with Windows process creation.'}
    $all=@(Get-CimInstance Win32_Process -ErrorAction Stop)
    $byId=@{};foreach($item in $all) {$byId[[int]$item.ProcessId]=$item}
    $tree=New-Object 'System.Collections.Generic.List[object]'
    $id=[int]$identity.Pid; $found=$false; $childStart=[long]::MaxValue
    for($depth=0;$depth -lt 12;$depth++) {
        if (-not $byId.ContainsKey($id)) {throw 'JVM ancestor disappeared during identity verification.'}
        $item=$byId[$id];$p=Get-Process -Id $id -ErrorAction Stop
        $start=$p.StartTime.ToUniversalTime().Ticks
        if ($start -gt $childStart) {throw 'JVM ancestor PID was reused.'}
        $childStart=$start
        $imageHash=if($depth -eq 0){(Get-FileHash -LiteralPath ([string]$item.ExecutablePath) -Algorithm SHA256).Hash}else{''}
        $tree.Add([pscustomobject]@{Pid=$id;ParentPid=[int]$item.ParentProcessId;StartUtcTicks=$start;ExecutablePath=$item.ExecutablePath;ExecutableSha256=$imageHash;CommandLine=$item.CommandLine})
        if ($id -eq $AppPid) {if($start -ne $AppStart){throw 'Application PID was reused.'};$found=$true;break}
        $id=[int]$item.ParentProcessId
    }
    if (-not $found) {throw 'Actual JVM is not descended from this isolated TwitchCraft process.'}
    $cmd=[string]$byId[[int]$identity.Pid].CommandLine
    $args=@($identity.InputArguments)
    if ($args -cnotcontains '-Xms2G' -or $args -cnotcontains ('-Xmx'+$HeapGB+'G') -or
        $cmd -notmatch ('(?i)(?:^|[\s"])\-Xmx'+$HeapGB+'G(?:$|[\s"])') -or
        $cmd -notmatch '(?i)(?:^|[\s"])\-Xms2G(?:$|[\s"])' -or
        $cmd.IndexOf([IO.Path]::GetFullPath($Jar),[StringComparison]::OrdinalIgnoreCase) -lt 0 -or
        ([string]$identity.Command).IndexOf([IO.Path]::GetFullPath($Jar),[StringComparison]::OrdinalIgnoreCase) -lt 0) {
        throw 'Actual in-JVM arguments/Windows command line do not identify the requested disposable Minecraft JVM.'
    }
    $image=[string]$byId[[int]$identity.Pid].ExecutablePath
    $javaBin=Join-Path ([string]$identity.JavaHome) 'bin'
    if (-not ([string]::Equals($image,(Join-Path $javaBin 'java.exe'),[StringComparison]::OrdinalIgnoreCase) -or
        [string]::Equals($image,(Join-Path $javaBin 'javaw.exe'),[StringComparison]::OrdinalIgnoreCase))) {throw 'JVM executable does not agree with java.home.'}
    [IO.File]::WriteAllText((Join-Path $CaseDir 'java-process-tree.json'),(ConvertTo-Json -InputObject $tree.ToArray() -Depth 6))
    return [pscustomobject]@{Pid=[int]$identity.Pid;StartTicks=$stamp;CommandLine=$cmd}
}
function Test-BenchHeapEvidence([string]$CaseDir,[string]$MonitorDir) {
    $issues=New-Object 'System.Collections.Generic.List[string]'
    $warnings=New-Object 'System.Collections.Generic.List[string]'
    $execution=$false;$delivered=$false;$processed=$false;$configuration=$false;$measurements=$false
    $metrics=$null
    try {
        $a=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'audit.json') -Raw | ConvertFrom-Json
        $s=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $MonitorDir 'summary.json') -Raw | ConvertFrom-Json
        $identity=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'jvm-identity.json') -Raw | ConvertFrom-Json
        $tree=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'java-process-tree.json') -Raw | ConvertFrom-Json
        $allOps=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'operations.json') -Raw | ConvertFrom-Json
        $ops=@($allOps | Where-Object {$_.Kind -in @('Workload','LocalIRC')})
        $beats=@(Read-BenchJsonArray (Join-Path $CaseDir 'heartbeats.json') | Sort-Object AtMs)
        $allSamples=@(Read-BenchJsonLines (Join-Path $CaseDir 'jvm-samples.jsonl'))
        $samples=@($allSamples | Where-Object {$_.EpochMs -ge $a.MeasureStartEpochMs -and $_.EpochMs -le $a.MeasureEndEpochMs})
        $events=@(Read-BenchJsonLines (Join-Path $CaseDir 'jvm-events.jsonl'))
        $during=@($events | Where-Object {$_.EpochMs -ge $a.MeasureStartEpochMs -and $_.EpochMs -le $a.MeasureEndEpochMs})
        $os=@(Import-Csv -LiteralPath (Join-Path $MonitorDir 'samples.csv'))
        $registeredMix=@('!night','!troll','!help','!playerlist','!tokens','!tokenleaderboard','!tokenrank','!anvil')
        if($a.SchemaVersion -ne 5 -or $a.RealCommandHandler -ne $true -or $a.GameplayCommand -cne 'Mixed' -or
            $a.GameplayNightCost -le 0 -or $a.GameplayTrollCost -le 0 -or $a.GameplayAnvilCost -le 0 -or
            $a.AnvilInterval -ne 64 -or $a.BenchmarkViewerCount -ne 32 -or
            $a.DaytimeQuery -cnotin @('time query daytime','time query minecraft:day') -or
            @($a.CommandMix).Count -ne $registeredMix.Count){
            throw 'Only the documented real mixed-command workload is accepted; start a fresh run.'
        }
        for($mixIndex=0;$mixIndex -lt $registeredMix.Count;$mixIndex++){
            if($a.CommandMix[$mixIndex] -cne $registeredMix[$mixIndex]){
                throw 'Recorded command mix differs from the actual workload contract.'
            }
        }
        $sampleSchemas=@{}
        foreach($sample in $allSamples){
            $sampleSchema=1
            if($sample.PSObject.Properties.Name -contains 'SampleSchemaVersion'){
                $sampleSchema=Get-BenchFiniteNumber $sample.SampleSchemaVersion 'JVM sample schema'
                if($sampleSchema -ne 2){throw 'Unknown JVM sample schema.'}
                # JFR can deliver measured events during the post-window drain.
                # Check the entire trace, including startup and drain samples.
                if((Get-BenchFiniteNumber $sample.EventWriteFailures 'JVM event write failures') -ne 0){throw 'JVM diagnostic event writes failed; missing GC/JFR events cannot be treated as zero.'}
            }
            $sampleSchemas[[string]$sampleSchema]=$true
        }
        if($sampleSchemas.Count -ne 1){throw 'JVM sample schema changed or telemetry is missing.'}
        if($sampleSchemas.ContainsKey('1')){$warnings.Add('Legacy JVM telemetry has no event-write loss counter. JFR readiness is checked, but file-specific event write loss cannot be independently excluded. Use fresh captures for stronger GC/JFR evidence.')}
        if($a.Profile -cnotin @('Minimum','LowResource','Normal','Maximum') -or $a.HeapGB -notin @(2,4,8,16) -or
            $a.PhaseMode -cnotin @('Fixed','FourPhase') -or $a.LocalIRCPath -isnot [bool] -or $a.ChatSpikeRecovery -isnot [bool]){throw 'Invalid profile/heap/workload schema.'}
        $duration=Get-BenchFiniteNumber $a.RequestedSeconds 'requested duration'
        if($duration -lt 60 -or $duration -gt 1800 -or $duration -ne [Math]::Floor($duration)){throw 'Unsupported measured duration.'}
        if($a.PhaseMode -eq 'FourPhase'){
            if($duration -ne 1200 -or $a.Workload -cne 'FourPhase' -or $a.Profile -cne 'Normal' -or $a.HeapGB -ne 4 -or $a.LocalIRCPath){throw 'Invalid four-phase configuration.'}
        } elseif($a.Workload -cnotin @('Low','Normal','Heavy','ChatSpike')){throw 'Unknown fixed workload.'}
        if ($a.ChatSpikeRecovery -ne ($a.Workload -ceq 'ChatSpike')) {throw 'Chat spike workload flag does not match the experiment.'}
        if ($a.ChatSpikeRecovery -and ($a.Profile -cne 'Normal' -or $a.HeapGB -ne 4 -or $duration -ne 120 -or -not $a.LocalIRCPath)) {throw 'Invalid chat spike experiment configuration.'}
        if($a.LocalIRCPath -and -not $a.ChatSpikeRecovery -and ($a.Profile -cne 'Normal' -or $a.HeapGB -ne 4 -or $a.Workload -cne 'Low')){throw 'Local IRC test is not the specified separate scenario.'}
        if(-not $a.LocalIRCPath -and -not $a.ChatSpikeRecovery -and $a.Workload -ceq 'Low' -and $a.Profile -cnotin @('Minimum','LowResource','Normal','Maximum')){throw 'Unexpected profile.'}
        $frequency=Get-BenchFiniteNumber $a.MonotonicFrequency 'clock frequency'
        $anchor=Get-BenchFiniteNumber $a.MeasureStartTimestamp 'measurement start clock'
        if($frequency -ne [Diagnostics.Stopwatch]::Frequency -or $s.MonotonicFrequency -ne $frequency -or $anchor -le 0 -or
            $s.MeasureStartTimestamp -ne $a.MeasureStartTimestamp -or $s.MeasureStartEpochMs -ne $a.MeasureStartEpochMs){throw 'Workload/monitor measurement clocks do not agree.'}
        if([Math]::Abs(($a.MeasureEndEpochMs-$a.MeasureStartEpochMs)-1000*(Get-BenchFiniteNumber $a.ActualSeconds 'actual duration')) -gt 2){throw 'Measured wall-clock window does not match monotonic duration.'}
        $chatTrace=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'chat-windows.json') -Raw | ConvertFrom-Json
        $uiTrace=@(Read-BenchJsonArray (Join-Path $CaseDir 'dispatcher-probes.json'))
        $execution=($a.SchemaVersion -in @(4,5) -and $a.ServerReady -eq $true -and $a.Failures -eq 0 -and
            $a.ShutdownGraceful -eq $true -and $a.JavaExitCode -eq 0 -and
            [string]::IsNullOrWhiteSpace([string]$a.Error) -and $s.Completion -eq 'Completed duration' -and
            $a.ActualSeconds -ge $a.RequestedSeconds -and $a.ActualSeconds -le ($a.RequestedSeconds+.5))
        if (-not $execution) {$issues.Add('Execution/readiness/duration or cleanup failed.')}
        $expected=if($a.ChatSpikeRecovery){320}elseif($a.PhaseMode -eq 'FourPhase'){3720}else{[int]$a.RequestedSeconds * $(if($a.Workload -eq 'Low'){1}elseif($a.Workload -eq 'Normal'){2}else{8})}
        $expectedChat=if($a.ChatSpikeRecovery){3240}elseif($a.PhaseMode -eq 'FourPhase'){44400}else{[int]$a.RequestedSeconds * $(if($a.Workload -eq 'Low'){1}elseif($a.Workload -eq 'Normal'){20}else{100})}
        $unique=@{};$badDelivery=0;$badProcessing=0
        $rate=if($a.Workload -eq 'Low'){1}elseif($a.Workload -eq 'Normal'){2}else{8}
        $chatRate=if($a.Workload -eq 'Low'){1}elseif($a.Workload -eq 'Normal'){20}else{100}
        $ops=@($ops | Sort-Object ScheduledMs)
        $verificationOps=@($allOps | Where-Object {$_.Kind -ceq 'Verification'})
        $verificationById=@{}
        foreach($verify in $verificationOps){
            if([string]$verify.ID -cnotmatch '^tcb[1-9][0-9]*$' -or $verificationById.ContainsKey([string]$verify.ID)){$badProcessing++}
            $verificationById[[string]$verify.ID]=$verify
            if($verify.TimeBasis -cne 'Measured' -or $verify.Command -cne $a.DaytimeQuery -or $verify.Status -cne 'Executed' -or
                (Get-BenchFiniteNumber $verify.Result 'server verification') -lt 0 -or $verify.Result -ge 24000 -or
                (Get-BenchFiniteNumber $verify.SubmittedMs 'verification submitted') -gt (Get-BenchFiniteNumber $verify.WrittenMs 'verification written') -or
                $verify.AckMs -lt $verify.SubmittedMs -or $verify.AckMs -gt $duration*1000){$badProcessing++}
        }
        $linkedVerification=@{}
        $expectedVerifications=0
        $expectedTokenSpend=0
        $expectedPerViewer=[int[]]::new([int]$a.BenchmarkViewerCount)
        $chargeMethod=if($a.PSObject.Properties.Name -contains 'ChargeObservationMethod'){[string]$a.ChargeObservationMethod}else{''}
        $paidObserver=$chargeMethod -ceq 'PaidCommitObserver-v1'
        if($chargeMethod -and -not $paidObserver){throw 'Unknown token-charge measurement method.'}
        for($index=0;$index -lt $ops.Count;$index++) {
            $op=$ops[$index]
            if([string]$op.ID -cnotmatch '^tcb[1-9][0-9]*$' -or $unique.ContainsKey([string]$op.ID)){$badDelivery++};$unique[[string]$op.ID]=$true
            $due=if($a.ChatSpikeRecovery){
                $cycle=[int][Math]::Floor($index / 80);$position=$index % 80
                if($position -lt 30){(30000.0*$cycle)+($position*500.0)}
                elseif($position -lt 70){(30000.0*$cycle)+15000+(($position-30)*125.0)}
                else{(30000.0*$cycle)+20000+(($position-70)*1000.0)}
            }elseif($a.PhaseMode -eq 'FourPhase'){if($index -lt 840){240000+$index*500.0}else{660000+($index-840)*125.0}}else{$index*1000.0/$rate}
            $scheduled=Get-BenchFiniteNumber $op.ScheduledMs 'scheduled command time'
            $attempt=Get-BenchFiniteNumber $op.AttemptMs 'command attempt time'
            $submitted=Get-BenchFiniteNumber $op.SubmittedMs 'command submission time'
            $written=Get-BenchFiniteNumber $op.WrittenMs 'handler completion/write time'
            $handler=Get-BenchFiniteNumber $op.HandlerCompletedMs 'handler completion time'
            $latency=Get-BenchFiniteNumber $op.LatencyMs 'registered handler latency'
            $expectedKind=if($a.LocalIRCPath){'LocalIRC'}else{'Workload'}
            $expectedCommand=if($index%$a.AnvilInterval -eq ($a.AnvilInterval-1)){'!anvil'}else{$registeredMix[$index%($registeredMix.Count-1)]}
            $expectedCharge=if($expectedCommand -ceq '!night'){$a.GameplayNightCost}elseif($expectedCommand -ceq '!troll'){$a.GameplayTrollCost}elseif($expectedCommand -ceq '!anvil'){$a.GameplayAnvilCost}else{0}
            $expectedViewer='benchviewer'+(($index%$a.BenchmarkViewerCount)+1).ToString('00')
            $expectedTokenSpend+=$expectedCharge
            $expectedPerViewer[$index%$a.BenchmarkViewerCount]+=$expectedCharge
            if($paidObserver -and $op.TokenChargeEvents -ne $(if($expectedCharge -gt 0){1}else{0})){$badProcessing++}
            if($op.TimeBasis -cne 'Measured' -or $op.Kind -cne $expectedKind -or $op.Command -cne $expectedCommand -or
                $op.Viewer -cne $expectedViewer -or $op.HandlerSucceeded -isnot [bool] -or $op.HandlerSucceeded -ne $true -or
                [Math]::Abs($scheduled-$due) -gt .001 -or $attempt -lt $due-.001 -or $submitted -lt $attempt -or
                $written -ne $handler -or $written -lt $submitted -or
                $written-$due -gt 250 -or $written -ge $duration*1000 -or $written -lt 0){$badDelivery++}
            if($a.PhaseMode -eq 'FourPhase' -and (($index -lt 840 -and $written -ge 660000) -or $written -ge 1020000)){$badDelivery++}
            if ($op.Status -cne 'Executed' -or $op.Result -ne 1 -or
                [Math]::Abs($latency-($handler-$submitted)) -gt .000001 -or
                (Get-BenchFiniteNumber $op.TokensCharged 'paid tokens') -ne $expectedCharge){$badProcessing++}
            $verificationId=[string]$op.VerificationId
            if($expectedCommand -ceq '!night'){
                $expectedVerifications++
                $ack=Get-BenchFiniteNumber $op.AckMs 'night verification acknowledgment'
                if(-not $verificationById.ContainsKey($verificationId) -or $linkedVerification.ContainsKey($verificationId)){$badProcessing++}
                else {
                    $linkedVerification[$verificationId]=$true
                    $verification=$verificationById[$verificationId]
                    if($ack -ne (Get-BenchFiniteNumber $verification.AckMs 'verification ack') -or
                        (Get-BenchFiniteNumber $verification.SubmittedMs 'verification submitted') -lt $handler -or
                        $ack -lt $handler -or $ack -gt $duration*1000 -or
                        [Math]::Abs((Get-BenchFiniteNumber $op.VerificationLatencyMs 'night verification latency')-($ack-$handler)) -gt .000001 -or
                        $verification.Result -lt 13000 -or $verification.Result -ge 14000){$badProcessing++}
                }
            } elseif ($verificationId.Length -ne 0 -or $null -ne $op.AckMs -or $null -ne $op.VerificationLatencyMs){$badProcessing++}
            if($a.RealCommandHandler){
                $stages=@($attempt,(Get-BenchFiniteNumber $op.ReceivedMs 'IRC receive time'),(Get-BenchFiniteNumber $op.ParsedMs 'IRC parse time'),(Get-BenchFiniteNumber $op.QueuedMs 'IRC queue time'),(Get-BenchFiniteNumber $op.DispatchedMs 'IRC dispatch time'),$submitted,$handler)
                for($stage=1;$stage -lt $stages.Count;$stage++){if($stages[$stage] -lt $stages[$stage-1]){$badProcessing++}}
                if([Math]::Abs((Get-BenchFiniteNumber $op.EndToEndMs 'IRC-to-handler latency')-($handler-$stages[1])) -gt .000001){$badProcessing++}
            }
        }
        if(@($allOps | Where-Object {$_.Kind -cnotin @('Setup','Heartbeat','Boundary','Workload','LocalIRC','Verification','PlayerSetup','PlayerProbe')}).Count){$badDelivery++}
        if($verificationOps.Count -ne $expectedVerifications -or $linkedVerification.Count -ne $expectedVerifications -or
            $a.ExpectedGameplayTokenSpend -ne $expectedTokenSpend -or
            (Get-BenchFiniteNumber $a.InitialGameplayTokens 'initial gameplay tokens') -
            (Get-BenchFiniteNumber $a.FinalGameplayTokens 'final gameplay tokens') -ne $expectedTokenSpend){$badProcessing++}
        if($paidObserver){
            $initialViewer=@($a.InitialViewerBalances)
            $finalViewer=@($a.FinalViewerBalances)
            if($initialViewer.Count -ne $a.BenchmarkViewerCount -or $finalViewer.Count -ne $a.BenchmarkViewerCount){
                throw 'Native observer lacks complete per-viewer token evidence.'
            }
            $startTotal=0.0;$endTotal=0.0
            for($viewerIndex=0;$viewerIndex -lt $a.BenchmarkViewerCount;$viewerIndex++){
                $before=Get-BenchFiniteNumber $initialViewer[$viewerIndex] 'initial viewer tokens'
                $after=Get-BenchFiniteNumber $finalViewer[$viewerIndex] 'final viewer tokens'
                if($before -lt 0 -or $after -lt 0 -or $before-$after -ne $expectedPerViewer[$viewerIndex]){$badProcessing++}
                $startTotal+=$before;$endTotal+=$after
            }
            if($startTotal -ne $a.InitialGameplayTokens -or $endTotal -ne $a.FinalGameplayTokens){$badProcessing++}
        }
        if(@($chatTrace).Count -ne $duration){$badDelivery++}
        $chatTotal=0;$chatLate=0
        for($second=0;$second -lt @($chatTrace).Count;$second++){
            $window=$chatTrace[$second]
            $needed=if($a.ChatSpikeRecovery){$part=$second % 30;if($part -lt 15){20}elseif($part -lt 20){100}else{1}}elseif($a.PhaseMode -eq 'FourPhase'){if($second -lt 240 -or $second -ge 1020){0}elseif($second -lt 660){20}else{100}}else{$chatRate}
            if($window.Second -ne $second -or $window.Count -ne $needed){$badDelivery++}
            $chatTotal+=$window.Count;$chatLate+=$window.LateCount
            if($needed -eq 0){if($null -ne $window.FirstMs -or $null -ne $window.LastMs -or $window.LateCount -ne 0){$badDelivery++};continue}
            $first=Get-BenchFiniteNumber $window.FirstMs 'first chat time';$last=Get-BenchFiniteNumber $window.LastMs 'last chat time'
            $minimum=Get-BenchFiniteNumber $window.MinLatenessMs 'minimum chat lateness';$maximum=Get-BenchFiniteNumber $window.MaxLatenessMs 'maximum chat lateness'
            if($a.PhaseMode -eq 'FourPhase' -and (($second -lt 660 -and $last -ge 660000) -or $last -ge 1020000)){$badDelivery++}
            if($minimum -lt -.001 -or $maximum -lt $minimum -or $maximum -gt 250 -or $first -lt $second*1000-.001 -or
                $last -lt ($second*1000+($needed-1)*1000.0/$needed)-.001 -or $last -lt $first -or
                $last -gt ($second+1)*1000+250 -or $last -ge $duration*1000 -or $window.LateCount -ne 0){$badDelivery++}
        }
        if($chatTotal -ne $expectedChat -or $chatLate -ne $a.MissedChatDeadlines){$badDelivery++}
        $delivered=($ops.Count -eq $expected -and $badDelivery -eq 0 -and $a.ExpectedConsoleCommands -eq $expected -and
            $a.ExpectedSyntheticChatLines -eq $expectedChat -and $a.SyntheticChatLines -eq $expectedChat -and
            $a.ScheduledCommands -eq $expected -and $a.AttemptedCommands -eq $expected -and $a.WrittenCommands -eq $expected -and
            $a.MissedDeadlines -eq 0 -and $a.MissedChatDeadlines -eq 0)
        if(-not $delivered){$issues.Add('Workload scheduling/write/chat count, interval or deadline check failed.')}
        $tickRates=New-Object 'System.Collections.Generic.List[double]';$tickGaps=0
        foreach($beat in $beats){
            $at=Get-BenchFiniteNumber $beat.AtMs 'heartbeat acknowledgment time'
            $gameTick=Get-BenchFiniteNumber $beat.GameTick 'heartbeat game tick'
            if($beat.Status -cne 'Executed' -or $at -lt 0 -or $at -gt $duration*1000+2500 -or
                $gameTick -lt 0 -or $gameTick -ne [Math]::Floor($gameTick)){$tickGaps++}
        }
        for($i=1;$i -lt $beats.Count;$i++) {
            $dt=([double]$beats[$i].AtMs-[double]$beats[$i-1].AtMs)/1000
            $ticks=[double]$beats[$i].GameTick-[double]$beats[$i-1].GameTick
            if($dt -le 0 -or $dt -gt 2.5 -or $ticks -le 0 -or $beats[$i].Status -ne 'Executed') {$tickGaps++;continue}
            $tickRates.Add($ticks/$dt)
        }
        $processed=($delivered -and $badProcessing -eq 0 -and $a.ExecutedCommands -eq $expected -and $a.ConsoleCommands -eq $expected -and
            $a.FailedCommands -eq 0 -and $a.TimedOutCommands -eq 0 -and $a.PendingCommands -eq 0 -and
            $a.PauseLines -eq 0 -and $a.ForcedChunkVerified -eq $true -and
            $beats.Count -ge [int]($a.RequestedSeconds*.8) -and $tickGaps -eq 0 -and
            $beats[0].AtMs -le 1500 -and $beats[-1].AtMs -ge ($a.RequestedSeconds-1)*1000)
        if(-not $processed){$issues.Add('Minecraft acknowledgment/ticking/forced-chunk coverage failed or a pause was detected.')}
        $heapValid=$true
        foreach($j in $samples) {
            foreach($field in @('EpochMs','MonotonicNs','ProcessCpuNs','GcCount','GcCollectionMs','HeapUsedBytes','HeapCommittedBytes','HeapMaxBytes','JfrFlushes')){
                if((Get-BenchFiniteNumber $j.$field ('JVM '+$field)) -lt 0){throw ('Negative JVM '+$field)}
            }
            if($j.GcCount -lt 0 -or $j.GcCollectionMs -lt 0 -or $j.ProcessCpuNs -lt 0){throw 'Required JVM CPU/GC counters are undefined; missing data is not zero.'}
            if ($j.Pid -ne $a.JavaPid -or $j.HeapUsedBytes -lt 0 -or $j.HeapUsedBytes -gt $j.HeapCommittedBytes -or
                $j.HeapCommittedBytes -gt $j.HeapMaxBytes -or $j.HeapMaxBytes -lt ($a.HeapGB*1GB*.98) -or
                $j.HeapMaxBytes -gt ($a.HeapGB*1GB*1.02) -or $j.HeapCommittedBytes -lt (2GB*.98)) {$heapValid=$false}
        }
        $requestedView=if($a.Profile -eq 'Minimum'){2}elseif($a.Profile -eq 'Maximum'){32}else{12}
        $requestedSim=if($a.Profile -eq 'Minimum'){2}elseif($a.Profile -eq 'Maximum'){32}else{10}
        $effective=@{}
        foreach($line in [IO.File]::ReadAllLines((Join-Path $CaseDir 'effective-server.properties.txt'))){
            if($line -match '^(view-distance|simulation-distance)=([0-9]+)$'){
                if($effective.ContainsKey($Matches[1])){throw 'Duplicate effective server property.'}
                $effective[$Matches[1]]=[int]$Matches[2]
            }
        }
        $configProof=($a.RequestedMinHeapGB -eq 2 -and $a.RequestedViewDistance -eq $requestedView -and $a.RequestedSimulationDistance -eq $requestedSim -and
            $a.RequestedLowResourceMode -eq ($a.Profile -in @('Minimum','LowResource')) -and
            $effective.Count -eq 2 -and $effective['view-distance'] -ge 1 -and $effective['view-distance'] -le 32 -and
            $effective['simulation-distance'] -ge 1 -and $effective['simulation-distance'] -le 32 -and
            $a.EffectiveViewDistance -eq $effective['view-distance'] -and $a.EffectiveSimulationDistance -eq $effective['simulation-distance'])
        $configuration=($configProof -and $a.StartupPropertiesVerified -eq $true -and $heapValid -and $identity.Pid -eq $a.JavaPid -and
            @($identity.InputArguments) -ccontains '-Xms2G' -and @($identity.InputArguments) -ccontains ('-Xmx'+$a.HeapGB+'G') -and
            $null -ne $a.EffectiveViewDistance -and $null -ne $a.EffectiveSimulationDistance -and
            $tree.Count -ge 2 -and $tree[0].Pid -eq $a.JavaPid -and $tree[0].StartUtcTicks -eq $a.JavaStartUtcTicks -and
            $tree[-1].Pid -eq $s.AppProcessId -and $tree[-1].StartUtcTicks -eq $s.AppProcessStartUtcTicks)
        if(-not $configuration){$issues.Add('Actual JVM heap/identity/effective server settings were not independently established.')}
        if ($a.EffectiveViewDistance -ne $a.RequestedViewDistance -or $a.EffectiveSimulationDistance -ne $a.RequestedSimulationDistance) {$warnings.Add('Minecraft clamped or changed the requested chunk distances; compare both requested and effective values.')}
        if($samples.Count -lt [int]($a.RequestedSeconds*.9)){throw 'Insufficient in-JVM telemetry coverage.'}
        if(@($samples | Where-Object {$_.Pid -ne $a.JavaPid}).Count -gt 0){throw 'JVM telemetry identity mismatch.'}
        $jFirst=$samples[0];$jLast=$samples[-1]
        $span=([double]$jLast.MonotonicNs-$jFirst.MonotonicNs)/1e9
        if($span -lt ($a.RequestedSeconds*.9)){throw 'JVM CPU/heap time coverage below 90 percent.'}
        for($i=1;$i -lt $samples.Count;$i++){
            $monoMs=([double]$samples[$i].MonotonicNs-$samples[$i-1].MonotonicNs)/1e6
            $wallMs=[double]$samples[$i].EpochMs-$samples[$i-1].EpochMs
            if($monoMs -le 0 -or $monoMs -gt 2500){throw 'In-JVM monotonic telemetry gap exceeded 2.5 seconds or regressed.'}
            if($samples[$i].ProcessCpuNs -lt $samples[$i-1].ProcessCpuNs -or $samples[$i].GcCount -lt $samples[$i-1].GcCount -or $samples[$i].GcCollectionMs -lt $samples[$i-1].GcCollectionMs){throw 'Cumulative JVM CPU/GC counters regressed.'}
            if([Math]::Abs($wallMs-$monoMs) -gt 500){throw 'Wall clock changed during measurement; event/window alignment is unreliable.'}
            $wallSpanMs=[double]$samples[$i].EpochMs-$jFirst.EpochMs
            $monoSpanMs=([double]$samples[$i].MonotonicNs-$jFirst.MonotonicNs)/1e6
            if([Math]::Abs($wallSpanMs-$monoSpanMs) -gt 500){throw 'Cumulative wall/monotonic clock drift exceeded 500 ms; event/window alignment is unreliable.'}
        }
        $jCpu=([double]$jLast.ProcessCpuNs-$jFirst.ProcessCpuNs)/1e9/$span*100
        $osValid=@($os | Where-Object { -not [string]::IsNullOrWhiteSpace($_.JavaCpuTimeTicks) -and $_.JavaCount -eq '1' -and $_.JavaMetricsComplete -eq 'True'})
        if($osValid.Count -lt [int]($a.RequestedSeconds*.9)){throw 'Windows Java counter coverage below 90 percent.'}
        if($os.Count -ne $s.SampleCount){throw 'Monitor sample count differs from its CSV.'}
        # Independently derive the app average from every raw counter, just as
        # Java CPU is checked below. A claimed summary is not counter evidence.
        $counterRateVersion=1
        if($s.PSObject.Properties.Name -contains 'ProcessCounterRateVersion'){
            $counterRateVersion=Get-BenchFiniteNumber $s.ProcessCounterRateVersion 'process counter rate version'
            if($counterRateVersion -notin @(1,2)){throw 'Unknown process counter rate version.'}
        }
        if($counterRateVersion -eq 1){$warnings.Add('Legacy process CPU and I/O sample rates were rounded to whole numbers. The app CPU time-weighted average is independently recomputed from unrounded cumulative counters; use a fresh run for precise sample/phase rates.')}
        $previousAppTime=$null;$previousAppCpu=$null;$appRateCount=0
        foreach($sample in $os){
            $time=Get-BenchFiniteNumber $sample.AppCpuReadMonotonicTicks 'app CPU timestamp'
            $cpu=Get-BenchFiniteNumber $sample.AppCpuTimeTicks 'app CPU clock'
            $elapsed=($time-$anchor)/$frequency
            if($sample.AppPid -ne $s.AppProcessId -or $cpu -lt 0 -or $time -le 0 -or
                $elapsed -lt -.05 -or $elapsed -gt $duration+.5 -or
                [Math]::Abs((Get-BenchFiniteNumber $sample.ElapsedS 'monitor elapsed time')-$elapsed) -gt .5){throw 'App CPU sample identity/window is inconsistent.'}
            if($null -ne $previousAppTime){
                $dt=($time-$previousAppTime)/$frequency
                if($dt -le .01 -or $dt -gt 2.5 -or $cpu -lt $previousAppCpu){throw 'App CPU counters regressed, duplicated or contain a coverage gap.'}
                $rate=Get-BenchFiniteNumber $sample.AppCpuCorePct 'app CPU rate'
                $expectedRate=($cpu-$previousAppCpu)/1e7/$dt*100
                if($counterRateVersion -eq 1){$expectedRate=[Math]::Round($expectedRate)}
                if([Math]::Abs($rate-$expectedRate) -gt .000001){throw 'App CPU sample rate differs from its cumulative counters.'}
                $appRateCount++
            } elseif(-not [string]::IsNullOrWhiteSpace([string]$sample.AppCpuCorePct)){throw 'First app CPU sample has no preceding counter for its claimed rate.'}
            $previousAppTime=$time;$previousAppCpu=$cpu
        }
        $appSpan=([double]$os[-1].AppCpuReadMonotonicTicks-[double]$os[0].AppCpuReadMonotonicTicks)/$frequency
        if($appSpan -lt $duration*.9){throw 'App CPU time span covers less than 90 percent of the requested interval.'}
        $appCpu=([double]$os[-1].AppCpuTimeTicks-[double]$os[0].AppCpuTimeTicks)/1e7/$appSpan*100
        $monitorDuration=Get-BenchFiniteNumber $s.DurationSeconds 'monitor duration'
        if($monitorDuration -le 0){throw 'Monitor duration must be positive.'}
        $appCoverage=[Math]::Min(100.0,100.0*$appSpan/$monitorDuration)
        if($s.Metrics.AppCpuWeightedCounterPairs -ne $os.Count -or $s.Metrics.AppCpuCorePct.Count -ne $appRateCount -or
            [Math]::Abs((Get-BenchFiniteNumber $s.Metrics.AppCpuCorePctTimeWeighted 'app CPU average')-$appCpu) -gt .000001 -or
            [Math]::Abs((Get-BenchFiniteNumber $s.Metrics.AppCpuWeightedCoverageSeconds 'app CPU coverage seconds')-$appSpan) -gt .000001 -or
            [Math]::Abs((Get-BenchFiniteNumber $s.Metrics.AppCpuWeightedCoveragePct 'app CPU coverage percent')-$appCoverage) -gt .05){throw 'Claimed app CPU average/coverage differs from raw observations.'}
        $previousTime=$null;$previousCpu=$null
        foreach($sample in $osValid){
            $time=Get-BenchFiniteNumber $sample.JavaCpuReadMonotonicTicks 'Windows CPU timestamp'
            $cpu=Get-BenchFiniteNumber $sample.JavaCpuTimeTicks 'Windows CPU clock'
            $elapsed=($time-$anchor)/$frequency
            if($sample.JavaPid -ne $a.JavaPid -or $sample.JavaStartUtcTicks -ne $a.JavaStartUtcTicks -or
                $sample.AppPid -ne $s.AppProcessId -or $elapsed -lt -.05 -or $elapsed -gt $duration+.5 -or $cpu -lt 0){throw 'Windows sample identity/window is inconsistent.'}
            if([Math]::Abs((Get-BenchFiniteNumber $sample.ElapsedS 'monitor elapsed time')-$elapsed) -gt .5){throw 'Monitor elapsed time disagrees with CPU timestamp.'}
            if($null -ne $previousTime -and ($time -le $previousTime -or ($time-$previousTime)/$frequency -gt 2.5 -or $cpu -lt $previousCpu)){throw 'Windows CPU samples regressed, duplicated or contain a coverage gap.'}
            foreach($memory in @('JavaPrivateMB','JavaWorkingMB')){if((Get-BenchFiniteNumber $sample.$memory $memory) -lt 0){throw 'Negative process memory.'}}
            $previousTime=$time;$previousCpu=$cpu
        }
        $osSpan=([double]$osValid[-1].JavaCpuReadMonotonicTicks-[double]$osValid[0].JavaCpuReadMonotonicTicks)/[Diagnostics.Stopwatch]::Frequency
        if($osSpan -lt $duration*.9){throw 'Windows CPU time span covers less than 90 percent of the requested interval.'}
        $osCpu=([double]$osValid[-1].JavaCpuTimeTicks-[double]$osValid[0].JavaCpuTimeTicks)/1e7/$osSpan*100
        $private=Get-BenchDistribution ($osValid | ForEach-Object {[double]$_.JavaPrivateMB})
        $resident=Get-BenchDistribution ($osValid | ForEach-Object {[double]$_.JavaWorkingMB})
        $committed=Get-BenchDistribution ($samples | ForEach-Object {$_.HeapCommittedBytes/1MB})
        if(-not $heapValid -or $resident.Mean -lt 64 -or $private.Mean -lt [Math]::Max(128.0,$committed.Mean*.5)) {throw 'Implausible Windows Java memory counters relative to the independently measured heap.'}
        if($jCpu -lt 0 -or $osCpu -lt 0 -or [Math]::Abs($jCpu-$osCpu) -gt [Math]::Max(3.0,.15*$jCpu)) {throw 'Windows CPU counters disagree with the JVM OS MXBean CPU clock.'}
        $tickTimes=@($samples | ForEach-Object {$_.ObservedTickMs})
        foreach($tick in $tickTimes){if((Get-BenchFiniteNumber $tick 'tick duration') -le 0){throw 'Invalid native tick duration.'}}
        foreach($sample in $samples){
            if($sample.JfrReady -isnot [bool] -or $sample.JfrClosed -isnot [bool] -or $sample.JfrReady -ne $true -or $sample.JfrClosed -ne $false){throw 'JFR recording was not live throughout measurement.'}
        }
        if($samples[-1].JfrFlushes -le $samples[0].JfrFlushes){throw 'JFR consumer never flushed during measurement.'}
        if(@($events | Where-Object {$_.Kind -eq 'RecordingReady' -and $_.GcPauseEvent -eq $true -and $_.AllocationEvent -eq $true -and $_.Pid -eq $a.JavaPid -and $_.EpochMs -le $a.MeasureStartEpochMs}).Count -ne 1){throw 'Actual JFR metadata readiness is missing.'}
        foreach($event in $events){if($event.Pid -ne $a.JavaPid){throw 'JFR/GC event belongs to another JVM.'}}
        if($tickTimes.Count -lt [int]($a.RequestedSeconds*10)){throw 'Native Minecraft JMX tick-duration coverage is missing/insufficient for this server version.'}
        $capability=@($events | Where-Object {$_.Kind -eq 'Capability' -and $_.Jfr -eq $true}).Count -gt 0
        if(-not $capability -or @($events | Where-Object {$_.Kind -eq 'JfrError'}).Count -gt 0){throw 'JVM GC pause recording was unavailable or failed.'}
        if(@($during | Where-Object {$_.Kind -eq 'SamplerError'}).Count -gt 0){throw 'JVM diagnostics reported errors during measurement.'}
        $pauses=@($events | Where-Object {$_.Kind -eq 'GCPause' -and $_.StartEpochMs -ge $a.MeasureStartEpochMs -and $_.StartEpochMs -le $a.MeasureEndEpochMs})
        $allocated=@($events | Where-Object {$_.Kind -eq 'AllocationSample' -and $_.StartEpochMs -ge $a.MeasureStartEpochMs -and $_.StartEpochMs -le $a.MeasureEndEpochMs})
        foreach($pause in $pauses){if((Get-BenchFiniteNumber $pause.DurationMs 'JFR pause duration') -lt 0){throw 'Negative JFR pause duration.'}}
        $allocationBytes=0.0;foreach($sample in $allocated){$weight=Get-BenchFiniteNumber $sample.EstimatedBytes 'JFR allocation weight';if($weight -lt 0){throw 'Negative allocation weight.'};$allocationBytes+=$weight}
        if($a.RealCommandHandler){
            if(-not (Test-BenchDistributionEqual $a.EndToEndMs @($ops | ForEach-Object {$_.HandlerCompletedMs-$_.ReceivedMs}))){throw 'IRC handler end-to-end distribution differs from raw timestamps.'}
            foreach($stage in @(
                @{Name='ReceiveToParse';From='ReceivedMs';To='ParsedMs'},@{Name='ParseToQueue';From='ParsedMs';To='QueuedMs'},
                @{Name='QueueToDispatch';From='QueuedMs';To='DispatchedMs'},@{Name='DispatchToSubmit';From='DispatchedMs';To='SubmittedMs'},
                @{Name='SubmitToHandler';From='SubmittedMs';To='HandlerCompletedMs'})){
                $observations=@($ops | ForEach-Object {$_.($stage.To)-$_.($stage.From)})
                if(-not (Test-BenchDistributionEqual $a.LocalIRCStagesMs.($stage.Name) $observations)){throw ('IRC stage distribution differs from raw timestamps: '+$stage.Name)}
            }
            $nightProbeTimes=@($ops | Where-Object {$_.Command -ceq '!night'} | ForEach-Object {$_.AckMs-$_.HandlerCompletedMs})
            if(-not (Test-BenchDistributionEqual $a.LocalIRCStagesMs.HandlerToNightProbe $nightProbeTimes)){throw 'Night verification distribution differs from raw timestamps.'}
        }
        $uiValues=New-Object 'System.Collections.Generic.List[double]';$rawTimeouts=0;$previousQueued=-1.0;$previousTimedOut=$false
        foreach($probe in @($uiTrace)){
            $queued=Get-BenchFiniteNumber $probe.QueuedMs 'dispatcher enqueue time'
            if($queued -lt 0 -or $queued -ge $duration*1000 -or $queued -le $previousQueued){throw 'Dispatcher trace timestamps are invalid.'}
            if($previousQueued -ge 0 -and $queued-$previousQueued -gt 3500){throw 'Dispatcher probe coverage gap exceeded 3.5 seconds.'}
            if($previousTimedOut -and $queued-$previousQueued -lt 1999){throw 'Dispatcher probe began before the prior deadline could expire.'}
            $previousQueued=$queued
            $previousTimedOut=$probe.Status -ceq 'TimedOut'
            if($previousTimedOut){$rawTimeouts++;if($null -ne $probe.LatencyMs){throw 'Censored UI timeout has a fabricated latency.'}}
            elseif($probe.Status -ceq 'Completed'){$delay=Get-BenchFiniteNumber $probe.LatencyMs 'dispatcher delay';if($delay -lt 0 -or $delay -gt $a.DispatcherDeadlineMs+50){throw 'Invalid dispatcher delay.'};$uiValues.Add($delay)}
            else{throw 'Unknown dispatcher probe status.'}
        }
        if($uiTrace.Count -lt 2 -or [double]$uiTrace[0].QueuedMs -gt 1500 -or
            [double]$uiTrace[-1].QueuedMs -lt $duration*1000-3500 -or
            ([double]$uiTrace[-1].QueuedMs-[double]$uiTrace[0].QueuedMs) -lt $duration*900){throw 'Dispatcher probes do not cover the measured interval.'}
        if($a.DispatcherDeadlineMs -ne 2000 -or @($uiTrace).Count -ne $a.DispatcherProbeAttempts -or $rawTimeouts -ne $a.DispatcherProbeTimeouts -or
            -not (Test-BenchDistributionEqual $a.DispatcherLatencyMs $uiValues.ToArray()) -or
            -not (Test-BenchDistributionEqual $a.CommandLatencyMs @($ops | ForEach-Object {$_.HandlerCompletedMs-$_.SubmittedMs}))){throw 'Claimed latency distributions/counts differ from raw observations.'}
        $appMetrics=Get-BenchAppMonitorMetrics $os
        if($s.ObservedPings -ne $appMetrics.UiObserved){throw 'WM_NULL summary count differs from observed samples.'}
        # A timed-out probe takes two seconds before the usual one-second delay.
        # Count that verified coverage, but do not infer latency for a timeout.
        $dispatcherCoverage=$uiTrace.Count+2*$rawTimeouts
        $measurements=($s.JavaTargetPid -eq $a.JavaPid -and $s.JavaTargetStartUtcTicks -eq $a.JavaStartUtcTicks -and
            $s.Metrics.AppCpuCorePct.Count -ge [int]($a.RequestedSeconds*.9) -and $s.Metrics.AppCpuWeightedCoveragePct -ge 90 -and
            $s.ObservedPings -ge [int]($a.RequestedSeconds*.9) -and $dispatcherCoverage -ge [int]($a.RequestedSeconds*.8))
        if(-not $measurements){$issues.Add('Required process/UI measurements did not cover the workload.')}
        $metrics=[pscustomobject]@{
            AppResidentMiB=$appMetrics.AppResidentMiB;AppPrivateMiB=$appMetrics.AppPrivateMiB
            UiPingMs=$appMetrics.UiPingMs;UiFailureRatePct=$appMetrics.UiFailureRatePct
            DispatcherTimeouts=$rawTimeouts;DispatcherAttempts=$uiTrace.Count
            DispatcherTimeoutRatePct=(100.0*$rawTimeouts/$uiTrace.Count)
            DispatcherLatencyMs=$(if($rawTimeouts -eq 0){Get-BenchDistribution $uiValues.ToArray()}else{$null})
            JavaCpuCorePctWindows=$osCpu;JavaCpuCorePctJvm=$jCpu;JavaPrivateMiB=$private;JavaResidentMiB=$resident
            HeapUsedMiB=(Get-BenchDistribution ($samples | ForEach-Object {$_.HeapUsedBytes/1MB}));HeapCommittedMiB=$committed
            HeapMaxMiB=($jLast.HeapMaxBytes/1MB);HeapUsedPctMax=(Get-BenchDistribution ($samples | ForEach-Object {100.0*$_.HeapUsedBytes/$_.HeapMaxBytes}))
            JvmSamples=$samples.Count;JvmCoverageSeconds=$span
            JavaGCCollections=($jLast.GcCount-$jFirst.GcCount);JavaGCCollectionsPerMinute=($jLast.GcCount-$jFirst.GcCount)*60/$span
            JavaGCCollectionTimeMs=($jLast.GcCollectionMs-$jFirst.GcCollectionMs)
            JavaGCPauseMs=(Get-BenchDistribution ($pauses | ForEach-Object {$_.DurationMs}));JavaLongPausesOver200Ms=@($pauses | Where-Object {$_.DurationMs -gt 200}).Count
            AllocationEstimatedMiBPerSecond=$(if($allocated.Count -gt 0){$allocationBytes/1MB/$a.ActualSeconds}else{$null})
            TPS=(Get-BenchDistribution $tickRates.ToArray());ObservedTickMs=(Get-BenchDistribution $tickTimes)
            ObservedTickOverruns50Ms=@($tickTimes | Where-Object {$_ -gt 50}).Count;LowTpsIntervals=@($tickRates | Where-Object {$_ -lt 18}).Count
            TickMethod='Minecraft JMX long[] nanoseconds; changed ring slots, not an exhaustive trace. TPS from acknowledged game-time deltas.'
        }
        $warnings.Add('Allocation is a low-rate JFR sample estimate, not exact allocated bytes. GC collection time and JFR stop-the-world pauses are separate.')
        if($a.SchemaVersion -eq 5) {
            $playerMetrics=Test-BenchPlayerEvidence $CaseDir $a $allOps
            $metrics | Add-Member -NotePropertyName Players -NotePropertyValue $playerMetrics
            $warnings.Add('Connected creative-flight player simulation was measured. No human client rendering, combat, mining or Twitch network traffic was measured. Node.js adds separate host CPU/memory load.')
        } else {$warnings.Add('Historical console-only case: no connected player or gameplay was measured.')}
    } catch {$issues.Add($_.Exception.Message);$measurements=$false}
    return [pscustomobject]@{SchemaVersion=1;Valid=($execution -and $delivered -and $processed -and $configuration -and $measurements -and $issues.Count -eq 0);
        ExecutionSucceeded=$execution;WorkloadDelivered=$delivered;MinecraftProcessed=$processed;ConfigurationApplied=$configuration;RequiredMeasurementsValid=$measurements;
        Issues=$issues.ToArray();Warnings=$warnings.ToArray();Metrics=$metrics}
}
function Write-BenchEvidenceManifest([string]$CaseDir) {
    $names=@('audit.json','operations.json','heartbeats.json','jvm-identity.json','jvm-samples.jsonl','jvm-events.jsonl','java-process-tree.json','validation.json','effective-server.properties.txt','chat-windows.json','dispatcher-probes.json')
    $a=Get-Content -LiteralPath (Join-Path $CaseDir 'audit.json') -Raw | ConvertFrom-Json
    if($a.SchemaVersion -eq 5){$names+=@('player-plan.json','player-process.json','player-events.jsonl','player-samples.json','player-summary.json','player-stderr.txt')}
    $lines=@();foreach($name in $names){$path=Join-Path $CaseDir $name;if(Test-Path -LiteralPath $path -PathType Leaf){$lines+=((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash+'  '+$name)}}
    [IO.File]::WriteAllLines((Join-Path $CaseDir 'evidence-sha256.txt'),[string[]]$lines)
}
function Test-BenchEvidenceManifest([string]$CaseDir,[string]$ExpectedHash) {
    $manifest=Join-Path $CaseDir 'evidence-sha256.txt'
    if($ExpectedHash -notmatch '^[A-Fa-f0-9]{64}$' -or (Get-FileHash -LiteralPath $manifest -Algorithm SHA256).Hash -ine $ExpectedHash){return $false}
    $seen=@{}
    foreach($line in [IO.File]::ReadAllLines($manifest)) {
        if($line -cnotmatch '^([A-Fa-f0-9]{64})  ([a-z0-9.-]+)$'){return $false}
        $hash=$Matches[1];$name=$Matches[2]
        if($seen.ContainsKey($name)){return $false};$seen[$name]=$true
        if((Get-FileHash -LiteralPath (Join-Path $CaseDir $name) -Algorithm SHA256).Hash -ine $hash){return $false}
    }
    foreach($required in @('audit.json','operations.json','heartbeats.json','jvm-identity.json','jvm-samples.jsonl','jvm-events.jsonl','java-process-tree.json','validation.json','effective-server.properties.txt','chat-windows.json','dispatcher-probes.json')){if(-not $seen.ContainsKey($required)){return $false}}
    $a=Get-Content -LiteralPath (Join-Path $CaseDir 'audit.json') -Raw | ConvertFrom-Json
    if($a.SchemaVersion -eq 5){foreach($name in @('player-plan.json','player-process.json','player-events.jsonl','player-samples.json','player-summary.json','player-stderr.txt')){if(-not $seen.ContainsKey($name)){return $false}}}
    return $true
}
function Assert-BenchBuildFingerprint([string]$SyntheticFolder,[string]$ToolRoot) {
    $published=Join-Path $SyntheticFolder 'app'
    $saved=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $SyntheticFolder 'instrumented-build-fingerprint.json') -Raw | ConvertFrom-Json
    $entries=New-Object 'System.Collections.Generic.List[string]'
    $prefix=[IO.Path]::GetFullPath($published).TrimEnd([char[]]@('\','/'))
    foreach($file in @(Get-ChildItem -LiteralPath $published -Recurse -File -ErrorAction Stop | Sort-Object FullName)) {
        $relative=$file.FullName.Substring($prefix.Length).TrimStart([char[]]@('\','/')).Replace('\','/').ToLowerInvariant()
        $entries.Add($relative+'|'+(Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash)
    }
    foreach($name in @('Run-SyntheticBench.ps1','TwitchCraftBench.ps1','BenchInjection.cs.txt','BenchDiagnostics.cs.txt','BenchAutoHeap.cs.txt','BenchUi.cs.txt','BenchEvidence.cs.txt','BenchLocalPath.cs.txt','BenchPlayers.cs.txt','BenchPlayers.cjs','package.json','package-lock.json','BenchPlayerValidation.ps1','Setup-Players.ps1','BenchJvmAgent.jar','BenchValidation.ps1','PLAYER-RUNTIME.sha256','PLAYER-RUNTIME-SOURCES.json')) {
        $entries.Add('harness/'+$name.ToLowerInvariant()+'|'+(Get-FileHash -LiteralPath (Join-Path $ToolRoot $name) -Algorithm SHA256).Hash)
    }
    if($saved.SchemaVersion -ne 1 -or ($saved.Files -join "`n") -cne ($entries.ToArray() -join "`n")) {
        throw 'Instrumented build/harness fingerprint mismatch. Rebuild a fresh isolated copy; do not mix changed instrumentation with saved results.'
    }
}
function Assert-BenchRuntimeFingerprint([string]$CaseDir,[string]$OutputFolder) {
    $identity=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'jvm-identity.json') -Raw | ConvertFrom-Json
    $tree=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'java-process-tree.json') -Raw | ConvertFrom-Json
    if([string]$tree[0].ExecutableSha256 -notmatch '^[A-Fa-f0-9]{64}$'){throw 'Actual JVM executable fingerprint is missing.'}
    $current=[ordered]@{JavaVersion=[string]$identity.JavaVersion;JavaHome=[string]$identity.JavaHome;ExecutableSha256=[string]$tree[0].ExecutableSha256}
    $path=Join-Path $OutputFolder 'java-runtime-fingerprint.json'
    if(Test-Path -LiteralPath $path){
        $old=Get-Content -Encoding UTF8 -LiteralPath $path -Raw | ConvertFrom-Json
        if($old.JavaVersion -cne $current.JavaVersion -or $old.JavaHome -ine $current.JavaHome -or $old.ExecutableSha256 -ine $current.ExecutableSha256){throw 'Actual JVM changed between cases/resume; start a fresh run rather than mix runtimes.'}
    } else {
        [IO.File]::WriteAllText($path+'.tmp',($current | ConvertTo-Json))
        [IO.File]::Move($path+'.tmp',$path)
    }
}
function Assert-BenchAgentPackage([string]$ToolRoot) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $jar=[IO.Compression.ZipFile]::OpenRead((Join-Path $ToolRoot 'BenchJvmAgent.jar'))
    try {
        $entry=$jar.GetEntry('bench-agent-source.sha256')
        if($null -eq $entry){throw 'Agent source fingerprint is missing; rebuild the JVM agent.'}
        $reader=[IO.StreamReader]::new($entry.Open())
        try{$expected=$reader.ReadToEnd().Trim()}finally{$reader.Dispose()}
        if($expected -ine (Get-FileHash -LiteralPath (Join-Path $ToolRoot 'BenchJvmAgent.java') -Algorithm SHA256).Hash){throw 'Agent JAR and Java source do not match; rebuild before running.'}
    } finally {$jar.Dispose()}
}

function Test-SavedSyntheticCase($Row, [string]$MatrixFolder) {
    # A saved ValidRun flag is NOT evidence that the underlying measurements
    # still exist and match this case. Treat damaged or missing evidence as
    # incomplete and retry this exact case with a fresh isolated process.
    try {
        if ($null -eq $Row -or $Row.ValidRun -ne 'True') { return $false }
        $duration=[int]$Row.RequestedSeconds
        if ($duration -le 0 -or $duration % 60 -ne 0) { return $false }
        $scenario='synth_'+$Row.Profile+'_'+$Row.Window+'_'+$Row.Workload+'_m'+($duration/60)+'_r'+$Row.Repeat
        $detail=[string]$Row.DetailFolder
        if ([string]::IsNullOrWhiteSpace($detail) -or -not (Test-Path -LiteralPath $detail -PathType Container)) { return $false }
        $summaryFile=Join-Path $detail 'summary.json'
        $samplesFile=Join-Path $detail 'samples.csv'
        $auditFile=Join-Path $MatrixFolder ($scenario+'.json')
        # A completed-case flag alone cannot prove that the original process
        # exited cleanly, or that detailed evidence has not changed since capture.
        # These hashes were written AFTER measurement, not during sampling.
        if ([string]$Row.ProcessExitCode -cne '0') { return $false }
        foreach ($field in @('SummarySha256','SamplesSha256','AuditSha256')) {
            $value=[string]$Row.$field
            if ($value -notmatch '^[A-Fa-f0-9]{64}$') { return $false }
        }
        if (-not (Test-Path -LiteralPath $summaryFile -PathType Leaf) -or
            -not (Test-Path -LiteralPath $samplesFile -PathType Leaf) -or
            -not (Test-Path -LiteralPath $auditFile -PathType Leaf)) { return $false }
        if ((Get-FileHash -LiteralPath $summaryFile -Algorithm SHA256).Hash -ine $Row.SummarySha256 -or
            (Get-FileHash -LiteralPath $samplesFile -Algorithm SHA256).Hash -ine $Row.SamplesSha256 -or
            (Get-FileHash -LiteralPath $auditFile -Algorithm SHA256).Hash -ine $Row.AuditSha256) { return $false }
        $s=Get-Content -LiteralPath $summaryFile -Raw | ConvertFrom-Json
        $a=Get-Content -LiteralPath $auditFile -Raw | ConvertFrom-Json
        if ($s.Type -ne 'Monitor' -or $s.Completion -ne 'Completed duration' -or
            $s.Scenario -cne $scenario -or $s.PhaseMode -ne 'Fixed' -or
            $s.WorkloadSource -ne 'Synthetic' -or
            $s.AppProcessId -le 0 -or $s.AppProcessStartUtcTicks -le 0 -or
            [int]$s.AppProcessId -ne [int]$Row.MonitoredProcessId -or
            [string]$s.AppProcessStartUtcTicks -cne [string]$Row.MonitoredProcessStartUtcTicks -or
            $s.SampleCount -lt $duration*0.83 -or
            $s.DurationSeconds -lt ($duration-2) -or
            $s.DurationSeconds -gt ($duration+10) -or
            [Math]::Abs([double]$a.ActualSeconds-$duration) -gt 1.5 -or
            $s.Metrics.AppCpuCorePct.Count -lt $duration*0.66 -or
            $s.Metrics.AppWorkingMB.Count -lt $duration*0.83 -or
            $s.ObservedPings -lt $duration*0.66 -or
            $null -eq $s.Metrics.AppCpuCorePctTimeWeighted -or
            $null -eq $s.Metrics.AppCpuWeightedCoveragePct -or
            [double]$s.Metrics.AppCpuWeightedCoveragePct -lt 90 -or
            $a.Profile -cne $Row.Profile -or $a.Workload -cne $Row.Workload -or
            $a.Window -cne $Row.Window -or [int]$a.RequestedSeconds -ne $duration -or
            $a.StatisticsPersistenceVerified -ne $true -or
            $a.UiFlushVerified -ne $true -or $a.StatisticsExceptions -ne 0 -or
            $a.MissedMinecraftLogs -ne 0 -or $a.MissedTwitchLogs -ne 0 -or
            $a.MissedStatisticsCalls -ne 0 -or
            ($Row.Workload -in @('Stress','Cycle','Burst','Roster') -and
                ($a.MinecraftLogs -lt (400*$duration*0.985) -or
                 $a.TwitchLogs -lt (200*$duration*0.985) -or
                 $a.StatisticsCalls -lt (5*$duration*0.985) -or
                 $a.ViewerRosterUpdates -lt ($duration-2) -or
                 $a.MaximumProducerLagSeconds -gt 0.75)) -or
            ($Row.Workload -in @('Protocol','Tokens','LargeTokens','Dispatcher','Queue','Rendering') -and
                ($a.DiagnosticOperations -le 0 -or $a.DiagnosticFailures -ne 0 -or
                 $a.DiagnosticTimedBatchCount -le 0 -or $a.DiagnosticSampledBatchCount -le 0 -or
                 $a.DiagnosticSampledBatchCount -gt 8192 -or
                 $a.DiagnosticSampledBatchCount -gt $a.DiagnosticTimedBatchCount)) -or
            ($Row.Workload -eq 'LargeTokens' -and $a.DiagnosticSeededViewerAccounts -ne 5000) -or
            ($Row.Workload -eq 'Rendering' -and $a.DiagnosticWpfRenderingCallbacks -lt 30) -or
            ($Row.Workload -eq 'Queue' -and
                ($a.QueueAccepted -le 0 -or $a.QueueRejected -le 0 -or
                 $a.QueueAccepted -ne $a.QueueCompleted -or
                 $null -eq $a.QueueDrainMilliseconds)) -or
            ($Row.Workload -eq 'Cycle' -and
                $a.CompletedWindowTransitions -lt ([Math]::Floor($duration/10.0)-1)) -or
            -not [string]::IsNullOrWhiteSpace([string]$a.Error)) { return $false }
        # Check that CSV still has the underlying measurement rows rather
        # than only a summary claiming that samples were captured.
        $sampleLines=0
        $reader=[IO.File]::OpenText($samplesFile)
        try {while ($null -ne $reader.ReadLine()) {$sampleLines++}}
        finally {$reader.Dispose()}
        # Monitor CSV contains one header and exactly SampleCount data rows;
        # extra unindexed samples are not evidence of the claimed run either.
        if ($sampleLines -ne ([int]$s.SampleCount+1) -or $sampleLines -lt $duration*0.83) { return $false }
        return $true
    } catch { return $false }
}

# Shared acceptance criteria for guided real-world cases and offline comparisons.
    function Test-BenchGuidedEvidence($Record, [int]$ExpectedMinutes) {
        try {
            if ($null -eq $Record -or $Record.ValidRun -ne 'True' -or
                [string]::IsNullOrWhiteSpace([string]$Record.ResultFolder)) { return $false }
            $declaredKey=[string]$Record.Profile+'_'+[string]$Record.DeclaredServerHeapGB+'GB_'+[string]$Record.DeclaredWorkload+'_rep'+[string]$Record.Repeat
            if ([string]$Record.Key -cne $declaredKey) { return $false }
            $resultDir=[string]$Record.ResultFolder
            $summaryPath=Join-Path $resultDir 'summary.json'
            $samplesPath=Join-Path $resultDir 'samples.csv'
            if (-not (Test-Path -LiteralPath $summaryPath -PathType Leaf) -or
                -not (Test-Path -LiteralPath $samplesPath -PathType Leaf)) { return $false }
            # Check cryptographic evidence, not only CSV line counts.
            if ([string]$Record.SummarySha256 -notmatch '^[A-Fa-f0-9]{64}$' -or
                [string]$Record.SamplesSha256 -notmatch '^[A-Fa-f0-9]{64}$' -or
                [string]$Record.ProcessStamp -notmatch '^[0-9]+_[0-9]+$' -or
                (Get-FileHash -LiteralPath $summaryPath -Algorithm SHA256).Hash -ine $Record.SummarySha256 -or
                (Get-FileHash -LiteralPath $samplesPath -Algorithm SHA256).Hash -ine $Record.SamplesSha256) { return $false }
            $s=Get-Content -LiteralPath $summaryPath -Raw | ConvertFrom-Json
            if ($s.Type -ne 'Monitor' -or $s.Completion -ne 'Completed duration' -or
                $s.Scenario -cne $Record.Key -or $s.PhaseMode -ne 'Fixed' -or
                $s.WorkloadSource -ne 'Manual' -or
                [string]::IsNullOrWhiteSpace([string]$s.Machine.Sha256) -or
                [string]$Record.BinaryFingerprint -notmatch '^[A-Fa-f0-9]{64}$' -or
                [string]$s.Machine.BinaryFingerprint -cne [string]$Record.BinaryFingerprint -or
                ($s.AppProcessId.ToString()+'_'+$s.AppProcessStartUtcTicks.ToString()) -cne [string]$Record.ProcessStamp -or
                ($s.JavaTargetPid.ToString()+'_'+$s.JavaTargetStartUtcTicks.ToString()) -cne [string]$Record.JavaStamp -or
                $s.SampleCount -lt $ExpectedMinutes*54 -or
                $s.DurationSeconds -lt ($ExpectedMinutes*60-3) -or
                $s.DurationSeconds -gt ($ExpectedMinutes*60+10) -or
                $s.Metrics.AppWorkingMB.Count -lt $ExpectedMinutes*54 -or
                $s.Metrics.AppCpuCorePct.Count -lt $ExpectedMinutes*48 -or
                $s.ObservedPings -lt $ExpectedMinutes*48 -or
                $s.Metrics.JavaWorkingMB.Count -lt $ExpectedMinutes*45 -or
                $s.Metrics.JavaCpuCorePct.Count -lt $ExpectedMinutes*40 -or
                $null -eq $s.Metrics.AppCpuCorePctTimeWeighted -or
                $null -eq $s.Metrics.AppCpuWeightedCoveragePct -or
                $s.Metrics.AppCpuWeightedCoveragePct -lt 90) { return $false }
            # Count every raw sample and retain only the final ten CSV records
            # in one streaming pass. Loading the entire CSV a second time for
            # the tail needlessly allocates thousands of objects on long runs.
            $tailLines=New-Object 'System.Collections.Generic.Queue[string]'
            $reader=[IO.File]::OpenText($samplesPath)
            try {
                $header=$reader.ReadLine()
                if ([string]::IsNullOrWhiteSpace($header)) { return $false }
                $lineCount=1
                while ($null -ne ($line=$reader.ReadLine())) {
                    $lineCount++
                    $tailLines.Enqueue($line)
                    if ($tailLines.Count -gt 10) { [void]$tailLines.Dequeue() }
                }
            } finally { $reader.Dispose() }
            if ($lineCount -ne ([int]$s.SampleCount+1)) { return $false }
            # A JVM that exits at the end cannot pass based only on earlier
            # readings, even when total sample coverage is high.
            $csvTail=@([string[]](@($header)+@($tailLines.ToArray())) | ConvertFrom-Csv)
            if (@($csvTail | Where-Object { [int]$_.JavaCount -gt 0 }).Count -lt 5) { return $false }
            # Five early readings are not enough if the JVM disappeared in the
            # final seconds. Allow brief sampler jitter, but require a Java
            # observation among the final three samples of the actual run.
            if (@($csvTail | Select-Object -Last 3 | Where-Object { [int]$_.JavaCount -gt 0 }).Count -eq 0) { return $false }
            return $true
        } catch { return $false }
    }
,'$1'
    if($preferredVersion -eq '26.1'){throw 'Minecraft 26.1 is no longer supported by UltraBench. Supply -BenchmarkVersion and -BenchmarkServerJar for Minecraft 26.3 or 26.4.'}
    $configuredJava=Get-BenchConfigField (Get-BenchConfigField $server 'Java') 'ExecutablePath'
    Add-Type -AssemblyName System.IO.Compression
    $folders=if($Directory){@($Directory)}
        elseif($ServerJar){@([IO.Path]::GetDirectoryName($ServerJar),$savedDirectory,$defaultDirectory)}
        else {Get-BenchServerSearchFolders $savedDirectory $savedJar $defaultDirectory}
    $eulaMissing=$null
    $jdkMissing=$null
    $javaByMajor=@{}
    foreach($folder in $folders | Where-Object {$_} | Select-Object -Unique){
        if(-not [IO.Directory]::Exists($folder)){continue}
        $jars=if($ServerJar){@($ServerJar)}
            else {
                if($savedJar -and [IO.Path]::GetDirectoryName($savedJar) -ieq $folder){$savedJar}
                Get-ChildItem -LiteralPath $folder -Filter '*.jar' -File -ErrorAction SilentlyContinue |
                    Where-Object {$_.Name -match '^(?:twitchcraft-server|minecraft[_-]server|server)(?:[-_.][\d.]+)?\.jar$'} |
                    Sort-Object Name | ForEach-Object {$_.FullName}
            }
        foreach($jar in $jars | Select-Object -Unique){
            if(-not [IO.File]::Exists($jar)){continue}
            $info=Get-BenchServerJarInfo $jar
            if(-not $info -or ($preferredVersion -and $info.Version -cne $preferredVersion)){continue}
            if(-not (Test-BenchAcceptedEula $folder)){
                if(-not $eulaMissing){$eulaMissing=Join-Path $folder 'eula.txt'}
                continue
            }
            if(-not $javaByMajor.ContainsKey($info.JavaMajor)){
                $javaByMajor[$info.JavaMajor]=if($JavaExe){Find-BenchJava $JavaExe $info.JavaMajor -Explicit}
                    else {Find-BenchJava $configuredJava $info.JavaMajor}
            }
            $java=$javaByMajor[$info.JavaMajor]
            if(-not $java){
                if(-not $jdkMissing){
                    $jdkMissing="Minecraft $($info.Version) at $jar needs the Windows x64 JDK $($info.JavaMajor)."
                    if($JavaExe){$jdkMissing+=" The selected Java executable did not pass its version and architecture check: $JavaExe"}
                    $jdkMissing+="`nThe server JAR and accepted EULA were found. Install JDK $($info.JavaMajor) using Oracle's Windows x64 Installer, then reopen UltraBench."
                }
                continue
            }
            Write-Host ("Minecraft $($info.Version) JAR: $jar") -ForegroundColor Cyan
            Write-Host ("Accepted EULA: "+(Join-Path $folder 'eula.txt')) -ForegroundColor Cyan
            Write-Host ("Java $($info.JavaMajor) x64: $java") -ForegroundColor Cyan
            return [pscustomobject]@{Directory=$folder;Version=$info.Version;Jar=$jar;Java=$java}
        }
    }
    if($jdkMissing){throw ($jdkMissing+"`nhttps://www.oracle.com/java/technologies/downloads/")}
    $reason=if($eulaMissing){"Minecraft server JAR found. An accepted Minecraft EULA is needed at $eulaMissing."}
        elseif($ServerJar){"The selected JAR could not be read as a Minecraft $Version server: $ServerJar"}
        elseif($preferredVersion){"No matching Minecraft $preferredVersion server JAR was found for the saved TwitchCraft version."}
        else {'No usable Minecraft server JAR was found in the setup locations.'}
    throw (Get-BenchServerSetupHelp $reason)
}
function Test-BenchHeapRowIdentity($Row,$audit,$summary) {
    try {
        if([string]$Row.Repeat -cnotmatch '^(?:[1-9]|[12][0-9]|30)$'){return $false}
        if(($audit.PhaseMode -ceq 'FourPhase' -or ($audit.LocalIRCPath -and -not $audit.ChatSpikeRecovery)) -and [string]$Row.Repeat -cne '1'){return $false}
        $key=if($audit.ChatSpikeRecovery){'ChatSpike_rep'+$Row.Repeat}elseif($audit.LocalIRCPath){'LOCAL_SYNTHETIC_IRC_PATH'}elseif($audit.PhaseMode -eq 'FourPhase'){'AUTOMATED_FOUR_PHASE_MINECRAFT'}else{$audit.Profile+'_'+$audit.HeapGB+'GB_'+$audit.Workload+'_rep'+$Row.Repeat}
        if($audit.SchemaVersion -eq 5){$key+='_P'+$audit.PlayerCount;if([string]$Row.PlayerCount -cne [string]$audit.PlayerCount){return $false}}
        return ($Row.Key -ceq $key -and $summary.Scenario -ceq $key -and $Row.Profile -ceq $audit.Profile -and
            [string]$Row.HeapGB -ceq [string]$audit.HeapGB -and $Row.Workload -ceq $audit.Workload -and
            [string]$Row.AppPid -ceq [string]$summary.AppProcessId -and [string]$Row.AppStartUtcTicks -ceq [string]$summary.AppProcessStartUtcTicks -and
            $Row.JavaStamp -ceq ([string]$audit.JavaPid+'_'+[string]$audit.JavaStartUtcTicks))
    } catch {return $false}
}
function Export-BenchCsvInvariant($Objects,[string]$Path) {
    $previous=[Threading.Thread]::CurrentThread.CurrentCulture
    try {
        [Threading.Thread]::CurrentThread.CurrentCulture=[Globalization.CultureInfo]::InvariantCulture
        $Objects | Export-Csv -LiteralPath $Path -NoTypeInformation -Encoding UTF8
    } finally {[Threading.Thread]::CurrentThread.CurrentCulture=$previous}
}
function Get-BenchMinecraftCases([int[]]$Counts,[int]$Repeats,[string]$Mode) {
    foreach($count in $Counts) {
        switch($Mode) {
            'FourPhase' {
                [pscustomobject]@{Key="AUTOMATED_FOUR_PHASE_MINECRAFT_P$count";Profile='Normal';HeapGB=4;Load='FourPhase';Repeat=1;PlayerCount=$count}
            }
            'LocalPath' {
                [pscustomobject]@{Key="LOCAL_SYNTHETIC_IRC_PATH_P$count";Profile='Normal';HeapGB=4;Load='Low';Repeat=1;PlayerCount=$count}
            }
            'ChatSpike' {
                foreach($repeat in 1..$Repeats) {
                    [pscustomobject]@{Key="ChatSpike_rep${repeat}_P$count";Profile='Normal';HeapGB=4;Load='ChatSpike';Repeat=$repeat;PlayerCount=$count}
                }
            }
            'HeapMatrix' {
                foreach($repeat in 1..$Repeats) {
                    foreach($profile in @('Minimum','LowResource','Normal','Maximum')) {
                        foreach($heap in @(2,4,8,16)) {
                            foreach($load in @('Low','Normal','Heavy')) {
                                [pscustomobject]@{Key="${profile}_${heap}GB_${load}_rep${repeat}_P$count";Profile=$profile;HeapGB=$heap;Load=$load;Repeat=$repeat;PlayerCount=$count}
                            }
                        }
                    }
                }
            }
            default {throw "Unknown Minecraft benchmark mode: $Mode"}
        }
    }
}

function Get-BenchAppMonitorMetrics($Samples) {
    $resident=New-Object 'System.Collections.Generic.List[double]'
    $private=New-Object 'System.Collections.Generic.List[double]'
    $ui=New-Object 'System.Collections.Generic.List[double]'
    $observed=0
    $unresponsive=0
    foreach($sample in $Samples) {
        foreach($counter in @(@{Name='AppWorkingBytes';Values=$resident},@{Name='AppPrivateBytes';Values=$private})) {
            $bytes=Get-BenchFiniteNumber $sample.($counter.Name) $counter.Name
            if($bytes -le 0 -or $bytes -ne [Math]::Floor($bytes)){throw 'Invalid raw TwitchCraft memory counter.'}
            $counter.Values.Add($bytes/1MB)
        }
        switch -CaseSensitive ([string]$sample.UiResponsive) {
            'True' {
                $observed++
                $ms=Get-BenchFiniteNumber $sample.UiPingMs 'WM_NULL response time'
                if($ms -lt 0){throw 'Negative WM_NULL response time.'}
                $ui.Add($ms)
            }
            'False' {$observed++;$unresponsive++}
            '' {}
            default {throw 'Unknown WM_NULL observation status.'}
        }
        if($sample.UiResponsive -cne 'True' -and -not [string]::IsNullOrWhiteSpace($sample.UiPingMs)){
            throw 'A timed-out or unavailable WM_NULL probe has a reported latency.'
        }
    }
    return [pscustomobject]@{
        AppResidentMiB=(Get-BenchDistribution $resident.ToArray())
        AppPrivateMiB=(Get-BenchDistribution $private.ToArray())
        UiPingMs=(Get-BenchDistribution $ui.ToArray())
        UiObserved=$observed;UiUnresponsive=$unresponsive
        UiFailureRatePct=$(if($observed){100.0*$unresponsive/$observed}else{$null})
    }
}

function Get-BenchDistribution($Values) {
    $v=[System.Collections.Generic.List[double]]::new()
    foreach($value in $Values){
        if($null -eq $value){continue}
        $number=[double]$value
        if(-not [double]::IsNaN($number) -and -not [double]::IsInfinity($number)){$v.Add($number)}
    }
    if ($v.Count -eq 0) {return [pscustomobject]@{Count=0;Mean=$null;P50=$null;P95=$null;P99=$null;Max=$null}}
    $v.Sort()
    $sum=0.0
    foreach($number in $v){$sum+=$number}
    return [pscustomobject]@{Count=$v.Count;Mean=($sum/$v.Count);P50=$v[[Math]::Max(0,[int][Math]::Ceiling($v.Count*.5)-1)];P95=$v[[Math]::Max(0,[int][Math]::Ceiling($v.Count*.95)-1)];P99=$v[[Math]::Max(0,[int][Math]::Ceiling($v.Count*.99)-1)];Max=$v[-1]}
}

function Get-BenchFiniteNumber($Value,[string]$Name) {
    if($Value -is [int] -or $Value -is [long]){return [double]$Value}
    if($Value -is [double]){
        if([double]::IsNaN($Value) -or [double]::IsInfinity($Value)){throw ('Non-finite '+$Name)}
        return $Value
    }
    if($null -eq $Value -or $Value -is [bool] -or $Value -is [array]){throw ('Missing/non-numeric '+$Name)}
    $number=0.0
    $numericText=if($Value -is [IFormattable]){$Value.ToString($null,[Globalization.CultureInfo]::InvariantCulture)}else{[string]$Value}
    if(-not [double]::TryParse($numericText,[Globalization.NumberStyles]::Float,[Globalization.CultureInfo]::InvariantCulture,[ref]$number) -or [double]::IsNaN($number) -or [double]::IsInfinity($number)){throw ('Non-finite '+$Name)}
    return $number
}
function Test-BenchDistributionEqual($Claim,$Values) {
    $actual=Get-BenchDistribution $Values
    if($Claim.Count -ne $actual.Count){return $false}
    foreach($field in @('Mean','P50','P95','P99','Max')) {
        if($null -eq $actual.$field){if($null -ne $Claim.$field){return $false};continue}
        if([Math]::Abs((Get-BenchFiniteNumber $Claim.$field $field)-$actual.$field) -gt 0.000001){return $false}
    }
    return $true
}
function Test-BenchIndexedHashes($Row) {
    try {
        foreach($part in @(@{Name='summary.json';Hash='SummarySha256';Path=(Join-Path $Row.MonitorFolder 'summary.json')},@{Name='samples.csv';Hash='SamplesSha256';Path=(Join-Path $Row.MonitorFolder 'samples.csv')},@{Name='audit.json';Hash='AuditSha256';Path=$Row.AuditPath})){
            $expected=[string]$Row.($part.Hash)
            if($expected -notmatch '^[0-9A-Fa-f]{64}$' -or (Get-FileHash -LiteralPath $part.Path -Algorithm SHA256).Hash -ine $expected){return $false}
        }
        if(-not (Test-BenchEvidenceManifest (Split-Path -Parent $Row.AuditPath) ([string]$Row.EvidenceManifestSha256))){return $false}
        $audit=Get-Content -Encoding UTF8 -LiteralPath $Row.AuditPath -Raw | ConvertFrom-Json
        $summary=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $Row.MonitorFolder 'summary.json') -Raw | ConvertFrom-Json
        $minutes=([double]$audit.RequestedSeconds)/60.0
        # Also enforce the original autoheap runner's monitor completeness rules.
        # Reporters and comparisons must not accept a row that the runner would
        # have rejected, even if its CSV index and hashed raw files agree.
        return ((Test-BenchHeapRowIdentity $Row $audit $summary) -and
            $minutes -ge 1 -and $minutes -le 30 -and
            $summary.Type -eq 'Monitor' -and $summary.Completion -eq 'Completed duration' -and
            $summary.WorkloadSource -eq 'Synthetic' -and $summary.PhaseMode -ceq $audit.PhaseMode -and
            $summary.DurationSeconds -ge ([double]$audit.RequestedSeconds-1) -and
            $summary.DurationSeconds -le ([double]$audit.RequestedSeconds+10) -and
            $summary.Metrics.JavaWorkingMB.Count -ge $minutes*50 -and
            $summary.Metrics.JavaCpuCorePct.Count -ge $minutes*45 -and
            $summary.Metrics.AppCpuCorePct.Count -ge $minutes*45)
    } catch {return $false}
}

# Report-only reuse within one runner invocation. Cached entries contain the
# small verdict/aggregate object, never raw traces. Every lookup still checks
# the indexed hashes and the complete raw evidence manifest.
function Get-BenchValidatorFingerprint([string]$ToolRoot) {
    return ((Get-FileHash -LiteralPath (Join-Path $ToolRoot 'BenchValidation.ps1') -Algorithm SHA256).Hash+'|'+
        (Get-FileHash -LiteralPath (Join-Path $ToolRoot 'BenchPlayerValidation.ps1') -Algorithm SHA256).Hash+'|'+
        $PSVersionTable.PSVersion.ToString()+'|'+[Environment]::Version.ToString()+'|'+[Diagnostics.Stopwatch]::Frequency)
}
function Get-BenchEvidenceCacheKey($Row) {
    return (([IO.Path]::GetFullPath([string]$Row.AuditPath))+'|'+([IO.Path]::GetFullPath([string]$Row.MonitorFolder))+'|'+
        [string]$Row.EvidenceManifestSha256+'|'+[string]$Row.SummarySha256+'|'+[string]$Row.SamplesSha256+'|'+[string]$Row.AuditSha256)
}
function Get-BenchReportEvidence($Row,$Cache,[string]$ValidatorFingerprint) {
    if(-not (Test-BenchIndexedHashes $Row)){return [pscustomobject]@{HashesValid=$false;Validation=$null;FromCache=$false}}
    $validation=$null;$cached=$false
    if($null -ne $Cache -and -not [string]::IsNullOrWhiteSpace($ValidatorFingerprint)){
        try {
            $key=Get-BenchEvidenceCacheKey $Row
            if($Cache.ContainsKey($key)){
                $entry=$Cache[$key]
                if($entry.ValidatorFingerprint -ceq $ValidatorFingerprint -and $entry.Validation.Valid -eq $true){
                    $validation=$entry.Validation;$cached=$true
                }
            }
        } catch { # A malformed/stale cache is only a miss, never failed evidence.
            $validation=$null;$cached=$false
        }
    }
    if($null -eq $validation){$validation=Test-BenchHeapEvidence (Split-Path -Parent $Row.AuditPath) $Row.MonitorFolder}
    return [pscustomobject]@{HashesValid=$true;Validation=$validation;FromCache=$cached}
}

function Read-BenchJsonLines([string]$Path) {
    # Stream long JVM trace files instead of materializing every raw line.
    # All nonblank JSON records are still parsed and validated by callers.
    $reader=[IO.File]::OpenText($Path)
    try {
        while ($null -ne ($line=$reader.ReadLine())) {
            if (-not [string]::IsNullOrWhiteSpace($line)) { ConvertFrom-Json -InputObject $line -ErrorAction Stop }
        }
    } finally { $reader.Dispose() }
}
function Read-BenchJsonArray([string]$Path) {
    $json=[IO.File]::ReadAllText($Path)
    if(-not $json.TrimStart().StartsWith('[')){throw ('Expected a JSON array: '+$Path)}
    $records=ConvertFrom-Json -InputObject $json -ErrorAction Stop
    # Windows PowerShell 5.1 emits the array as one pipeline object. Explicit
    # enumeration also handles PowerShell 7, singleton arrays and empty arrays.
    foreach($record in $records){$record}
}
function Confirm-BenchJvm([string]$CaseDir,[string]$Nonce,[int]$AppPid,[long]$AppStart,[string]$Jar,[int]$HeapGB) {
    $identity=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'jvm-identity.json') -Raw | ConvertFrom-Json
    if ($identity.Nonce -cne $Nonce -or $identity.SchemaVersion -ne 1) {throw 'JVM identity nonce/schema mismatch.'}
    $actual=Get-Process -Id ([int]$identity.Pid) -ErrorAction Stop
    $stamp=$actual.StartTime.ToUniversalTime().Ticks
    $createdMs=([DateTimeOffset]$actual.StartTime.ToUniversalTime()).ToUnixTimeMilliseconds()
    if ([Math]::Abs($createdMs-[long]$identity.StartEpochMs) -gt 10000) {throw 'JVM runtime start disagrees with Windows process creation.'}
    $all=@(Get-CimInstance Win32_Process -ErrorAction Stop)
    $byId=@{};foreach($item in $all) {$byId[[int]$item.ProcessId]=$item}
    $tree=New-Object 'System.Collections.Generic.List[object]'
    $id=[int]$identity.Pid; $found=$false; $childStart=[long]::MaxValue
    for($depth=0;$depth -lt 12;$depth++) {
        if (-not $byId.ContainsKey($id)) {throw 'JVM ancestor disappeared during identity verification.'}
        $item=$byId[$id];$p=Get-Process -Id $id -ErrorAction Stop
        $start=$p.StartTime.ToUniversalTime().Ticks
        if ($start -gt $childStart) {throw 'JVM ancestor PID was reused.'}
        $childStart=$start
        $imageHash=if($depth -eq 0){(Get-FileHash -LiteralPath ([string]$item.ExecutablePath) -Algorithm SHA256).Hash}else{''}
        $tree.Add([pscustomobject]@{Pid=$id;ParentPid=[int]$item.ParentProcessId;StartUtcTicks=$start;ExecutablePath=$item.ExecutablePath;ExecutableSha256=$imageHash;CommandLine=$item.CommandLine})
        if ($id -eq $AppPid) {if($start -ne $AppStart){throw 'Application PID was reused.'};$found=$true;break}
        $id=[int]$item.ParentProcessId
    }
    if (-not $found) {throw 'Actual JVM is not descended from this isolated TwitchCraft process.'}
    $cmd=[string]$byId[[int]$identity.Pid].CommandLine
    $args=@($identity.InputArguments)
    if ($args -cnotcontains '-Xms2G' -or $args -cnotcontains ('-Xmx'+$HeapGB+'G') -or
        $cmd -notmatch ('(?i)(?:^|[\s"])\-Xmx'+$HeapGB+'G(?:$|[\s"])') -or
        $cmd -notmatch '(?i)(?:^|[\s"])\-Xms2G(?:$|[\s"])' -or
        $cmd.IndexOf([IO.Path]::GetFullPath($Jar),[StringComparison]::OrdinalIgnoreCase) -lt 0 -or
        ([string]$identity.Command).IndexOf([IO.Path]::GetFullPath($Jar),[StringComparison]::OrdinalIgnoreCase) -lt 0) {
        throw 'Actual in-JVM arguments/Windows command line do not identify the requested disposable Minecraft JVM.'
    }
    $image=[string]$byId[[int]$identity.Pid].ExecutablePath
    $javaBin=Join-Path ([string]$identity.JavaHome) 'bin'
    if (-not ([string]::Equals($image,(Join-Path $javaBin 'java.exe'),[StringComparison]::OrdinalIgnoreCase) -or
        [string]::Equals($image,(Join-Path $javaBin 'javaw.exe'),[StringComparison]::OrdinalIgnoreCase))) {throw 'JVM executable does not agree with java.home.'}
    [IO.File]::WriteAllText((Join-Path $CaseDir 'java-process-tree.json'),(ConvertTo-Json -InputObject $tree.ToArray() -Depth 6))
    return [pscustomobject]@{Pid=[int]$identity.Pid;StartTicks=$stamp;CommandLine=$cmd}
}
function Test-BenchHeapEvidence([string]$CaseDir,[string]$MonitorDir) {
    $issues=New-Object 'System.Collections.Generic.List[string]'
    $warnings=New-Object 'System.Collections.Generic.List[string]'
    $execution=$false;$delivered=$false;$processed=$false;$configuration=$false;$measurements=$false
    $metrics=$null
    try {
        $a=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'audit.json') -Raw | ConvertFrom-Json
        $s=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $MonitorDir 'summary.json') -Raw | ConvertFrom-Json
        $identity=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'jvm-identity.json') -Raw | ConvertFrom-Json
        $tree=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'java-process-tree.json') -Raw | ConvertFrom-Json
        $allOps=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'operations.json') -Raw | ConvertFrom-Json
        $ops=@($allOps | Where-Object {$_.Kind -in @('Workload','LocalIRC')})
        $beats=@(Read-BenchJsonArray (Join-Path $CaseDir 'heartbeats.json') | Sort-Object AtMs)
        $allSamples=@(Read-BenchJsonLines (Join-Path $CaseDir 'jvm-samples.jsonl'))
        $samples=@($allSamples | Where-Object {$_.EpochMs -ge $a.MeasureStartEpochMs -and $_.EpochMs -le $a.MeasureEndEpochMs})
        $events=@(Read-BenchJsonLines (Join-Path $CaseDir 'jvm-events.jsonl'))
        $during=@($events | Where-Object {$_.EpochMs -ge $a.MeasureStartEpochMs -and $_.EpochMs -le $a.MeasureEndEpochMs})
        $os=@(Import-Csv -LiteralPath (Join-Path $MonitorDir 'samples.csv'))
        $registeredMix=@('!night','!troll','!help','!playerlist','!tokens','!tokenleaderboard','!tokenrank','!anvil')
        if($a.SchemaVersion -ne 5 -or $a.RealCommandHandler -ne $true -or $a.GameplayCommand -cne 'Mixed' -or
            $a.GameplayNightCost -le 0 -or $a.GameplayTrollCost -le 0 -or $a.GameplayAnvilCost -le 0 -or
            $a.AnvilInterval -ne 64 -or $a.BenchmarkViewerCount -ne 32 -or
            $a.DaytimeQuery -cnotin @('time query daytime','time query minecraft:day') -or
            @($a.CommandMix).Count -ne $registeredMix.Count){
            throw 'Only the documented real mixed-command workload is accepted; start a fresh run.'
        }
        for($mixIndex=0;$mixIndex -lt $registeredMix.Count;$mixIndex++){
            if($a.CommandMix[$mixIndex] -cne $registeredMix[$mixIndex]){
                throw 'Recorded command mix differs from the actual workload contract.'
            }
        }
        $sampleSchemas=@{}
        foreach($sample in $allSamples){
            $sampleSchema=1
            if($sample.PSObject.Properties.Name -contains 'SampleSchemaVersion'){
                $sampleSchema=Get-BenchFiniteNumber $sample.SampleSchemaVersion 'JVM sample schema'
                if($sampleSchema -ne 2){throw 'Unknown JVM sample schema.'}
                # JFR can deliver measured events during the post-window drain.
                # Check the entire trace, including startup and drain samples.
                if((Get-BenchFiniteNumber $sample.EventWriteFailures 'JVM event write failures') -ne 0){throw 'JVM diagnostic event writes failed; missing GC/JFR events cannot be treated as zero.'}
            }
            $sampleSchemas[[string]$sampleSchema]=$true
        }
        if($sampleSchemas.Count -ne 1){throw 'JVM sample schema changed or telemetry is missing.'}
        if($sampleSchemas.ContainsKey('1')){$warnings.Add('Legacy JVM telemetry has no event-write loss counter. JFR readiness is checked, but file-specific event write loss cannot be independently excluded. Use fresh captures for stronger GC/JFR evidence.')}
        if($a.Profile -cnotin @('Minimum','LowResource','Normal','Maximum') -or $a.HeapGB -notin @(2,4,8,16) -or
            $a.PhaseMode -cnotin @('Fixed','FourPhase') -or $a.LocalIRCPath -isnot [bool] -or $a.ChatSpikeRecovery -isnot [bool]){throw 'Invalid profile/heap/workload schema.'}
        $duration=Get-BenchFiniteNumber $a.RequestedSeconds 'requested duration'
        if($duration -lt 60 -or $duration -gt 1800 -or $duration -ne [Math]::Floor($duration)){throw 'Unsupported measured duration.'}
        if($a.PhaseMode -eq 'FourPhase'){
            if($duration -ne 1200 -or $a.Workload -cne 'FourPhase' -or $a.Profile -cne 'Normal' -or $a.HeapGB -ne 4 -or $a.LocalIRCPath){throw 'Invalid four-phase configuration.'}
        } elseif($a.Workload -cnotin @('Low','Normal','Heavy','ChatSpike')){throw 'Unknown fixed workload.'}
        if ($a.ChatSpikeRecovery -ne ($a.Workload -ceq 'ChatSpike')) {throw 'Chat spike workload flag does not match the experiment.'}
        if ($a.ChatSpikeRecovery -and ($a.Profile -cne 'Normal' -or $a.HeapGB -ne 4 -or $duration -ne 120 -or -not $a.LocalIRCPath)) {throw 'Invalid chat spike experiment configuration.'}
        if($a.LocalIRCPath -and -not $a.ChatSpikeRecovery -and ($a.Profile -cne 'Normal' -or $a.HeapGB -ne 4 -or $a.Workload -cne 'Low')){throw 'Local IRC test is not the specified separate scenario.'}
        if(-not $a.LocalIRCPath -and -not $a.ChatSpikeRecovery -and $a.Workload -ceq 'Low' -and $a.Profile -cnotin @('Minimum','LowResource','Normal','Maximum')){throw 'Unexpected profile.'}
        $frequency=Get-BenchFiniteNumber $a.MonotonicFrequency 'clock frequency'
        $anchor=Get-BenchFiniteNumber $a.MeasureStartTimestamp 'measurement start clock'
        if($frequency -ne [Diagnostics.Stopwatch]::Frequency -or $s.MonotonicFrequency -ne $frequency -or $anchor -le 0 -or
            $s.MeasureStartTimestamp -ne $a.MeasureStartTimestamp -or $s.MeasureStartEpochMs -ne $a.MeasureStartEpochMs){throw 'Workload/monitor measurement clocks do not agree.'}
        if([Math]::Abs(($a.MeasureEndEpochMs-$a.MeasureStartEpochMs)-1000*(Get-BenchFiniteNumber $a.ActualSeconds 'actual duration')) -gt 2){throw 'Measured wall-clock window does not match monotonic duration.'}
        $chatTrace=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'chat-windows.json') -Raw | ConvertFrom-Json
        $uiTrace=@(Read-BenchJsonArray (Join-Path $CaseDir 'dispatcher-probes.json'))
        $execution=($a.SchemaVersion -in @(4,5) -and $a.ServerReady -eq $true -and $a.Failures -eq 0 -and
            $a.ShutdownGraceful -eq $true -and $a.JavaExitCode -eq 0 -and
            [string]::IsNullOrWhiteSpace([string]$a.Error) -and $s.Completion -eq 'Completed duration' -and
            $a.ActualSeconds -ge $a.RequestedSeconds -and $a.ActualSeconds -le ($a.RequestedSeconds+.5))
        if (-not $execution) {$issues.Add('Execution/readiness/duration or cleanup failed.')}
        $expected=if($a.ChatSpikeRecovery){320}elseif($a.PhaseMode -eq 'FourPhase'){3720}else{[int]$a.RequestedSeconds * $(if($a.Workload -eq 'Low'){1}elseif($a.Workload -eq 'Normal'){2}else{8})}
        $expectedChat=if($a.ChatSpikeRecovery){3240}elseif($a.PhaseMode -eq 'FourPhase'){44400}else{[int]$a.RequestedSeconds * $(if($a.Workload -eq 'Low'){1}elseif($a.Workload -eq 'Normal'){20}else{100})}
        $unique=@{};$badDelivery=0;$badProcessing=0
        $rate=if($a.Workload -eq 'Low'){1}elseif($a.Workload -eq 'Normal'){2}else{8}
        $chatRate=if($a.Workload -eq 'Low'){1}elseif($a.Workload -eq 'Normal'){20}else{100}
        $ops=@($ops | Sort-Object ScheduledMs)
        $verificationOps=@($allOps | Where-Object {$_.Kind -ceq 'Verification'})
        $verificationById=@{}
        foreach($verify in $verificationOps){
            if([string]$verify.ID -cnotmatch '^tcb[1-9][0-9]*$' -or $verificationById.ContainsKey([string]$verify.ID)){$badProcessing++}
            $verificationById[[string]$verify.ID]=$verify
            if($verify.TimeBasis -cne 'Measured' -or $verify.Command -cne $a.DaytimeQuery -or $verify.Status -cne 'Executed' -or
                (Get-BenchFiniteNumber $verify.Result 'server verification') -lt 0 -or $verify.Result -ge 24000 -or
                (Get-BenchFiniteNumber $verify.SubmittedMs 'verification submitted') -gt (Get-BenchFiniteNumber $verify.WrittenMs 'verification written') -or
                $verify.AckMs -lt $verify.SubmittedMs -or $verify.AckMs -gt $duration*1000){$badProcessing++}
        }
        $linkedVerification=@{}
        $expectedVerifications=0
        $expectedTokenSpend=0
        $expectedPerViewer=[int[]]::new([int]$a.BenchmarkViewerCount)
        $chargeMethod=if($a.PSObject.Properties.Name -contains 'ChargeObservationMethod'){[string]$a.ChargeObservationMethod}else{''}
        $paidObserver=$chargeMethod -ceq 'PaidCommitObserver-v1'
        if($chargeMethod -and -not $paidObserver){throw 'Unknown token-charge measurement method.'}
        for($index=0;$index -lt $ops.Count;$index++) {
            $op=$ops[$index]
            if([string]$op.ID -cnotmatch '^tcb[1-9][0-9]*$' -or $unique.ContainsKey([string]$op.ID)){$badDelivery++};$unique[[string]$op.ID]=$true
            $due=if($a.ChatSpikeRecovery){
                $cycle=[int][Math]::Floor($index / 80);$position=$index % 80
                if($position -lt 30){(30000.0*$cycle)+($position*500.0)}
                elseif($position -lt 70){(30000.0*$cycle)+15000+(($position-30)*125.0)}
                else{(30000.0*$cycle)+20000+(($position-70)*1000.0)}
            }elseif($a.PhaseMode -eq 'FourPhase'){if($index -lt 840){240000+$index*500.0}else{660000+($index-840)*125.0}}else{$index*1000.0/$rate}
            $scheduled=Get-BenchFiniteNumber $op.ScheduledMs 'scheduled command time'
            $attempt=Get-BenchFiniteNumber $op.AttemptMs 'command attempt time'
            $submitted=Get-BenchFiniteNumber $op.SubmittedMs 'command submission time'
            $written=Get-BenchFiniteNumber $op.WrittenMs 'handler completion/write time'
            $handler=Get-BenchFiniteNumber $op.HandlerCompletedMs 'handler completion time'
            $latency=Get-BenchFiniteNumber $op.LatencyMs 'registered handler latency'
            $expectedKind=if($a.LocalIRCPath){'LocalIRC'}else{'Workload'}
            $expectedCommand=if($index%$a.AnvilInterval -eq ($a.AnvilInterval-1)){'!anvil'}else{$registeredMix[$index%($registeredMix.Count-1)]}
            $expectedCharge=if($expectedCommand -ceq '!night'){$a.GameplayNightCost}elseif($expectedCommand -ceq '!troll'){$a.GameplayTrollCost}elseif($expectedCommand -ceq '!anvil'){$a.GameplayAnvilCost}else{0}
            $expectedViewer='benchviewer'+(($index%$a.BenchmarkViewerCount)+1).ToString('00')
            $expectedTokenSpend+=$expectedCharge
            $expectedPerViewer[$index%$a.BenchmarkViewerCount]+=$expectedCharge
            if($paidObserver -and $op.TokenChargeEvents -ne $(if($expectedCharge -gt 0){1}else{0})){$badProcessing++}
            if($op.TimeBasis -cne 'Measured' -or $op.Kind -cne $expectedKind -or $op.Command -cne $expectedCommand -or
                $op.Viewer -cne $expectedViewer -or $op.HandlerSucceeded -isnot [bool] -or $op.HandlerSucceeded -ne $true -or
                [Math]::Abs($scheduled-$due) -gt .001 -or $attempt -lt $due-.001 -or $submitted -lt $attempt -or
                $written -ne $handler -or $written -lt $submitted -or
                $written-$due -gt 250 -or $written -ge $duration*1000 -or $written -lt 0){$badDelivery++}
            if($a.PhaseMode -eq 'FourPhase' -and (($index -lt 840 -and $written -ge 660000) -or $written -ge 1020000)){$badDelivery++}
            if ($op.Status -cne 'Executed' -or $op.Result -ne 1 -or
                [Math]::Abs($latency-($handler-$submitted)) -gt .000001 -or
                (Get-BenchFiniteNumber $op.TokensCharged 'paid tokens') -ne $expectedCharge){$badProcessing++}
            $verificationId=[string]$op.VerificationId
            if($expectedCommand -ceq '!night'){
                $expectedVerifications++
                $ack=Get-BenchFiniteNumber $op.AckMs 'night verification acknowledgment'
                if(-not $verificationById.ContainsKey($verificationId) -or $linkedVerification.ContainsKey($verificationId)){$badProcessing++}
                else {
                    $linkedVerification[$verificationId]=$true
                    $verification=$verificationById[$verificationId]
                    if($ack -ne (Get-BenchFiniteNumber $verification.AckMs 'verification ack') -or
                        (Get-BenchFiniteNumber $verification.SubmittedMs 'verification submitted') -lt $handler -or
                        $ack -lt $handler -or $ack -gt $duration*1000 -or
                        [Math]::Abs((Get-BenchFiniteNumber $op.VerificationLatencyMs 'night verification latency')-($ack-$handler)) -gt .000001 -or
                        $verification.Result -lt 13000 -or $verification.Result -ge 14000){$badProcessing++}
                }
            } elseif ($verificationId.Length -ne 0 -or $null -ne $op.AckMs -or $null -ne $op.VerificationLatencyMs){$badProcessing++}
            if($a.RealCommandHandler){
                $stages=@($attempt,(Get-BenchFiniteNumber $op.ReceivedMs 'IRC receive time'),(Get-BenchFiniteNumber $op.ParsedMs 'IRC parse time'),(Get-BenchFiniteNumber $op.QueuedMs 'IRC queue time'),(Get-BenchFiniteNumber $op.DispatchedMs 'IRC dispatch time'),$submitted,$handler)
                for($stage=1;$stage -lt $stages.Count;$stage++){if($stages[$stage] -lt $stages[$stage-1]){$badProcessing++}}
                if([Math]::Abs((Get-BenchFiniteNumber $op.EndToEndMs 'IRC-to-handler latency')-($handler-$stages[1])) -gt .000001){$badProcessing++}
            }
        }
        if(@($allOps | Where-Object {$_.Kind -cnotin @('Setup','Heartbeat','Boundary','Workload','LocalIRC','Verification','PlayerSetup','PlayerProbe')}).Count){$badDelivery++}
        if($verificationOps.Count -ne $expectedVerifications -or $linkedVerification.Count -ne $expectedVerifications -or
            $a.ExpectedGameplayTokenSpend -ne $expectedTokenSpend -or
            (Get-BenchFiniteNumber $a.InitialGameplayTokens 'initial gameplay tokens') -
            (Get-BenchFiniteNumber $a.FinalGameplayTokens 'final gameplay tokens') -ne $expectedTokenSpend){$badProcessing++}
        if($paidObserver){
            $initialViewer=@($a.InitialViewerBalances)
            $finalViewer=@($a.FinalViewerBalances)
            if($initialViewer.Count -ne $a.BenchmarkViewerCount -or $finalViewer.Count -ne $a.BenchmarkViewerCount){
                throw 'Native observer lacks complete per-viewer token evidence.'
            }
            $startTotal=0.0;$endTotal=0.0
            for($viewerIndex=0;$viewerIndex -lt $a.BenchmarkViewerCount;$viewerIndex++){
                $before=Get-BenchFiniteNumber $initialViewer[$viewerIndex] 'initial viewer tokens'
                $after=Get-BenchFiniteNumber $finalViewer[$viewerIndex] 'final viewer tokens'
                if($before -lt 0 -or $after -lt 0 -or $before-$after -ne $expectedPerViewer[$viewerIndex]){$badProcessing++}
                $startTotal+=$before;$endTotal+=$after
            }
            if($startTotal -ne $a.InitialGameplayTokens -or $endTotal -ne $a.FinalGameplayTokens){$badProcessing++}
        }
        if(@($chatTrace).Count -ne $duration){$badDelivery++}
        $chatTotal=0;$chatLate=0
        for($second=0;$second -lt @($chatTrace).Count;$second++){
            $window=$chatTrace[$second]
            $needed=if($a.ChatSpikeRecovery){$part=$second % 30;if($part -lt 15){20}elseif($part -lt 20){100}else{1}}elseif($a.PhaseMode -eq 'FourPhase'){if($second -lt 240 -or $second -ge 1020){0}elseif($second -lt 660){20}else{100}}else{$chatRate}
            if($window.Second -ne $second -or $window.Count -ne $needed){$badDelivery++}
            $chatTotal+=$window.Count;$chatLate+=$window.LateCount
            if($needed -eq 0){if($null -ne $window.FirstMs -or $null -ne $window.LastMs -or $window.LateCount -ne 0){$badDelivery++};continue}
            $first=Get-BenchFiniteNumber $window.FirstMs 'first chat time';$last=Get-BenchFiniteNumber $window.LastMs 'last chat time'
            $minimum=Get-BenchFiniteNumber $window.MinLatenessMs 'minimum chat lateness';$maximum=Get-BenchFiniteNumber $window.MaxLatenessMs 'maximum chat lateness'
            if($a.PhaseMode -eq 'FourPhase' -and (($second -lt 660 -and $last -ge 660000) -or $last -ge 1020000)){$badDelivery++}
            if($minimum -lt -.001 -or $maximum -lt $minimum -or $maximum -gt 250 -or $first -lt $second*1000-.001 -or
                $last -lt ($second*1000+($needed-1)*1000.0/$needed)-.001 -or $last -lt $first -or
                $last -gt ($second+1)*1000+250 -or $last -ge $duration*1000 -or $window.LateCount -ne 0){$badDelivery++}
        }
        if($chatTotal -ne $expectedChat -or $chatLate -ne $a.MissedChatDeadlines){$badDelivery++}
        $delivered=($ops.Count -eq $expected -and $badDelivery -eq 0 -and $a.ExpectedConsoleCommands -eq $expected -and
            $a.ExpectedSyntheticChatLines -eq $expectedChat -and $a.SyntheticChatLines -eq $expectedChat -and
            $a.ScheduledCommands -eq $expected -and $a.AttemptedCommands -eq $expected -and $a.WrittenCommands -eq $expected -and
            $a.MissedDeadlines -eq 0 -and $a.MissedChatDeadlines -eq 0)
        if(-not $delivered){$issues.Add('Workload scheduling/write/chat count, interval or deadline check failed.')}
        $tickRates=New-Object 'System.Collections.Generic.List[double]';$tickGaps=0
        foreach($beat in $beats){
            $at=Get-BenchFiniteNumber $beat.AtMs 'heartbeat acknowledgment time'
            $gameTick=Get-BenchFiniteNumber $beat.GameTick 'heartbeat game tick'
            if($beat.Status -cne 'Executed' -or $at -lt 0 -or $at -gt $duration*1000+2500 -or
                $gameTick -lt 0 -or $gameTick -ne [Math]::Floor($gameTick)){$tickGaps++}
        }
        for($i=1;$i -lt $beats.Count;$i++) {
            $dt=([double]$beats[$i].AtMs-[double]$beats[$i-1].AtMs)/1000
            $ticks=[double]$beats[$i].GameTick-[double]$beats[$i-1].GameTick
            if($dt -le 0 -or $dt -gt 2.5 -or $ticks -le 0 -or $beats[$i].Status -ne 'Executed') {$tickGaps++;continue}
            $tickRates.Add($ticks/$dt)
        }
        $processed=($delivered -and $badProcessing -eq 0 -and $a.ExecutedCommands -eq $expected -and $a.ConsoleCommands -eq $expected -and
            $a.FailedCommands -eq 0 -and $a.TimedOutCommands -eq 0 -and $a.PendingCommands -eq 0 -and
            $a.PauseLines -eq 0 -and $a.ForcedChunkVerified -eq $true -and
            $beats.Count -ge [int]($a.RequestedSeconds*.8) -and $tickGaps -eq 0 -and
            $beats[0].AtMs -le 1500 -and $beats[-1].AtMs -ge ($a.RequestedSeconds-1)*1000)
        if(-not $processed){$issues.Add('Minecraft acknowledgment/ticking/forced-chunk coverage failed or a pause was detected.')}
        $heapValid=$true
        foreach($j in $samples) {
            foreach($field in @('EpochMs','MonotonicNs','ProcessCpuNs','GcCount','GcCollectionMs','HeapUsedBytes','HeapCommittedBytes','HeapMaxBytes','JfrFlushes')){
                if((Get-BenchFiniteNumber $j.$field ('JVM '+$field)) -lt 0){throw ('Negative JVM '+$field)}
            }
            if($j.GcCount -lt 0 -or $j.GcCollectionMs -lt 0 -or $j.ProcessCpuNs -lt 0){throw 'Required JVM CPU/GC counters are undefined; missing data is not zero.'}
            if ($j.Pid -ne $a.JavaPid -or $j.HeapUsedBytes -lt 0 -or $j.HeapUsedBytes -gt $j.HeapCommittedBytes -or
                $j.HeapCommittedBytes -gt $j.HeapMaxBytes -or $j.HeapMaxBytes -lt ($a.HeapGB*1GB*.98) -or
                $j.HeapMaxBytes -gt ($a.HeapGB*1GB*1.02) -or $j.HeapCommittedBytes -lt (2GB*.98)) {$heapValid=$false}
        }
        $requestedView=if($a.Profile -eq 'Minimum'){2}elseif($a.Profile -eq 'Maximum'){32}else{12}
        $requestedSim=if($a.Profile -eq 'Minimum'){2}elseif($a.Profile -eq 'Maximum'){32}else{10}
        $effective=@{}
        foreach($line in [IO.File]::ReadAllLines((Join-Path $CaseDir 'effective-server.properties.txt'))){
            if($line -match '^(view-distance|simulation-distance)=([0-9]+)$'){
                if($effective.ContainsKey($Matches[1])){throw 'Duplicate effective server property.'}
                $effective[$Matches[1]]=[int]$Matches[2]
            }
        }
        $configProof=($a.RequestedMinHeapGB -eq 2 -and $a.RequestedViewDistance -eq $requestedView -and $a.RequestedSimulationDistance -eq $requestedSim -and
            $a.RequestedLowResourceMode -eq ($a.Profile -in @('Minimum','LowResource')) -and
            $effective.Count -eq 2 -and $effective['view-distance'] -ge 1 -and $effective['view-distance'] -le 32 -and
            $effective['simulation-distance'] -ge 1 -and $effective['simulation-distance'] -le 32 -and
            $a.EffectiveViewDistance -eq $effective['view-distance'] -and $a.EffectiveSimulationDistance -eq $effective['simulation-distance'])
        $configuration=($configProof -and $a.StartupPropertiesVerified -eq $true -and $heapValid -and $identity.Pid -eq $a.JavaPid -and
            @($identity.InputArguments) -ccontains '-Xms2G' -and @($identity.InputArguments) -ccontains ('-Xmx'+$a.HeapGB+'G') -and
            $null -ne $a.EffectiveViewDistance -and $null -ne $a.EffectiveSimulationDistance -and
            $tree.Count -ge 2 -and $tree[0].Pid -eq $a.JavaPid -and $tree[0].StartUtcTicks -eq $a.JavaStartUtcTicks -and
            $tree[-1].Pid -eq $s.AppProcessId -and $tree[-1].StartUtcTicks -eq $s.AppProcessStartUtcTicks)
        if(-not $configuration){$issues.Add('Actual JVM heap/identity/effective server settings were not independently established.')}
        if ($a.EffectiveViewDistance -ne $a.RequestedViewDistance -or $a.EffectiveSimulationDistance -ne $a.RequestedSimulationDistance) {$warnings.Add('Minecraft clamped or changed the requested chunk distances; compare both requested and effective values.')}
        if($samples.Count -lt [int]($a.RequestedSeconds*.9)){throw 'Insufficient in-JVM telemetry coverage.'}
        if(@($samples | Where-Object {$_.Pid -ne $a.JavaPid}).Count -gt 0){throw 'JVM telemetry identity mismatch.'}
        $jFirst=$samples[0];$jLast=$samples[-1]
        $span=([double]$jLast.MonotonicNs-$jFirst.MonotonicNs)/1e9
        if($span -lt ($a.RequestedSeconds*.9)){throw 'JVM CPU/heap time coverage below 90 percent.'}
        for($i=1;$i -lt $samples.Count;$i++){
            $monoMs=([double]$samples[$i].MonotonicNs-$samples[$i-1].MonotonicNs)/1e6
            $wallMs=[double]$samples[$i].EpochMs-$samples[$i-1].EpochMs
            if($monoMs -le 0 -or $monoMs -gt 2500){throw 'In-JVM monotonic telemetry gap exceeded 2.5 seconds or regressed.'}
            if($samples[$i].ProcessCpuNs -lt $samples[$i-1].ProcessCpuNs -or $samples[$i].GcCount -lt $samples[$i-1].GcCount -or $samples[$i].GcCollectionMs -lt $samples[$i-1].GcCollectionMs){throw 'Cumulative JVM CPU/GC counters regressed.'}
            if([Math]::Abs($wallMs-$monoMs) -gt 500){throw 'Wall clock changed during measurement; event/window alignment is unreliable.'}
            $wallSpanMs=[double]$samples[$i].EpochMs-$jFirst.EpochMs
            $monoSpanMs=([double]$samples[$i].MonotonicNs-$jFirst.MonotonicNs)/1e6
            if([Math]::Abs($wallSpanMs-$monoSpanMs) -gt 500){throw 'Cumulative wall/monotonic clock drift exceeded 500 ms; event/window alignment is unreliable.'}
        }
        $jCpu=([double]$jLast.ProcessCpuNs-$jFirst.ProcessCpuNs)/1e9/$span*100
        $osValid=@($os | Where-Object { -not [string]::IsNullOrWhiteSpace($_.JavaCpuTimeTicks) -and $_.JavaCount -eq '1' -and $_.JavaMetricsComplete -eq 'True'})
        if($osValid.Count -lt [int]($a.RequestedSeconds*.9)){throw 'Windows Java counter coverage below 90 percent.'}
        if($os.Count -ne $s.SampleCount){throw 'Monitor sample count differs from its CSV.'}
        # Independently derive the app average from every raw counter, just as
        # Java CPU is checked below. A claimed summary is not counter evidence.
        $counterRateVersion=1
        if($s.PSObject.Properties.Name -contains 'ProcessCounterRateVersion'){
            $counterRateVersion=Get-BenchFiniteNumber $s.ProcessCounterRateVersion 'process counter rate version'
            if($counterRateVersion -notin @(1,2)){throw 'Unknown process counter rate version.'}
        }
        if($counterRateVersion -eq 1){$warnings.Add('Legacy process CPU and I/O sample rates were rounded to whole numbers. The app CPU time-weighted average is independently recomputed from unrounded cumulative counters; use a fresh run for precise sample/phase rates.')}
        $previousAppTime=$null;$previousAppCpu=$null;$appRateCount=0
        foreach($sample in $os){
            $time=Get-BenchFiniteNumber $sample.AppCpuReadMonotonicTicks 'app CPU timestamp'
            $cpu=Get-BenchFiniteNumber $sample.AppCpuTimeTicks 'app CPU clock'
            $elapsed=($time-$anchor)/$frequency
            if($sample.AppPid -ne $s.AppProcessId -or $cpu -lt 0 -or $time -le 0 -or
                $elapsed -lt -.05 -or $elapsed -gt $duration+.5 -or
                [Math]::Abs((Get-BenchFiniteNumber $sample.ElapsedS 'monitor elapsed time')-$elapsed) -gt .5){throw 'App CPU sample identity/window is inconsistent.'}
            if($null -ne $previousAppTime){
                $dt=($time-$previousAppTime)/$frequency
                if($dt -le .01 -or $dt -gt 2.5 -or $cpu -lt $previousAppCpu){throw 'App CPU counters regressed, duplicated or contain a coverage gap.'}
                $rate=Get-BenchFiniteNumber $sample.AppCpuCorePct 'app CPU rate'
                $expectedRate=($cpu-$previousAppCpu)/1e7/$dt*100
                if($counterRateVersion -eq 1){$expectedRate=[Math]::Round($expectedRate)}
                if([Math]::Abs($rate-$expectedRate) -gt .000001){throw 'App CPU sample rate differs from its cumulative counters.'}
                $appRateCount++
            } elseif(-not [string]::IsNullOrWhiteSpace([string]$sample.AppCpuCorePct)){throw 'First app CPU sample has no preceding counter for its claimed rate.'}
            $previousAppTime=$time;$previousAppCpu=$cpu
        }
        $appSpan=([double]$os[-1].AppCpuReadMonotonicTicks-[double]$os[0].AppCpuReadMonotonicTicks)/$frequency
        if($appSpan -lt $duration*.9){throw 'App CPU time span covers less than 90 percent of the requested interval.'}
        $appCpu=([double]$os[-1].AppCpuTimeTicks-[double]$os[0].AppCpuTimeTicks)/1e7/$appSpan*100
        $monitorDuration=Get-BenchFiniteNumber $s.DurationSeconds 'monitor duration'
        if($monitorDuration -le 0){throw 'Monitor duration must be positive.'}
        $appCoverage=[Math]::Min(100.0,100.0*$appSpan/$monitorDuration)
        if($s.Metrics.AppCpuWeightedCounterPairs -ne $os.Count -or $s.Metrics.AppCpuCorePct.Count -ne $appRateCount -or
            [Math]::Abs((Get-BenchFiniteNumber $s.Metrics.AppCpuCorePctTimeWeighted 'app CPU average')-$appCpu) -gt .000001 -or
            [Math]::Abs((Get-BenchFiniteNumber $s.Metrics.AppCpuWeightedCoverageSeconds 'app CPU coverage seconds')-$appSpan) -gt .000001 -or
            [Math]::Abs((Get-BenchFiniteNumber $s.Metrics.AppCpuWeightedCoveragePct 'app CPU coverage percent')-$appCoverage) -gt .05){throw 'Claimed app CPU average/coverage differs from raw observations.'}
        $previousTime=$null;$previousCpu=$null
        foreach($sample in $osValid){
            $time=Get-BenchFiniteNumber $sample.JavaCpuReadMonotonicTicks 'Windows CPU timestamp'
            $cpu=Get-BenchFiniteNumber $sample.JavaCpuTimeTicks 'Windows CPU clock'
            $elapsed=($time-$anchor)/$frequency
            if($sample.JavaPid -ne $a.JavaPid -or $sample.JavaStartUtcTicks -ne $a.JavaStartUtcTicks -or
                $sample.AppPid -ne $s.AppProcessId -or $elapsed -lt -.05 -or $elapsed -gt $duration+.5 -or $cpu -lt 0){throw 'Windows sample identity/window is inconsistent.'}
            if([Math]::Abs((Get-BenchFiniteNumber $sample.ElapsedS 'monitor elapsed time')-$elapsed) -gt .5){throw 'Monitor elapsed time disagrees with CPU timestamp.'}
            if($null -ne $previousTime -and ($time -le $previousTime -or ($time-$previousTime)/$frequency -gt 2.5 -or $cpu -lt $previousCpu)){throw 'Windows CPU samples regressed, duplicated or contain a coverage gap.'}
            foreach($memory in @('JavaPrivateMB','JavaWorkingMB')){if((Get-BenchFiniteNumber $sample.$memory $memory) -lt 0){throw 'Negative process memory.'}}
            $previousTime=$time;$previousCpu=$cpu
        }
        $osSpan=([double]$osValid[-1].JavaCpuReadMonotonicTicks-[double]$osValid[0].JavaCpuReadMonotonicTicks)/[Diagnostics.Stopwatch]::Frequency
        if($osSpan -lt $duration*.9){throw 'Windows CPU time span covers less than 90 percent of the requested interval.'}
        $osCpu=([double]$osValid[-1].JavaCpuTimeTicks-[double]$osValid[0].JavaCpuTimeTicks)/1e7/$osSpan*100
        $private=Get-BenchDistribution ($osValid | ForEach-Object {[double]$_.JavaPrivateMB})
        $resident=Get-BenchDistribution ($osValid | ForEach-Object {[double]$_.JavaWorkingMB})
        $committed=Get-BenchDistribution ($samples | ForEach-Object {$_.HeapCommittedBytes/1MB})
        if(-not $heapValid -or $resident.Mean -lt 64 -or $private.Mean -lt [Math]::Max(128.0,$committed.Mean*.5)) {throw 'Implausible Windows Java memory counters relative to the independently measured heap.'}
        if($jCpu -lt 0 -or $osCpu -lt 0 -or [Math]::Abs($jCpu-$osCpu) -gt [Math]::Max(3.0,.15*$jCpu)) {throw 'Windows CPU counters disagree with the JVM OS MXBean CPU clock.'}
        $tickTimes=@($samples | ForEach-Object {$_.ObservedTickMs})
        foreach($tick in $tickTimes){if((Get-BenchFiniteNumber $tick 'tick duration') -le 0){throw 'Invalid native tick duration.'}}
        foreach($sample in $samples){
            if($sample.JfrReady -isnot [bool] -or $sample.JfrClosed -isnot [bool] -or $sample.JfrReady -ne $true -or $sample.JfrClosed -ne $false){throw 'JFR recording was not live throughout measurement.'}
        }
        if($samples[-1].JfrFlushes -le $samples[0].JfrFlushes){throw 'JFR consumer never flushed during measurement.'}
        if(@($events | Where-Object {$_.Kind -eq 'RecordingReady' -and $_.GcPauseEvent -eq $true -and $_.AllocationEvent -eq $true -and $_.Pid -eq $a.JavaPid -and $_.EpochMs -le $a.MeasureStartEpochMs}).Count -ne 1){throw 'Actual JFR metadata readiness is missing.'}
        foreach($event in $events){if($event.Pid -ne $a.JavaPid){throw 'JFR/GC event belongs to another JVM.'}}
        if($tickTimes.Count -lt [int]($a.RequestedSeconds*10)){throw 'Native Minecraft JMX tick-duration coverage is missing/insufficient for this server version.'}
        $capability=@($events | Where-Object {$_.Kind -eq 'Capability' -and $_.Jfr -eq $true}).Count -gt 0
        if(-not $capability -or @($events | Where-Object {$_.Kind -eq 'JfrError'}).Count -gt 0){throw 'JVM GC pause recording was unavailable or failed.'}
        if(@($during | Where-Object {$_.Kind -eq 'SamplerError'}).Count -gt 0){throw 'JVM diagnostics reported errors during measurement.'}
        $pauses=@($events | Where-Object {$_.Kind -eq 'GCPause' -and $_.StartEpochMs -ge $a.MeasureStartEpochMs -and $_.StartEpochMs -le $a.MeasureEndEpochMs})
        $allocated=@($events | Where-Object {$_.Kind -eq 'AllocationSample' -and $_.StartEpochMs -ge $a.MeasureStartEpochMs -and $_.StartEpochMs -le $a.MeasureEndEpochMs})
        foreach($pause in $pauses){if((Get-BenchFiniteNumber $pause.DurationMs 'JFR pause duration') -lt 0){throw 'Negative JFR pause duration.'}}
        $allocationBytes=0.0;foreach($sample in $allocated){$weight=Get-BenchFiniteNumber $sample.EstimatedBytes 'JFR allocation weight';if($weight -lt 0){throw 'Negative allocation weight.'};$allocationBytes+=$weight}
        if($a.RealCommandHandler){
            if(-not (Test-BenchDistributionEqual $a.EndToEndMs @($ops | ForEach-Object {$_.HandlerCompletedMs-$_.ReceivedMs}))){throw 'IRC handler end-to-end distribution differs from raw timestamps.'}
            foreach($stage in @(
                @{Name='ReceiveToParse';From='ReceivedMs';To='ParsedMs'},@{Name='ParseToQueue';From='ParsedMs';To='QueuedMs'},
                @{Name='QueueToDispatch';From='QueuedMs';To='DispatchedMs'},@{Name='DispatchToSubmit';From='DispatchedMs';To='SubmittedMs'},
                @{Name='SubmitToHandler';From='SubmittedMs';To='HandlerCompletedMs'})){
                $observations=@($ops | ForEach-Object {$_.($stage.To)-$_.($stage.From)})
                if(-not (Test-BenchDistributionEqual $a.LocalIRCStagesMs.($stage.Name) $observations)){throw ('IRC stage distribution differs from raw timestamps: '+$stage.Name)}
            }
            $nightProbeTimes=@($ops | Where-Object {$_.Command -ceq '!night'} | ForEach-Object {$_.AckMs-$_.HandlerCompletedMs})
            if(-not (Test-BenchDistributionEqual $a.LocalIRCStagesMs.HandlerToNightProbe $nightProbeTimes)){throw 'Night verification distribution differs from raw timestamps.'}
        }
        $uiValues=New-Object 'System.Collections.Generic.List[double]';$rawTimeouts=0;$previousQueued=-1.0;$previousTimedOut=$false
        foreach($probe in @($uiTrace)){
            $queued=Get-BenchFiniteNumber $probe.QueuedMs 'dispatcher enqueue time'
            if($queued -lt 0 -or $queued -ge $duration*1000 -or $queued -le $previousQueued){throw 'Dispatcher trace timestamps are invalid.'}
            if($previousQueued -ge 0 -and $queued-$previousQueued -gt 3500){throw 'Dispatcher probe coverage gap exceeded 3.5 seconds.'}
            if($previousTimedOut -and $queued-$previousQueued -lt 1999){throw 'Dispatcher probe began before the prior deadline could expire.'}
            $previousQueued=$queued
            $previousTimedOut=$probe.Status -ceq 'TimedOut'
            if($previousTimedOut){$rawTimeouts++;if($null -ne $probe.LatencyMs){throw 'Censored UI timeout has a fabricated latency.'}}
            elseif($probe.Status -ceq 'Completed'){$delay=Get-BenchFiniteNumber $probe.LatencyMs 'dispatcher delay';if($delay -lt 0 -or $delay -gt $a.DispatcherDeadlineMs+50){throw 'Invalid dispatcher delay.'};$uiValues.Add($delay)}
            else{throw 'Unknown dispatcher probe status.'}
        }
        if($uiTrace.Count -lt 2 -or [double]$uiTrace[0].QueuedMs -gt 1500 -or
            [double]$uiTrace[-1].QueuedMs -lt $duration*1000-3500 -or
            ([double]$uiTrace[-1].QueuedMs-[double]$uiTrace[0].QueuedMs) -lt $duration*900){throw 'Dispatcher probes do not cover the measured interval.'}
        if($a.DispatcherDeadlineMs -ne 2000 -or @($uiTrace).Count -ne $a.DispatcherProbeAttempts -or $rawTimeouts -ne $a.DispatcherProbeTimeouts -or
            -not (Test-BenchDistributionEqual $a.DispatcherLatencyMs $uiValues.ToArray()) -or
            -not (Test-BenchDistributionEqual $a.CommandLatencyMs @($ops | ForEach-Object {$_.HandlerCompletedMs-$_.SubmittedMs}))){throw 'Claimed latency distributions/counts differ from raw observations.'}
        $appMetrics=Get-BenchAppMonitorMetrics $os
        if($s.ObservedPings -ne $appMetrics.UiObserved){throw 'WM_NULL summary count differs from observed samples.'}
        # A timed-out probe takes two seconds before the usual one-second delay.
        # Count that verified coverage, but do not infer latency for a timeout.
        $dispatcherCoverage=$uiTrace.Count+2*$rawTimeouts
        $measurements=($s.JavaTargetPid -eq $a.JavaPid -and $s.JavaTargetStartUtcTicks -eq $a.JavaStartUtcTicks -and
            $s.Metrics.AppCpuCorePct.Count -ge [int]($a.RequestedSeconds*.9) -and $s.Metrics.AppCpuWeightedCoveragePct -ge 90 -and
            $s.ObservedPings -ge [int]($a.RequestedSeconds*.9) -and $dispatcherCoverage -ge [int]($a.RequestedSeconds*.8))
        if(-not $measurements){$issues.Add('Required process/UI measurements did not cover the workload.')}
        $metrics=[pscustomobject]@{
            AppResidentMiB=$appMetrics.AppResidentMiB;AppPrivateMiB=$appMetrics.AppPrivateMiB
            UiPingMs=$appMetrics.UiPingMs;UiFailureRatePct=$appMetrics.UiFailureRatePct
            DispatcherTimeouts=$rawTimeouts;DispatcherAttempts=$uiTrace.Count
            DispatcherTimeoutRatePct=(100.0*$rawTimeouts/$uiTrace.Count)
            DispatcherLatencyMs=$(if($rawTimeouts -eq 0){Get-BenchDistribution $uiValues.ToArray()}else{$null})
            JavaCpuCorePctWindows=$osCpu;JavaCpuCorePctJvm=$jCpu;JavaPrivateMiB=$private;JavaResidentMiB=$resident
            HeapUsedMiB=(Get-BenchDistribution ($samples | ForEach-Object {$_.HeapUsedBytes/1MB}));HeapCommittedMiB=$committed
            HeapMaxMiB=($jLast.HeapMaxBytes/1MB);HeapUsedPctMax=(Get-BenchDistribution ($samples | ForEach-Object {100.0*$_.HeapUsedBytes/$_.HeapMaxBytes}))
            JvmSamples=$samples.Count;JvmCoverageSeconds=$span
            JavaGCCollections=($jLast.GcCount-$jFirst.GcCount);JavaGCCollectionsPerMinute=($jLast.GcCount-$jFirst.GcCount)*60/$span
            JavaGCCollectionTimeMs=($jLast.GcCollectionMs-$jFirst.GcCollectionMs)
            JavaGCPauseMs=(Get-BenchDistribution ($pauses | ForEach-Object {$_.DurationMs}));JavaLongPausesOver200Ms=@($pauses | Where-Object {$_.DurationMs -gt 200}).Count
            AllocationEstimatedMiBPerSecond=$(if($allocated.Count -gt 0){$allocationBytes/1MB/$a.ActualSeconds}else{$null})
            TPS=(Get-BenchDistribution $tickRates.ToArray());ObservedTickMs=(Get-BenchDistribution $tickTimes)
            ObservedTickOverruns50Ms=@($tickTimes | Where-Object {$_ -gt 50}).Count;LowTpsIntervals=@($tickRates | Where-Object {$_ -lt 18}).Count
            TickMethod='Minecraft JMX long[] nanoseconds; changed ring slots, not an exhaustive trace. TPS from acknowledged game-time deltas.'
        }
        $warnings.Add('Allocation is a low-rate JFR sample estimate, not exact allocated bytes. GC collection time and JFR stop-the-world pauses are separate.')
        if($a.SchemaVersion -eq 5) {
            $playerMetrics=Test-BenchPlayerEvidence $CaseDir $a $allOps
            $metrics | Add-Member -NotePropertyName Players -NotePropertyValue $playerMetrics
            $warnings.Add('Connected creative-flight player simulation was measured. No human client rendering, combat, mining or Twitch network traffic was measured. Node.js adds separate host CPU/memory load.')
        } else {$warnings.Add('Historical console-only case: no connected player or gameplay was measured.')}
    } catch {$issues.Add($_.Exception.Message);$measurements=$false}
    return [pscustomobject]@{SchemaVersion=1;Valid=($execution -and $delivered -and $processed -and $configuration -and $measurements -and $issues.Count -eq 0);
        ExecutionSucceeded=$execution;WorkloadDelivered=$delivered;MinecraftProcessed=$processed;ConfigurationApplied=$configuration;RequiredMeasurementsValid=$measurements;
        Issues=$issues.ToArray();Warnings=$warnings.ToArray();Metrics=$metrics}
}
function Write-BenchEvidenceManifest([string]$CaseDir) {
    $names=@('audit.json','operations.json','heartbeats.json','jvm-identity.json','jvm-samples.jsonl','jvm-events.jsonl','java-process-tree.json','validation.json','effective-server.properties.txt','chat-windows.json','dispatcher-probes.json')
    $a=Get-Content -LiteralPath (Join-Path $CaseDir 'audit.json') -Raw | ConvertFrom-Json
    if($a.SchemaVersion -eq 5){$names+=@('player-plan.json','player-process.json','player-events.jsonl','player-samples.json','player-summary.json','player-stderr.txt')}
    $lines=@();foreach($name in $names){$path=Join-Path $CaseDir $name;if(Test-Path -LiteralPath $path -PathType Leaf){$lines+=((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash+'  '+$name)}}
    [IO.File]::WriteAllLines((Join-Path $CaseDir 'evidence-sha256.txt'),[string[]]$lines)
}
function Test-BenchEvidenceManifest([string]$CaseDir,[string]$ExpectedHash) {
    $manifest=Join-Path $CaseDir 'evidence-sha256.txt'
    if($ExpectedHash -notmatch '^[A-Fa-f0-9]{64}$' -or (Get-FileHash -LiteralPath $manifest -Algorithm SHA256).Hash -ine $ExpectedHash){return $false}
    $seen=@{}
    foreach($line in [IO.File]::ReadAllLines($manifest)) {
        if($line -cnotmatch '^([A-Fa-f0-9]{64})  ([a-z0-9.-]+)$'){return $false}
        $hash=$Matches[1];$name=$Matches[2]
        if($seen.ContainsKey($name)){return $false};$seen[$name]=$true
        if((Get-FileHash -LiteralPath (Join-Path $CaseDir $name) -Algorithm SHA256).Hash -ine $hash){return $false}
    }
    foreach($required in @('audit.json','operations.json','heartbeats.json','jvm-identity.json','jvm-samples.jsonl','jvm-events.jsonl','java-process-tree.json','validation.json','effective-server.properties.txt','chat-windows.json','dispatcher-probes.json')){if(-not $seen.ContainsKey($required)){return $false}}
    $a=Get-Content -LiteralPath (Join-Path $CaseDir 'audit.json') -Raw | ConvertFrom-Json
    if($a.SchemaVersion -eq 5){foreach($name in @('player-plan.json','player-process.json','player-events.jsonl','player-samples.json','player-summary.json','player-stderr.txt')){if(-not $seen.ContainsKey($name)){return $false}}}
    return $true
}
function Assert-BenchBuildFingerprint([string]$SyntheticFolder,[string]$ToolRoot) {
    $published=Join-Path $SyntheticFolder 'app'
    $saved=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $SyntheticFolder 'instrumented-build-fingerprint.json') -Raw | ConvertFrom-Json
    $entries=New-Object 'System.Collections.Generic.List[string]'
    $prefix=[IO.Path]::GetFullPath($published).TrimEnd([char[]]@('\','/'))
    foreach($file in @(Get-ChildItem -LiteralPath $published -Recurse -File -ErrorAction Stop | Sort-Object FullName)) {
        $relative=$file.FullName.Substring($prefix.Length).TrimStart([char[]]@('\','/')).Replace('\','/').ToLowerInvariant()
        $entries.Add($relative+'|'+(Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash)
    }
    foreach($name in @('Run-SyntheticBench.ps1','TwitchCraftBench.ps1','BenchInjection.cs.txt','BenchDiagnostics.cs.txt','BenchAutoHeap.cs.txt','BenchUi.cs.txt','BenchEvidence.cs.txt','BenchLocalPath.cs.txt','BenchPlayers.cs.txt','BenchPlayers.cjs','package.json','package-lock.json','BenchPlayerValidation.ps1','Setup-Players.ps1','BenchJvmAgent.jar','BenchValidation.ps1','PLAYER-RUNTIME.sha256','PLAYER-RUNTIME-SOURCES.json')) {
        $entries.Add('harness/'+$name.ToLowerInvariant()+'|'+(Get-FileHash -LiteralPath (Join-Path $ToolRoot $name) -Algorithm SHA256).Hash)
    }
    if($saved.SchemaVersion -ne 1 -or ($saved.Files -join "`n") -cne ($entries.ToArray() -join "`n")) {
        throw 'Instrumented build/harness fingerprint mismatch. Rebuild a fresh isolated copy; do not mix changed instrumentation with saved results.'
    }
}
function Assert-BenchRuntimeFingerprint([string]$CaseDir,[string]$OutputFolder) {
    $identity=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'jvm-identity.json') -Raw | ConvertFrom-Json
    $tree=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'java-process-tree.json') -Raw | ConvertFrom-Json
    if([string]$tree[0].ExecutableSha256 -notmatch '^[A-Fa-f0-9]{64}$'){throw 'Actual JVM executable fingerprint is missing.'}
    $current=[ordered]@{JavaVersion=[string]$identity.JavaVersion;JavaHome=[string]$identity.JavaHome;ExecutableSha256=[string]$tree[0].ExecutableSha256}
    $path=Join-Path $OutputFolder 'java-runtime-fingerprint.json'
    if(Test-Path -LiteralPath $path){
        $old=Get-Content -Encoding UTF8 -LiteralPath $path -Raw | ConvertFrom-Json
        if($old.JavaVersion -cne $current.JavaVersion -or $old.JavaHome -ine $current.JavaHome -or $old.ExecutableSha256 -ine $current.ExecutableSha256){throw 'Actual JVM changed between cases/resume; start a fresh run rather than mix runtimes.'}
    } else {
        [IO.File]::WriteAllText($path+'.tmp',($current | ConvertTo-Json))
        [IO.File]::Move($path+'.tmp',$path)
    }
}
function Assert-BenchAgentPackage([string]$ToolRoot) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $jar=[IO.Compression.ZipFile]::OpenRead((Join-Path $ToolRoot 'BenchJvmAgent.jar'))
    try {
        $entry=$jar.GetEntry('bench-agent-source.sha256')
        if($null -eq $entry){throw 'Agent source fingerprint is missing; rebuild the JVM agent.'}
        $reader=[IO.StreamReader]::new($entry.Open())
        try{$expected=$reader.ReadToEnd().Trim()}finally{$reader.Dispose()}
        if($expected -ine (Get-FileHash -LiteralPath (Join-Path $ToolRoot 'BenchJvmAgent.java') -Algorithm SHA256).Hash){throw 'Agent JAR and Java source do not match; rebuild before running.'}
    } finally {$jar.Dispose()}
}

function Test-SavedSyntheticCase($Row, [string]$MatrixFolder) {
    # A saved ValidRun flag is NOT evidence that the underlying measurements
    # still exist and match this case. Treat damaged or missing evidence as
    # incomplete and retry this exact case with a fresh isolated process.
    try {
        if ($null -eq $Row -or $Row.ValidRun -ne 'True') { return $false }
        $duration=[int]$Row.RequestedSeconds
        if ($duration -le 0 -or $duration % 60 -ne 0) { return $false }
        $scenario='synth_'+$Row.Profile+'_'+$Row.Window+'_'+$Row.Workload+'_m'+($duration/60)+'_r'+$Row.Repeat
        $detail=[string]$Row.DetailFolder
        if ([string]::IsNullOrWhiteSpace($detail) -or -not (Test-Path -LiteralPath $detail -PathType Container)) { return $false }
        $summaryFile=Join-Path $detail 'summary.json'
        $samplesFile=Join-Path $detail 'samples.csv'
        $auditFile=Join-Path $MatrixFolder ($scenario+'.json')
        # A completed-case flag alone cannot prove that the original process
        # exited cleanly, or that detailed evidence has not changed since capture.
        # These hashes were written AFTER measurement, not during sampling.
        if ([string]$Row.ProcessExitCode -cne '0') { return $false }
        foreach ($field in @('SummarySha256','SamplesSha256','AuditSha256')) {
            $value=[string]$Row.$field
            if ($value -notmatch '^[A-Fa-f0-9]{64}$') { return $false }
        }
        if (-not (Test-Path -LiteralPath $summaryFile -PathType Leaf) -or
            -not (Test-Path -LiteralPath $samplesFile -PathType Leaf) -or
            -not (Test-Path -LiteralPath $auditFile -PathType Leaf)) { return $false }
        if ((Get-FileHash -LiteralPath $summaryFile -Algorithm SHA256).Hash -ine $Row.SummarySha256 -or
            (Get-FileHash -LiteralPath $samplesFile -Algorithm SHA256).Hash -ine $Row.SamplesSha256 -or
            (Get-FileHash -LiteralPath $auditFile -Algorithm SHA256).Hash -ine $Row.AuditSha256) { return $false }
        $s=Get-Content -LiteralPath $summaryFile -Raw | ConvertFrom-Json
        $a=Get-Content -LiteralPath $auditFile -Raw | ConvertFrom-Json
        if ($s.Type -ne 'Monitor' -or $s.Completion -ne 'Completed duration' -or
            $s.Scenario -cne $scenario -or $s.PhaseMode -ne 'Fixed' -or
            $s.WorkloadSource -ne 'Synthetic' -or
            $s.AppProcessId -le 0 -or $s.AppProcessStartUtcTicks -le 0 -or
            [int]$s.AppProcessId -ne [int]$Row.MonitoredProcessId -or
            [string]$s.AppProcessStartUtcTicks -cne [string]$Row.MonitoredProcessStartUtcTicks -or
            $s.SampleCount -lt $duration*0.83 -or
            $s.DurationSeconds -lt ($duration-2) -or
            $s.DurationSeconds -gt ($duration+10) -or
            [Math]::Abs([double]$a.ActualSeconds-$duration) -gt 1.5 -or
            $s.Metrics.AppCpuCorePct.Count -lt $duration*0.66 -or
            $s.Metrics.AppWorkingMB.Count -lt $duration*0.83 -or
            $s.ObservedPings -lt $duration*0.66 -or
            $null -eq $s.Metrics.AppCpuCorePctTimeWeighted -or
            $null -eq $s.Metrics.AppCpuWeightedCoveragePct -or
            [double]$s.Metrics.AppCpuWeightedCoveragePct -lt 90 -or
            $a.Profile -cne $Row.Profile -or $a.Workload -cne $Row.Workload -or
            $a.Window -cne $Row.Window -or [int]$a.RequestedSeconds -ne $duration -or
            $a.StatisticsPersistenceVerified -ne $true -or
            $a.UiFlushVerified -ne $true -or $a.StatisticsExceptions -ne 0 -or
            $a.MissedMinecraftLogs -ne 0 -or $a.MissedTwitchLogs -ne 0 -or
            $a.MissedStatisticsCalls -ne 0 -or
            ($Row.Workload -in @('Stress','Cycle','Burst','Roster') -and
                ($a.MinecraftLogs -lt (400*$duration*0.985) -or
                 $a.TwitchLogs -lt (200*$duration*0.985) -or
                 $a.StatisticsCalls -lt (5*$duration*0.985) -or
                 $a.ViewerRosterUpdates -lt ($duration-2) -or
                 $a.MaximumProducerLagSeconds -gt 0.75)) -or
            ($Row.Workload -in @('Protocol','Tokens','LargeTokens','Dispatcher','Queue','Rendering') -and
                ($a.DiagnosticOperations -le 0 -or $a.DiagnosticFailures -ne 0 -or
                 $a.DiagnosticTimedBatchCount -le 0 -or $a.DiagnosticSampledBatchCount -le 0 -or
                 $a.DiagnosticSampledBatchCount -gt 8192 -or
                 $a.DiagnosticSampledBatchCount -gt $a.DiagnosticTimedBatchCount)) -or
            ($Row.Workload -eq 'LargeTokens' -and $a.DiagnosticSeededViewerAccounts -ne 5000) -or
            ($Row.Workload -eq 'Rendering' -and $a.DiagnosticWpfRenderingCallbacks -lt 30) -or
            ($Row.Workload -eq 'Queue' -and
                ($a.QueueAccepted -le 0 -or $a.QueueRejected -le 0 -or
                 $a.QueueAccepted -ne $a.QueueCompleted -or
                 $null -eq $a.QueueDrainMilliseconds)) -or
            ($Row.Workload -eq 'Cycle' -and
                $a.CompletedWindowTransitions -lt ([Math]::Floor($duration/10.0)-1)) -or
            -not [string]::IsNullOrWhiteSpace([string]$a.Error)) { return $false }
        # Check that CSV still has the underlying measurement rows rather
        # than only a summary claiming that samples were captured.
        $sampleLines=0
        $reader=[IO.File]::OpenText($samplesFile)
        try {while ($null -ne $reader.ReadLine()) {$sampleLines++}}
        finally {$reader.Dispose()}
        # Monitor CSV contains one header and exactly SampleCount data rows;
        # extra unindexed samples are not evidence of the claimed run either.
        if ($sampleLines -ne ([int]$s.SampleCount+1) -or $sampleLines -lt $duration*0.83) { return $false }
        return $true
    } catch { return $false }
}

# Shared acceptance criteria for guided real-world cases and offline comparisons.
    function Test-BenchGuidedEvidence($Record, [int]$ExpectedMinutes) {
        try {
            if ($null -eq $Record -or $Record.ValidRun -ne 'True' -or
                [string]::IsNullOrWhiteSpace([string]$Record.ResultFolder)) { return $false }
            $declaredKey=[string]$Record.Profile+'_'+[string]$Record.DeclaredServerHeapGB+'GB_'+[string]$Record.DeclaredWorkload+'_rep'+[string]$Record.Repeat
            if ([string]$Record.Key -cne $declaredKey) { return $false }
            $resultDir=[string]$Record.ResultFolder
            $summaryPath=Join-Path $resultDir 'summary.json'
            $samplesPath=Join-Path $resultDir 'samples.csv'
            if (-not (Test-Path -LiteralPath $summaryPath -PathType Leaf) -or
                -not (Test-Path -LiteralPath $samplesPath -PathType Leaf)) { return $false }
            # Check cryptographic evidence, not only CSV line counts.
            if ([string]$Record.SummarySha256 -notmatch '^[A-Fa-f0-9]{64}$' -or
                [string]$Record.SamplesSha256 -notmatch '^[A-Fa-f0-9]{64}$' -or
                [string]$Record.ProcessStamp -notmatch '^[0-9]+_[0-9]+$' -or
                (Get-FileHash -LiteralPath $summaryPath -Algorithm SHA256).Hash -ine $Record.SummarySha256 -or
                (Get-FileHash -LiteralPath $samplesPath -Algorithm SHA256).Hash -ine $Record.SamplesSha256) { return $false }
            $s=Get-Content -LiteralPath $summaryPath -Raw | ConvertFrom-Json
            if ($s.Type -ne 'Monitor' -or $s.Completion -ne 'Completed duration' -or
                $s.Scenario -cne $Record.Key -or $s.PhaseMode -ne 'Fixed' -or
                $s.WorkloadSource -ne 'Manual' -or
                [string]::IsNullOrWhiteSpace([string]$s.Machine.Sha256) -or
                [string]$Record.BinaryFingerprint -notmatch '^[A-Fa-f0-9]{64}$' -or
                [string]$s.Machine.BinaryFingerprint -cne [string]$Record.BinaryFingerprint -or
                ($s.AppProcessId.ToString()+'_'+$s.AppProcessStartUtcTicks.ToString()) -cne [string]$Record.ProcessStamp -or
                ($s.JavaTargetPid.ToString()+'_'+$s.JavaTargetStartUtcTicks.ToString()) -cne [string]$Record.JavaStamp -or
                $s.SampleCount -lt $ExpectedMinutes*54 -or
                $s.DurationSeconds -lt ($ExpectedMinutes*60-3) -or
                $s.DurationSeconds -gt ($ExpectedMinutes*60+10) -or
                $s.Metrics.AppWorkingMB.Count -lt $ExpectedMinutes*54 -or
                $s.Metrics.AppCpuCorePct.Count -lt $ExpectedMinutes*48 -or
                $s.ObservedPings -lt $ExpectedMinutes*48 -or
                $s.Metrics.JavaWorkingMB.Count -lt $ExpectedMinutes*45 -or
                $s.Metrics.JavaCpuCorePct.Count -lt $ExpectedMinutes*40 -or
                $null -eq $s.Metrics.AppCpuCorePctTimeWeighted -or
                $null -eq $s.Metrics.AppCpuWeightedCoveragePct -or
                $s.Metrics.AppCpuWeightedCoveragePct -lt 90) { return $false }
            # Count every raw sample and retain only the final ten CSV records
            # in one streaming pass. Loading the entire CSV a second time for
            # the tail needlessly allocates thousands of objects on long runs.
            $tailLines=New-Object 'System.Collections.Generic.Queue[string]'
            $reader=[IO.File]::OpenText($samplesPath)
            try {
                $header=$reader.ReadLine()
                if ([string]::IsNullOrWhiteSpace($header)) { return $false }
                $lineCount=1
                while ($null -ne ($line=$reader.ReadLine())) {
                    $lineCount++
                    $tailLines.Enqueue($line)
                    if ($tailLines.Count -gt 10) { [void]$tailLines.Dequeue() }
                }
            } finally { $reader.Dispose() }
            if ($lineCount -ne ([int]$s.SampleCount+1)) { return $false }
            # A JVM that exits at the end cannot pass based only on earlier
            # readings, even when total sample coverage is high.
            $csvTail=@([string[]](@($header)+@($tailLines.ToArray())) | ConvertFrom-Csv)
            if (@($csvTail | Where-Object { [int]$_.JavaCount -gt 0 }).Count -lt 5) { return $false }
            # Five early readings are not enough if the JVM disappeared in the
            # final seconds. Allow brief sampler jitter, but require a Java
            # observation among the final three samples of the actual run.
            if (@($csvTail | Select-Object -Last 3 | Where-Object { [int]$_.JavaCount -gt 0 }).Count -eq 0) { return $false }
            return $true
        } catch { return $false }
    }
){throw 'Minecraft 26.1 is no longer supported by UltraBench. Select Minecraft 26.3 or 26.4.'}
    if($ServerJar){$ServerJar=[IO.Path]::GetFullPath($ServerJar)}
    if($Directory){$Directory=[IO.Path]::GetFullPath($Directory)}
    if($JavaExe){$JavaExe=[IO.Path]::GetFullPath($JavaExe)}
    # In-process stages receive the complete selection verified by the master.
    # They still check EULA, isolation, hashes and the actual JVM independently.
    if($Version -and $ServerJar -and $JavaExe -and $Directory -and -not $VerifyRuntime){
        return [pscustomobject]@{Directory=$Directory;Version=$Version;Jar=$ServerJar;Java=$JavaExe}
    }
    $defaultDirectory=''
    $server=$null
    if($env:APPDATA){
        $appFolder=Join-Path $env:APPDATA 'TwitchCraft'
        $defaultDirectory=Join-Path $appFolder 'MCServer'
        $configFile=Join-Path $appFolder 'config.json'
        if([IO.File]::Exists($configFile)){
            try {$server=Get-BenchConfigField ([IO.File]::ReadAllText($configFile) | ConvertFrom-Json) 'Server'}
            catch {Write-Warning 'TwitchCraft saved settings could not be read. Searching for an existing local server.'}
        }
    }
    $savedDirectory=Get-BenchLocalPath (Get-BenchConfigField $server 'ServerDirectory')
    $savedJar=Get-BenchLocalPath (Get-BenchConfigField $server 'JarPath')
    $preferredVersion=$Version
    if(-not $preferredVersion -and -not $Directory){$preferredVersion=Get-BenchConfigField $server 'MinecraftVersion'}
    $preferredVersion=$preferredVersion -replace '^(26\.\d+)\.0$','$1'
    $configuredJava=Get-BenchConfigField (Get-BenchConfigField $server 'Java') 'ExecutablePath'
    Add-Type -AssemblyName System.IO.Compression
    $folders=if($Directory){@($Directory)}
        elseif($ServerJar){@([IO.Path]::GetDirectoryName($ServerJar),$savedDirectory,$defaultDirectory)}
        else {Get-BenchServerSearchFolders $savedDirectory $savedJar $defaultDirectory}
    $eulaMissing=$null
    $jdkMissing=$null
    $javaByMajor=@{}
    foreach($folder in $folders | Where-Object {$_} | Select-Object -Unique){
        if(-not [IO.Directory]::Exists($folder)){continue}
        $jars=if($ServerJar){@($ServerJar)}
            else {
                if($savedJar -and [IO.Path]::GetDirectoryName($savedJar) -ieq $folder){$savedJar}
                Get-ChildItem -LiteralPath $folder -Filter '*.jar' -File -ErrorAction SilentlyContinue |
                    Where-Object {$_.Name -match '^(?:twitchcraft-server|minecraft[_-]server|server)(?:[-_.][\d.]+)?\.jar$'} |
                    Sort-Object Name | ForEach-Object {$_.FullName}
            }
        foreach($jar in $jars | Select-Object -Unique){
            if(-not [IO.File]::Exists($jar)){continue}
            $info=Get-BenchServerJarInfo $jar
            if(-not $info -or ($preferredVersion -and $info.Version -cne $preferredVersion)){continue}
            if(-not (Test-BenchAcceptedEula $folder)){
                if(-not $eulaMissing){$eulaMissing=Join-Path $folder 'eula.txt'}
                continue
            }
            if(-not $javaByMajor.ContainsKey($info.JavaMajor)){
                $javaByMajor[$info.JavaMajor]=if($JavaExe){Find-BenchJava $JavaExe $info.JavaMajor -Explicit}
                    else {Find-BenchJava $configuredJava $info.JavaMajor}
            }
            $java=$javaByMajor[$info.JavaMajor]
            if(-not $java){
                if(-not $jdkMissing){
                    $jdkMissing="Minecraft $($info.Version) at $jar needs the Windows x64 JDK $($info.JavaMajor)."
                    if($JavaExe){$jdkMissing+=" The selected Java executable did not pass its version and architecture check: $JavaExe"}
                    $jdkMissing+="`nThe server JAR and accepted EULA were found. Install JDK $($info.JavaMajor) using Oracle's Windows x64 Installer, then reopen UltraBench."
                }
                continue
            }
            Write-Host ("Minecraft $($info.Version) JAR: $jar") -ForegroundColor Cyan
            Write-Host ("Accepted EULA: "+(Join-Path $folder 'eula.txt')) -ForegroundColor Cyan
            Write-Host ("Java $($info.JavaMajor) x64: $java") -ForegroundColor Cyan
            return [pscustomobject]@{Directory=$folder;Version=$info.Version;Jar=$jar;Java=$java}
        }
    }
    if($jdkMissing){throw ($jdkMissing+"`nhttps://www.oracle.com/java/technologies/downloads/")}
    $reason=if($eulaMissing){"Minecraft server JAR found. An accepted Minecraft EULA is needed at $eulaMissing."}
        elseif($ServerJar){"The selected JAR could not be read as a Minecraft $Version server: $ServerJar"}
        elseif($preferredVersion){"No matching Minecraft $preferredVersion server JAR was found for the saved TwitchCraft version."}
        else {'No usable Minecraft server JAR was found in the setup locations.'}
    throw (Get-BenchServerSetupHelp $reason)
}
function Test-BenchHeapRowIdentity($Row,$audit,$summary) {
    try {
        if([string]$Row.Repeat -cnotmatch '^(?:[1-9]|[12][0-9]|30)$'){return $false}
        if(($audit.PhaseMode -ceq 'FourPhase' -or ($audit.LocalIRCPath -and -not $audit.ChatSpikeRecovery)) -and [string]$Row.Repeat -cne '1'){return $false}
        $key=if($audit.ChatSpikeRecovery){'ChatSpike_rep'+$Row.Repeat}elseif($audit.LocalIRCPath){'LOCAL_SYNTHETIC_IRC_PATH'}elseif($audit.PhaseMode -eq 'FourPhase'){'AUTOMATED_FOUR_PHASE_MINECRAFT'}else{$audit.Profile+'_'+$audit.HeapGB+'GB_'+$audit.Workload+'_rep'+$Row.Repeat}
        if($audit.SchemaVersion -eq 5){$key+='_P'+$audit.PlayerCount;if([string]$Row.PlayerCount -cne [string]$audit.PlayerCount){return $false}}
        return ($Row.Key -ceq $key -and $summary.Scenario -ceq $key -and $Row.Profile -ceq $audit.Profile -and
            [string]$Row.HeapGB -ceq [string]$audit.HeapGB -and $Row.Workload -ceq $audit.Workload -and
            [string]$Row.AppPid -ceq [string]$summary.AppProcessId -and [string]$Row.AppStartUtcTicks -ceq [string]$summary.AppProcessStartUtcTicks -and
            $Row.JavaStamp -ceq ([string]$audit.JavaPid+'_'+[string]$audit.JavaStartUtcTicks))
    } catch {return $false}
}
function Export-BenchCsvInvariant($Objects,[string]$Path) {
    $previous=[Threading.Thread]::CurrentThread.CurrentCulture
    try {
        [Threading.Thread]::CurrentThread.CurrentCulture=[Globalization.CultureInfo]::InvariantCulture
        $Objects | Export-Csv -LiteralPath $Path -NoTypeInformation -Encoding UTF8
    } finally {[Threading.Thread]::CurrentThread.CurrentCulture=$previous}
}
function Get-BenchMinecraftCases([int[]]$Counts,[int]$Repeats,[string]$Mode) {
    foreach($count in $Counts) {
        switch($Mode) {
            'FourPhase' {
                [pscustomobject]@{Key="AUTOMATED_FOUR_PHASE_MINECRAFT_P$count";Profile='Normal';HeapGB=4;Load='FourPhase';Repeat=1;PlayerCount=$count}
            }
            'LocalPath' {
                [pscustomobject]@{Key="LOCAL_SYNTHETIC_IRC_PATH_P$count";Profile='Normal';HeapGB=4;Load='Low';Repeat=1;PlayerCount=$count}
            }
            'ChatSpike' {
                foreach($repeat in 1..$Repeats) {
                    [pscustomobject]@{Key="ChatSpike_rep${repeat}_P$count";Profile='Normal';HeapGB=4;Load='ChatSpike';Repeat=$repeat;PlayerCount=$count}
                }
            }
            'HeapMatrix' {
                foreach($repeat in 1..$Repeats) {
                    foreach($profile in @('Minimum','LowResource','Normal','Maximum')) {
                        foreach($heap in @(2,4,8,16)) {
                            foreach($load in @('Low','Normal','Heavy')) {
                                [pscustomobject]@{Key="${profile}_${heap}GB_${load}_rep${repeat}_P$count";Profile=$profile;HeapGB=$heap;Load=$load;Repeat=$repeat;PlayerCount=$count}
                            }
                        }
                    }
                }
            }
            default {throw "Unknown Minecraft benchmark mode: $Mode"}
        }
    }
}

function Get-BenchAppMonitorMetrics($Samples) {
    $resident=New-Object 'System.Collections.Generic.List[double]'
    $private=New-Object 'System.Collections.Generic.List[double]'
    $ui=New-Object 'System.Collections.Generic.List[double]'
    $observed=0
    $unresponsive=0
    foreach($sample in $Samples) {
        foreach($counter in @(@{Name='AppWorkingBytes';Values=$resident},@{Name='AppPrivateBytes';Values=$private})) {
            $bytes=Get-BenchFiniteNumber $sample.($counter.Name) $counter.Name
            if($bytes -le 0 -or $bytes -ne [Math]::Floor($bytes)){throw 'Invalid raw TwitchCraft memory counter.'}
            $counter.Values.Add($bytes/1MB)
        }
        switch -CaseSensitive ([string]$sample.UiResponsive) {
            'True' {
                $observed++
                $ms=Get-BenchFiniteNumber $sample.UiPingMs 'WM_NULL response time'
                if($ms -lt 0){throw 'Negative WM_NULL response time.'}
                $ui.Add($ms)
            }
            'False' {$observed++;$unresponsive++}
            '' {}
            default {throw 'Unknown WM_NULL observation status.'}
        }
        if($sample.UiResponsive -cne 'True' -and -not [string]::IsNullOrWhiteSpace($sample.UiPingMs)){
            throw 'A timed-out or unavailable WM_NULL probe has a reported latency.'
        }
    }
    return [pscustomobject]@{
        AppResidentMiB=(Get-BenchDistribution $resident.ToArray())
        AppPrivateMiB=(Get-BenchDistribution $private.ToArray())
        UiPingMs=(Get-BenchDistribution $ui.ToArray())
        UiObserved=$observed;UiUnresponsive=$unresponsive
        UiFailureRatePct=$(if($observed){100.0*$unresponsive/$observed}else{$null})
    }
}

function Get-BenchDistribution($Values) {
    $v=[System.Collections.Generic.List[double]]::new()
    foreach($value in $Values){
        if($null -eq $value){continue}
        $number=[double]$value
        if(-not [double]::IsNaN($number) -and -not [double]::IsInfinity($number)){$v.Add($number)}
    }
    if ($v.Count -eq 0) {return [pscustomobject]@{Count=0;Mean=$null;P50=$null;P95=$null;P99=$null;Max=$null}}
    $v.Sort()
    $sum=0.0
    foreach($number in $v){$sum+=$number}
    return [pscustomobject]@{Count=$v.Count;Mean=($sum/$v.Count);P50=$v[[Math]::Max(0,[int][Math]::Ceiling($v.Count*.5)-1)];P95=$v[[Math]::Max(0,[int][Math]::Ceiling($v.Count*.95)-1)];P99=$v[[Math]::Max(0,[int][Math]::Ceiling($v.Count*.99)-1)];Max=$v[-1]}
}

function Get-BenchFiniteNumber($Value,[string]$Name) {
    if($Value -is [int] -or $Value -is [long]){return [double]$Value}
    if($Value -is [double]){
        if([double]::IsNaN($Value) -or [double]::IsInfinity($Value)){throw ('Non-finite '+$Name)}
        return $Value
    }
    if($null -eq $Value -or $Value -is [bool] -or $Value -is [array]){throw ('Missing/non-numeric '+$Name)}
    $number=0.0
    $numericText=if($Value -is [IFormattable]){$Value.ToString($null,[Globalization.CultureInfo]::InvariantCulture)}else{[string]$Value}
    if(-not [double]::TryParse($numericText,[Globalization.NumberStyles]::Float,[Globalization.CultureInfo]::InvariantCulture,[ref]$number) -or [double]::IsNaN($number) -or [double]::IsInfinity($number)){throw ('Non-finite '+$Name)}
    return $number
}
function Test-BenchDistributionEqual($Claim,$Values) {
    $actual=Get-BenchDistribution $Values
    if($Claim.Count -ne $actual.Count){return $false}
    foreach($field in @('Mean','P50','P95','P99','Max')) {
        if($null -eq $actual.$field){if($null -ne $Claim.$field){return $false};continue}
        if([Math]::Abs((Get-BenchFiniteNumber $Claim.$field $field)-$actual.$field) -gt 0.000001){return $false}
    }
    return $true
}
function Test-BenchIndexedHashes($Row) {
    try {
        foreach($part in @(@{Name='summary.json';Hash='SummarySha256';Path=(Join-Path $Row.MonitorFolder 'summary.json')},@{Name='samples.csv';Hash='SamplesSha256';Path=(Join-Path $Row.MonitorFolder 'samples.csv')},@{Name='audit.json';Hash='AuditSha256';Path=$Row.AuditPath})){
            $expected=[string]$Row.($part.Hash)
            if($expected -notmatch '^[0-9A-Fa-f]{64}$' -or (Get-FileHash -LiteralPath $part.Path -Algorithm SHA256).Hash -ine $expected){return $false}
        }
        if(-not (Test-BenchEvidenceManifest (Split-Path -Parent $Row.AuditPath) ([string]$Row.EvidenceManifestSha256))){return $false}
        $audit=Get-Content -Encoding UTF8 -LiteralPath $Row.AuditPath -Raw | ConvertFrom-Json
        $summary=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $Row.MonitorFolder 'summary.json') -Raw | ConvertFrom-Json
        $minutes=([double]$audit.RequestedSeconds)/60.0
        # Also enforce the original autoheap runner's monitor completeness rules.
        # Reporters and comparisons must not accept a row that the runner would
        # have rejected, even if its CSV index and hashed raw files agree.
        return ((Test-BenchHeapRowIdentity $Row $audit $summary) -and
            $minutes -ge 1 -and $minutes -le 30 -and
            $summary.Type -eq 'Monitor' -and $summary.Completion -eq 'Completed duration' -and
            $summary.WorkloadSource -eq 'Synthetic' -and $summary.PhaseMode -ceq $audit.PhaseMode -and
            $summary.DurationSeconds -ge ([double]$audit.RequestedSeconds-1) -and
            $summary.DurationSeconds -le ([double]$audit.RequestedSeconds+10) -and
            $summary.Metrics.JavaWorkingMB.Count -ge $minutes*50 -and
            $summary.Metrics.JavaCpuCorePct.Count -ge $minutes*45 -and
            $summary.Metrics.AppCpuCorePct.Count -ge $minutes*45)
    } catch {return $false}
}

# Report-only reuse within one runner invocation. Cached entries contain the
# small verdict/aggregate object, never raw traces. Every lookup still checks
# the indexed hashes and the complete raw evidence manifest.
function Get-BenchValidatorFingerprint([string]$ToolRoot) {
    return ((Get-FileHash -LiteralPath (Join-Path $ToolRoot 'BenchValidation.ps1') -Algorithm SHA256).Hash+'|'+
        (Get-FileHash -LiteralPath (Join-Path $ToolRoot 'BenchPlayerValidation.ps1') -Algorithm SHA256).Hash+'|'+
        $PSVersionTable.PSVersion.ToString()+'|'+[Environment]::Version.ToString()+'|'+[Diagnostics.Stopwatch]::Frequency)
}
function Get-BenchEvidenceCacheKey($Row) {
    return (([IO.Path]::GetFullPath([string]$Row.AuditPath))+'|'+([IO.Path]::GetFullPath([string]$Row.MonitorFolder))+'|'+
        [string]$Row.EvidenceManifestSha256+'|'+[string]$Row.SummarySha256+'|'+[string]$Row.SamplesSha256+'|'+[string]$Row.AuditSha256)
}
function Get-BenchReportEvidence($Row,$Cache,[string]$ValidatorFingerprint) {
    if(-not (Test-BenchIndexedHashes $Row)){return [pscustomobject]@{HashesValid=$false;Validation=$null;FromCache=$false}}
    $validation=$null;$cached=$false
    if($null -ne $Cache -and -not [string]::IsNullOrWhiteSpace($ValidatorFingerprint)){
        try {
            $key=Get-BenchEvidenceCacheKey $Row
            if($Cache.ContainsKey($key)){
                $entry=$Cache[$key]
                if($entry.ValidatorFingerprint -ceq $ValidatorFingerprint -and $entry.Validation.Valid -eq $true){
                    $validation=$entry.Validation;$cached=$true
                }
            }
        } catch { # A malformed/stale cache is only a miss, never failed evidence.
            $validation=$null;$cached=$false
        }
    }
    if($null -eq $validation){$validation=Test-BenchHeapEvidence (Split-Path -Parent $Row.AuditPath) $Row.MonitorFolder}
    return [pscustomobject]@{HashesValid=$true;Validation=$validation;FromCache=$cached}
}

function Read-BenchJsonLines([string]$Path) {
    # Stream long JVM trace files instead of materializing every raw line.
    # All nonblank JSON records are still parsed and validated by callers.
    $reader=[IO.File]::OpenText($Path)
    try {
        while ($null -ne ($line=$reader.ReadLine())) {
            if (-not [string]::IsNullOrWhiteSpace($line)) { ConvertFrom-Json -InputObject $line -ErrorAction Stop }
        }
    } finally { $reader.Dispose() }
}
function Read-BenchJsonArray([string]$Path) {
    $json=[IO.File]::ReadAllText($Path)
    if(-not $json.TrimStart().StartsWith('[')){throw ('Expected a JSON array: '+$Path)}
    $records=ConvertFrom-Json -InputObject $json -ErrorAction Stop
    # Windows PowerShell 5.1 emits the array as one pipeline object. Explicit
    # enumeration also handles PowerShell 7, singleton arrays and empty arrays.
    foreach($record in $records){$record}
}
function Confirm-BenchJvm([string]$CaseDir,[string]$Nonce,[int]$AppPid,[long]$AppStart,[string]$Jar,[int]$HeapGB) {
    $identity=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'jvm-identity.json') -Raw | ConvertFrom-Json
    if ($identity.Nonce -cne $Nonce -or $identity.SchemaVersion -ne 1) {throw 'JVM identity nonce/schema mismatch.'}
    $actual=Get-Process -Id ([int]$identity.Pid) -ErrorAction Stop
    $stamp=$actual.StartTime.ToUniversalTime().Ticks
    $createdMs=([DateTimeOffset]$actual.StartTime.ToUniversalTime()).ToUnixTimeMilliseconds()
    if ([Math]::Abs($createdMs-[long]$identity.StartEpochMs) -gt 10000) {throw 'JVM runtime start disagrees with Windows process creation.'}
    $all=@(Get-CimInstance Win32_Process -ErrorAction Stop)
    $byId=@{};foreach($item in $all) {$byId[[int]$item.ProcessId]=$item}
    $tree=New-Object 'System.Collections.Generic.List[object]'
    $id=[int]$identity.Pid; $found=$false; $childStart=[long]::MaxValue
    for($depth=0;$depth -lt 12;$depth++) {
        if (-not $byId.ContainsKey($id)) {throw 'JVM ancestor disappeared during identity verification.'}
        $item=$byId[$id];$p=Get-Process -Id $id -ErrorAction Stop
        $start=$p.StartTime.ToUniversalTime().Ticks
        if ($start -gt $childStart) {throw 'JVM ancestor PID was reused.'}
        $childStart=$start
        $imageHash=if($depth -eq 0){(Get-FileHash -LiteralPath ([string]$item.ExecutablePath) -Algorithm SHA256).Hash}else{''}
        $tree.Add([pscustomobject]@{Pid=$id;ParentPid=[int]$item.ParentProcessId;StartUtcTicks=$start;ExecutablePath=$item.ExecutablePath;ExecutableSha256=$imageHash;CommandLine=$item.CommandLine})
        if ($id -eq $AppPid) {if($start -ne $AppStart){throw 'Application PID was reused.'};$found=$true;break}
        $id=[int]$item.ParentProcessId
    }
    if (-not $found) {throw 'Actual JVM is not descended from this isolated TwitchCraft process.'}
    $cmd=[string]$byId[[int]$identity.Pid].CommandLine
    $args=@($identity.InputArguments)
    if ($args -cnotcontains '-Xms2G' -or $args -cnotcontains ('-Xmx'+$HeapGB+'G') -or
        $cmd -notmatch ('(?i)(?:^|[\s"])\-Xmx'+$HeapGB+'G(?:$|[\s"])') -or
        $cmd -notmatch '(?i)(?:^|[\s"])\-Xms2G(?:$|[\s"])' -or
        $cmd.IndexOf([IO.Path]::GetFullPath($Jar),[StringComparison]::OrdinalIgnoreCase) -lt 0 -or
        ([string]$identity.Command).IndexOf([IO.Path]::GetFullPath($Jar),[StringComparison]::OrdinalIgnoreCase) -lt 0) {
        throw 'Actual in-JVM arguments/Windows command line do not identify the requested disposable Minecraft JVM.'
    }
    $image=[string]$byId[[int]$identity.Pid].ExecutablePath
    $javaBin=Join-Path ([string]$identity.JavaHome) 'bin'
    if (-not ([string]::Equals($image,(Join-Path $javaBin 'java.exe'),[StringComparison]::OrdinalIgnoreCase) -or
        [string]::Equals($image,(Join-Path $javaBin 'javaw.exe'),[StringComparison]::OrdinalIgnoreCase))) {throw 'JVM executable does not agree with java.home.'}
    [IO.File]::WriteAllText((Join-Path $CaseDir 'java-process-tree.json'),(ConvertTo-Json -InputObject $tree.ToArray() -Depth 6))
    return [pscustomobject]@{Pid=[int]$identity.Pid;StartTicks=$stamp;CommandLine=$cmd}
}
function Test-BenchHeapEvidence([string]$CaseDir,[string]$MonitorDir) {
    $issues=New-Object 'System.Collections.Generic.List[string]'
    $warnings=New-Object 'System.Collections.Generic.List[string]'
    $execution=$false;$delivered=$false;$processed=$false;$configuration=$false;$measurements=$false
    $metrics=$null
    try {
        $a=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'audit.json') -Raw | ConvertFrom-Json
        $s=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $MonitorDir 'summary.json') -Raw | ConvertFrom-Json
        $identity=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'jvm-identity.json') -Raw | ConvertFrom-Json
        $tree=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'java-process-tree.json') -Raw | ConvertFrom-Json
        $allOps=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'operations.json') -Raw | ConvertFrom-Json
        $ops=@($allOps | Where-Object {$_.Kind -in @('Workload','LocalIRC')})
        $beats=@(Read-BenchJsonArray (Join-Path $CaseDir 'heartbeats.json') | Sort-Object AtMs)
        $allSamples=@(Read-BenchJsonLines (Join-Path $CaseDir 'jvm-samples.jsonl'))
        $samples=@($allSamples | Where-Object {$_.EpochMs -ge $a.MeasureStartEpochMs -and $_.EpochMs -le $a.MeasureEndEpochMs})
        $events=@(Read-BenchJsonLines (Join-Path $CaseDir 'jvm-events.jsonl'))
        $during=@($events | Where-Object {$_.EpochMs -ge $a.MeasureStartEpochMs -and $_.EpochMs -le $a.MeasureEndEpochMs})
        $os=@(Import-Csv -LiteralPath (Join-Path $MonitorDir 'samples.csv'))
        $registeredMix=@('!night','!troll','!help','!playerlist','!tokens','!tokenleaderboard','!tokenrank','!anvil')
        if($a.SchemaVersion -ne 5 -or $a.RealCommandHandler -ne $true -or $a.GameplayCommand -cne 'Mixed' -or
            $a.GameplayNightCost -le 0 -or $a.GameplayTrollCost -le 0 -or $a.GameplayAnvilCost -le 0 -or
            $a.AnvilInterval -ne 64 -or $a.BenchmarkViewerCount -ne 32 -or
            $a.DaytimeQuery -cnotin @('time query daytime','time query minecraft:day') -or
            @($a.CommandMix).Count -ne $registeredMix.Count){
            throw 'Only the documented real mixed-command workload is accepted; start a fresh run.'
        }
        for($mixIndex=0;$mixIndex -lt $registeredMix.Count;$mixIndex++){
            if($a.CommandMix[$mixIndex] -cne $registeredMix[$mixIndex]){
                throw 'Recorded command mix differs from the actual workload contract.'
            }
        }
        $sampleSchemas=@{}
        foreach($sample in $allSamples){
            $sampleSchema=1
            if($sample.PSObject.Properties.Name -contains 'SampleSchemaVersion'){
                $sampleSchema=Get-BenchFiniteNumber $sample.SampleSchemaVersion 'JVM sample schema'
                if($sampleSchema -ne 2){throw 'Unknown JVM sample schema.'}
                # JFR can deliver measured events during the post-window drain.
                # Check the entire trace, including startup and drain samples.
                if((Get-BenchFiniteNumber $sample.EventWriteFailures 'JVM event write failures') -ne 0){throw 'JVM diagnostic event writes failed; missing GC/JFR events cannot be treated as zero.'}
            }
            $sampleSchemas[[string]$sampleSchema]=$true
        }
        if($sampleSchemas.Count -ne 1){throw 'JVM sample schema changed or telemetry is missing.'}
        if($sampleSchemas.ContainsKey('1')){$warnings.Add('Legacy JVM telemetry has no event-write loss counter. JFR readiness is checked, but file-specific event write loss cannot be independently excluded. Use fresh captures for stronger GC/JFR evidence.')}
        if($a.Profile -cnotin @('Minimum','LowResource','Normal','Maximum') -or $a.HeapGB -notin @(2,4,8,16) -or
            $a.PhaseMode -cnotin @('Fixed','FourPhase') -or $a.LocalIRCPath -isnot [bool] -or $a.ChatSpikeRecovery -isnot [bool]){throw 'Invalid profile/heap/workload schema.'}
        $duration=Get-BenchFiniteNumber $a.RequestedSeconds 'requested duration'
        if($duration -lt 60 -or $duration -gt 1800 -or $duration -ne [Math]::Floor($duration)){throw 'Unsupported measured duration.'}
        if($a.PhaseMode -eq 'FourPhase'){
            if($duration -ne 1200 -or $a.Workload -cne 'FourPhase' -or $a.Profile -cne 'Normal' -or $a.HeapGB -ne 4 -or $a.LocalIRCPath){throw 'Invalid four-phase configuration.'}
        } elseif($a.Workload -cnotin @('Low','Normal','Heavy','ChatSpike')){throw 'Unknown fixed workload.'}
        if ($a.ChatSpikeRecovery -ne ($a.Workload -ceq 'ChatSpike')) {throw 'Chat spike workload flag does not match the experiment.'}
        if ($a.ChatSpikeRecovery -and ($a.Profile -cne 'Normal' -or $a.HeapGB -ne 4 -or $duration -ne 120 -or -not $a.LocalIRCPath)) {throw 'Invalid chat spike experiment configuration.'}
        if($a.LocalIRCPath -and -not $a.ChatSpikeRecovery -and ($a.Profile -cne 'Normal' -or $a.HeapGB -ne 4 -or $a.Workload -cne 'Low')){throw 'Local IRC test is not the specified separate scenario.'}
        if(-not $a.LocalIRCPath -and -not $a.ChatSpikeRecovery -and $a.Workload -ceq 'Low' -and $a.Profile -cnotin @('Minimum','LowResource','Normal','Maximum')){throw 'Unexpected profile.'}
        $frequency=Get-BenchFiniteNumber $a.MonotonicFrequency 'clock frequency'
        $anchor=Get-BenchFiniteNumber $a.MeasureStartTimestamp 'measurement start clock'
        if($frequency -ne [Diagnostics.Stopwatch]::Frequency -or $s.MonotonicFrequency -ne $frequency -or $anchor -le 0 -or
            $s.MeasureStartTimestamp -ne $a.MeasureStartTimestamp -or $s.MeasureStartEpochMs -ne $a.MeasureStartEpochMs){throw 'Workload/monitor measurement clocks do not agree.'}
        if([Math]::Abs(($a.MeasureEndEpochMs-$a.MeasureStartEpochMs)-1000*(Get-BenchFiniteNumber $a.ActualSeconds 'actual duration')) -gt 2){throw 'Measured wall-clock window does not match monotonic duration.'}
        $chatTrace=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'chat-windows.json') -Raw | ConvertFrom-Json
        $uiTrace=@(Read-BenchJsonArray (Join-Path $CaseDir 'dispatcher-probes.json'))
        $execution=($a.SchemaVersion -in @(4,5) -and $a.ServerReady -eq $true -and $a.Failures -eq 0 -and
            $a.ShutdownGraceful -eq $true -and $a.JavaExitCode -eq 0 -and
            [string]::IsNullOrWhiteSpace([string]$a.Error) -and $s.Completion -eq 'Completed duration' -and
            $a.ActualSeconds -ge $a.RequestedSeconds -and $a.ActualSeconds -le ($a.RequestedSeconds+.5))
        if (-not $execution) {$issues.Add('Execution/readiness/duration or cleanup failed.')}
        $expected=if($a.ChatSpikeRecovery){320}elseif($a.PhaseMode -eq 'FourPhase'){3720}else{[int]$a.RequestedSeconds * $(if($a.Workload -eq 'Low'){1}elseif($a.Workload -eq 'Normal'){2}else{8})}
        $expectedChat=if($a.ChatSpikeRecovery){3240}elseif($a.PhaseMode -eq 'FourPhase'){44400}else{[int]$a.RequestedSeconds * $(if($a.Workload -eq 'Low'){1}elseif($a.Workload -eq 'Normal'){20}else{100})}
        $unique=@{};$badDelivery=0;$badProcessing=0
        $rate=if($a.Workload -eq 'Low'){1}elseif($a.Workload -eq 'Normal'){2}else{8}
        $chatRate=if($a.Workload -eq 'Low'){1}elseif($a.Workload -eq 'Normal'){20}else{100}
        $ops=@($ops | Sort-Object ScheduledMs)
        $verificationOps=@($allOps | Where-Object {$_.Kind -ceq 'Verification'})
        $verificationById=@{}
        foreach($verify in $verificationOps){
            if([string]$verify.ID -cnotmatch '^tcb[1-9][0-9]*$' -or $verificationById.ContainsKey([string]$verify.ID)){$badProcessing++}
            $verificationById[[string]$verify.ID]=$verify
            if($verify.TimeBasis -cne 'Measured' -or $verify.Command -cne $a.DaytimeQuery -or $verify.Status -cne 'Executed' -or
                (Get-BenchFiniteNumber $verify.Result 'server verification') -lt 0 -or $verify.Result -ge 24000 -or
                (Get-BenchFiniteNumber $verify.SubmittedMs 'verification submitted') -gt (Get-BenchFiniteNumber $verify.WrittenMs 'verification written') -or
                $verify.AckMs -lt $verify.SubmittedMs -or $verify.AckMs -gt $duration*1000){$badProcessing++}
        }
        $linkedVerification=@{}
        $expectedVerifications=0
        $expectedTokenSpend=0
        $expectedPerViewer=[int[]]::new([int]$a.BenchmarkViewerCount)
        $chargeMethod=if($a.PSObject.Properties.Name -contains 'ChargeObservationMethod'){[string]$a.ChargeObservationMethod}else{''}
        $paidObserver=$chargeMethod -ceq 'PaidCommitObserver-v1'
        if($chargeMethod -and -not $paidObserver){throw 'Unknown token-charge measurement method.'}
        for($index=0;$index -lt $ops.Count;$index++) {
            $op=$ops[$index]
            if([string]$op.ID -cnotmatch '^tcb[1-9][0-9]*$' -or $unique.ContainsKey([string]$op.ID)){$badDelivery++};$unique[[string]$op.ID]=$true
            $due=if($a.ChatSpikeRecovery){
                $cycle=[int][Math]::Floor($index / 80);$position=$index % 80
                if($position -lt 30){(30000.0*$cycle)+($position*500.0)}
                elseif($position -lt 70){(30000.0*$cycle)+15000+(($position-30)*125.0)}
                else{(30000.0*$cycle)+20000+(($position-70)*1000.0)}
            }elseif($a.PhaseMode -eq 'FourPhase'){if($index -lt 840){240000+$index*500.0}else{660000+($index-840)*125.0}}else{$index*1000.0/$rate}
            $scheduled=Get-BenchFiniteNumber $op.ScheduledMs 'scheduled command time'
            $attempt=Get-BenchFiniteNumber $op.AttemptMs 'command attempt time'
            $submitted=Get-BenchFiniteNumber $op.SubmittedMs 'command submission time'
            $written=Get-BenchFiniteNumber $op.WrittenMs 'handler completion/write time'
            $handler=Get-BenchFiniteNumber $op.HandlerCompletedMs 'handler completion time'
            $latency=Get-BenchFiniteNumber $op.LatencyMs 'registered handler latency'
            $expectedKind=if($a.LocalIRCPath){'LocalIRC'}else{'Workload'}
            $expectedCommand=if($index%$a.AnvilInterval -eq ($a.AnvilInterval-1)){'!anvil'}else{$registeredMix[$index%($registeredMix.Count-1)]}
            $expectedCharge=if($expectedCommand -ceq '!night'){$a.GameplayNightCost}elseif($expectedCommand -ceq '!troll'){$a.GameplayTrollCost}elseif($expectedCommand -ceq '!anvil'){$a.GameplayAnvilCost}else{0}
            $expectedViewer='benchviewer'+(($index%$a.BenchmarkViewerCount)+1).ToString('00')
            $expectedTokenSpend+=$expectedCharge
            $expectedPerViewer[$index%$a.BenchmarkViewerCount]+=$expectedCharge
            if($paidObserver -and $op.TokenChargeEvents -ne $(if($expectedCharge -gt 0){1}else{0})){$badProcessing++}
            if($op.TimeBasis -cne 'Measured' -or $op.Kind -cne $expectedKind -or $op.Command -cne $expectedCommand -or
                $op.Viewer -cne $expectedViewer -or $op.HandlerSucceeded -isnot [bool] -or $op.HandlerSucceeded -ne $true -or
                [Math]::Abs($scheduled-$due) -gt .001 -or $attempt -lt $due-.001 -or $submitted -lt $attempt -or
                $written -ne $handler -or $written -lt $submitted -or
                $written-$due -gt 250 -or $written -ge $duration*1000 -or $written -lt 0){$badDelivery++}
            if($a.PhaseMode -eq 'FourPhase' -and (($index -lt 840 -and $written -ge 660000) -or $written -ge 1020000)){$badDelivery++}
            if ($op.Status -cne 'Executed' -or $op.Result -ne 1 -or
                [Math]::Abs($latency-($handler-$submitted)) -gt .000001 -or
                (Get-BenchFiniteNumber $op.TokensCharged 'paid tokens') -ne $expectedCharge){$badProcessing++}
            $verificationId=[string]$op.VerificationId
            if($expectedCommand -ceq '!night'){
                $expectedVerifications++
                $ack=Get-BenchFiniteNumber $op.AckMs 'night verification acknowledgment'
                if(-not $verificationById.ContainsKey($verificationId) -or $linkedVerification.ContainsKey($verificationId)){$badProcessing++}
                else {
                    $linkedVerification[$verificationId]=$true
                    $verification=$verificationById[$verificationId]
                    if($ack -ne (Get-BenchFiniteNumber $verification.AckMs 'verification ack') -or
                        (Get-BenchFiniteNumber $verification.SubmittedMs 'verification submitted') -lt $handler -or
                        $ack -lt $handler -or $ack -gt $duration*1000 -or
                        [Math]::Abs((Get-BenchFiniteNumber $op.VerificationLatencyMs 'night verification latency')-($ack-$handler)) -gt .000001 -or
                        $verification.Result -lt 13000 -or $verification.Result -ge 14000){$badProcessing++}
                }
            } elseif ($verificationId.Length -ne 0 -or $null -ne $op.AckMs -or $null -ne $op.VerificationLatencyMs){$badProcessing++}
            if($a.RealCommandHandler){
                $stages=@($attempt,(Get-BenchFiniteNumber $op.ReceivedMs 'IRC receive time'),(Get-BenchFiniteNumber $op.ParsedMs 'IRC parse time'),(Get-BenchFiniteNumber $op.QueuedMs 'IRC queue time'),(Get-BenchFiniteNumber $op.DispatchedMs 'IRC dispatch time'),$submitted,$handler)
                for($stage=1;$stage -lt $stages.Count;$stage++){if($stages[$stage] -lt $stages[$stage-1]){$badProcessing++}}
                if([Math]::Abs((Get-BenchFiniteNumber $op.EndToEndMs 'IRC-to-handler latency')-($handler-$stages[1])) -gt .000001){$badProcessing++}
            }
        }
        if(@($allOps | Where-Object {$_.Kind -cnotin @('Setup','Heartbeat','Boundary','Workload','LocalIRC','Verification','PlayerSetup','PlayerProbe')}).Count){$badDelivery++}
        if($verificationOps.Count -ne $expectedVerifications -or $linkedVerification.Count -ne $expectedVerifications -or
            $a.ExpectedGameplayTokenSpend -ne $expectedTokenSpend -or
            (Get-BenchFiniteNumber $a.InitialGameplayTokens 'initial gameplay tokens') -
            (Get-BenchFiniteNumber $a.FinalGameplayTokens 'final gameplay tokens') -ne $expectedTokenSpend){$badProcessing++}
        if($paidObserver){
            $initialViewer=@($a.InitialViewerBalances)
            $finalViewer=@($a.FinalViewerBalances)
            if($initialViewer.Count -ne $a.BenchmarkViewerCount -or $finalViewer.Count -ne $a.BenchmarkViewerCount){
                throw 'Native observer lacks complete per-viewer token evidence.'
            }
            $startTotal=0.0;$endTotal=0.0
            for($viewerIndex=0;$viewerIndex -lt $a.BenchmarkViewerCount;$viewerIndex++){
                $before=Get-BenchFiniteNumber $initialViewer[$viewerIndex] 'initial viewer tokens'
                $after=Get-BenchFiniteNumber $finalViewer[$viewerIndex] 'final viewer tokens'
                if($before -lt 0 -or $after -lt 0 -or $before-$after -ne $expectedPerViewer[$viewerIndex]){$badProcessing++}
                $startTotal+=$before;$endTotal+=$after
            }
            if($startTotal -ne $a.InitialGameplayTokens -or $endTotal -ne $a.FinalGameplayTokens){$badProcessing++}
        }
        if(@($chatTrace).Count -ne $duration){$badDelivery++}
        $chatTotal=0;$chatLate=0
        for($second=0;$second -lt @($chatTrace).Count;$second++){
            $window=$chatTrace[$second]
            $needed=if($a.ChatSpikeRecovery){$part=$second % 30;if($part -lt 15){20}elseif($part -lt 20){100}else{1}}elseif($a.PhaseMode -eq 'FourPhase'){if($second -lt 240 -or $second -ge 1020){0}elseif($second -lt 660){20}else{100}}else{$chatRate}
            if($window.Second -ne $second -or $window.Count -ne $needed){$badDelivery++}
            $chatTotal+=$window.Count;$chatLate+=$window.LateCount
            if($needed -eq 0){if($null -ne $window.FirstMs -or $null -ne $window.LastMs -or $window.LateCount -ne 0){$badDelivery++};continue}
            $first=Get-BenchFiniteNumber $window.FirstMs 'first chat time';$last=Get-BenchFiniteNumber $window.LastMs 'last chat time'
            $minimum=Get-BenchFiniteNumber $window.MinLatenessMs 'minimum chat lateness';$maximum=Get-BenchFiniteNumber $window.MaxLatenessMs 'maximum chat lateness'
            if($a.PhaseMode -eq 'FourPhase' -and (($second -lt 660 -and $last -ge 660000) -or $last -ge 1020000)){$badDelivery++}
            if($minimum -lt -.001 -or $maximum -lt $minimum -or $maximum -gt 250 -or $first -lt $second*1000-.001 -or
                $last -lt ($second*1000+($needed-1)*1000.0/$needed)-.001 -or $last -lt $first -or
                $last -gt ($second+1)*1000+250 -or $last -ge $duration*1000 -or $window.LateCount -ne 0){$badDelivery++}
        }
        if($chatTotal -ne $expectedChat -or $chatLate -ne $a.MissedChatDeadlines){$badDelivery++}
        $delivered=($ops.Count -eq $expected -and $badDelivery -eq 0 -and $a.ExpectedConsoleCommands -eq $expected -and
            $a.ExpectedSyntheticChatLines -eq $expectedChat -and $a.SyntheticChatLines -eq $expectedChat -and
            $a.ScheduledCommands -eq $expected -and $a.AttemptedCommands -eq $expected -and $a.WrittenCommands -eq $expected -and
            $a.MissedDeadlines -eq 0 -and $a.MissedChatDeadlines -eq 0)
        if(-not $delivered){$issues.Add('Workload scheduling/write/chat count, interval or deadline check failed.')}
        $tickRates=New-Object 'System.Collections.Generic.List[double]';$tickGaps=0
        foreach($beat in $beats){
            $at=Get-BenchFiniteNumber $beat.AtMs 'heartbeat acknowledgment time'
            $gameTick=Get-BenchFiniteNumber $beat.GameTick 'heartbeat game tick'
            if($beat.Status -cne 'Executed' -or $at -lt 0 -or $at -gt $duration*1000+2500 -or
                $gameTick -lt 0 -or $gameTick -ne [Math]::Floor($gameTick)){$tickGaps++}
        }
        for($i=1;$i -lt $beats.Count;$i++) {
            $dt=([double]$beats[$i].AtMs-[double]$beats[$i-1].AtMs)/1000
            $ticks=[double]$beats[$i].GameTick-[double]$beats[$i-1].GameTick
            if($dt -le 0 -or $dt -gt 2.5 -or $ticks -le 0 -or $beats[$i].Status -ne 'Executed') {$tickGaps++;continue}
            $tickRates.Add($ticks/$dt)
        }
        $processed=($delivered -and $badProcessing -eq 0 -and $a.ExecutedCommands -eq $expected -and $a.ConsoleCommands -eq $expected -and
            $a.FailedCommands -eq 0 -and $a.TimedOutCommands -eq 0 -and $a.PendingCommands -eq 0 -and
            $a.PauseLines -eq 0 -and $a.ForcedChunkVerified -eq $true -and
            $beats.Count -ge [int]($a.RequestedSeconds*.8) -and $tickGaps -eq 0 -and
            $beats[0].AtMs -le 1500 -and $beats[-1].AtMs -ge ($a.RequestedSeconds-1)*1000)
        if(-not $processed){$issues.Add('Minecraft acknowledgment/ticking/forced-chunk coverage failed or a pause was detected.')}
        $heapValid=$true
        foreach($j in $samples) {
            foreach($field in @('EpochMs','MonotonicNs','ProcessCpuNs','GcCount','GcCollectionMs','HeapUsedBytes','HeapCommittedBytes','HeapMaxBytes','JfrFlushes')){
                if((Get-BenchFiniteNumber $j.$field ('JVM '+$field)) -lt 0){throw ('Negative JVM '+$field)}
            }
            if($j.GcCount -lt 0 -or $j.GcCollectionMs -lt 0 -or $j.ProcessCpuNs -lt 0){throw 'Required JVM CPU/GC counters are undefined; missing data is not zero.'}
            if ($j.Pid -ne $a.JavaPid -or $j.HeapUsedBytes -lt 0 -or $j.HeapUsedBytes -gt $j.HeapCommittedBytes -or
                $j.HeapCommittedBytes -gt $j.HeapMaxBytes -or $j.HeapMaxBytes -lt ($a.HeapGB*1GB*.98) -or
                $j.HeapMaxBytes -gt ($a.HeapGB*1GB*1.02) -or $j.HeapCommittedBytes -lt (2GB*.98)) {$heapValid=$false}
        }
        $requestedView=if($a.Profile -eq 'Minimum'){2}elseif($a.Profile -eq 'Maximum'){32}else{12}
        $requestedSim=if($a.Profile -eq 'Minimum'){2}elseif($a.Profile -eq 'Maximum'){32}else{10}
        $effective=@{}
        foreach($line in [IO.File]::ReadAllLines((Join-Path $CaseDir 'effective-server.properties.txt'))){
            if($line -match '^(view-distance|simulation-distance)=([0-9]+)$'){
                if($effective.ContainsKey($Matches[1])){throw 'Duplicate effective server property.'}
                $effective[$Matches[1]]=[int]$Matches[2]
            }
        }
        $configProof=($a.RequestedMinHeapGB -eq 2 -and $a.RequestedViewDistance -eq $requestedView -and $a.RequestedSimulationDistance -eq $requestedSim -and
            $a.RequestedLowResourceMode -eq ($a.Profile -in @('Minimum','LowResource')) -and
            $effective.Count -eq 2 -and $effective['view-distance'] -ge 1 -and $effective['view-distance'] -le 32 -and
            $effective['simulation-distance'] -ge 1 -and $effective['simulation-distance'] -le 32 -and
            $a.EffectiveViewDistance -eq $effective['view-distance'] -and $a.EffectiveSimulationDistance -eq $effective['simulation-distance'])
        $configuration=($configProof -and $a.StartupPropertiesVerified -eq $true -and $heapValid -and $identity.Pid -eq $a.JavaPid -and
            @($identity.InputArguments) -ccontains '-Xms2G' -and @($identity.InputArguments) -ccontains ('-Xmx'+$a.HeapGB+'G') -and
            $null -ne $a.EffectiveViewDistance -and $null -ne $a.EffectiveSimulationDistance -and
            $tree.Count -ge 2 -and $tree[0].Pid -eq $a.JavaPid -and $tree[0].StartUtcTicks -eq $a.JavaStartUtcTicks -and
            $tree[-1].Pid -eq $s.AppProcessId -and $tree[-1].StartUtcTicks -eq $s.AppProcessStartUtcTicks)
        if(-not $configuration){$issues.Add('Actual JVM heap/identity/effective server settings were not independently established.')}
        if ($a.EffectiveViewDistance -ne $a.RequestedViewDistance -or $a.EffectiveSimulationDistance -ne $a.RequestedSimulationDistance) {$warnings.Add('Minecraft clamped or changed the requested chunk distances; compare both requested and effective values.')}
        if($samples.Count -lt [int]($a.RequestedSeconds*.9)){throw 'Insufficient in-JVM telemetry coverage.'}
        if(@($samples | Where-Object {$_.Pid -ne $a.JavaPid}).Count -gt 0){throw 'JVM telemetry identity mismatch.'}
        $jFirst=$samples[0];$jLast=$samples[-1]
        $span=([double]$jLast.MonotonicNs-$jFirst.MonotonicNs)/1e9
        if($span -lt ($a.RequestedSeconds*.9)){throw 'JVM CPU/heap time coverage below 90 percent.'}
        for($i=1;$i -lt $samples.Count;$i++){
            $monoMs=([double]$samples[$i].MonotonicNs-$samples[$i-1].MonotonicNs)/1e6
            $wallMs=[double]$samples[$i].EpochMs-$samples[$i-1].EpochMs
            if($monoMs -le 0 -or $monoMs -gt 2500){throw 'In-JVM monotonic telemetry gap exceeded 2.5 seconds or regressed.'}
            if($samples[$i].ProcessCpuNs -lt $samples[$i-1].ProcessCpuNs -or $samples[$i].GcCount -lt $samples[$i-1].GcCount -or $samples[$i].GcCollectionMs -lt $samples[$i-1].GcCollectionMs){throw 'Cumulative JVM CPU/GC counters regressed.'}
            if([Math]::Abs($wallMs-$monoMs) -gt 500){throw 'Wall clock changed during measurement; event/window alignment is unreliable.'}
            $wallSpanMs=[double]$samples[$i].EpochMs-$jFirst.EpochMs
            $monoSpanMs=([double]$samples[$i].MonotonicNs-$jFirst.MonotonicNs)/1e6
            if([Math]::Abs($wallSpanMs-$monoSpanMs) -gt 500){throw 'Cumulative wall/monotonic clock drift exceeded 500 ms; event/window alignment is unreliable.'}
        }
        $jCpu=([double]$jLast.ProcessCpuNs-$jFirst.ProcessCpuNs)/1e9/$span*100
        $osValid=@($os | Where-Object { -not [string]::IsNullOrWhiteSpace($_.JavaCpuTimeTicks) -and $_.JavaCount -eq '1' -and $_.JavaMetricsComplete -eq 'True'})
        if($osValid.Count -lt [int]($a.RequestedSeconds*.9)){throw 'Windows Java counter coverage below 90 percent.'}
        if($os.Count -ne $s.SampleCount){throw 'Monitor sample count differs from its CSV.'}
        # Independently derive the app average from every raw counter, just as
        # Java CPU is checked below. A claimed summary is not counter evidence.
        $counterRateVersion=1
        if($s.PSObject.Properties.Name -contains 'ProcessCounterRateVersion'){
            $counterRateVersion=Get-BenchFiniteNumber $s.ProcessCounterRateVersion 'process counter rate version'
            if($counterRateVersion -notin @(1,2)){throw 'Unknown process counter rate version.'}
        }
        if($counterRateVersion -eq 1){$warnings.Add('Legacy process CPU and I/O sample rates were rounded to whole numbers. The app CPU time-weighted average is independently recomputed from unrounded cumulative counters; use a fresh run for precise sample/phase rates.')}
        $previousAppTime=$null;$previousAppCpu=$null;$appRateCount=0
        foreach($sample in $os){
            $time=Get-BenchFiniteNumber $sample.AppCpuReadMonotonicTicks 'app CPU timestamp'
            $cpu=Get-BenchFiniteNumber $sample.AppCpuTimeTicks 'app CPU clock'
            $elapsed=($time-$anchor)/$frequency
            if($sample.AppPid -ne $s.AppProcessId -or $cpu -lt 0 -or $time -le 0 -or
                $elapsed -lt -.05 -or $elapsed -gt $duration+.5 -or
                [Math]::Abs((Get-BenchFiniteNumber $sample.ElapsedS 'monitor elapsed time')-$elapsed) -gt .5){throw 'App CPU sample identity/window is inconsistent.'}
            if($null -ne $previousAppTime){
                $dt=($time-$previousAppTime)/$frequency
                if($dt -le .01 -or $dt -gt 2.5 -or $cpu -lt $previousAppCpu){throw 'App CPU counters regressed, duplicated or contain a coverage gap.'}
                $rate=Get-BenchFiniteNumber $sample.AppCpuCorePct 'app CPU rate'
                $expectedRate=($cpu-$previousAppCpu)/1e7/$dt*100
                if($counterRateVersion -eq 1){$expectedRate=[Math]::Round($expectedRate)}
                if([Math]::Abs($rate-$expectedRate) -gt .000001){throw 'App CPU sample rate differs from its cumulative counters.'}
                $appRateCount++
            } elseif(-not [string]::IsNullOrWhiteSpace([string]$sample.AppCpuCorePct)){throw 'First app CPU sample has no preceding counter for its claimed rate.'}
            $previousAppTime=$time;$previousAppCpu=$cpu
        }
        $appSpan=([double]$os[-1].AppCpuReadMonotonicTicks-[double]$os[0].AppCpuReadMonotonicTicks)/$frequency
        if($appSpan -lt $duration*.9){throw 'App CPU time span covers less than 90 percent of the requested interval.'}
        $appCpu=([double]$os[-1].AppCpuTimeTicks-[double]$os[0].AppCpuTimeTicks)/1e7/$appSpan*100
        $monitorDuration=Get-BenchFiniteNumber $s.DurationSeconds 'monitor duration'
        if($monitorDuration -le 0){throw 'Monitor duration must be positive.'}
        $appCoverage=[Math]::Min(100.0,100.0*$appSpan/$monitorDuration)
        if($s.Metrics.AppCpuWeightedCounterPairs -ne $os.Count -or $s.Metrics.AppCpuCorePct.Count -ne $appRateCount -or
            [Math]::Abs((Get-BenchFiniteNumber $s.Metrics.AppCpuCorePctTimeWeighted 'app CPU average')-$appCpu) -gt .000001 -or
            [Math]::Abs((Get-BenchFiniteNumber $s.Metrics.AppCpuWeightedCoverageSeconds 'app CPU coverage seconds')-$appSpan) -gt .000001 -or
            [Math]::Abs((Get-BenchFiniteNumber $s.Metrics.AppCpuWeightedCoveragePct 'app CPU coverage percent')-$appCoverage) -gt .05){throw 'Claimed app CPU average/coverage differs from raw observations.'}
        $previousTime=$null;$previousCpu=$null
        foreach($sample in $osValid){
            $time=Get-BenchFiniteNumber $sample.JavaCpuReadMonotonicTicks 'Windows CPU timestamp'
            $cpu=Get-BenchFiniteNumber $sample.JavaCpuTimeTicks 'Windows CPU clock'
            $elapsed=($time-$anchor)/$frequency
            if($sample.JavaPid -ne $a.JavaPid -or $sample.JavaStartUtcTicks -ne $a.JavaStartUtcTicks -or
                $sample.AppPid -ne $s.AppProcessId -or $elapsed -lt -.05 -or $elapsed -gt $duration+.5 -or $cpu -lt 0){throw 'Windows sample identity/window is inconsistent.'}
            if([Math]::Abs((Get-BenchFiniteNumber $sample.ElapsedS 'monitor elapsed time')-$elapsed) -gt .5){throw 'Monitor elapsed time disagrees with CPU timestamp.'}
            if($null -ne $previousTime -and ($time -le $previousTime -or ($time-$previousTime)/$frequency -gt 2.5 -or $cpu -lt $previousCpu)){throw 'Windows CPU samples regressed, duplicated or contain a coverage gap.'}
            foreach($memory in @('JavaPrivateMB','JavaWorkingMB')){if((Get-BenchFiniteNumber $sample.$memory $memory) -lt 0){throw 'Negative process memory.'}}
            $previousTime=$time;$previousCpu=$cpu
        }
        $osSpan=([double]$osValid[-1].JavaCpuReadMonotonicTicks-[double]$osValid[0].JavaCpuReadMonotonicTicks)/[Diagnostics.Stopwatch]::Frequency
        if($osSpan -lt $duration*.9){throw 'Windows CPU time span covers less than 90 percent of the requested interval.'}
        $osCpu=([double]$osValid[-1].JavaCpuTimeTicks-[double]$osValid[0].JavaCpuTimeTicks)/1e7/$osSpan*100
        $private=Get-BenchDistribution ($osValid | ForEach-Object {[double]$_.JavaPrivateMB})
        $resident=Get-BenchDistribution ($osValid | ForEach-Object {[double]$_.JavaWorkingMB})
        $committed=Get-BenchDistribution ($samples | ForEach-Object {$_.HeapCommittedBytes/1MB})
        if(-not $heapValid -or $resident.Mean -lt 64 -or $private.Mean -lt [Math]::Max(128.0,$committed.Mean*.5)) {throw 'Implausible Windows Java memory counters relative to the independently measured heap.'}
        if($jCpu -lt 0 -or $osCpu -lt 0 -or [Math]::Abs($jCpu-$osCpu) -gt [Math]::Max(3.0,.15*$jCpu)) {throw 'Windows CPU counters disagree with the JVM OS MXBean CPU clock.'}
        $tickTimes=@($samples | ForEach-Object {$_.ObservedTickMs})
        foreach($tick in $tickTimes){if((Get-BenchFiniteNumber $tick 'tick duration') -le 0){throw 'Invalid native tick duration.'}}
        foreach($sample in $samples){
            if($sample.JfrReady -isnot [bool] -or $sample.JfrClosed -isnot [bool] -or $sample.JfrReady -ne $true -or $sample.JfrClosed -ne $false){throw 'JFR recording was not live throughout measurement.'}
        }
        if($samples[-1].JfrFlushes -le $samples[0].JfrFlushes){throw 'JFR consumer never flushed during measurement.'}
        if(@($events | Where-Object {$_.Kind -eq 'RecordingReady' -and $_.GcPauseEvent -eq $true -and $_.AllocationEvent -eq $true -and $_.Pid -eq $a.JavaPid -and $_.EpochMs -le $a.MeasureStartEpochMs}).Count -ne 1){throw 'Actual JFR metadata readiness is missing.'}
        foreach($event in $events){if($event.Pid -ne $a.JavaPid){throw 'JFR/GC event belongs to another JVM.'}}
        if($tickTimes.Count -lt [int]($a.RequestedSeconds*10)){throw 'Native Minecraft JMX tick-duration coverage is missing/insufficient for this server version.'}
        $capability=@($events | Where-Object {$_.Kind -eq 'Capability' -and $_.Jfr -eq $true}).Count -gt 0
        if(-not $capability -or @($events | Where-Object {$_.Kind -eq 'JfrError'}).Count -gt 0){throw 'JVM GC pause recording was unavailable or failed.'}
        if(@($during | Where-Object {$_.Kind -eq 'SamplerError'}).Count -gt 0){throw 'JVM diagnostics reported errors during measurement.'}
        $pauses=@($events | Where-Object {$_.Kind -eq 'GCPause' -and $_.StartEpochMs -ge $a.MeasureStartEpochMs -and $_.StartEpochMs -le $a.MeasureEndEpochMs})
        $allocated=@($events | Where-Object {$_.Kind -eq 'AllocationSample' -and $_.StartEpochMs -ge $a.MeasureStartEpochMs -and $_.StartEpochMs -le $a.MeasureEndEpochMs})
        foreach($pause in $pauses){if((Get-BenchFiniteNumber $pause.DurationMs 'JFR pause duration') -lt 0){throw 'Negative JFR pause duration.'}}
        $allocationBytes=0.0;foreach($sample in $allocated){$weight=Get-BenchFiniteNumber $sample.EstimatedBytes 'JFR allocation weight';if($weight -lt 0){throw 'Negative allocation weight.'};$allocationBytes+=$weight}
        if($a.RealCommandHandler){
            if(-not (Test-BenchDistributionEqual $a.EndToEndMs @($ops | ForEach-Object {$_.HandlerCompletedMs-$_.ReceivedMs}))){throw 'IRC handler end-to-end distribution differs from raw timestamps.'}
            foreach($stage in @(
                @{Name='ReceiveToParse';From='ReceivedMs';To='ParsedMs'},@{Name='ParseToQueue';From='ParsedMs';To='QueuedMs'},
                @{Name='QueueToDispatch';From='QueuedMs';To='DispatchedMs'},@{Name='DispatchToSubmit';From='DispatchedMs';To='SubmittedMs'},
                @{Name='SubmitToHandler';From='SubmittedMs';To='HandlerCompletedMs'})){
                $observations=@($ops | ForEach-Object {$_.($stage.To)-$_.($stage.From)})
                if(-not (Test-BenchDistributionEqual $a.LocalIRCStagesMs.($stage.Name) $observations)){throw ('IRC stage distribution differs from raw timestamps: '+$stage.Name)}
            }
            $nightProbeTimes=@($ops | Where-Object {$_.Command -ceq '!night'} | ForEach-Object {$_.AckMs-$_.HandlerCompletedMs})
            if(-not (Test-BenchDistributionEqual $a.LocalIRCStagesMs.HandlerToNightProbe $nightProbeTimes)){throw 'Night verification distribution differs from raw timestamps.'}
        }
        $uiValues=New-Object 'System.Collections.Generic.List[double]';$rawTimeouts=0;$previousQueued=-1.0;$previousTimedOut=$false
        foreach($probe in @($uiTrace)){
            $queued=Get-BenchFiniteNumber $probe.QueuedMs 'dispatcher enqueue time'
            if($queued -lt 0 -or $queued -ge $duration*1000 -or $queued -le $previousQueued){throw 'Dispatcher trace timestamps are invalid.'}
            if($previousQueued -ge 0 -and $queued-$previousQueued -gt 3500){throw 'Dispatcher probe coverage gap exceeded 3.5 seconds.'}
            if($previousTimedOut -and $queued-$previousQueued -lt 1999){throw 'Dispatcher probe began before the prior deadline could expire.'}
            $previousQueued=$queued
            $previousTimedOut=$probe.Status -ceq 'TimedOut'
            if($previousTimedOut){$rawTimeouts++;if($null -ne $probe.LatencyMs){throw 'Censored UI timeout has a fabricated latency.'}}
            elseif($probe.Status -ceq 'Completed'){$delay=Get-BenchFiniteNumber $probe.LatencyMs 'dispatcher delay';if($delay -lt 0 -or $delay -gt $a.DispatcherDeadlineMs+50){throw 'Invalid dispatcher delay.'};$uiValues.Add($delay)}
            else{throw 'Unknown dispatcher probe status.'}
        }
        if($uiTrace.Count -lt 2 -or [double]$uiTrace[0].QueuedMs -gt 1500 -or
            [double]$uiTrace[-1].QueuedMs -lt $duration*1000-3500 -or
            ([double]$uiTrace[-1].QueuedMs-[double]$uiTrace[0].QueuedMs) -lt $duration*900){throw 'Dispatcher probes do not cover the measured interval.'}
        if($a.DispatcherDeadlineMs -ne 2000 -or @($uiTrace).Count -ne $a.DispatcherProbeAttempts -or $rawTimeouts -ne $a.DispatcherProbeTimeouts -or
            -not (Test-BenchDistributionEqual $a.DispatcherLatencyMs $uiValues.ToArray()) -or
            -not (Test-BenchDistributionEqual $a.CommandLatencyMs @($ops | ForEach-Object {$_.HandlerCompletedMs-$_.SubmittedMs}))){throw 'Claimed latency distributions/counts differ from raw observations.'}
        $appMetrics=Get-BenchAppMonitorMetrics $os
        if($s.ObservedPings -ne $appMetrics.UiObserved){throw 'WM_NULL summary count differs from observed samples.'}
        # A timed-out probe takes two seconds before the usual one-second delay.
        # Count that verified coverage, but do not infer latency for a timeout.
        $dispatcherCoverage=$uiTrace.Count+2*$rawTimeouts
        $measurements=($s.JavaTargetPid -eq $a.JavaPid -and $s.JavaTargetStartUtcTicks -eq $a.JavaStartUtcTicks -and
            $s.Metrics.AppCpuCorePct.Count -ge [int]($a.RequestedSeconds*.9) -and $s.Metrics.AppCpuWeightedCoveragePct -ge 90 -and
            $s.ObservedPings -ge [int]($a.RequestedSeconds*.9) -and $dispatcherCoverage -ge [int]($a.RequestedSeconds*.8))
        if(-not $measurements){$issues.Add('Required process/UI measurements did not cover the workload.')}
        $metrics=[pscustomobject]@{
            AppResidentMiB=$appMetrics.AppResidentMiB;AppPrivateMiB=$appMetrics.AppPrivateMiB
            UiPingMs=$appMetrics.UiPingMs;UiFailureRatePct=$appMetrics.UiFailureRatePct
            DispatcherTimeouts=$rawTimeouts;DispatcherAttempts=$uiTrace.Count
            DispatcherTimeoutRatePct=(100.0*$rawTimeouts/$uiTrace.Count)
            DispatcherLatencyMs=$(if($rawTimeouts -eq 0){Get-BenchDistribution $uiValues.ToArray()}else{$null})
            JavaCpuCorePctWindows=$osCpu;JavaCpuCorePctJvm=$jCpu;JavaPrivateMiB=$private;JavaResidentMiB=$resident
            HeapUsedMiB=(Get-BenchDistribution ($samples | ForEach-Object {$_.HeapUsedBytes/1MB}));HeapCommittedMiB=$committed
            HeapMaxMiB=($jLast.HeapMaxBytes/1MB);HeapUsedPctMax=(Get-BenchDistribution ($samples | ForEach-Object {100.0*$_.HeapUsedBytes/$_.HeapMaxBytes}))
            JvmSamples=$samples.Count;JvmCoverageSeconds=$span
            JavaGCCollections=($jLast.GcCount-$jFirst.GcCount);JavaGCCollectionsPerMinute=($jLast.GcCount-$jFirst.GcCount)*60/$span
            JavaGCCollectionTimeMs=($jLast.GcCollectionMs-$jFirst.GcCollectionMs)
            JavaGCPauseMs=(Get-BenchDistribution ($pauses | ForEach-Object {$_.DurationMs}));JavaLongPausesOver200Ms=@($pauses | Where-Object {$_.DurationMs -gt 200}).Count
            AllocationEstimatedMiBPerSecond=$(if($allocated.Count -gt 0){$allocationBytes/1MB/$a.ActualSeconds}else{$null})
            TPS=(Get-BenchDistribution $tickRates.ToArray());ObservedTickMs=(Get-BenchDistribution $tickTimes)
            ObservedTickOverruns50Ms=@($tickTimes | Where-Object {$_ -gt 50}).Count;LowTpsIntervals=@($tickRates | Where-Object {$_ -lt 18}).Count
            TickMethod='Minecraft JMX long[] nanoseconds; changed ring slots, not an exhaustive trace. TPS from acknowledged game-time deltas.'
        }
        $warnings.Add('Allocation is a low-rate JFR sample estimate, not exact allocated bytes. GC collection time and JFR stop-the-world pauses are separate.')
        if($a.SchemaVersion -eq 5) {
            $playerMetrics=Test-BenchPlayerEvidence $CaseDir $a $allOps
            $metrics | Add-Member -NotePropertyName Players -NotePropertyValue $playerMetrics
            $warnings.Add('Connected creative-flight player simulation was measured. No human client rendering, combat, mining or Twitch network traffic was measured. Node.js adds separate host CPU/memory load.')
        } else {$warnings.Add('Historical console-only case: no connected player or gameplay was measured.')}
    } catch {$issues.Add($_.Exception.Message);$measurements=$false}
    return [pscustomobject]@{SchemaVersion=1;Valid=($execution -and $delivered -and $processed -and $configuration -and $measurements -and $issues.Count -eq 0);
        ExecutionSucceeded=$execution;WorkloadDelivered=$delivered;MinecraftProcessed=$processed;ConfigurationApplied=$configuration;RequiredMeasurementsValid=$measurements;
        Issues=$issues.ToArray();Warnings=$warnings.ToArray();Metrics=$metrics}
}
function Write-BenchEvidenceManifest([string]$CaseDir) {
    $names=@('audit.json','operations.json','heartbeats.json','jvm-identity.json','jvm-samples.jsonl','jvm-events.jsonl','java-process-tree.json','validation.json','effective-server.properties.txt','chat-windows.json','dispatcher-probes.json')
    $a=Get-Content -LiteralPath (Join-Path $CaseDir 'audit.json') -Raw | ConvertFrom-Json
    if($a.SchemaVersion -eq 5){$names+=@('player-plan.json','player-process.json','player-events.jsonl','player-samples.json','player-summary.json','player-stderr.txt')}
    $lines=@();foreach($name in $names){$path=Join-Path $CaseDir $name;if(Test-Path -LiteralPath $path -PathType Leaf){$lines+=((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash+'  '+$name)}}
    [IO.File]::WriteAllLines((Join-Path $CaseDir 'evidence-sha256.txt'),[string[]]$lines)
}
function Test-BenchEvidenceManifest([string]$CaseDir,[string]$ExpectedHash) {
    $manifest=Join-Path $CaseDir 'evidence-sha256.txt'
    if($ExpectedHash -notmatch '^[A-Fa-f0-9]{64}$' -or (Get-FileHash -LiteralPath $manifest -Algorithm SHA256).Hash -ine $ExpectedHash){return $false}
    $seen=@{}
    foreach($line in [IO.File]::ReadAllLines($manifest)) {
        if($line -cnotmatch '^([A-Fa-f0-9]{64})  ([a-z0-9.-]+)$'){return $false}
        $hash=$Matches[1];$name=$Matches[2]
        if($seen.ContainsKey($name)){return $false};$seen[$name]=$true
        if((Get-FileHash -LiteralPath (Join-Path $CaseDir $name) -Algorithm SHA256).Hash -ine $hash){return $false}
    }
    foreach($required in @('audit.json','operations.json','heartbeats.json','jvm-identity.json','jvm-samples.jsonl','jvm-events.jsonl','java-process-tree.json','validation.json','effective-server.properties.txt','chat-windows.json','dispatcher-probes.json')){if(-not $seen.ContainsKey($required)){return $false}}
    $a=Get-Content -LiteralPath (Join-Path $CaseDir 'audit.json') -Raw | ConvertFrom-Json
    if($a.SchemaVersion -eq 5){foreach($name in @('player-plan.json','player-process.json','player-events.jsonl','player-samples.json','player-summary.json','player-stderr.txt')){if(-not $seen.ContainsKey($name)){return $false}}}
    return $true
}
function Assert-BenchBuildFingerprint([string]$SyntheticFolder,[string]$ToolRoot) {
    $published=Join-Path $SyntheticFolder 'app'
    $saved=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $SyntheticFolder 'instrumented-build-fingerprint.json') -Raw | ConvertFrom-Json
    $entries=New-Object 'System.Collections.Generic.List[string]'
    $prefix=[IO.Path]::GetFullPath($published).TrimEnd([char[]]@('\','/'))
    foreach($file in @(Get-ChildItem -LiteralPath $published -Recurse -File -ErrorAction Stop | Sort-Object FullName)) {
        $relative=$file.FullName.Substring($prefix.Length).TrimStart([char[]]@('\','/')).Replace('\','/').ToLowerInvariant()
        $entries.Add($relative+'|'+(Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash)
    }
    foreach($name in @('Run-SyntheticBench.ps1','TwitchCraftBench.ps1','BenchInjection.cs.txt','BenchDiagnostics.cs.txt','BenchAutoHeap.cs.txt','BenchUi.cs.txt','BenchEvidence.cs.txt','BenchLocalPath.cs.txt','BenchPlayers.cs.txt','BenchPlayers.cjs','package.json','package-lock.json','BenchPlayerValidation.ps1','Setup-Players.ps1','BenchJvmAgent.jar','BenchValidation.ps1','PLAYER-RUNTIME.sha256','PLAYER-RUNTIME-SOURCES.json')) {
        $entries.Add('harness/'+$name.ToLowerInvariant()+'|'+(Get-FileHash -LiteralPath (Join-Path $ToolRoot $name) -Algorithm SHA256).Hash)
    }
    if($saved.SchemaVersion -ne 1 -or ($saved.Files -join "`n") -cne ($entries.ToArray() -join "`n")) {
        throw 'Instrumented build/harness fingerprint mismatch. Rebuild a fresh isolated copy; do not mix changed instrumentation with saved results.'
    }
}
function Assert-BenchRuntimeFingerprint([string]$CaseDir,[string]$OutputFolder) {
    $identity=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'jvm-identity.json') -Raw | ConvertFrom-Json
    $tree=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'java-process-tree.json') -Raw | ConvertFrom-Json
    if([string]$tree[0].ExecutableSha256 -notmatch '^[A-Fa-f0-9]{64}$'){throw 'Actual JVM executable fingerprint is missing.'}
    $current=[ordered]@{JavaVersion=[string]$identity.JavaVersion;JavaHome=[string]$identity.JavaHome;ExecutableSha256=[string]$tree[0].ExecutableSha256}
    $path=Join-Path $OutputFolder 'java-runtime-fingerprint.json'
    if(Test-Path -LiteralPath $path){
        $old=Get-Content -Encoding UTF8 -LiteralPath $path -Raw | ConvertFrom-Json
        if($old.JavaVersion -cne $current.JavaVersion -or $old.JavaHome -ine $current.JavaHome -or $old.ExecutableSha256 -ine $current.ExecutableSha256){throw 'Actual JVM changed between cases/resume; start a fresh run rather than mix runtimes.'}
    } else {
        [IO.File]::WriteAllText($path+'.tmp',($current | ConvertTo-Json))
        [IO.File]::Move($path+'.tmp',$path)
    }
}
function Assert-BenchAgentPackage([string]$ToolRoot) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $jar=[IO.Compression.ZipFile]::OpenRead((Join-Path $ToolRoot 'BenchJvmAgent.jar'))
    try {
        $entry=$jar.GetEntry('bench-agent-source.sha256')
        if($null -eq $entry){throw 'Agent source fingerprint is missing; rebuild the JVM agent.'}
        $reader=[IO.StreamReader]::new($entry.Open())
        try{$expected=$reader.ReadToEnd().Trim()}finally{$reader.Dispose()}
        if($expected -ine (Get-FileHash -LiteralPath (Join-Path $ToolRoot 'BenchJvmAgent.java') -Algorithm SHA256).Hash){throw 'Agent JAR and Java source do not match; rebuild before running.'}
    } finally {$jar.Dispose()}
}

function Test-SavedSyntheticCase($Row, [string]$MatrixFolder) {
    # A saved ValidRun flag is NOT evidence that the underlying measurements
    # still exist and match this case. Treat damaged or missing evidence as
    # incomplete and retry this exact case with a fresh isolated process.
    try {
        if ($null -eq $Row -or $Row.ValidRun -ne 'True') { return $false }
        $duration=[int]$Row.RequestedSeconds
        if ($duration -le 0 -or $duration % 60 -ne 0) { return $false }
        $scenario='synth_'+$Row.Profile+'_'+$Row.Window+'_'+$Row.Workload+'_m'+($duration/60)+'_r'+$Row.Repeat
        $detail=[string]$Row.DetailFolder
        if ([string]::IsNullOrWhiteSpace($detail) -or -not (Test-Path -LiteralPath $detail -PathType Container)) { return $false }
        $summaryFile=Join-Path $detail 'summary.json'
        $samplesFile=Join-Path $detail 'samples.csv'
        $auditFile=Join-Path $MatrixFolder ($scenario+'.json')
        # A completed-case flag alone cannot prove that the original process
        # exited cleanly, or that detailed evidence has not changed since capture.
        # These hashes were written AFTER measurement, not during sampling.
        if ([string]$Row.ProcessExitCode -cne '0') { return $false }
        foreach ($field in @('SummarySha256','SamplesSha256','AuditSha256')) {
            $value=[string]$Row.$field
            if ($value -notmatch '^[A-Fa-f0-9]{64}$') { return $false }
        }
        if (-not (Test-Path -LiteralPath $summaryFile -PathType Leaf) -or
            -not (Test-Path -LiteralPath $samplesFile -PathType Leaf) -or
            -not (Test-Path -LiteralPath $auditFile -PathType Leaf)) { return $false }
        if ((Get-FileHash -LiteralPath $summaryFile -Algorithm SHA256).Hash -ine $Row.SummarySha256 -or
            (Get-FileHash -LiteralPath $samplesFile -Algorithm SHA256).Hash -ine $Row.SamplesSha256 -or
            (Get-FileHash -LiteralPath $auditFile -Algorithm SHA256).Hash -ine $Row.AuditSha256) { return $false }
        $s=Get-Content -LiteralPath $summaryFile -Raw | ConvertFrom-Json
        $a=Get-Content -LiteralPath $auditFile -Raw | ConvertFrom-Json
        if ($s.Type -ne 'Monitor' -or $s.Completion -ne 'Completed duration' -or
            $s.Scenario -cne $scenario -or $s.PhaseMode -ne 'Fixed' -or
            $s.WorkloadSource -ne 'Synthetic' -or
            $s.AppProcessId -le 0 -or $s.AppProcessStartUtcTicks -le 0 -or
            [int]$s.AppProcessId -ne [int]$Row.MonitoredProcessId -or
            [string]$s.AppProcessStartUtcTicks -cne [string]$Row.MonitoredProcessStartUtcTicks -or
            $s.SampleCount -lt $duration*0.83 -or
            $s.DurationSeconds -lt ($duration-2) -or
            $s.DurationSeconds -gt ($duration+10) -or
            [Math]::Abs([double]$a.ActualSeconds-$duration) -gt 1.5 -or
            $s.Metrics.AppCpuCorePct.Count -lt $duration*0.66 -or
            $s.Metrics.AppWorkingMB.Count -lt $duration*0.83 -or
            $s.ObservedPings -lt $duration*0.66 -or
            $null -eq $s.Metrics.AppCpuCorePctTimeWeighted -or
            $null -eq $s.Metrics.AppCpuWeightedCoveragePct -or
            [double]$s.Metrics.AppCpuWeightedCoveragePct -lt 90 -or
            $a.Profile -cne $Row.Profile -or $a.Workload -cne $Row.Workload -or
            $a.Window -cne $Row.Window -or [int]$a.RequestedSeconds -ne $duration -or
            $a.StatisticsPersistenceVerified -ne $true -or
            $a.UiFlushVerified -ne $true -or $a.StatisticsExceptions -ne 0 -or
            $a.MissedMinecraftLogs -ne 0 -or $a.MissedTwitchLogs -ne 0 -or
            $a.MissedStatisticsCalls -ne 0 -or
            ($Row.Workload -in @('Stress','Cycle','Burst','Roster') -and
                ($a.MinecraftLogs -lt (400*$duration*0.985) -or
                 $a.TwitchLogs -lt (200*$duration*0.985) -or
                 $a.StatisticsCalls -lt (5*$duration*0.985) -or
                 $a.ViewerRosterUpdates -lt ($duration-2) -or
                 $a.MaximumProducerLagSeconds -gt 0.75)) -or
            ($Row.Workload -in @('Protocol','Tokens','LargeTokens','Dispatcher','Queue','Rendering') -and
                ($a.DiagnosticOperations -le 0 -or $a.DiagnosticFailures -ne 0 -or
                 $a.DiagnosticTimedBatchCount -le 0 -or $a.DiagnosticSampledBatchCount -le 0 -or
                 $a.DiagnosticSampledBatchCount -gt 8192 -or
                 $a.DiagnosticSampledBatchCount -gt $a.DiagnosticTimedBatchCount)) -or
            ($Row.Workload -eq 'LargeTokens' -and $a.DiagnosticSeededViewerAccounts -ne 5000) -or
            ($Row.Workload -eq 'Rendering' -and $a.DiagnosticWpfRenderingCallbacks -lt 30) -or
            ($Row.Workload -eq 'Queue' -and
                ($a.QueueAccepted -le 0 -or $a.QueueRejected -le 0 -or
                 $a.QueueAccepted -ne $a.QueueCompleted -or
                 $null -eq $a.QueueDrainMilliseconds)) -or
            ($Row.Workload -eq 'Cycle' -and
                $a.CompletedWindowTransitions -lt ([Math]::Floor($duration/10.0)-1)) -or
            -not [string]::IsNullOrWhiteSpace([string]$a.Error)) { return $false }
        # Check that CSV still has the underlying measurement rows rather
        # than only a summary claiming that samples were captured.
        $sampleLines=0
        $reader=[IO.File]::OpenText($samplesFile)
        try {while ($null -ne $reader.ReadLine()) {$sampleLines++}}
        finally {$reader.Dispose()}
        # Monitor CSV contains one header and exactly SampleCount data rows;
        # extra unindexed samples are not evidence of the claimed run either.
        if ($sampleLines -ne ([int]$s.SampleCount+1) -or $sampleLines -lt $duration*0.83) { return $false }
        return $true
    } catch { return $false }
}

# Shared acceptance criteria for guided real-world cases and offline comparisons.
    function Test-BenchGuidedEvidence($Record, [int]$ExpectedMinutes) {
        try {
            if ($null -eq $Record -or $Record.ValidRun -ne 'True' -or
                [string]::IsNullOrWhiteSpace([string]$Record.ResultFolder)) { return $false }
            $declaredKey=[string]$Record.Profile+'_'+[string]$Record.DeclaredServerHeapGB+'GB_'+[string]$Record.DeclaredWorkload+'_rep'+[string]$Record.Repeat
            if ([string]$Record.Key -cne $declaredKey) { return $false }
            $resultDir=[string]$Record.ResultFolder
            $summaryPath=Join-Path $resultDir 'summary.json'
            $samplesPath=Join-Path $resultDir 'samples.csv'
            if (-not (Test-Path -LiteralPath $summaryPath -PathType Leaf) -or
                -not (Test-Path -LiteralPath $samplesPath -PathType Leaf)) { return $false }
            # Check cryptographic evidence, not only CSV line counts.
            if ([string]$Record.SummarySha256 -notmatch '^[A-Fa-f0-9]{64}$' -or
                [string]$Record.SamplesSha256 -notmatch '^[A-Fa-f0-9]{64}$' -or
                [string]$Record.ProcessStamp -notmatch '^[0-9]+_[0-9]+$' -or
                (Get-FileHash -LiteralPath $summaryPath -Algorithm SHA256).Hash -ine $Record.SummarySha256 -or
                (Get-FileHash -LiteralPath $samplesPath -Algorithm SHA256).Hash -ine $Record.SamplesSha256) { return $false }
            $s=Get-Content -LiteralPath $summaryPath -Raw | ConvertFrom-Json
            if ($s.Type -ne 'Monitor' -or $s.Completion -ne 'Completed duration' -or
                $s.Scenario -cne $Record.Key -or $s.PhaseMode -ne 'Fixed' -or
                $s.WorkloadSource -ne 'Manual' -or
                [string]::IsNullOrWhiteSpace([string]$s.Machine.Sha256) -or
                [string]$Record.BinaryFingerprint -notmatch '^[A-Fa-f0-9]{64}$' -or
                [string]$s.Machine.BinaryFingerprint -cne [string]$Record.BinaryFingerprint -or
                ($s.AppProcessId.ToString()+'_'+$s.AppProcessStartUtcTicks.ToString()) -cne [string]$Record.ProcessStamp -or
                ($s.JavaTargetPid.ToString()+'_'+$s.JavaTargetStartUtcTicks.ToString()) -cne [string]$Record.JavaStamp -or
                $s.SampleCount -lt $ExpectedMinutes*54 -or
                $s.DurationSeconds -lt ($ExpectedMinutes*60-3) -or
                $s.DurationSeconds -gt ($ExpectedMinutes*60+10) -or
                $s.Metrics.AppWorkingMB.Count -lt $ExpectedMinutes*54 -or
                $s.Metrics.AppCpuCorePct.Count -lt $ExpectedMinutes*48 -or
                $s.ObservedPings -lt $ExpectedMinutes*48 -or
                $s.Metrics.JavaWorkingMB.Count -lt $ExpectedMinutes*45 -or
                $s.Metrics.JavaCpuCorePct.Count -lt $ExpectedMinutes*40 -or
                $null -eq $s.Metrics.AppCpuCorePctTimeWeighted -or
                $null -eq $s.Metrics.AppCpuWeightedCoveragePct -or
                $s.Metrics.AppCpuWeightedCoveragePct -lt 90) { return $false }
            # Count every raw sample and retain only the final ten CSV records
            # in one streaming pass. Loading the entire CSV a second time for
            # the tail needlessly allocates thousands of objects on long runs.
            $tailLines=New-Object 'System.Collections.Generic.Queue[string]'
            $reader=[IO.File]::OpenText($samplesPath)
            try {
                $header=$reader.ReadLine()
                if ([string]::IsNullOrWhiteSpace($header)) { return $false }
                $lineCount=1
                while ($null -ne ($line=$reader.ReadLine())) {
                    $lineCount++
                    $tailLines.Enqueue($line)
                    if ($tailLines.Count -gt 10) { [void]$tailLines.Dequeue() }
                }
            } finally { $reader.Dispose() }
            if ($lineCount -ne ([int]$s.SampleCount+1)) { return $false }
            # A JVM that exits at the end cannot pass based only on earlier
            # readings, even when total sample coverage is high.
            $csvTail=@([string[]](@($header)+@($tailLines.ToArray())) | ConvertFrom-Csv)
            if (@($csvTail | Where-Object { [int]$_.JavaCount -gt 0 }).Count -lt 5) { return $false }
            # Five early readings are not enough if the JVM disappeared in the
            # final seconds. Allow brief sampler jitter, but require a Java
            # observation among the final three samples of the actual run.
            if (@($csvTail | Select-Object -Last 3 | Where-Object { [int]$_.JavaCount -gt 0 }).Count -eq 0) { return $false }
            return $true
        } catch { return $false }
    }
){$retiredVersionFound=$true;continue}
            if(-not (Test-BenchAcceptedEula $folder)){
                if(-not $eulaMissing){$eulaMissing=Join-Path $folder 'eula.txt'}
                continue
            }
            if(-not $javaByMajor.ContainsKey($info.JavaMajor)){
                $javaByMajor[$info.JavaMajor]=if($JavaExe){Find-BenchJava $JavaExe $info.JavaMajor -Explicit}
                    else {Find-BenchJava $configuredJava $info.JavaMajor}
            }
            $java=$javaByMajor[$info.JavaMajor]
            if(-not $java){
                if(-not $jdkMissing){
                    $jdkMissing="Minecraft $($info.Version) at $jar needs the Windows x64 JDK $($info.JavaMajor)."
                    if($JavaExe){$jdkMissing+=" The selected Java executable did not pass its version and architecture check: $JavaExe"}
                    $jdkMissing+="`nThe server JAR and accepted EULA were found. Install JDK $($info.JavaMajor) using Oracle's Windows x64 Installer, then reopen UltraBench."
                }
                continue
            }
            Write-Host ("Minecraft $($info.Version) JAR: $jar") -ForegroundColor Cyan
            Write-Host ("Accepted EULA: "+(Join-Path $folder 'eula.txt')) -ForegroundColor Cyan
            Write-Host ("Java $($info.JavaMajor) x64: $java") -ForegroundColor Cyan
            return [pscustomobject]@{Directory=$folder;Version=$info.Version;Jar=$jar;Java=$java}
        }
    }
    if($jdkMissing){throw ($jdkMissing+"`nhttps://www.oracle.com/java/technologies/downloads/")}
    $reason=if($eulaMissing){"Minecraft server JAR found. An accepted Minecraft EULA is needed at $eulaMissing."}
        elseif($ServerJar){"The selected JAR could not be read as a Minecraft $Version server: $ServerJar"}
        elseif($preferredVersion){"No matching Minecraft $preferredVersion server JAR was found for the saved TwitchCraft version."}
        else {'No usable Minecraft server JAR was found in the setup locations.'}
    throw (Get-BenchServerSetupHelp $reason)
}
function Test-BenchHeapRowIdentity($Row,$audit,$summary) {
    try {
        if([string]$Row.Repeat -cnotmatch '^(?:[1-9]|[12][0-9]|30)$'){return $false}
        if(($audit.PhaseMode -ceq 'FourPhase' -or ($audit.LocalIRCPath -and -not $audit.ChatSpikeRecovery)) -and [string]$Row.Repeat -cne '1'){return $false}
        $key=if($audit.ChatSpikeRecovery){'ChatSpike_rep'+$Row.Repeat}elseif($audit.LocalIRCPath){'LOCAL_SYNTHETIC_IRC_PATH'}elseif($audit.PhaseMode -eq 'FourPhase'){'AUTOMATED_FOUR_PHASE_MINECRAFT'}else{$audit.Profile+'_'+$audit.HeapGB+'GB_'+$audit.Workload+'_rep'+$Row.Repeat}
        if($audit.SchemaVersion -eq 5){$key+='_P'+$audit.PlayerCount;if([string]$Row.PlayerCount -cne [string]$audit.PlayerCount){return $false}}
        return ($Row.Key -ceq $key -and $summary.Scenario -ceq $key -and $Row.Profile -ceq $audit.Profile -and
            [string]$Row.HeapGB -ceq [string]$audit.HeapGB -and $Row.Workload -ceq $audit.Workload -and
            [string]$Row.AppPid -ceq [string]$summary.AppProcessId -and [string]$Row.AppStartUtcTicks -ceq [string]$summary.AppProcessStartUtcTicks -and
            $Row.JavaStamp -ceq ([string]$audit.JavaPid+'_'+[string]$audit.JavaStartUtcTicks))
    } catch {return $false}
}
function Export-BenchCsvInvariant($Objects,[string]$Path) {
    $previous=[Threading.Thread]::CurrentThread.CurrentCulture
    try {
        [Threading.Thread]::CurrentThread.CurrentCulture=[Globalization.CultureInfo]::InvariantCulture
        $Objects | Export-Csv -LiteralPath $Path -NoTypeInformation -Encoding UTF8
    } finally {[Threading.Thread]::CurrentThread.CurrentCulture=$previous}
}
function Get-BenchMinecraftCases([int[]]$Counts,[int]$Repeats,[string]$Mode) {
    foreach($count in $Counts) {
        switch($Mode) {
            'FourPhase' {
                [pscustomobject]@{Key="AUTOMATED_FOUR_PHASE_MINECRAFT_P$count";Profile='Normal';HeapGB=4;Load='FourPhase';Repeat=1;PlayerCount=$count}
            }
            'LocalPath' {
                [pscustomobject]@{Key="LOCAL_SYNTHETIC_IRC_PATH_P$count";Profile='Normal';HeapGB=4;Load='Low';Repeat=1;PlayerCount=$count}
            }
            'ChatSpike' {
                foreach($repeat in 1..$Repeats) {
                    [pscustomobject]@{Key="ChatSpike_rep${repeat}_P$count";Profile='Normal';HeapGB=4;Load='ChatSpike';Repeat=$repeat;PlayerCount=$count}
                }
            }
            'HeapMatrix' {
                foreach($repeat in 1..$Repeats) {
                    foreach($profile in @('Minimum','LowResource','Normal','Maximum')) {
                        foreach($heap in @(2,4,8,16)) {
                            foreach($load in @('Low','Normal','Heavy')) {
                                [pscustomobject]@{Key="${profile}_${heap}GB_${load}_rep${repeat}_P$count";Profile=$profile;HeapGB=$heap;Load=$load;Repeat=$repeat;PlayerCount=$count}
                            }
                        }
                    }
                }
            }
            default {throw "Unknown Minecraft benchmark mode: $Mode"}
        }
    }
}

function Get-BenchAppMonitorMetrics($Samples) {
    $resident=New-Object 'System.Collections.Generic.List[double]'
    $private=New-Object 'System.Collections.Generic.List[double]'
    $ui=New-Object 'System.Collections.Generic.List[double]'
    $observed=0
    $unresponsive=0
    foreach($sample in $Samples) {
        foreach($counter in @(@{Name='AppWorkingBytes';Values=$resident},@{Name='AppPrivateBytes';Values=$private})) {
            $bytes=Get-BenchFiniteNumber $sample.($counter.Name) $counter.Name
            if($bytes -le 0 -or $bytes -ne [Math]::Floor($bytes)){throw 'Invalid raw TwitchCraft memory counter.'}
            $counter.Values.Add($bytes/1MB)
        }
        switch -CaseSensitive ([string]$sample.UiResponsive) {
            'True' {
                $observed++
                $ms=Get-BenchFiniteNumber $sample.UiPingMs 'WM_NULL response time'
                if($ms -lt 0){throw 'Negative WM_NULL response time.'}
                $ui.Add($ms)
            }
            'False' {$observed++;$unresponsive++}
            '' {}
            default {throw 'Unknown WM_NULL observation status.'}
        }
        if($sample.UiResponsive -cne 'True' -and -not [string]::IsNullOrWhiteSpace($sample.UiPingMs)){
            throw 'A timed-out or unavailable WM_NULL probe has a reported latency.'
        }
    }
    return [pscustomobject]@{
        AppResidentMiB=(Get-BenchDistribution $resident.ToArray())
        AppPrivateMiB=(Get-BenchDistribution $private.ToArray())
        UiPingMs=(Get-BenchDistribution $ui.ToArray())
        UiObserved=$observed;UiUnresponsive=$unresponsive
        UiFailureRatePct=$(if($observed){100.0*$unresponsive/$observed}else{$null})
    }
}

function Get-BenchDistribution($Values) {
    $v=[System.Collections.Generic.List[double]]::new()
    foreach($value in $Values){
        if($null -eq $value){continue}
        $number=[double]$value
        if(-not [double]::IsNaN($number) -and -not [double]::IsInfinity($number)){$v.Add($number)}
    }
    if ($v.Count -eq 0) {return [pscustomobject]@{Count=0;Mean=$null;P50=$null;P95=$null;P99=$null;Max=$null}}
    $v.Sort()
    $sum=0.0
    foreach($number in $v){$sum+=$number}
    return [pscustomobject]@{Count=$v.Count;Mean=($sum/$v.Count);P50=$v[[Math]::Max(0,[int][Math]::Ceiling($v.Count*.5)-1)];P95=$v[[Math]::Max(0,[int][Math]::Ceiling($v.Count*.95)-1)];P99=$v[[Math]::Max(0,[int][Math]::Ceiling($v.Count*.99)-1)];Max=$v[-1]}
}

function Get-BenchFiniteNumber($Value,[string]$Name) {
    if($Value -is [int] -or $Value -is [long]){return [double]$Value}
    if($Value -is [double]){
        if([double]::IsNaN($Value) -or [double]::IsInfinity($Value)){throw ('Non-finite '+$Name)}
        return $Value
    }
    if($null -eq $Value -or $Value -is [bool] -or $Value -is [array]){throw ('Missing/non-numeric '+$Name)}
    $number=0.0
    $numericText=if($Value -is [IFormattable]){$Value.ToString($null,[Globalization.CultureInfo]::InvariantCulture)}else{[string]$Value}
    if(-not [double]::TryParse($numericText,[Globalization.NumberStyles]::Float,[Globalization.CultureInfo]::InvariantCulture,[ref]$number) -or [double]::IsNaN($number) -or [double]::IsInfinity($number)){throw ('Non-finite '+$Name)}
    return $number
}
function Test-BenchDistributionEqual($Claim,$Values) {
    $actual=Get-BenchDistribution $Values
    if($Claim.Count -ne $actual.Count){return $false}
    foreach($field in @('Mean','P50','P95','P99','Max')) {
        if($null -eq $actual.$field){if($null -ne $Claim.$field){return $false};continue}
        if([Math]::Abs((Get-BenchFiniteNumber $Claim.$field $field)-$actual.$field) -gt 0.000001){return $false}
    }
    return $true
}
function Test-BenchIndexedHashes($Row) {
    try {
        foreach($part in @(@{Name='summary.json';Hash='SummarySha256';Path=(Join-Path $Row.MonitorFolder 'summary.json')},@{Name='samples.csv';Hash='SamplesSha256';Path=(Join-Path $Row.MonitorFolder 'samples.csv')},@{Name='audit.json';Hash='AuditSha256';Path=$Row.AuditPath})){
            $expected=[string]$Row.($part.Hash)
            if($expected -notmatch '^[0-9A-Fa-f]{64}$' -or (Get-FileHash -LiteralPath $part.Path -Algorithm SHA256).Hash -ine $expected){return $false}
        }
        if(-not (Test-BenchEvidenceManifest (Split-Path -Parent $Row.AuditPath) ([string]$Row.EvidenceManifestSha256))){return $false}
        $audit=Get-Content -Encoding UTF8 -LiteralPath $Row.AuditPath -Raw | ConvertFrom-Json
        $summary=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $Row.MonitorFolder 'summary.json') -Raw | ConvertFrom-Json
        $minutes=([double]$audit.RequestedSeconds)/60.0
        # Also enforce the original autoheap runner's monitor completeness rules.
        # Reporters and comparisons must not accept a row that the runner would
        # have rejected, even if its CSV index and hashed raw files agree.
        return ((Test-BenchHeapRowIdentity $Row $audit $summary) -and
            $minutes -ge 1 -and $minutes -le 30 -and
            $summary.Type -eq 'Monitor' -and $summary.Completion -eq 'Completed duration' -and
            $summary.WorkloadSource -eq 'Synthetic' -and $summary.PhaseMode -ceq $audit.PhaseMode -and
            $summary.DurationSeconds -ge ([double]$audit.RequestedSeconds-1) -and
            $summary.DurationSeconds -le ([double]$audit.RequestedSeconds+10) -and
            $summary.Metrics.JavaWorkingMB.Count -ge $minutes*50 -and
            $summary.Metrics.JavaCpuCorePct.Count -ge $minutes*45 -and
            $summary.Metrics.AppCpuCorePct.Count -ge $minutes*45)
    } catch {return $false}
}

# Report-only reuse within one runner invocation. Cached entries contain the
# small verdict/aggregate object, never raw traces. Every lookup still checks
# the indexed hashes and the complete raw evidence manifest.
function Get-BenchValidatorFingerprint([string]$ToolRoot) {
    return ((Get-FileHash -LiteralPath (Join-Path $ToolRoot 'BenchValidation.ps1') -Algorithm SHA256).Hash+'|'+
        (Get-FileHash -LiteralPath (Join-Path $ToolRoot 'BenchPlayerValidation.ps1') -Algorithm SHA256).Hash+'|'+
        $PSVersionTable.PSVersion.ToString()+'|'+[Environment]::Version.ToString()+'|'+[Diagnostics.Stopwatch]::Frequency)
}
function Get-BenchEvidenceCacheKey($Row) {
    return (([IO.Path]::GetFullPath([string]$Row.AuditPath))+'|'+([IO.Path]::GetFullPath([string]$Row.MonitorFolder))+'|'+
        [string]$Row.EvidenceManifestSha256+'|'+[string]$Row.SummarySha256+'|'+[string]$Row.SamplesSha256+'|'+[string]$Row.AuditSha256)
}
function Get-BenchReportEvidence($Row,$Cache,[string]$ValidatorFingerprint) {
    if(-not (Test-BenchIndexedHashes $Row)){return [pscustomobject]@{HashesValid=$false;Validation=$null;FromCache=$false}}
    $validation=$null;$cached=$false
    if($null -ne $Cache -and -not [string]::IsNullOrWhiteSpace($ValidatorFingerprint)){
        try {
            $key=Get-BenchEvidenceCacheKey $Row
            if($Cache.ContainsKey($key)){
                $entry=$Cache[$key]
                if($entry.ValidatorFingerprint -ceq $ValidatorFingerprint -and $entry.Validation.Valid -eq $true){
                    $validation=$entry.Validation;$cached=$true
                }
            }
        } catch { # A malformed/stale cache is only a miss, never failed evidence.
            $validation=$null;$cached=$false
        }
    }
    if($null -eq $validation){$validation=Test-BenchHeapEvidence (Split-Path -Parent $Row.AuditPath) $Row.MonitorFolder}
    return [pscustomobject]@{HashesValid=$true;Validation=$validation;FromCache=$cached}
}

function Read-BenchJsonLines([string]$Path) {
    # Stream long JVM trace files instead of materializing every raw line.
    # All nonblank JSON records are still parsed and validated by callers.
    $reader=[IO.File]::OpenText($Path)
    try {
        while ($null -ne ($line=$reader.ReadLine())) {
            if (-not [string]::IsNullOrWhiteSpace($line)) { ConvertFrom-Json -InputObject $line -ErrorAction Stop }
        }
    } finally { $reader.Dispose() }
}
function Read-BenchJsonArray([string]$Path) {
    $json=[IO.File]::ReadAllText($Path)
    if(-not $json.TrimStart().StartsWith('[')){throw ('Expected a JSON array: '+$Path)}
    $records=ConvertFrom-Json -InputObject $json -ErrorAction Stop
    # Windows PowerShell 5.1 emits the array as one pipeline object. Explicit
    # enumeration also handles PowerShell 7, singleton arrays and empty arrays.
    foreach($record in $records){$record}
}
function Confirm-BenchJvm([string]$CaseDir,[string]$Nonce,[int]$AppPid,[long]$AppStart,[string]$Jar,[int]$HeapGB) {
    $identity=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'jvm-identity.json') -Raw | ConvertFrom-Json
    if ($identity.Nonce -cne $Nonce -or $identity.SchemaVersion -ne 1) {throw 'JVM identity nonce/schema mismatch.'}
    $actual=Get-Process -Id ([int]$identity.Pid) -ErrorAction Stop
    $stamp=$actual.StartTime.ToUniversalTime().Ticks
    $createdMs=([DateTimeOffset]$actual.StartTime.ToUniversalTime()).ToUnixTimeMilliseconds()
    if ([Math]::Abs($createdMs-[long]$identity.StartEpochMs) -gt 10000) {throw 'JVM runtime start disagrees with Windows process creation.'}
    $all=@(Get-CimInstance Win32_Process -ErrorAction Stop)
    $byId=@{};foreach($item in $all) {$byId[[int]$item.ProcessId]=$item}
    $tree=New-Object 'System.Collections.Generic.List[object]'
    $id=[int]$identity.Pid; $found=$false; $childStart=[long]::MaxValue
    for($depth=0;$depth -lt 12;$depth++) {
        if (-not $byId.ContainsKey($id)) {throw 'JVM ancestor disappeared during identity verification.'}
        $item=$byId[$id];$p=Get-Process -Id $id -ErrorAction Stop
        $start=$p.StartTime.ToUniversalTime().Ticks
        if ($start -gt $childStart) {throw 'JVM ancestor PID was reused.'}
        $childStart=$start
        $imageHash=if($depth -eq 0){(Get-FileHash -LiteralPath ([string]$item.ExecutablePath) -Algorithm SHA256).Hash}else{''}
        $tree.Add([pscustomobject]@{Pid=$id;ParentPid=[int]$item.ParentProcessId;StartUtcTicks=$start;ExecutablePath=$item.ExecutablePath;ExecutableSha256=$imageHash;CommandLine=$item.CommandLine})
        if ($id -eq $AppPid) {if($start -ne $AppStart){throw 'Application PID was reused.'};$found=$true;break}
        $id=[int]$item.ParentProcessId
    }
    if (-not $found) {throw 'Actual JVM is not descended from this isolated TwitchCraft process.'}
    $cmd=[string]$byId[[int]$identity.Pid].CommandLine
    $args=@($identity.InputArguments)
    if ($args -cnotcontains '-Xms2G' -or $args -cnotcontains ('-Xmx'+$HeapGB+'G') -or
        $cmd -notmatch ('(?i)(?:^|[\s"])\-Xmx'+$HeapGB+'G(?:$|[\s"])') -or
        $cmd -notmatch '(?i)(?:^|[\s"])\-Xms2G(?:$|[\s"])' -or
        $cmd.IndexOf([IO.Path]::GetFullPath($Jar),[StringComparison]::OrdinalIgnoreCase) -lt 0 -or
        ([string]$identity.Command).IndexOf([IO.Path]::GetFullPath($Jar),[StringComparison]::OrdinalIgnoreCase) -lt 0) {
        throw 'Actual in-JVM arguments/Windows command line do not identify the requested disposable Minecraft JVM.'
    }
    $image=[string]$byId[[int]$identity.Pid].ExecutablePath
    $javaBin=Join-Path ([string]$identity.JavaHome) 'bin'
    if (-not ([string]::Equals($image,(Join-Path $javaBin 'java.exe'),[StringComparison]::OrdinalIgnoreCase) -or
        [string]::Equals($image,(Join-Path $javaBin 'javaw.exe'),[StringComparison]::OrdinalIgnoreCase))) {throw 'JVM executable does not agree with java.home.'}
    [IO.File]::WriteAllText((Join-Path $CaseDir 'java-process-tree.json'),(ConvertTo-Json -InputObject $tree.ToArray() -Depth 6))
    return [pscustomobject]@{Pid=[int]$identity.Pid;StartTicks=$stamp;CommandLine=$cmd}
}
function Test-BenchHeapEvidence([string]$CaseDir,[string]$MonitorDir) {
    $issues=New-Object 'System.Collections.Generic.List[string]'
    $warnings=New-Object 'System.Collections.Generic.List[string]'
    $execution=$false;$delivered=$false;$processed=$false;$configuration=$false;$measurements=$false
    $metrics=$null
    try {
        $a=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'audit.json') -Raw | ConvertFrom-Json
        $s=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $MonitorDir 'summary.json') -Raw | ConvertFrom-Json
        $identity=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'jvm-identity.json') -Raw | ConvertFrom-Json
        $tree=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'java-process-tree.json') -Raw | ConvertFrom-Json
        $allOps=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'operations.json') -Raw | ConvertFrom-Json
        $ops=@($allOps | Where-Object {$_.Kind -in @('Workload','LocalIRC')})
        $beats=@(Read-BenchJsonArray (Join-Path $CaseDir 'heartbeats.json') | Sort-Object AtMs)
        $allSamples=@(Read-BenchJsonLines (Join-Path $CaseDir 'jvm-samples.jsonl'))
        $samples=@($allSamples | Where-Object {$_.EpochMs -ge $a.MeasureStartEpochMs -and $_.EpochMs -le $a.MeasureEndEpochMs})
        $events=@(Read-BenchJsonLines (Join-Path $CaseDir 'jvm-events.jsonl'))
        $during=@($events | Where-Object {$_.EpochMs -ge $a.MeasureStartEpochMs -and $_.EpochMs -le $a.MeasureEndEpochMs})
        $os=@(Import-Csv -LiteralPath (Join-Path $MonitorDir 'samples.csv'))
        $registeredMix=@('!night','!troll','!help','!playerlist','!tokens','!tokenleaderboard','!tokenrank','!anvil')
        if($a.SchemaVersion -ne 5 -or $a.RealCommandHandler -ne $true -or $a.GameplayCommand -cne 'Mixed' -or
            $a.GameplayNightCost -le 0 -or $a.GameplayTrollCost -le 0 -or $a.GameplayAnvilCost -le 0 -or
            $a.AnvilInterval -ne 64 -or $a.BenchmarkViewerCount -ne 32 -or
            $a.DaytimeQuery -cnotin @('time query daytime','time query minecraft:day') -or
            @($a.CommandMix).Count -ne $registeredMix.Count){
            throw 'Only the documented real mixed-command workload is accepted; start a fresh run.'
        }
        for($mixIndex=0;$mixIndex -lt $registeredMix.Count;$mixIndex++){
            if($a.CommandMix[$mixIndex] -cne $registeredMix[$mixIndex]){
                throw 'Recorded command mix differs from the actual workload contract.'
            }
        }
        $sampleSchemas=@{}
        foreach($sample in $allSamples){
            $sampleSchema=1
            if($sample.PSObject.Properties.Name -contains 'SampleSchemaVersion'){
                $sampleSchema=Get-BenchFiniteNumber $sample.SampleSchemaVersion 'JVM sample schema'
                if($sampleSchema -ne 2){throw 'Unknown JVM sample schema.'}
                # JFR can deliver measured events during the post-window drain.
                # Check the entire trace, including startup and drain samples.
                if((Get-BenchFiniteNumber $sample.EventWriteFailures 'JVM event write failures') -ne 0){throw 'JVM diagnostic event writes failed; missing GC/JFR events cannot be treated as zero.'}
            }
            $sampleSchemas[[string]$sampleSchema]=$true
        }
        if($sampleSchemas.Count -ne 1){throw 'JVM sample schema changed or telemetry is missing.'}
        if($sampleSchemas.ContainsKey('1')){$warnings.Add('Legacy JVM telemetry has no event-write loss counter. JFR readiness is checked, but file-specific event write loss cannot be independently excluded. Use fresh captures for stronger GC/JFR evidence.')}
        if($a.Profile -cnotin @('Minimum','LowResource','Normal','Maximum') -or $a.HeapGB -notin @(2,4,8,16) -or
            $a.PhaseMode -cnotin @('Fixed','FourPhase') -or $a.LocalIRCPath -isnot [bool] -or $a.ChatSpikeRecovery -isnot [bool]){throw 'Invalid profile/heap/workload schema.'}
        $duration=Get-BenchFiniteNumber $a.RequestedSeconds 'requested duration'
        if($duration -lt 60 -or $duration -gt 1800 -or $duration -ne [Math]::Floor($duration)){throw 'Unsupported measured duration.'}
        if($a.PhaseMode -eq 'FourPhase'){
            if($duration -ne 1200 -or $a.Workload -cne 'FourPhase' -or $a.Profile -cne 'Normal' -or $a.HeapGB -ne 4 -or $a.LocalIRCPath){throw 'Invalid four-phase configuration.'}
        } elseif($a.Workload -cnotin @('Low','Normal','Heavy','ChatSpike')){throw 'Unknown fixed workload.'}
        if ($a.ChatSpikeRecovery -ne ($a.Workload -ceq 'ChatSpike')) {throw 'Chat spike workload flag does not match the experiment.'}
        if ($a.ChatSpikeRecovery -and ($a.Profile -cne 'Normal' -or $a.HeapGB -ne 4 -or $duration -ne 120 -or -not $a.LocalIRCPath)) {throw 'Invalid chat spike experiment configuration.'}
        if($a.LocalIRCPath -and -not $a.ChatSpikeRecovery -and ($a.Profile -cne 'Normal' -or $a.HeapGB -ne 4 -or $a.Workload -cne 'Low')){throw 'Local IRC test is not the specified separate scenario.'}
        if(-not $a.LocalIRCPath -and -not $a.ChatSpikeRecovery -and $a.Workload -ceq 'Low' -and $a.Profile -cnotin @('Minimum','LowResource','Normal','Maximum')){throw 'Unexpected profile.'}
        $frequency=Get-BenchFiniteNumber $a.MonotonicFrequency 'clock frequency'
        $anchor=Get-BenchFiniteNumber $a.MeasureStartTimestamp 'measurement start clock'
        if($frequency -ne [Diagnostics.Stopwatch]::Frequency -or $s.MonotonicFrequency -ne $frequency -or $anchor -le 0 -or
            $s.MeasureStartTimestamp -ne $a.MeasureStartTimestamp -or $s.MeasureStartEpochMs -ne $a.MeasureStartEpochMs){throw 'Workload/monitor measurement clocks do not agree.'}
        if([Math]::Abs(($a.MeasureEndEpochMs-$a.MeasureStartEpochMs)-1000*(Get-BenchFiniteNumber $a.ActualSeconds 'actual duration')) -gt 2){throw 'Measured wall-clock window does not match monotonic duration.'}
        $chatTrace=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'chat-windows.json') -Raw | ConvertFrom-Json
        $uiTrace=@(Read-BenchJsonArray (Join-Path $CaseDir 'dispatcher-probes.json'))
        $execution=($a.SchemaVersion -in @(4,5) -and $a.ServerReady -eq $true -and $a.Failures -eq 0 -and
            $a.ShutdownGraceful -eq $true -and $a.JavaExitCode -eq 0 -and
            [string]::IsNullOrWhiteSpace([string]$a.Error) -and $s.Completion -eq 'Completed duration' -and
            $a.ActualSeconds -ge $a.RequestedSeconds -and $a.ActualSeconds -le ($a.RequestedSeconds+.5))
        if (-not $execution) {$issues.Add('Execution/readiness/duration or cleanup failed.')}
        $expected=if($a.ChatSpikeRecovery){320}elseif($a.PhaseMode -eq 'FourPhase'){3720}else{[int]$a.RequestedSeconds * $(if($a.Workload -eq 'Low'){1}elseif($a.Workload -eq 'Normal'){2}else{8})}
        $expectedChat=if($a.ChatSpikeRecovery){3240}elseif($a.PhaseMode -eq 'FourPhase'){44400}else{[int]$a.RequestedSeconds * $(if($a.Workload -eq 'Low'){1}elseif($a.Workload -eq 'Normal'){20}else{100})}
        $unique=@{};$badDelivery=0;$badProcessing=0
        $rate=if($a.Workload -eq 'Low'){1}elseif($a.Workload -eq 'Normal'){2}else{8}
        $chatRate=if($a.Workload -eq 'Low'){1}elseif($a.Workload -eq 'Normal'){20}else{100}
        $ops=@($ops | Sort-Object ScheduledMs)
        $verificationOps=@($allOps | Where-Object {$_.Kind -ceq 'Verification'})
        $verificationById=@{}
        foreach($verify in $verificationOps){
            if([string]$verify.ID -cnotmatch '^tcb[1-9][0-9]*$' -or $verificationById.ContainsKey([string]$verify.ID)){$badProcessing++}
            $verificationById[[string]$verify.ID]=$verify
            if($verify.TimeBasis -cne 'Measured' -or $verify.Command -cne $a.DaytimeQuery -or $verify.Status -cne 'Executed' -or
                (Get-BenchFiniteNumber $verify.Result 'server verification') -lt 0 -or $verify.Result -ge 24000 -or
                (Get-BenchFiniteNumber $verify.SubmittedMs 'verification submitted') -gt (Get-BenchFiniteNumber $verify.WrittenMs 'verification written') -or
                $verify.AckMs -lt $verify.SubmittedMs -or $verify.AckMs -gt $duration*1000){$badProcessing++}
        }
        $linkedVerification=@{}
        $expectedVerifications=0
        $expectedTokenSpend=0
        $expectedPerViewer=[int[]]::new([int]$a.BenchmarkViewerCount)
        $chargeMethod=if($a.PSObject.Properties.Name -contains 'ChargeObservationMethod'){[string]$a.ChargeObservationMethod}else{''}
        $paidObserver=$chargeMethod -ceq 'PaidCommitObserver-v1'
        if($chargeMethod -and -not $paidObserver){throw 'Unknown token-charge measurement method.'}
        for($index=0;$index -lt $ops.Count;$index++) {
            $op=$ops[$index]
            if([string]$op.ID -cnotmatch '^tcb[1-9][0-9]*$' -or $unique.ContainsKey([string]$op.ID)){$badDelivery++};$unique[[string]$op.ID]=$true
            $due=if($a.ChatSpikeRecovery){
                $cycle=[int][Math]::Floor($index / 80);$position=$index % 80
                if($position -lt 30){(30000.0*$cycle)+($position*500.0)}
                elseif($position -lt 70){(30000.0*$cycle)+15000+(($position-30)*125.0)}
                else{(30000.0*$cycle)+20000+(($position-70)*1000.0)}
            }elseif($a.PhaseMode -eq 'FourPhase'){if($index -lt 840){240000+$index*500.0}else{660000+($index-840)*125.0}}else{$index*1000.0/$rate}
            $scheduled=Get-BenchFiniteNumber $op.ScheduledMs 'scheduled command time'
            $attempt=Get-BenchFiniteNumber $op.AttemptMs 'command attempt time'
            $submitted=Get-BenchFiniteNumber $op.SubmittedMs 'command submission time'
            $written=Get-BenchFiniteNumber $op.WrittenMs 'handler completion/write time'
            $handler=Get-BenchFiniteNumber $op.HandlerCompletedMs 'handler completion time'
            $latency=Get-BenchFiniteNumber $op.LatencyMs 'registered handler latency'
            $expectedKind=if($a.LocalIRCPath){'LocalIRC'}else{'Workload'}
            $expectedCommand=if($index%$a.AnvilInterval -eq ($a.AnvilInterval-1)){'!anvil'}else{$registeredMix[$index%($registeredMix.Count-1)]}
            $expectedCharge=if($expectedCommand -ceq '!night'){$a.GameplayNightCost}elseif($expectedCommand -ceq '!troll'){$a.GameplayTrollCost}elseif($expectedCommand -ceq '!anvil'){$a.GameplayAnvilCost}else{0}
            $expectedViewer='benchviewer'+(($index%$a.BenchmarkViewerCount)+1).ToString('00')
            $expectedTokenSpend+=$expectedCharge
            $expectedPerViewer[$index%$a.BenchmarkViewerCount]+=$expectedCharge
            if($paidObserver -and $op.TokenChargeEvents -ne $(if($expectedCharge -gt 0){1}else{0})){$badProcessing++}
            if($op.TimeBasis -cne 'Measured' -or $op.Kind -cne $expectedKind -or $op.Command -cne $expectedCommand -or
                $op.Viewer -cne $expectedViewer -or $op.HandlerSucceeded -isnot [bool] -or $op.HandlerSucceeded -ne $true -or
                [Math]::Abs($scheduled-$due) -gt .001 -or $attempt -lt $due-.001 -or $submitted -lt $attempt -or
                $written -ne $handler -or $written -lt $submitted -or
                $written-$due -gt 250 -or $written -ge $duration*1000 -or $written -lt 0){$badDelivery++}
            if($a.PhaseMode -eq 'FourPhase' -and (($index -lt 840 -and $written -ge 660000) -or $written -ge 1020000)){$badDelivery++}
            if ($op.Status -cne 'Executed' -or $op.Result -ne 1 -or
                [Math]::Abs($latency-($handler-$submitted)) -gt .000001 -or
                (Get-BenchFiniteNumber $op.TokensCharged 'paid tokens') -ne $expectedCharge){$badProcessing++}
            $verificationId=[string]$op.VerificationId
            if($expectedCommand -ceq '!night'){
                $expectedVerifications++
                $ack=Get-BenchFiniteNumber $op.AckMs 'night verification acknowledgment'
                if(-not $verificationById.ContainsKey($verificationId) -or $linkedVerification.ContainsKey($verificationId)){$badProcessing++}
                else {
                    $linkedVerification[$verificationId]=$true
                    $verification=$verificationById[$verificationId]
                    if($ack -ne (Get-BenchFiniteNumber $verification.AckMs 'verification ack') -or
                        (Get-BenchFiniteNumber $verification.SubmittedMs 'verification submitted') -lt $handler -or
                        $ack -lt $handler -or $ack -gt $duration*1000 -or
                        [Math]::Abs((Get-BenchFiniteNumber $op.VerificationLatencyMs 'night verification latency')-($ack-$handler)) -gt .000001 -or
                        $verification.Result -lt 13000 -or $verification.Result -ge 14000){$badProcessing++}
                }
            } elseif ($verificationId.Length -ne 0 -or $null -ne $op.AckMs -or $null -ne $op.VerificationLatencyMs){$badProcessing++}
            if($a.RealCommandHandler){
                $stages=@($attempt,(Get-BenchFiniteNumber $op.ReceivedMs 'IRC receive time'),(Get-BenchFiniteNumber $op.ParsedMs 'IRC parse time'),(Get-BenchFiniteNumber $op.QueuedMs 'IRC queue time'),(Get-BenchFiniteNumber $op.DispatchedMs 'IRC dispatch time'),$submitted,$handler)
                for($stage=1;$stage -lt $stages.Count;$stage++){if($stages[$stage] -lt $stages[$stage-1]){$badProcessing++}}
                if([Math]::Abs((Get-BenchFiniteNumber $op.EndToEndMs 'IRC-to-handler latency')-($handler-$stages[1])) -gt .000001){$badProcessing++}
            }
        }
        if(@($allOps | Where-Object {$_.Kind -cnotin @('Setup','Heartbeat','Boundary','Workload','LocalIRC','Verification','PlayerSetup','PlayerProbe')}).Count){$badDelivery++}
        if($verificationOps.Count -ne $expectedVerifications -or $linkedVerification.Count -ne $expectedVerifications -or
            $a.ExpectedGameplayTokenSpend -ne $expectedTokenSpend -or
            (Get-BenchFiniteNumber $a.InitialGameplayTokens 'initial gameplay tokens') -
            (Get-BenchFiniteNumber $a.FinalGameplayTokens 'final gameplay tokens') -ne $expectedTokenSpend){$badProcessing++}
        if($paidObserver){
            $initialViewer=@($a.InitialViewerBalances)
            $finalViewer=@($a.FinalViewerBalances)
            if($initialViewer.Count -ne $a.BenchmarkViewerCount -or $finalViewer.Count -ne $a.BenchmarkViewerCount){
                throw 'Native observer lacks complete per-viewer token evidence.'
            }
            $startTotal=0.0;$endTotal=0.0
            for($viewerIndex=0;$viewerIndex -lt $a.BenchmarkViewerCount;$viewerIndex++){
                $before=Get-BenchFiniteNumber $initialViewer[$viewerIndex] 'initial viewer tokens'
                $after=Get-BenchFiniteNumber $finalViewer[$viewerIndex] 'final viewer tokens'
                if($before -lt 0 -or $after -lt 0 -or $before-$after -ne $expectedPerViewer[$viewerIndex]){$badProcessing++}
                $startTotal+=$before;$endTotal+=$after
            }
            if($startTotal -ne $a.InitialGameplayTokens -or $endTotal -ne $a.FinalGameplayTokens){$badProcessing++}
        }
        if(@($chatTrace).Count -ne $duration){$badDelivery++}
        $chatTotal=0;$chatLate=0
        for($second=0;$second -lt @($chatTrace).Count;$second++){
            $window=$chatTrace[$second]
            $needed=if($a.ChatSpikeRecovery){$part=$second % 30;if($part -lt 15){20}elseif($part -lt 20){100}else{1}}elseif($a.PhaseMode -eq 'FourPhase'){if($second -lt 240 -or $second -ge 1020){0}elseif($second -lt 660){20}else{100}}else{$chatRate}
            if($window.Second -ne $second -or $window.Count -ne $needed){$badDelivery++}
            $chatTotal+=$window.Count;$chatLate+=$window.LateCount
            if($needed -eq 0){if($null -ne $window.FirstMs -or $null -ne $window.LastMs -or $window.LateCount -ne 0){$badDelivery++};continue}
            $first=Get-BenchFiniteNumber $window.FirstMs 'first chat time';$last=Get-BenchFiniteNumber $window.LastMs 'last chat time'
            $minimum=Get-BenchFiniteNumber $window.MinLatenessMs 'minimum chat lateness';$maximum=Get-BenchFiniteNumber $window.MaxLatenessMs 'maximum chat lateness'
            if($a.PhaseMode -eq 'FourPhase' -and (($second -lt 660 -and $last -ge 660000) -or $last -ge 1020000)){$badDelivery++}
            if($minimum -lt -.001 -or $maximum -lt $minimum -or $maximum -gt 250 -or $first -lt $second*1000-.001 -or
                $last -lt ($second*1000+($needed-1)*1000.0/$needed)-.001 -or $last -lt $first -or
                $last -gt ($second+1)*1000+250 -or $last -ge $duration*1000 -or $window.LateCount -ne 0){$badDelivery++}
        }
        if($chatTotal -ne $expectedChat -or $chatLate -ne $a.MissedChatDeadlines){$badDelivery++}
        $delivered=($ops.Count -eq $expected -and $badDelivery -eq 0 -and $a.ExpectedConsoleCommands -eq $expected -and
            $a.ExpectedSyntheticChatLines -eq $expectedChat -and $a.SyntheticChatLines -eq $expectedChat -and
            $a.ScheduledCommands -eq $expected -and $a.AttemptedCommands -eq $expected -and $a.WrittenCommands -eq $expected -and
            $a.MissedDeadlines -eq 0 -and $a.MissedChatDeadlines -eq 0)
        if(-not $delivered){$issues.Add('Workload scheduling/write/chat count, interval or deadline check failed.')}
        $tickRates=New-Object 'System.Collections.Generic.List[double]';$tickGaps=0
        foreach($beat in $beats){
            $at=Get-BenchFiniteNumber $beat.AtMs 'heartbeat acknowledgment time'
            $gameTick=Get-BenchFiniteNumber $beat.GameTick 'heartbeat game tick'
            if($beat.Status -cne 'Executed' -or $at -lt 0 -or $at -gt $duration*1000+2500 -or
                $gameTick -lt 0 -or $gameTick -ne [Math]::Floor($gameTick)){$tickGaps++}
        }
        for($i=1;$i -lt $beats.Count;$i++) {
            $dt=([double]$beats[$i].AtMs-[double]$beats[$i-1].AtMs)/1000
            $ticks=[double]$beats[$i].GameTick-[double]$beats[$i-1].GameTick
            if($dt -le 0 -or $dt -gt 2.5 -or $ticks -le 0 -or $beats[$i].Status -ne 'Executed') {$tickGaps++;continue}
            $tickRates.Add($ticks/$dt)
        }
        $processed=($delivered -and $badProcessing -eq 0 -and $a.ExecutedCommands -eq $expected -and $a.ConsoleCommands -eq $expected -and
            $a.FailedCommands -eq 0 -and $a.TimedOutCommands -eq 0 -and $a.PendingCommands -eq 0 -and
            $a.PauseLines -eq 0 -and $a.ForcedChunkVerified -eq $true -and
            $beats.Count -ge [int]($a.RequestedSeconds*.8) -and $tickGaps -eq 0 -and
            $beats[0].AtMs -le 1500 -and $beats[-1].AtMs -ge ($a.RequestedSeconds-1)*1000)
        if(-not $processed){$issues.Add('Minecraft acknowledgment/ticking/forced-chunk coverage failed or a pause was detected.')}
        $heapValid=$true
        foreach($j in $samples) {
            foreach($field in @('EpochMs','MonotonicNs','ProcessCpuNs','GcCount','GcCollectionMs','HeapUsedBytes','HeapCommittedBytes','HeapMaxBytes','JfrFlushes')){
                if((Get-BenchFiniteNumber $j.$field ('JVM '+$field)) -lt 0){throw ('Negative JVM '+$field)}
            }
            if($j.GcCount -lt 0 -or $j.GcCollectionMs -lt 0 -or $j.ProcessCpuNs -lt 0){throw 'Required JVM CPU/GC counters are undefined; missing data is not zero.'}
            if ($j.Pid -ne $a.JavaPid -or $j.HeapUsedBytes -lt 0 -or $j.HeapUsedBytes -gt $j.HeapCommittedBytes -or
                $j.HeapCommittedBytes -gt $j.HeapMaxBytes -or $j.HeapMaxBytes -lt ($a.HeapGB*1GB*.98) -or
                $j.HeapMaxBytes -gt ($a.HeapGB*1GB*1.02) -or $j.HeapCommittedBytes -lt (2GB*.98)) {$heapValid=$false}
        }
        $requestedView=if($a.Profile -eq 'Minimum'){2}elseif($a.Profile -eq 'Maximum'){32}else{12}
        $requestedSim=if($a.Profile -eq 'Minimum'){2}elseif($a.Profile -eq 'Maximum'){32}else{10}
        $effective=@{}
        foreach($line in [IO.File]::ReadAllLines((Join-Path $CaseDir 'effective-server.properties.txt'))){
            if($line -match '^(view-distance|simulation-distance)=([0-9]+)$'){
                if($effective.ContainsKey($Matches[1])){throw 'Duplicate effective server property.'}
                $effective[$Matches[1]]=[int]$Matches[2]
            }
        }
        $configProof=($a.RequestedMinHeapGB -eq 2 -and $a.RequestedViewDistance -eq $requestedView -and $a.RequestedSimulationDistance -eq $requestedSim -and
            $a.RequestedLowResourceMode -eq ($a.Profile -in @('Minimum','LowResource')) -and
            $effective.Count -eq 2 -and $effective['view-distance'] -ge 1 -and $effective['view-distance'] -le 32 -and
            $effective['simulation-distance'] -ge 1 -and $effective['simulation-distance'] -le 32 -and
            $a.EffectiveViewDistance -eq $effective['view-distance'] -and $a.EffectiveSimulationDistance -eq $effective['simulation-distance'])
        $configuration=($configProof -and $a.StartupPropertiesVerified -eq $true -and $heapValid -and $identity.Pid -eq $a.JavaPid -and
            @($identity.InputArguments) -ccontains '-Xms2G' -and @($identity.InputArguments) -ccontains ('-Xmx'+$a.HeapGB+'G') -and
            $null -ne $a.EffectiveViewDistance -and $null -ne $a.EffectiveSimulationDistance -and
            $tree.Count -ge 2 -and $tree[0].Pid -eq $a.JavaPid -and $tree[0].StartUtcTicks -eq $a.JavaStartUtcTicks -and
            $tree[-1].Pid -eq $s.AppProcessId -and $tree[-1].StartUtcTicks -eq $s.AppProcessStartUtcTicks)
        if(-not $configuration){$issues.Add('Actual JVM heap/identity/effective server settings were not independently established.')}
        if ($a.EffectiveViewDistance -ne $a.RequestedViewDistance -or $a.EffectiveSimulationDistance -ne $a.RequestedSimulationDistance) {$warnings.Add('Minecraft clamped or changed the requested chunk distances; compare both requested and effective values.')}
        if($samples.Count -lt [int]($a.RequestedSeconds*.9)){throw 'Insufficient in-JVM telemetry coverage.'}
        if(@($samples | Where-Object {$_.Pid -ne $a.JavaPid}).Count -gt 0){throw 'JVM telemetry identity mismatch.'}
        $jFirst=$samples[0];$jLast=$samples[-1]
        $span=([double]$jLast.MonotonicNs-$jFirst.MonotonicNs)/1e9
        if($span -lt ($a.RequestedSeconds*.9)){throw 'JVM CPU/heap time coverage below 90 percent.'}
        for($i=1;$i -lt $samples.Count;$i++){
            $monoMs=([double]$samples[$i].MonotonicNs-$samples[$i-1].MonotonicNs)/1e6
            $wallMs=[double]$samples[$i].EpochMs-$samples[$i-1].EpochMs
            if($monoMs -le 0 -or $monoMs -gt 2500){throw 'In-JVM monotonic telemetry gap exceeded 2.5 seconds or regressed.'}
            if($samples[$i].ProcessCpuNs -lt $samples[$i-1].ProcessCpuNs -or $samples[$i].GcCount -lt $samples[$i-1].GcCount -or $samples[$i].GcCollectionMs -lt $samples[$i-1].GcCollectionMs){throw 'Cumulative JVM CPU/GC counters regressed.'}
            if([Math]::Abs($wallMs-$monoMs) -gt 500){throw 'Wall clock changed during measurement; event/window alignment is unreliable.'}
            $wallSpanMs=[double]$samples[$i].EpochMs-$jFirst.EpochMs
            $monoSpanMs=([double]$samples[$i].MonotonicNs-$jFirst.MonotonicNs)/1e6
            if([Math]::Abs($wallSpanMs-$monoSpanMs) -gt 500){throw 'Cumulative wall/monotonic clock drift exceeded 500 ms; event/window alignment is unreliable.'}
        }
        $jCpu=([double]$jLast.ProcessCpuNs-$jFirst.ProcessCpuNs)/1e9/$span*100
        $osValid=@($os | Where-Object { -not [string]::IsNullOrWhiteSpace($_.JavaCpuTimeTicks) -and $_.JavaCount -eq '1' -and $_.JavaMetricsComplete -eq 'True'})
        if($osValid.Count -lt [int]($a.RequestedSeconds*.9)){throw 'Windows Java counter coverage below 90 percent.'}
        if($os.Count -ne $s.SampleCount){throw 'Monitor sample count differs from its CSV.'}
        # Independently derive the app average from every raw counter, just as
        # Java CPU is checked below. A claimed summary is not counter evidence.
        $counterRateVersion=1
        if($s.PSObject.Properties.Name -contains 'ProcessCounterRateVersion'){
            $counterRateVersion=Get-BenchFiniteNumber $s.ProcessCounterRateVersion 'process counter rate version'
            if($counterRateVersion -notin @(1,2)){throw 'Unknown process counter rate version.'}
        }
        if($counterRateVersion -eq 1){$warnings.Add('Legacy process CPU and I/O sample rates were rounded to whole numbers. The app CPU time-weighted average is independently recomputed from unrounded cumulative counters; use a fresh run for precise sample/phase rates.')}
        $previousAppTime=$null;$previousAppCpu=$null;$appRateCount=0
        foreach($sample in $os){
            $time=Get-BenchFiniteNumber $sample.AppCpuReadMonotonicTicks 'app CPU timestamp'
            $cpu=Get-BenchFiniteNumber $sample.AppCpuTimeTicks 'app CPU clock'
            $elapsed=($time-$anchor)/$frequency
            if($sample.AppPid -ne $s.AppProcessId -or $cpu -lt 0 -or $time -le 0 -or
                $elapsed -lt -.05 -or $elapsed -gt $duration+.5 -or
                [Math]::Abs((Get-BenchFiniteNumber $sample.ElapsedS 'monitor elapsed time')-$elapsed) -gt .5){throw 'App CPU sample identity/window is inconsistent.'}
            if($null -ne $previousAppTime){
                $dt=($time-$previousAppTime)/$frequency
                if($dt -le .01 -or $dt -gt 2.5 -or $cpu -lt $previousAppCpu){throw 'App CPU counters regressed, duplicated or contain a coverage gap.'}
                $rate=Get-BenchFiniteNumber $sample.AppCpuCorePct 'app CPU rate'
                $expectedRate=($cpu-$previousAppCpu)/1e7/$dt*100
                if($counterRateVersion -eq 1){$expectedRate=[Math]::Round($expectedRate)}
                if([Math]::Abs($rate-$expectedRate) -gt .000001){throw 'App CPU sample rate differs from its cumulative counters.'}
                $appRateCount++
            } elseif(-not [string]::IsNullOrWhiteSpace([string]$sample.AppCpuCorePct)){throw 'First app CPU sample has no preceding counter for its claimed rate.'}
            $previousAppTime=$time;$previousAppCpu=$cpu
        }
        $appSpan=([double]$os[-1].AppCpuReadMonotonicTicks-[double]$os[0].AppCpuReadMonotonicTicks)/$frequency
        if($appSpan -lt $duration*.9){throw 'App CPU time span covers less than 90 percent of the requested interval.'}
        $appCpu=([double]$os[-1].AppCpuTimeTicks-[double]$os[0].AppCpuTimeTicks)/1e7/$appSpan*100
        $monitorDuration=Get-BenchFiniteNumber $s.DurationSeconds 'monitor duration'
        if($monitorDuration -le 0){throw 'Monitor duration must be positive.'}
        $appCoverage=[Math]::Min(100.0,100.0*$appSpan/$monitorDuration)
        if($s.Metrics.AppCpuWeightedCounterPairs -ne $os.Count -or $s.Metrics.AppCpuCorePct.Count -ne $appRateCount -or
            [Math]::Abs((Get-BenchFiniteNumber $s.Metrics.AppCpuCorePctTimeWeighted 'app CPU average')-$appCpu) -gt .000001 -or
            [Math]::Abs((Get-BenchFiniteNumber $s.Metrics.AppCpuWeightedCoverageSeconds 'app CPU coverage seconds')-$appSpan) -gt .000001 -or
            [Math]::Abs((Get-BenchFiniteNumber $s.Metrics.AppCpuWeightedCoveragePct 'app CPU coverage percent')-$appCoverage) -gt .05){throw 'Claimed app CPU average/coverage differs from raw observations.'}
        $previousTime=$null;$previousCpu=$null
        foreach($sample in $osValid){
            $time=Get-BenchFiniteNumber $sample.JavaCpuReadMonotonicTicks 'Windows CPU timestamp'
            $cpu=Get-BenchFiniteNumber $sample.JavaCpuTimeTicks 'Windows CPU clock'
            $elapsed=($time-$anchor)/$frequency
            if($sample.JavaPid -ne $a.JavaPid -or $sample.JavaStartUtcTicks -ne $a.JavaStartUtcTicks -or
                $sample.AppPid -ne $s.AppProcessId -or $elapsed -lt -.05 -or $elapsed -gt $duration+.5 -or $cpu -lt 0){throw 'Windows sample identity/window is inconsistent.'}
            if([Math]::Abs((Get-BenchFiniteNumber $sample.ElapsedS 'monitor elapsed time')-$elapsed) -gt .5){throw 'Monitor elapsed time disagrees with CPU timestamp.'}
            if($null -ne $previousTime -and ($time -le $previousTime -or ($time-$previousTime)/$frequency -gt 2.5 -or $cpu -lt $previousCpu)){throw 'Windows CPU samples regressed, duplicated or contain a coverage gap.'}
            foreach($memory in @('JavaPrivateMB','JavaWorkingMB')){if((Get-BenchFiniteNumber $sample.$memory $memory) -lt 0){throw 'Negative process memory.'}}
            $previousTime=$time;$previousCpu=$cpu
        }
        $osSpan=([double]$osValid[-1].JavaCpuReadMonotonicTicks-[double]$osValid[0].JavaCpuReadMonotonicTicks)/[Diagnostics.Stopwatch]::Frequency
        if($osSpan -lt $duration*.9){throw 'Windows CPU time span covers less than 90 percent of the requested interval.'}
        $osCpu=([double]$osValid[-1].JavaCpuTimeTicks-[double]$osValid[0].JavaCpuTimeTicks)/1e7/$osSpan*100
        $private=Get-BenchDistribution ($osValid | ForEach-Object {[double]$_.JavaPrivateMB})
        $resident=Get-BenchDistribution ($osValid | ForEach-Object {[double]$_.JavaWorkingMB})
        $committed=Get-BenchDistribution ($samples | ForEach-Object {$_.HeapCommittedBytes/1MB})
        if(-not $heapValid -or $resident.Mean -lt 64 -or $private.Mean -lt [Math]::Max(128.0,$committed.Mean*.5)) {throw 'Implausible Windows Java memory counters relative to the independently measured heap.'}
        if($jCpu -lt 0 -or $osCpu -lt 0 -or [Math]::Abs($jCpu-$osCpu) -gt [Math]::Max(3.0,.15*$jCpu)) {throw 'Windows CPU counters disagree with the JVM OS MXBean CPU clock.'}
        $tickTimes=@($samples | ForEach-Object {$_.ObservedTickMs})
        foreach($tick in $tickTimes){if((Get-BenchFiniteNumber $tick 'tick duration') -le 0){throw 'Invalid native tick duration.'}}
        foreach($sample in $samples){
            if($sample.JfrReady -isnot [bool] -or $sample.JfrClosed -isnot [bool] -or $sample.JfrReady -ne $true -or $sample.JfrClosed -ne $false){throw 'JFR recording was not live throughout measurement.'}
        }
        if($samples[-1].JfrFlushes -le $samples[0].JfrFlushes){throw 'JFR consumer never flushed during measurement.'}
        if(@($events | Where-Object {$_.Kind -eq 'RecordingReady' -and $_.GcPauseEvent -eq $true -and $_.AllocationEvent -eq $true -and $_.Pid -eq $a.JavaPid -and $_.EpochMs -le $a.MeasureStartEpochMs}).Count -ne 1){throw 'Actual JFR metadata readiness is missing.'}
        foreach($event in $events){if($event.Pid -ne $a.JavaPid){throw 'JFR/GC event belongs to another JVM.'}}
        if($tickTimes.Count -lt [int]($a.RequestedSeconds*10)){throw 'Native Minecraft JMX tick-duration coverage is missing/insufficient for this server version.'}
        $capability=@($events | Where-Object {$_.Kind -eq 'Capability' -and $_.Jfr -eq $true}).Count -gt 0
        if(-not $capability -or @($events | Where-Object {$_.Kind -eq 'JfrError'}).Count -gt 0){throw 'JVM GC pause recording was unavailable or failed.'}
        if(@($during | Where-Object {$_.Kind -eq 'SamplerError'}).Count -gt 0){throw 'JVM diagnostics reported errors during measurement.'}
        $pauses=@($events | Where-Object {$_.Kind -eq 'GCPause' -and $_.StartEpochMs -ge $a.MeasureStartEpochMs -and $_.StartEpochMs -le $a.MeasureEndEpochMs})
        $allocated=@($events | Where-Object {$_.Kind -eq 'AllocationSample' -and $_.StartEpochMs -ge $a.MeasureStartEpochMs -and $_.StartEpochMs -le $a.MeasureEndEpochMs})
        foreach($pause in $pauses){if((Get-BenchFiniteNumber $pause.DurationMs 'JFR pause duration') -lt 0){throw 'Negative JFR pause duration.'}}
        $allocationBytes=0.0;foreach($sample in $allocated){$weight=Get-BenchFiniteNumber $sample.EstimatedBytes 'JFR allocation weight';if($weight -lt 0){throw 'Negative allocation weight.'};$allocationBytes+=$weight}
        if($a.RealCommandHandler){
            if(-not (Test-BenchDistributionEqual $a.EndToEndMs @($ops | ForEach-Object {$_.HandlerCompletedMs-$_.ReceivedMs}))){throw 'IRC handler end-to-end distribution differs from raw timestamps.'}
            foreach($stage in @(
                @{Name='ReceiveToParse';From='ReceivedMs';To='ParsedMs'},@{Name='ParseToQueue';From='ParsedMs';To='QueuedMs'},
                @{Name='QueueToDispatch';From='QueuedMs';To='DispatchedMs'},@{Name='DispatchToSubmit';From='DispatchedMs';To='SubmittedMs'},
                @{Name='SubmitToHandler';From='SubmittedMs';To='HandlerCompletedMs'})){
                $observations=@($ops | ForEach-Object {$_.($stage.To)-$_.($stage.From)})
                if(-not (Test-BenchDistributionEqual $a.LocalIRCStagesMs.($stage.Name) $observations)){throw ('IRC stage distribution differs from raw timestamps: '+$stage.Name)}
            }
            $nightProbeTimes=@($ops | Where-Object {$_.Command -ceq '!night'} | ForEach-Object {$_.AckMs-$_.HandlerCompletedMs})
            if(-not (Test-BenchDistributionEqual $a.LocalIRCStagesMs.HandlerToNightProbe $nightProbeTimes)){throw 'Night verification distribution differs from raw timestamps.'}
        }
        $uiValues=New-Object 'System.Collections.Generic.List[double]';$rawTimeouts=0;$previousQueued=-1.0;$previousTimedOut=$false
        foreach($probe in @($uiTrace)){
            $queued=Get-BenchFiniteNumber $probe.QueuedMs 'dispatcher enqueue time'
            if($queued -lt 0 -or $queued -ge $duration*1000 -or $queued -le $previousQueued){throw 'Dispatcher trace timestamps are invalid.'}
            if($previousQueued -ge 0 -and $queued-$previousQueued -gt 3500){throw 'Dispatcher probe coverage gap exceeded 3.5 seconds.'}
            if($previousTimedOut -and $queued-$previousQueued -lt 1999){throw 'Dispatcher probe began before the prior deadline could expire.'}
            $previousQueued=$queued
            $previousTimedOut=$probe.Status -ceq 'TimedOut'
            if($previousTimedOut){$rawTimeouts++;if($null -ne $probe.LatencyMs){throw 'Censored UI timeout has a fabricated latency.'}}
            elseif($probe.Status -ceq 'Completed'){$delay=Get-BenchFiniteNumber $probe.LatencyMs 'dispatcher delay';if($delay -lt 0 -or $delay -gt $a.DispatcherDeadlineMs+50){throw 'Invalid dispatcher delay.'};$uiValues.Add($delay)}
            else{throw 'Unknown dispatcher probe status.'}
        }
        if($uiTrace.Count -lt 2 -or [double]$uiTrace[0].QueuedMs -gt 1500 -or
            [double]$uiTrace[-1].QueuedMs -lt $duration*1000-3500 -or
            ([double]$uiTrace[-1].QueuedMs-[double]$uiTrace[0].QueuedMs) -lt $duration*900){throw 'Dispatcher probes do not cover the measured interval.'}
        if($a.DispatcherDeadlineMs -ne 2000 -or @($uiTrace).Count -ne $a.DispatcherProbeAttempts -or $rawTimeouts -ne $a.DispatcherProbeTimeouts -or
            -not (Test-BenchDistributionEqual $a.DispatcherLatencyMs $uiValues.ToArray()) -or
            -not (Test-BenchDistributionEqual $a.CommandLatencyMs @($ops | ForEach-Object {$_.HandlerCompletedMs-$_.SubmittedMs}))){throw 'Claimed latency distributions/counts differ from raw observations.'}
        $appMetrics=Get-BenchAppMonitorMetrics $os
        if($s.ObservedPings -ne $appMetrics.UiObserved){throw 'WM_NULL summary count differs from observed samples.'}
        # A timed-out probe takes two seconds before the usual one-second delay.
        # Count that verified coverage, but do not infer latency for a timeout.
        $dispatcherCoverage=$uiTrace.Count+2*$rawTimeouts
        $measurements=($s.JavaTargetPid -eq $a.JavaPid -and $s.JavaTargetStartUtcTicks -eq $a.JavaStartUtcTicks -and
            $s.Metrics.AppCpuCorePct.Count -ge [int]($a.RequestedSeconds*.9) -and $s.Metrics.AppCpuWeightedCoveragePct -ge 90 -and
            $s.ObservedPings -ge [int]($a.RequestedSeconds*.9) -and $dispatcherCoverage -ge [int]($a.RequestedSeconds*.8))
        if(-not $measurements){$issues.Add('Required process/UI measurements did not cover the workload.')}
        $metrics=[pscustomobject]@{
            AppResidentMiB=$appMetrics.AppResidentMiB;AppPrivateMiB=$appMetrics.AppPrivateMiB
            UiPingMs=$appMetrics.UiPingMs;UiFailureRatePct=$appMetrics.UiFailureRatePct
            DispatcherTimeouts=$rawTimeouts;DispatcherAttempts=$uiTrace.Count
            DispatcherTimeoutRatePct=(100.0*$rawTimeouts/$uiTrace.Count)
            DispatcherLatencyMs=$(if($rawTimeouts -eq 0){Get-BenchDistribution $uiValues.ToArray()}else{$null})
            JavaCpuCorePctWindows=$osCpu;JavaCpuCorePctJvm=$jCpu;JavaPrivateMiB=$private;JavaResidentMiB=$resident
            HeapUsedMiB=(Get-BenchDistribution ($samples | ForEach-Object {$_.HeapUsedBytes/1MB}));HeapCommittedMiB=$committed
            HeapMaxMiB=($jLast.HeapMaxBytes/1MB);HeapUsedPctMax=(Get-BenchDistribution ($samples | ForEach-Object {100.0*$_.HeapUsedBytes/$_.HeapMaxBytes}))
            JvmSamples=$samples.Count;JvmCoverageSeconds=$span
            JavaGCCollections=($jLast.GcCount-$jFirst.GcCount);JavaGCCollectionsPerMinute=($jLast.GcCount-$jFirst.GcCount)*60/$span
            JavaGCCollectionTimeMs=($jLast.GcCollectionMs-$jFirst.GcCollectionMs)
            JavaGCPauseMs=(Get-BenchDistribution ($pauses | ForEach-Object {$_.DurationMs}));JavaLongPausesOver200Ms=@($pauses | Where-Object {$_.DurationMs -gt 200}).Count
            AllocationEstimatedMiBPerSecond=$(if($allocated.Count -gt 0){$allocationBytes/1MB/$a.ActualSeconds}else{$null})
            TPS=(Get-BenchDistribution $tickRates.ToArray());ObservedTickMs=(Get-BenchDistribution $tickTimes)
            ObservedTickOverruns50Ms=@($tickTimes | Where-Object {$_ -gt 50}).Count;LowTpsIntervals=@($tickRates | Where-Object {$_ -lt 18}).Count
            TickMethod='Minecraft JMX long[] nanoseconds; changed ring slots, not an exhaustive trace. TPS from acknowledged game-time deltas.'
        }
        $warnings.Add('Allocation is a low-rate JFR sample estimate, not exact allocated bytes. GC collection time and JFR stop-the-world pauses are separate.')
        if($a.SchemaVersion -eq 5) {
            $playerMetrics=Test-BenchPlayerEvidence $CaseDir $a $allOps
            $metrics | Add-Member -NotePropertyName Players -NotePropertyValue $playerMetrics
            $warnings.Add('Connected creative-flight player simulation was measured. No human client rendering, combat, mining or Twitch network traffic was measured. Node.js adds separate host CPU/memory load.')
        } else {$warnings.Add('Historical console-only case: no connected player or gameplay was measured.')}
    } catch {$issues.Add($_.Exception.Message);$measurements=$false}
    return [pscustomobject]@{SchemaVersion=1;Valid=($execution -and $delivered -and $processed -and $configuration -and $measurements -and $issues.Count -eq 0);
        ExecutionSucceeded=$execution;WorkloadDelivered=$delivered;MinecraftProcessed=$processed;ConfigurationApplied=$configuration;RequiredMeasurementsValid=$measurements;
        Issues=$issues.ToArray();Warnings=$warnings.ToArray();Metrics=$metrics}
}
function Write-BenchEvidenceManifest([string]$CaseDir) {
    $names=@('audit.json','operations.json','heartbeats.json','jvm-identity.json','jvm-samples.jsonl','jvm-events.jsonl','java-process-tree.json','validation.json','effective-server.properties.txt','chat-windows.json','dispatcher-probes.json')
    $a=Get-Content -LiteralPath (Join-Path $CaseDir 'audit.json') -Raw | ConvertFrom-Json
    if($a.SchemaVersion -eq 5){$names+=@('player-plan.json','player-process.json','player-events.jsonl','player-samples.json','player-summary.json','player-stderr.txt')}
    $lines=@();foreach($name in $names){$path=Join-Path $CaseDir $name;if(Test-Path -LiteralPath $path -PathType Leaf){$lines+=((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash+'  '+$name)}}
    [IO.File]::WriteAllLines((Join-Path $CaseDir 'evidence-sha256.txt'),[string[]]$lines)
}
function Test-BenchEvidenceManifest([string]$CaseDir,[string]$ExpectedHash) {
    $manifest=Join-Path $CaseDir 'evidence-sha256.txt'
    if($ExpectedHash -notmatch '^[A-Fa-f0-9]{64}$' -or (Get-FileHash -LiteralPath $manifest -Algorithm SHA256).Hash -ine $ExpectedHash){return $false}
    $seen=@{}
    foreach($line in [IO.File]::ReadAllLines($manifest)) {
        if($line -cnotmatch '^([A-Fa-f0-9]{64})  ([a-z0-9.-]+)$'){return $false}
        $hash=$Matches[1];$name=$Matches[2]
        if($seen.ContainsKey($name)){return $false};$seen[$name]=$true
        if((Get-FileHash -LiteralPath (Join-Path $CaseDir $name) -Algorithm SHA256).Hash -ine $hash){return $false}
    }
    foreach($required in @('audit.json','operations.json','heartbeats.json','jvm-identity.json','jvm-samples.jsonl','jvm-events.jsonl','java-process-tree.json','validation.json','effective-server.properties.txt','chat-windows.json','dispatcher-probes.json')){if(-not $seen.ContainsKey($required)){return $false}}
    $a=Get-Content -LiteralPath (Join-Path $CaseDir 'audit.json') -Raw | ConvertFrom-Json
    if($a.SchemaVersion -eq 5){foreach($name in @('player-plan.json','player-process.json','player-events.jsonl','player-samples.json','player-summary.json','player-stderr.txt')){if(-not $seen.ContainsKey($name)){return $false}}}
    return $true
}
function Assert-BenchBuildFingerprint([string]$SyntheticFolder,[string]$ToolRoot) {
    $published=Join-Path $SyntheticFolder 'app'
    $saved=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $SyntheticFolder 'instrumented-build-fingerprint.json') -Raw | ConvertFrom-Json
    $entries=New-Object 'System.Collections.Generic.List[string]'
    $prefix=[IO.Path]::GetFullPath($published).TrimEnd([char[]]@('\','/'))
    foreach($file in @(Get-ChildItem -LiteralPath $published -Recurse -File -ErrorAction Stop | Sort-Object FullName)) {
        $relative=$file.FullName.Substring($prefix.Length).TrimStart([char[]]@('\','/')).Replace('\','/').ToLowerInvariant()
        $entries.Add($relative+'|'+(Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash)
    }
    foreach($name in @('Run-SyntheticBench.ps1','TwitchCraftBench.ps1','BenchInjection.cs.txt','BenchDiagnostics.cs.txt','BenchAutoHeap.cs.txt','BenchUi.cs.txt','BenchEvidence.cs.txt','BenchLocalPath.cs.txt','BenchPlayers.cs.txt','BenchPlayers.cjs','package.json','package-lock.json','BenchPlayerValidation.ps1','Setup-Players.ps1','BenchJvmAgent.jar','BenchValidation.ps1','PLAYER-RUNTIME.sha256','PLAYER-RUNTIME-SOURCES.json')) {
        $entries.Add('harness/'+$name.ToLowerInvariant()+'|'+(Get-FileHash -LiteralPath (Join-Path $ToolRoot $name) -Algorithm SHA256).Hash)
    }
    if($saved.SchemaVersion -ne 1 -or ($saved.Files -join "`n") -cne ($entries.ToArray() -join "`n")) {
        throw 'Instrumented build/harness fingerprint mismatch. Rebuild a fresh isolated copy; do not mix changed instrumentation with saved results.'
    }
}
function Assert-BenchRuntimeFingerprint([string]$CaseDir,[string]$OutputFolder) {
    $identity=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'jvm-identity.json') -Raw | ConvertFrom-Json
    $tree=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'java-process-tree.json') -Raw | ConvertFrom-Json
    if([string]$tree[0].ExecutableSha256 -notmatch '^[A-Fa-f0-9]{64}$'){throw 'Actual JVM executable fingerprint is missing.'}
    $current=[ordered]@{JavaVersion=[string]$identity.JavaVersion;JavaHome=[string]$identity.JavaHome;ExecutableSha256=[string]$tree[0].ExecutableSha256}
    $path=Join-Path $OutputFolder 'java-runtime-fingerprint.json'
    if(Test-Path -LiteralPath $path){
        $old=Get-Content -Encoding UTF8 -LiteralPath $path -Raw | ConvertFrom-Json
        if($old.JavaVersion -cne $current.JavaVersion -or $old.JavaHome -ine $current.JavaHome -or $old.ExecutableSha256 -ine $current.ExecutableSha256){throw 'Actual JVM changed between cases/resume; start a fresh run rather than mix runtimes.'}
    } else {
        [IO.File]::WriteAllText($path+'.tmp',($current | ConvertTo-Json))
        [IO.File]::Move($path+'.tmp',$path)
    }
}
function Assert-BenchAgentPackage([string]$ToolRoot) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $jar=[IO.Compression.ZipFile]::OpenRead((Join-Path $ToolRoot 'BenchJvmAgent.jar'))
    try {
        $entry=$jar.GetEntry('bench-agent-source.sha256')
        if($null -eq $entry){throw 'Agent source fingerprint is missing; rebuild the JVM agent.'}
        $reader=[IO.StreamReader]::new($entry.Open())
        try{$expected=$reader.ReadToEnd().Trim()}finally{$reader.Dispose()}
        if($expected -ine (Get-FileHash -LiteralPath (Join-Path $ToolRoot 'BenchJvmAgent.java') -Algorithm SHA256).Hash){throw 'Agent JAR and Java source do not match; rebuild before running.'}
    } finally {$jar.Dispose()}
}

function Test-SavedSyntheticCase($Row, [string]$MatrixFolder) {
    # A saved ValidRun flag is NOT evidence that the underlying measurements
    # still exist and match this case. Treat damaged or missing evidence as
    # incomplete and retry this exact case with a fresh isolated process.
    try {
        if ($null -eq $Row -or $Row.ValidRun -ne 'True') { return $false }
        $duration=[int]$Row.RequestedSeconds
        if ($duration -le 0 -or $duration % 60 -ne 0) { return $false }
        $scenario='synth_'+$Row.Profile+'_'+$Row.Window+'_'+$Row.Workload+'_m'+($duration/60)+'_r'+$Row.Repeat
        $detail=[string]$Row.DetailFolder
        if ([string]::IsNullOrWhiteSpace($detail) -or -not (Test-Path -LiteralPath $detail -PathType Container)) { return $false }
        $summaryFile=Join-Path $detail 'summary.json'
        $samplesFile=Join-Path $detail 'samples.csv'
        $auditFile=Join-Path $MatrixFolder ($scenario+'.json')
        # A completed-case flag alone cannot prove that the original process
        # exited cleanly, or that detailed evidence has not changed since capture.
        # These hashes were written AFTER measurement, not during sampling.
        if ([string]$Row.ProcessExitCode -cne '0') { return $false }
        foreach ($field in @('SummarySha256','SamplesSha256','AuditSha256')) {
            $value=[string]$Row.$field
            if ($value -notmatch '^[A-Fa-f0-9]{64}$') { return $false }
        }
        if (-not (Test-Path -LiteralPath $summaryFile -PathType Leaf) -or
            -not (Test-Path -LiteralPath $samplesFile -PathType Leaf) -or
            -not (Test-Path -LiteralPath $auditFile -PathType Leaf)) { return $false }
        if ((Get-FileHash -LiteralPath $summaryFile -Algorithm SHA256).Hash -ine $Row.SummarySha256 -or
            (Get-FileHash -LiteralPath $samplesFile -Algorithm SHA256).Hash -ine $Row.SamplesSha256 -or
            (Get-FileHash -LiteralPath $auditFile -Algorithm SHA256).Hash -ine $Row.AuditSha256) { return $false }
        $s=Get-Content -LiteralPath $summaryFile -Raw | ConvertFrom-Json
        $a=Get-Content -LiteralPath $auditFile -Raw | ConvertFrom-Json
        if ($s.Type -ne 'Monitor' -or $s.Completion -ne 'Completed duration' -or
            $s.Scenario -cne $scenario -or $s.PhaseMode -ne 'Fixed' -or
            $s.WorkloadSource -ne 'Synthetic' -or
            $s.AppProcessId -le 0 -or $s.AppProcessStartUtcTicks -le 0 -or
            [int]$s.AppProcessId -ne [int]$Row.MonitoredProcessId -or
            [string]$s.AppProcessStartUtcTicks -cne [string]$Row.MonitoredProcessStartUtcTicks -or
            $s.SampleCount -lt $duration*0.83 -or
            $s.DurationSeconds -lt ($duration-2) -or
            $s.DurationSeconds -gt ($duration+10) -or
            [Math]::Abs([double]$a.ActualSeconds-$duration) -gt 1.5 -or
            $s.Metrics.AppCpuCorePct.Count -lt $duration*0.66 -or
            $s.Metrics.AppWorkingMB.Count -lt $duration*0.83 -or
            $s.ObservedPings -lt $duration*0.66 -or
            $null -eq $s.Metrics.AppCpuCorePctTimeWeighted -or
            $null -eq $s.Metrics.AppCpuWeightedCoveragePct -or
            [double]$s.Metrics.AppCpuWeightedCoveragePct -lt 90 -or
            $a.Profile -cne $Row.Profile -or $a.Workload -cne $Row.Workload -or
            $a.Window -cne $Row.Window -or [int]$a.RequestedSeconds -ne $duration -or
            $a.StatisticsPersistenceVerified -ne $true -or
            $a.UiFlushVerified -ne $true -or $a.StatisticsExceptions -ne 0 -or
            $a.MissedMinecraftLogs -ne 0 -or $a.MissedTwitchLogs -ne 0 -or
            $a.MissedStatisticsCalls -ne 0 -or
            ($Row.Workload -in @('Stress','Cycle','Burst','Roster') -and
                ($a.MinecraftLogs -lt (400*$duration*0.985) -or
                 $a.TwitchLogs -lt (200*$duration*0.985) -or
                 $a.StatisticsCalls -lt (5*$duration*0.985) -or
                 $a.ViewerRosterUpdates -lt ($duration-2) -or
                 $a.MaximumProducerLagSeconds -gt 0.75)) -or
            ($Row.Workload -in @('Protocol','Tokens','LargeTokens','Dispatcher','Queue','Rendering') -and
                ($a.DiagnosticOperations -le 0 -or $a.DiagnosticFailures -ne 0 -or
                 $a.DiagnosticTimedBatchCount -le 0 -or $a.DiagnosticSampledBatchCount -le 0 -or
                 $a.DiagnosticSampledBatchCount -gt 8192 -or
                 $a.DiagnosticSampledBatchCount -gt $a.DiagnosticTimedBatchCount)) -or
            ($Row.Workload -eq 'LargeTokens' -and $a.DiagnosticSeededViewerAccounts -ne 5000) -or
            ($Row.Workload -eq 'Rendering' -and $a.DiagnosticWpfRenderingCallbacks -lt 30) -or
            ($Row.Workload -eq 'Queue' -and
                ($a.QueueAccepted -le 0 -or $a.QueueRejected -le 0 -or
                 $a.QueueAccepted -ne $a.QueueCompleted -or
                 $null -eq $a.QueueDrainMilliseconds)) -or
            ($Row.Workload -eq 'Cycle' -and
                $a.CompletedWindowTransitions -lt ([Math]::Floor($duration/10.0)-1)) -or
            -not [string]::IsNullOrWhiteSpace([string]$a.Error)) { return $false }
        # Check that CSV still has the underlying measurement rows rather
        # than only a summary claiming that samples were captured.
        $sampleLines=0
        $reader=[IO.File]::OpenText($samplesFile)
        try {while ($null -ne $reader.ReadLine()) {$sampleLines++}}
        finally {$reader.Dispose()}
        # Monitor CSV contains one header and exactly SampleCount data rows;
        # extra unindexed samples are not evidence of the claimed run either.
        if ($sampleLines -ne ([int]$s.SampleCount+1) -or $sampleLines -lt $duration*0.83) { return $false }
        return $true
    } catch { return $false }
}

# Shared acceptance criteria for guided real-world cases and offline comparisons.
    function Test-BenchGuidedEvidence($Record, [int]$ExpectedMinutes) {
        try {
            if ($null -eq $Record -or $Record.ValidRun -ne 'True' -or
                [string]::IsNullOrWhiteSpace([string]$Record.ResultFolder)) { return $false }
            $declaredKey=[string]$Record.Profile+'_'+[string]$Record.DeclaredServerHeapGB+'GB_'+[string]$Record.DeclaredWorkload+'_rep'+[string]$Record.Repeat
            if ([string]$Record.Key -cne $declaredKey) { return $false }
            $resultDir=[string]$Record.ResultFolder
            $summaryPath=Join-Path $resultDir 'summary.json'
            $samplesPath=Join-Path $resultDir 'samples.csv'
            if (-not (Test-Path -LiteralPath $summaryPath -PathType Leaf) -or
                -not (Test-Path -LiteralPath $samplesPath -PathType Leaf)) { return $false }
            # Check cryptographic evidence, not only CSV line counts.
            if ([string]$Record.SummarySha256 -notmatch '^[A-Fa-f0-9]{64}$' -or
                [string]$Record.SamplesSha256 -notmatch '^[A-Fa-f0-9]{64}$' -or
                [string]$Record.ProcessStamp -notmatch '^[0-9]+_[0-9]+$' -or
                (Get-FileHash -LiteralPath $summaryPath -Algorithm SHA256).Hash -ine $Record.SummarySha256 -or
                (Get-FileHash -LiteralPath $samplesPath -Algorithm SHA256).Hash -ine $Record.SamplesSha256) { return $false }
            $s=Get-Content -LiteralPath $summaryPath -Raw | ConvertFrom-Json
            if ($s.Type -ne 'Monitor' -or $s.Completion -ne 'Completed duration' -or
                $s.Scenario -cne $Record.Key -or $s.PhaseMode -ne 'Fixed' -or
                $s.WorkloadSource -ne 'Manual' -or
                [string]::IsNullOrWhiteSpace([string]$s.Machine.Sha256) -or
                [string]$Record.BinaryFingerprint -notmatch '^[A-Fa-f0-9]{64}$' -or
                [string]$s.Machine.BinaryFingerprint -cne [string]$Record.BinaryFingerprint -or
                ($s.AppProcessId.ToString()+'_'+$s.AppProcessStartUtcTicks.ToString()) -cne [string]$Record.ProcessStamp -or
                ($s.JavaTargetPid.ToString()+'_'+$s.JavaTargetStartUtcTicks.ToString()) -cne [string]$Record.JavaStamp -or
                $s.SampleCount -lt $ExpectedMinutes*54 -or
                $s.DurationSeconds -lt ($ExpectedMinutes*60-3) -or
                $s.DurationSeconds -gt ($ExpectedMinutes*60+10) -or
                $s.Metrics.AppWorkingMB.Count -lt $ExpectedMinutes*54 -or
                $s.Metrics.AppCpuCorePct.Count -lt $ExpectedMinutes*48 -or
                $s.ObservedPings -lt $ExpectedMinutes*48 -or
                $s.Metrics.JavaWorkingMB.Count -lt $ExpectedMinutes*45 -or
                $s.Metrics.JavaCpuCorePct.Count -lt $ExpectedMinutes*40 -or
                $null -eq $s.Metrics.AppCpuCorePctTimeWeighted -or
                $null -eq $s.Metrics.AppCpuWeightedCoveragePct -or
                $s.Metrics.AppCpuWeightedCoveragePct -lt 90) { return $false }
            # Count every raw sample and retain only the final ten CSV records
            # in one streaming pass. Loading the entire CSV a second time for
            # the tail needlessly allocates thousands of objects on long runs.
            $tailLines=New-Object 'System.Collections.Generic.Queue[string]'
            $reader=[IO.File]::OpenText($samplesPath)
            try {
                $header=$reader.ReadLine()
                if ([string]::IsNullOrWhiteSpace($header)) { return $false }
                $lineCount=1
                while ($null -ne ($line=$reader.ReadLine())) {
                    $lineCount++
                    $tailLines.Enqueue($line)
                    if ($tailLines.Count -gt 10) { [void]$tailLines.Dequeue() }
                }
            } finally { $reader.Dispose() }
            if ($lineCount -ne ([int]$s.SampleCount+1)) { return $false }
            # A JVM that exits at the end cannot pass based only on earlier
            # readings, even when total sample coverage is high.
            $csvTail=@([string[]](@($header)+@($tailLines.ToArray())) | ConvertFrom-Csv)
            if (@($csvTail | Where-Object { [int]$_.JavaCount -gt 0 }).Count -lt 5) { return $false }
            # Five early readings are not enough if the JVM disappeared in the
            # final seconds. Allow brief sampler jitter, but require a Java
            # observation among the final three samples of the actual run.
            if (@($csvTail | Select-Object -Last 3 | Where-Object { [int]$_.JavaCount -gt 0 }).Count -eq 0) { return $false }
            return $true
        } catch { return $false }
    }
){throw 'Minecraft 26.1 is no longer supported by UltraBench. Select Minecraft 26.3 or 26.4.'}
    if($ServerJar){$ServerJar=[IO.Path]::GetFullPath($ServerJar)}
    if($Directory){$Directory=[IO.Path]::GetFullPath($Directory)}
    if($JavaExe){$JavaExe=[IO.Path]::GetFullPath($JavaExe)}
    # In-process stages receive the complete selection verified by the master.
    # They still check EULA, isolation, hashes and the actual JVM independently.
    if($Version -and $ServerJar -and $JavaExe -and $Directory -and -not $VerifyRuntime){
        return [pscustomobject]@{Directory=$Directory;Version=$Version;Jar=$ServerJar;Java=$JavaExe}
    }
    $defaultDirectory=''
    $server=$null
    if($env:APPDATA){
        $appFolder=Join-Path $env:APPDATA 'TwitchCraft'
        $defaultDirectory=Join-Path $appFolder 'MCServer'
        $configFile=Join-Path $appFolder 'config.json'
        if([IO.File]::Exists($configFile)){
            try {$server=Get-BenchConfigField ([IO.File]::ReadAllText($configFile) | ConvertFrom-Json) 'Server'}
            catch {Write-Warning 'TwitchCraft saved settings could not be read. Searching for an existing local server.'}
        }
    }
    $savedDirectory=Get-BenchLocalPath (Get-BenchConfigField $server 'ServerDirectory')
    $savedJar=Get-BenchLocalPath (Get-BenchConfigField $server 'JarPath')
    $preferredVersion=$Version
    if(-not $preferredVersion -and -not $Directory){$preferredVersion=Get-BenchConfigField $server 'MinecraftVersion'}
    $preferredVersion=$preferredVersion -replace '^(26\.\d+)\.0$','$1'
    $configuredJava=Get-BenchConfigField (Get-BenchConfigField $server 'Java') 'ExecutablePath'
    Add-Type -AssemblyName System.IO.Compression
    $folders=if($Directory){@($Directory)}
        elseif($ServerJar){@([IO.Path]::GetDirectoryName($ServerJar),$savedDirectory,$defaultDirectory)}
        else {Get-BenchServerSearchFolders $savedDirectory $savedJar $defaultDirectory}
    $eulaMissing=$null
    $jdkMissing=$null
    $javaByMajor=@{}
    foreach($folder in $folders | Where-Object {$_} | Select-Object -Unique){
        if(-not [IO.Directory]::Exists($folder)){continue}
        $jars=if($ServerJar){@($ServerJar)}
            else {
                if($savedJar -and [IO.Path]::GetDirectoryName($savedJar) -ieq $folder){$savedJar}
                Get-ChildItem -LiteralPath $folder -Filter '*.jar' -File -ErrorAction SilentlyContinue |
                    Where-Object {$_.Name -match '^(?:twitchcraft-server|minecraft[_-]server|server)(?:[-_.][\d.]+)?\.jar$'} |
                    Sort-Object Name | ForEach-Object {$_.FullName}
            }
        foreach($jar in $jars | Select-Object -Unique){
            if(-not [IO.File]::Exists($jar)){continue}
            $info=Get-BenchServerJarInfo $jar
            if(-not $info -or ($preferredVersion -and $info.Version -cne $preferredVersion)){continue}
            if(-not (Test-BenchAcceptedEula $folder)){
                if(-not $eulaMissing){$eulaMissing=Join-Path $folder 'eula.txt'}
                continue
            }
            if(-not $javaByMajor.ContainsKey($info.JavaMajor)){
                $javaByMajor[$info.JavaMajor]=if($JavaExe){Find-BenchJava $JavaExe $info.JavaMajor -Explicit}
                    else {Find-BenchJava $configuredJava $info.JavaMajor}
            }
            $java=$javaByMajor[$info.JavaMajor]
            if(-not $java){
                if(-not $jdkMissing){
                    $jdkMissing="Minecraft $($info.Version) at $jar needs the Windows x64 JDK $($info.JavaMajor)."
                    if($JavaExe){$jdkMissing+=" The selected Java executable did not pass its version and architecture check: $JavaExe"}
                    $jdkMissing+="`nThe server JAR and accepted EULA were found. Install JDK $($info.JavaMajor) using Oracle's Windows x64 Installer, then reopen UltraBench."
                }
                continue
            }
            Write-Host ("Minecraft $($info.Version) JAR: $jar") -ForegroundColor Cyan
            Write-Host ("Accepted EULA: "+(Join-Path $folder 'eula.txt')) -ForegroundColor Cyan
            Write-Host ("Java $($info.JavaMajor) x64: $java") -ForegroundColor Cyan
            return [pscustomobject]@{Directory=$folder;Version=$info.Version;Jar=$jar;Java=$java}
        }
    }
    if($jdkMissing){throw ($jdkMissing+"`nhttps://www.oracle.com/java/technologies/downloads/")}
    $reason=if($eulaMissing){"Minecraft server JAR found. An accepted Minecraft EULA is needed at $eulaMissing."}
        elseif($ServerJar){"The selected JAR could not be read as a Minecraft $Version server: $ServerJar"}
        elseif($preferredVersion){"No matching Minecraft $preferredVersion server JAR was found for the saved TwitchCraft version."}
        else {'No usable Minecraft server JAR was found in the setup locations.'}
    throw (Get-BenchServerSetupHelp $reason)
}
function Test-BenchHeapRowIdentity($Row,$audit,$summary) {
    try {
        if([string]$Row.Repeat -cnotmatch '^(?:[1-9]|[12][0-9]|30)$'){return $false}
        if(($audit.PhaseMode -ceq 'FourPhase' -or ($audit.LocalIRCPath -and -not $audit.ChatSpikeRecovery)) -and [string]$Row.Repeat -cne '1'){return $false}
        $key=if($audit.ChatSpikeRecovery){'ChatSpike_rep'+$Row.Repeat}elseif($audit.LocalIRCPath){'LOCAL_SYNTHETIC_IRC_PATH'}elseif($audit.PhaseMode -eq 'FourPhase'){'AUTOMATED_FOUR_PHASE_MINECRAFT'}else{$audit.Profile+'_'+$audit.HeapGB+'GB_'+$audit.Workload+'_rep'+$Row.Repeat}
        if($audit.SchemaVersion -eq 5){$key+='_P'+$audit.PlayerCount;if([string]$Row.PlayerCount -cne [string]$audit.PlayerCount){return $false}}
        return ($Row.Key -ceq $key -and $summary.Scenario -ceq $key -and $Row.Profile -ceq $audit.Profile -and
            [string]$Row.HeapGB -ceq [string]$audit.HeapGB -and $Row.Workload -ceq $audit.Workload -and
            [string]$Row.AppPid -ceq [string]$summary.AppProcessId -and [string]$Row.AppStartUtcTicks -ceq [string]$summary.AppProcessStartUtcTicks -and
            $Row.JavaStamp -ceq ([string]$audit.JavaPid+'_'+[string]$audit.JavaStartUtcTicks))
    } catch {return $false}
}
function Export-BenchCsvInvariant($Objects,[string]$Path) {
    $previous=[Threading.Thread]::CurrentThread.CurrentCulture
    try {
        [Threading.Thread]::CurrentThread.CurrentCulture=[Globalization.CultureInfo]::InvariantCulture
        $Objects | Export-Csv -LiteralPath $Path -NoTypeInformation -Encoding UTF8
    } finally {[Threading.Thread]::CurrentThread.CurrentCulture=$previous}
}
function Get-BenchMinecraftCases([int[]]$Counts,[int]$Repeats,[string]$Mode) {
    foreach($count in $Counts) {
        switch($Mode) {
            'FourPhase' {
                [pscustomobject]@{Key="AUTOMATED_FOUR_PHASE_MINECRAFT_P$count";Profile='Normal';HeapGB=4;Load='FourPhase';Repeat=1;PlayerCount=$count}
            }
            'LocalPath' {
                [pscustomobject]@{Key="LOCAL_SYNTHETIC_IRC_PATH_P$count";Profile='Normal';HeapGB=4;Load='Low';Repeat=1;PlayerCount=$count}
            }
            'ChatSpike' {
                foreach($repeat in 1..$Repeats) {
                    [pscustomobject]@{Key="ChatSpike_rep${repeat}_P$count";Profile='Normal';HeapGB=4;Load='ChatSpike';Repeat=$repeat;PlayerCount=$count}
                }
            }
            'HeapMatrix' {
                foreach($repeat in 1..$Repeats) {
                    foreach($profile in @('Minimum','LowResource','Normal','Maximum')) {
                        foreach($heap in @(2,4,8,16)) {
                            foreach($load in @('Low','Normal','Heavy')) {
                                [pscustomobject]@{Key="${profile}_${heap}GB_${load}_rep${repeat}_P$count";Profile=$profile;HeapGB=$heap;Load=$load;Repeat=$repeat;PlayerCount=$count}
                            }
                        }
                    }
                }
            }
            default {throw "Unknown Minecraft benchmark mode: $Mode"}
        }
    }
}

function Get-BenchAppMonitorMetrics($Samples) {
    $resident=New-Object 'System.Collections.Generic.List[double]'
    $private=New-Object 'System.Collections.Generic.List[double]'
    $ui=New-Object 'System.Collections.Generic.List[double]'
    $observed=0
    $unresponsive=0
    foreach($sample in $Samples) {
        foreach($counter in @(@{Name='AppWorkingBytes';Values=$resident},@{Name='AppPrivateBytes';Values=$private})) {
            $bytes=Get-BenchFiniteNumber $sample.($counter.Name) $counter.Name
            if($bytes -le 0 -or $bytes -ne [Math]::Floor($bytes)){throw 'Invalid raw TwitchCraft memory counter.'}
            $counter.Values.Add($bytes/1MB)
        }
        switch -CaseSensitive ([string]$sample.UiResponsive) {
            'True' {
                $observed++
                $ms=Get-BenchFiniteNumber $sample.UiPingMs 'WM_NULL response time'
                if($ms -lt 0){throw 'Negative WM_NULL response time.'}
                $ui.Add($ms)
            }
            'False' {$observed++;$unresponsive++}
            '' {}
            default {throw 'Unknown WM_NULL observation status.'}
        }
        if($sample.UiResponsive -cne 'True' -and -not [string]::IsNullOrWhiteSpace($sample.UiPingMs)){
            throw 'A timed-out or unavailable WM_NULL probe has a reported latency.'
        }
    }
    return [pscustomobject]@{
        AppResidentMiB=(Get-BenchDistribution $resident.ToArray())
        AppPrivateMiB=(Get-BenchDistribution $private.ToArray())
        UiPingMs=(Get-BenchDistribution $ui.ToArray())
        UiObserved=$observed;UiUnresponsive=$unresponsive
        UiFailureRatePct=$(if($observed){100.0*$unresponsive/$observed}else{$null})
    }
}

function Get-BenchDistribution($Values) {
    $v=[System.Collections.Generic.List[double]]::new()
    foreach($value in $Values){
        if($null -eq $value){continue}
        $number=[double]$value
        if(-not [double]::IsNaN($number) -and -not [double]::IsInfinity($number)){$v.Add($number)}
    }
    if ($v.Count -eq 0) {return [pscustomobject]@{Count=0;Mean=$null;P50=$null;P95=$null;P99=$null;Max=$null}}
    $v.Sort()
    $sum=0.0
    foreach($number in $v){$sum+=$number}
    return [pscustomobject]@{Count=$v.Count;Mean=($sum/$v.Count);P50=$v[[Math]::Max(0,[int][Math]::Ceiling($v.Count*.5)-1)];P95=$v[[Math]::Max(0,[int][Math]::Ceiling($v.Count*.95)-1)];P99=$v[[Math]::Max(0,[int][Math]::Ceiling($v.Count*.99)-1)];Max=$v[-1]}
}

function Get-BenchFiniteNumber($Value,[string]$Name) {
    if($Value -is [int] -or $Value -is [long]){return [double]$Value}
    if($Value -is [double]){
        if([double]::IsNaN($Value) -or [double]::IsInfinity($Value)){throw ('Non-finite '+$Name)}
        return $Value
    }
    if($null -eq $Value -or $Value -is [bool] -or $Value -is [array]){throw ('Missing/non-numeric '+$Name)}
    $number=0.0
    $numericText=if($Value -is [IFormattable]){$Value.ToString($null,[Globalization.CultureInfo]::InvariantCulture)}else{[string]$Value}
    if(-not [double]::TryParse($numericText,[Globalization.NumberStyles]::Float,[Globalization.CultureInfo]::InvariantCulture,[ref]$number) -or [double]::IsNaN($number) -or [double]::IsInfinity($number)){throw ('Non-finite '+$Name)}
    return $number
}
function Test-BenchDistributionEqual($Claim,$Values) {
    $actual=Get-BenchDistribution $Values
    if($Claim.Count -ne $actual.Count){return $false}
    foreach($field in @('Mean','P50','P95','P99','Max')) {
        if($null -eq $actual.$field){if($null -ne $Claim.$field){return $false};continue}
        if([Math]::Abs((Get-BenchFiniteNumber $Claim.$field $field)-$actual.$field) -gt 0.000001){return $false}
    }
    return $true
}
function Test-BenchIndexedHashes($Row) {
    try {
        foreach($part in @(@{Name='summary.json';Hash='SummarySha256';Path=(Join-Path $Row.MonitorFolder 'summary.json')},@{Name='samples.csv';Hash='SamplesSha256';Path=(Join-Path $Row.MonitorFolder 'samples.csv')},@{Name='audit.json';Hash='AuditSha256';Path=$Row.AuditPath})){
            $expected=[string]$Row.($part.Hash)
            if($expected -notmatch '^[0-9A-Fa-f]{64}$' -or (Get-FileHash -LiteralPath $part.Path -Algorithm SHA256).Hash -ine $expected){return $false}
        }
        if(-not (Test-BenchEvidenceManifest (Split-Path -Parent $Row.AuditPath) ([string]$Row.EvidenceManifestSha256))){return $false}
        $audit=Get-Content -Encoding UTF8 -LiteralPath $Row.AuditPath -Raw | ConvertFrom-Json
        $summary=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $Row.MonitorFolder 'summary.json') -Raw | ConvertFrom-Json
        $minutes=([double]$audit.RequestedSeconds)/60.0
        # Also enforce the original autoheap runner's monitor completeness rules.
        # Reporters and comparisons must not accept a row that the runner would
        # have rejected, even if its CSV index and hashed raw files agree.
        return ((Test-BenchHeapRowIdentity $Row $audit $summary) -and
            $minutes -ge 1 -and $minutes -le 30 -and
            $summary.Type -eq 'Monitor' -and $summary.Completion -eq 'Completed duration' -and
            $summary.WorkloadSource -eq 'Synthetic' -and $summary.PhaseMode -ceq $audit.PhaseMode -and
            $summary.DurationSeconds -ge ([double]$audit.RequestedSeconds-1) -and
            $summary.DurationSeconds -le ([double]$audit.RequestedSeconds+10) -and
            $summary.Metrics.JavaWorkingMB.Count -ge $minutes*50 -and
            $summary.Metrics.JavaCpuCorePct.Count -ge $minutes*45 -and
            $summary.Metrics.AppCpuCorePct.Count -ge $minutes*45)
    } catch {return $false}
}

# Report-only reuse within one runner invocation. Cached entries contain the
# small verdict/aggregate object, never raw traces. Every lookup still checks
# the indexed hashes and the complete raw evidence manifest.
function Get-BenchValidatorFingerprint([string]$ToolRoot) {
    return ((Get-FileHash -LiteralPath (Join-Path $ToolRoot 'BenchValidation.ps1') -Algorithm SHA256).Hash+'|'+
        (Get-FileHash -LiteralPath (Join-Path $ToolRoot 'BenchPlayerValidation.ps1') -Algorithm SHA256).Hash+'|'+
        $PSVersionTable.PSVersion.ToString()+'|'+[Environment]::Version.ToString()+'|'+[Diagnostics.Stopwatch]::Frequency)
}
function Get-BenchEvidenceCacheKey($Row) {
    return (([IO.Path]::GetFullPath([string]$Row.AuditPath))+'|'+([IO.Path]::GetFullPath([string]$Row.MonitorFolder))+'|'+
        [string]$Row.EvidenceManifestSha256+'|'+[string]$Row.SummarySha256+'|'+[string]$Row.SamplesSha256+'|'+[string]$Row.AuditSha256)
}
function Get-BenchReportEvidence($Row,$Cache,[string]$ValidatorFingerprint) {
    if(-not (Test-BenchIndexedHashes $Row)){return [pscustomobject]@{HashesValid=$false;Validation=$null;FromCache=$false}}
    $validation=$null;$cached=$false
    if($null -ne $Cache -and -not [string]::IsNullOrWhiteSpace($ValidatorFingerprint)){
        try {
            $key=Get-BenchEvidenceCacheKey $Row
            if($Cache.ContainsKey($key)){
                $entry=$Cache[$key]
                if($entry.ValidatorFingerprint -ceq $ValidatorFingerprint -and $entry.Validation.Valid -eq $true){
                    $validation=$entry.Validation;$cached=$true
                }
            }
        } catch { # A malformed/stale cache is only a miss, never failed evidence.
            $validation=$null;$cached=$false
        }
    }
    if($null -eq $validation){$validation=Test-BenchHeapEvidence (Split-Path -Parent $Row.AuditPath) $Row.MonitorFolder}
    return [pscustomobject]@{HashesValid=$true;Validation=$validation;FromCache=$cached}
}

function Read-BenchJsonLines([string]$Path) {
    # Stream long JVM trace files instead of materializing every raw line.
    # All nonblank JSON records are still parsed and validated by callers.
    $reader=[IO.File]::OpenText($Path)
    try {
        while ($null -ne ($line=$reader.ReadLine())) {
            if (-not [string]::IsNullOrWhiteSpace($line)) { ConvertFrom-Json -InputObject $line -ErrorAction Stop }
        }
    } finally { $reader.Dispose() }
}
function Read-BenchJsonArray([string]$Path) {
    $json=[IO.File]::ReadAllText($Path)
    if(-not $json.TrimStart().StartsWith('[')){throw ('Expected a JSON array: '+$Path)}
    $records=ConvertFrom-Json -InputObject $json -ErrorAction Stop
    # Windows PowerShell 5.1 emits the array as one pipeline object. Explicit
    # enumeration also handles PowerShell 7, singleton arrays and empty arrays.
    foreach($record in $records){$record}
}
function Confirm-BenchJvm([string]$CaseDir,[string]$Nonce,[int]$AppPid,[long]$AppStart,[string]$Jar,[int]$HeapGB) {
    $identity=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'jvm-identity.json') -Raw | ConvertFrom-Json
    if ($identity.Nonce -cne $Nonce -or $identity.SchemaVersion -ne 1) {throw 'JVM identity nonce/schema mismatch.'}
    $actual=Get-Process -Id ([int]$identity.Pid) -ErrorAction Stop
    $stamp=$actual.StartTime.ToUniversalTime().Ticks
    $createdMs=([DateTimeOffset]$actual.StartTime.ToUniversalTime()).ToUnixTimeMilliseconds()
    if ([Math]::Abs($createdMs-[long]$identity.StartEpochMs) -gt 10000) {throw 'JVM runtime start disagrees with Windows process creation.'}
    $all=@(Get-CimInstance Win32_Process -ErrorAction Stop)
    $byId=@{};foreach($item in $all) {$byId[[int]$item.ProcessId]=$item}
    $tree=New-Object 'System.Collections.Generic.List[object]'
    $id=[int]$identity.Pid; $found=$false; $childStart=[long]::MaxValue
    for($depth=0;$depth -lt 12;$depth++) {
        if (-not $byId.ContainsKey($id)) {throw 'JVM ancestor disappeared during identity verification.'}
        $item=$byId[$id];$p=Get-Process -Id $id -ErrorAction Stop
        $start=$p.StartTime.ToUniversalTime().Ticks
        if ($start -gt $childStart) {throw 'JVM ancestor PID was reused.'}
        $childStart=$start
        $imageHash=if($depth -eq 0){(Get-FileHash -LiteralPath ([string]$item.ExecutablePath) -Algorithm SHA256).Hash}else{''}
        $tree.Add([pscustomobject]@{Pid=$id;ParentPid=[int]$item.ParentProcessId;StartUtcTicks=$start;ExecutablePath=$item.ExecutablePath;ExecutableSha256=$imageHash;CommandLine=$item.CommandLine})
        if ($id -eq $AppPid) {if($start -ne $AppStart){throw 'Application PID was reused.'};$found=$true;break}
        $id=[int]$item.ParentProcessId
    }
    if (-not $found) {throw 'Actual JVM is not descended from this isolated TwitchCraft process.'}
    $cmd=[string]$byId[[int]$identity.Pid].CommandLine
    $args=@($identity.InputArguments)
    if ($args -cnotcontains '-Xms2G' -or $args -cnotcontains ('-Xmx'+$HeapGB+'G') -or
        $cmd -notmatch ('(?i)(?:^|[\s"])\-Xmx'+$HeapGB+'G(?:$|[\s"])') -or
        $cmd -notmatch '(?i)(?:^|[\s"])\-Xms2G(?:$|[\s"])' -or
        $cmd.IndexOf([IO.Path]::GetFullPath($Jar),[StringComparison]::OrdinalIgnoreCase) -lt 0 -or
        ([string]$identity.Command).IndexOf([IO.Path]::GetFullPath($Jar),[StringComparison]::OrdinalIgnoreCase) -lt 0) {
        throw 'Actual in-JVM arguments/Windows command line do not identify the requested disposable Minecraft JVM.'
    }
    $image=[string]$byId[[int]$identity.Pid].ExecutablePath
    $javaBin=Join-Path ([string]$identity.JavaHome) 'bin'
    if (-not ([string]::Equals($image,(Join-Path $javaBin 'java.exe'),[StringComparison]::OrdinalIgnoreCase) -or
        [string]::Equals($image,(Join-Path $javaBin 'javaw.exe'),[StringComparison]::OrdinalIgnoreCase))) {throw 'JVM executable does not agree with java.home.'}
    [IO.File]::WriteAllText((Join-Path $CaseDir 'java-process-tree.json'),(ConvertTo-Json -InputObject $tree.ToArray() -Depth 6))
    return [pscustomobject]@{Pid=[int]$identity.Pid;StartTicks=$stamp;CommandLine=$cmd}
}
function Test-BenchHeapEvidence([string]$CaseDir,[string]$MonitorDir) {
    $issues=New-Object 'System.Collections.Generic.List[string]'
    $warnings=New-Object 'System.Collections.Generic.List[string]'
    $execution=$false;$delivered=$false;$processed=$false;$configuration=$false;$measurements=$false
    $metrics=$null
    try {
        $a=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'audit.json') -Raw | ConvertFrom-Json
        $s=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $MonitorDir 'summary.json') -Raw | ConvertFrom-Json
        $identity=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'jvm-identity.json') -Raw | ConvertFrom-Json
        $tree=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'java-process-tree.json') -Raw | ConvertFrom-Json
        $allOps=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'operations.json') -Raw | ConvertFrom-Json
        $ops=@($allOps | Where-Object {$_.Kind -in @('Workload','LocalIRC')})
        $beats=@(Read-BenchJsonArray (Join-Path $CaseDir 'heartbeats.json') | Sort-Object AtMs)
        $allSamples=@(Read-BenchJsonLines (Join-Path $CaseDir 'jvm-samples.jsonl'))
        $samples=@($allSamples | Where-Object {$_.EpochMs -ge $a.MeasureStartEpochMs -and $_.EpochMs -le $a.MeasureEndEpochMs})
        $events=@(Read-BenchJsonLines (Join-Path $CaseDir 'jvm-events.jsonl'))
        $during=@($events | Where-Object {$_.EpochMs -ge $a.MeasureStartEpochMs -and $_.EpochMs -le $a.MeasureEndEpochMs})
        $os=@(Import-Csv -LiteralPath (Join-Path $MonitorDir 'samples.csv'))
        $registeredMix=@('!night','!troll','!help','!playerlist','!tokens','!tokenleaderboard','!tokenrank','!anvil')
        if($a.SchemaVersion -ne 5 -or $a.RealCommandHandler -ne $true -or $a.GameplayCommand -cne 'Mixed' -or
            $a.GameplayNightCost -le 0 -or $a.GameplayTrollCost -le 0 -or $a.GameplayAnvilCost -le 0 -or
            $a.AnvilInterval -ne 64 -or $a.BenchmarkViewerCount -ne 32 -or
            $a.DaytimeQuery -cnotin @('time query daytime','time query minecraft:day') -or
            @($a.CommandMix).Count -ne $registeredMix.Count){
            throw 'Only the documented real mixed-command workload is accepted; start a fresh run.'
        }
        for($mixIndex=0;$mixIndex -lt $registeredMix.Count;$mixIndex++){
            if($a.CommandMix[$mixIndex] -cne $registeredMix[$mixIndex]){
                throw 'Recorded command mix differs from the actual workload contract.'
            }
        }
        $sampleSchemas=@{}
        foreach($sample in $allSamples){
            $sampleSchema=1
            if($sample.PSObject.Properties.Name -contains 'SampleSchemaVersion'){
                $sampleSchema=Get-BenchFiniteNumber $sample.SampleSchemaVersion 'JVM sample schema'
                if($sampleSchema -ne 2){throw 'Unknown JVM sample schema.'}
                # JFR can deliver measured events during the post-window drain.
                # Check the entire trace, including startup and drain samples.
                if((Get-BenchFiniteNumber $sample.EventWriteFailures 'JVM event write failures') -ne 0){throw 'JVM diagnostic event writes failed; missing GC/JFR events cannot be treated as zero.'}
            }
            $sampleSchemas[[string]$sampleSchema]=$true
        }
        if($sampleSchemas.Count -ne 1){throw 'JVM sample schema changed or telemetry is missing.'}
        if($sampleSchemas.ContainsKey('1')){$warnings.Add('Legacy JVM telemetry has no event-write loss counter. JFR readiness is checked, but file-specific event write loss cannot be independently excluded. Use fresh captures for stronger GC/JFR evidence.')}
        if($a.Profile -cnotin @('Minimum','LowResource','Normal','Maximum') -or $a.HeapGB -notin @(2,4,8,16) -or
            $a.PhaseMode -cnotin @('Fixed','FourPhase') -or $a.LocalIRCPath -isnot [bool] -or $a.ChatSpikeRecovery -isnot [bool]){throw 'Invalid profile/heap/workload schema.'}
        $duration=Get-BenchFiniteNumber $a.RequestedSeconds 'requested duration'
        if($duration -lt 60 -or $duration -gt 1800 -or $duration -ne [Math]::Floor($duration)){throw 'Unsupported measured duration.'}
        if($a.PhaseMode -eq 'FourPhase'){
            if($duration -ne 1200 -or $a.Workload -cne 'FourPhase' -or $a.Profile -cne 'Normal' -or $a.HeapGB -ne 4 -or $a.LocalIRCPath){throw 'Invalid four-phase configuration.'}
        } elseif($a.Workload -cnotin @('Low','Normal','Heavy','ChatSpike')){throw 'Unknown fixed workload.'}
        if ($a.ChatSpikeRecovery -ne ($a.Workload -ceq 'ChatSpike')) {throw 'Chat spike workload flag does not match the experiment.'}
        if ($a.ChatSpikeRecovery -and ($a.Profile -cne 'Normal' -or $a.HeapGB -ne 4 -or $duration -ne 120 -or -not $a.LocalIRCPath)) {throw 'Invalid chat spike experiment configuration.'}
        if($a.LocalIRCPath -and -not $a.ChatSpikeRecovery -and ($a.Profile -cne 'Normal' -or $a.HeapGB -ne 4 -or $a.Workload -cne 'Low')){throw 'Local IRC test is not the specified separate scenario.'}
        if(-not $a.LocalIRCPath -and -not $a.ChatSpikeRecovery -and $a.Workload -ceq 'Low' -and $a.Profile -cnotin @('Minimum','LowResource','Normal','Maximum')){throw 'Unexpected profile.'}
        $frequency=Get-BenchFiniteNumber $a.MonotonicFrequency 'clock frequency'
        $anchor=Get-BenchFiniteNumber $a.MeasureStartTimestamp 'measurement start clock'
        if($frequency -ne [Diagnostics.Stopwatch]::Frequency -or $s.MonotonicFrequency -ne $frequency -or $anchor -le 0 -or
            $s.MeasureStartTimestamp -ne $a.MeasureStartTimestamp -or $s.MeasureStartEpochMs -ne $a.MeasureStartEpochMs){throw 'Workload/monitor measurement clocks do not agree.'}
        if([Math]::Abs(($a.MeasureEndEpochMs-$a.MeasureStartEpochMs)-1000*(Get-BenchFiniteNumber $a.ActualSeconds 'actual duration')) -gt 2){throw 'Measured wall-clock window does not match monotonic duration.'}
        $chatTrace=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'chat-windows.json') -Raw | ConvertFrom-Json
        $uiTrace=@(Read-BenchJsonArray (Join-Path $CaseDir 'dispatcher-probes.json'))
        $execution=($a.SchemaVersion -in @(4,5) -and $a.ServerReady -eq $true -and $a.Failures -eq 0 -and
            $a.ShutdownGraceful -eq $true -and $a.JavaExitCode -eq 0 -and
            [string]::IsNullOrWhiteSpace([string]$a.Error) -and $s.Completion -eq 'Completed duration' -and
            $a.ActualSeconds -ge $a.RequestedSeconds -and $a.ActualSeconds -le ($a.RequestedSeconds+.5))
        if (-not $execution) {$issues.Add('Execution/readiness/duration or cleanup failed.')}
        $expected=if($a.ChatSpikeRecovery){320}elseif($a.PhaseMode -eq 'FourPhase'){3720}else{[int]$a.RequestedSeconds * $(if($a.Workload -eq 'Low'){1}elseif($a.Workload -eq 'Normal'){2}else{8})}
        $expectedChat=if($a.ChatSpikeRecovery){3240}elseif($a.PhaseMode -eq 'FourPhase'){44400}else{[int]$a.RequestedSeconds * $(if($a.Workload -eq 'Low'){1}elseif($a.Workload -eq 'Normal'){20}else{100})}
        $unique=@{};$badDelivery=0;$badProcessing=0
        $rate=if($a.Workload -eq 'Low'){1}elseif($a.Workload -eq 'Normal'){2}else{8}
        $chatRate=if($a.Workload -eq 'Low'){1}elseif($a.Workload -eq 'Normal'){20}else{100}
        $ops=@($ops | Sort-Object ScheduledMs)
        $verificationOps=@($allOps | Where-Object {$_.Kind -ceq 'Verification'})
        $verificationById=@{}
        foreach($verify in $verificationOps){
            if([string]$verify.ID -cnotmatch '^tcb[1-9][0-9]*$' -or $verificationById.ContainsKey([string]$verify.ID)){$badProcessing++}
            $verificationById[[string]$verify.ID]=$verify
            if($verify.TimeBasis -cne 'Measured' -or $verify.Command -cne $a.DaytimeQuery -or $verify.Status -cne 'Executed' -or
                (Get-BenchFiniteNumber $verify.Result 'server verification') -lt 0 -or $verify.Result -ge 24000 -or
                (Get-BenchFiniteNumber $verify.SubmittedMs 'verification submitted') -gt (Get-BenchFiniteNumber $verify.WrittenMs 'verification written') -or
                $verify.AckMs -lt $verify.SubmittedMs -or $verify.AckMs -gt $duration*1000){$badProcessing++}
        }
        $linkedVerification=@{}
        $expectedVerifications=0
        $expectedTokenSpend=0
        $expectedPerViewer=[int[]]::new([int]$a.BenchmarkViewerCount)
        $chargeMethod=if($a.PSObject.Properties.Name -contains 'ChargeObservationMethod'){[string]$a.ChargeObservationMethod}else{''}
        $paidObserver=$chargeMethod -ceq 'PaidCommitObserver-v1'
        if($chargeMethod -and -not $paidObserver){throw 'Unknown token-charge measurement method.'}
        for($index=0;$index -lt $ops.Count;$index++) {
            $op=$ops[$index]
            if([string]$op.ID -cnotmatch '^tcb[1-9][0-9]*$' -or $unique.ContainsKey([string]$op.ID)){$badDelivery++};$unique[[string]$op.ID]=$true
            $due=if($a.ChatSpikeRecovery){
                $cycle=[int][Math]::Floor($index / 80);$position=$index % 80
                if($position -lt 30){(30000.0*$cycle)+($position*500.0)}
                elseif($position -lt 70){(30000.0*$cycle)+15000+(($position-30)*125.0)}
                else{(30000.0*$cycle)+20000+(($position-70)*1000.0)}
            }elseif($a.PhaseMode -eq 'FourPhase'){if($index -lt 840){240000+$index*500.0}else{660000+($index-840)*125.0}}else{$index*1000.0/$rate}
            $scheduled=Get-BenchFiniteNumber $op.ScheduledMs 'scheduled command time'
            $attempt=Get-BenchFiniteNumber $op.AttemptMs 'command attempt time'
            $submitted=Get-BenchFiniteNumber $op.SubmittedMs 'command submission time'
            $written=Get-BenchFiniteNumber $op.WrittenMs 'handler completion/write time'
            $handler=Get-BenchFiniteNumber $op.HandlerCompletedMs 'handler completion time'
            $latency=Get-BenchFiniteNumber $op.LatencyMs 'registered handler latency'
            $expectedKind=if($a.LocalIRCPath){'LocalIRC'}else{'Workload'}
            $expectedCommand=if($index%$a.AnvilInterval -eq ($a.AnvilInterval-1)){'!anvil'}else{$registeredMix[$index%($registeredMix.Count-1)]}
            $expectedCharge=if($expectedCommand -ceq '!night'){$a.GameplayNightCost}elseif($expectedCommand -ceq '!troll'){$a.GameplayTrollCost}elseif($expectedCommand -ceq '!anvil'){$a.GameplayAnvilCost}else{0}
            $expectedViewer='benchviewer'+(($index%$a.BenchmarkViewerCount)+1).ToString('00')
            $expectedTokenSpend+=$expectedCharge
            $expectedPerViewer[$index%$a.BenchmarkViewerCount]+=$expectedCharge
            if($paidObserver -and $op.TokenChargeEvents -ne $(if($expectedCharge -gt 0){1}else{0})){$badProcessing++}
            if($op.TimeBasis -cne 'Measured' -or $op.Kind -cne $expectedKind -or $op.Command -cne $expectedCommand -or
                $op.Viewer -cne $expectedViewer -or $op.HandlerSucceeded -isnot [bool] -or $op.HandlerSucceeded -ne $true -or
                [Math]::Abs($scheduled-$due) -gt .001 -or $attempt -lt $due-.001 -or $submitted -lt $attempt -or
                $written -ne $handler -or $written -lt $submitted -or
                $written-$due -gt 250 -or $written -ge $duration*1000 -or $written -lt 0){$badDelivery++}
            if($a.PhaseMode -eq 'FourPhase' -and (($index -lt 840 -and $written -ge 660000) -or $written -ge 1020000)){$badDelivery++}
            if ($op.Status -cne 'Executed' -or $op.Result -ne 1 -or
                [Math]::Abs($latency-($handler-$submitted)) -gt .000001 -or
                (Get-BenchFiniteNumber $op.TokensCharged 'paid tokens') -ne $expectedCharge){$badProcessing++}
            $verificationId=[string]$op.VerificationId
            if($expectedCommand -ceq '!night'){
                $expectedVerifications++
                $ack=Get-BenchFiniteNumber $op.AckMs 'night verification acknowledgment'
                if(-not $verificationById.ContainsKey($verificationId) -or $linkedVerification.ContainsKey($verificationId)){$badProcessing++}
                else {
                    $linkedVerification[$verificationId]=$true
                    $verification=$verificationById[$verificationId]
                    if($ack -ne (Get-BenchFiniteNumber $verification.AckMs 'verification ack') -or
                        (Get-BenchFiniteNumber $verification.SubmittedMs 'verification submitted') -lt $handler -or
                        $ack -lt $handler -or $ack -gt $duration*1000 -or
                        [Math]::Abs((Get-BenchFiniteNumber $op.VerificationLatencyMs 'night verification latency')-($ack-$handler)) -gt .000001 -or
                        $verification.Result -lt 13000 -or $verification.Result -ge 14000){$badProcessing++}
                }
            } elseif ($verificationId.Length -ne 0 -or $null -ne $op.AckMs -or $null -ne $op.VerificationLatencyMs){$badProcessing++}
            if($a.RealCommandHandler){
                $stages=@($attempt,(Get-BenchFiniteNumber $op.ReceivedMs 'IRC receive time'),(Get-BenchFiniteNumber $op.ParsedMs 'IRC parse time'),(Get-BenchFiniteNumber $op.QueuedMs 'IRC queue time'),(Get-BenchFiniteNumber $op.DispatchedMs 'IRC dispatch time'),$submitted,$handler)
                for($stage=1;$stage -lt $stages.Count;$stage++){if($stages[$stage] -lt $stages[$stage-1]){$badProcessing++}}
                if([Math]::Abs((Get-BenchFiniteNumber $op.EndToEndMs 'IRC-to-handler latency')-($handler-$stages[1])) -gt .000001){$badProcessing++}
            }
        }
        if(@($allOps | Where-Object {$_.Kind -cnotin @('Setup','Heartbeat','Boundary','Workload','LocalIRC','Verification','PlayerSetup','PlayerProbe')}).Count){$badDelivery++}
        if($verificationOps.Count -ne $expectedVerifications -or $linkedVerification.Count -ne $expectedVerifications -or
            $a.ExpectedGameplayTokenSpend -ne $expectedTokenSpend -or
            (Get-BenchFiniteNumber $a.InitialGameplayTokens 'initial gameplay tokens') -
            (Get-BenchFiniteNumber $a.FinalGameplayTokens 'final gameplay tokens') -ne $expectedTokenSpend){$badProcessing++}
        if($paidObserver){
            $initialViewer=@($a.InitialViewerBalances)
            $finalViewer=@($a.FinalViewerBalances)
            if($initialViewer.Count -ne $a.BenchmarkViewerCount -or $finalViewer.Count -ne $a.BenchmarkViewerCount){
                throw 'Native observer lacks complete per-viewer token evidence.'
            }
            $startTotal=0.0;$endTotal=0.0
            for($viewerIndex=0;$viewerIndex -lt $a.BenchmarkViewerCount;$viewerIndex++){
                $before=Get-BenchFiniteNumber $initialViewer[$viewerIndex] 'initial viewer tokens'
                $after=Get-BenchFiniteNumber $finalViewer[$viewerIndex] 'final viewer tokens'
                if($before -lt 0 -or $after -lt 0 -or $before-$after -ne $expectedPerViewer[$viewerIndex]){$badProcessing++}
                $startTotal+=$before;$endTotal+=$after
            }
            if($startTotal -ne $a.InitialGameplayTokens -or $endTotal -ne $a.FinalGameplayTokens){$badProcessing++}
        }
        if(@($chatTrace).Count -ne $duration){$badDelivery++}
        $chatTotal=0;$chatLate=0
        for($second=0;$second -lt @($chatTrace).Count;$second++){
            $window=$chatTrace[$second]
            $needed=if($a.ChatSpikeRecovery){$part=$second % 30;if($part -lt 15){20}elseif($part -lt 20){100}else{1}}elseif($a.PhaseMode -eq 'FourPhase'){if($second -lt 240 -or $second -ge 1020){0}elseif($second -lt 660){20}else{100}}else{$chatRate}
            if($window.Second -ne $second -or $window.Count -ne $needed){$badDelivery++}
            $chatTotal+=$window.Count;$chatLate+=$window.LateCount
            if($needed -eq 0){if($null -ne $window.FirstMs -or $null -ne $window.LastMs -or $window.LateCount -ne 0){$badDelivery++};continue}
            $first=Get-BenchFiniteNumber $window.FirstMs 'first chat time';$last=Get-BenchFiniteNumber $window.LastMs 'last chat time'
            $minimum=Get-BenchFiniteNumber $window.MinLatenessMs 'minimum chat lateness';$maximum=Get-BenchFiniteNumber $window.MaxLatenessMs 'maximum chat lateness'
            if($a.PhaseMode -eq 'FourPhase' -and (($second -lt 660 -and $last -ge 660000) -or $last -ge 1020000)){$badDelivery++}
            if($minimum -lt -.001 -or $maximum -lt $minimum -or $maximum -gt 250 -or $first -lt $second*1000-.001 -or
                $last -lt ($second*1000+($needed-1)*1000.0/$needed)-.001 -or $last -lt $first -or
                $last -gt ($second+1)*1000+250 -or $last -ge $duration*1000 -or $window.LateCount -ne 0){$badDelivery++}
        }
        if($chatTotal -ne $expectedChat -or $chatLate -ne $a.MissedChatDeadlines){$badDelivery++}
        $delivered=($ops.Count -eq $expected -and $badDelivery -eq 0 -and $a.ExpectedConsoleCommands -eq $expected -and
            $a.ExpectedSyntheticChatLines -eq $expectedChat -and $a.SyntheticChatLines -eq $expectedChat -and
            $a.ScheduledCommands -eq $expected -and $a.AttemptedCommands -eq $expected -and $a.WrittenCommands -eq $expected -and
            $a.MissedDeadlines -eq 0 -and $a.MissedChatDeadlines -eq 0)
        if(-not $delivered){$issues.Add('Workload scheduling/write/chat count, interval or deadline check failed.')}
        $tickRates=New-Object 'System.Collections.Generic.List[double]';$tickGaps=0
        foreach($beat in $beats){
            $at=Get-BenchFiniteNumber $beat.AtMs 'heartbeat acknowledgment time'
            $gameTick=Get-BenchFiniteNumber $beat.GameTick 'heartbeat game tick'
            if($beat.Status -cne 'Executed' -or $at -lt 0 -or $at -gt $duration*1000+2500 -or
                $gameTick -lt 0 -or $gameTick -ne [Math]::Floor($gameTick)){$tickGaps++}
        }
        for($i=1;$i -lt $beats.Count;$i++) {
            $dt=([double]$beats[$i].AtMs-[double]$beats[$i-1].AtMs)/1000
            $ticks=[double]$beats[$i].GameTick-[double]$beats[$i-1].GameTick
            if($dt -le 0 -or $dt -gt 2.5 -or $ticks -le 0 -or $beats[$i].Status -ne 'Executed') {$tickGaps++;continue}
            $tickRates.Add($ticks/$dt)
        }
        $processed=($delivered -and $badProcessing -eq 0 -and $a.ExecutedCommands -eq $expected -and $a.ConsoleCommands -eq $expected -and
            $a.FailedCommands -eq 0 -and $a.TimedOutCommands -eq 0 -and $a.PendingCommands -eq 0 -and
            $a.PauseLines -eq 0 -and $a.ForcedChunkVerified -eq $true -and
            $beats.Count -ge [int]($a.RequestedSeconds*.8) -and $tickGaps -eq 0 -and
            $beats[0].AtMs -le 1500 -and $beats[-1].AtMs -ge ($a.RequestedSeconds-1)*1000)
        if(-not $processed){$issues.Add('Minecraft acknowledgment/ticking/forced-chunk coverage failed or a pause was detected.')}
        $heapValid=$true
        foreach($j in $samples) {
            foreach($field in @('EpochMs','MonotonicNs','ProcessCpuNs','GcCount','GcCollectionMs','HeapUsedBytes','HeapCommittedBytes','HeapMaxBytes','JfrFlushes')){
                if((Get-BenchFiniteNumber $j.$field ('JVM '+$field)) -lt 0){throw ('Negative JVM '+$field)}
            }
            if($j.GcCount -lt 0 -or $j.GcCollectionMs -lt 0 -or $j.ProcessCpuNs -lt 0){throw 'Required JVM CPU/GC counters are undefined; missing data is not zero.'}
            if ($j.Pid -ne $a.JavaPid -or $j.HeapUsedBytes -lt 0 -or $j.HeapUsedBytes -gt $j.HeapCommittedBytes -or
                $j.HeapCommittedBytes -gt $j.HeapMaxBytes -or $j.HeapMaxBytes -lt ($a.HeapGB*1GB*.98) -or
                $j.HeapMaxBytes -gt ($a.HeapGB*1GB*1.02) -or $j.HeapCommittedBytes -lt (2GB*.98)) {$heapValid=$false}
        }
        $requestedView=if($a.Profile -eq 'Minimum'){2}elseif($a.Profile -eq 'Maximum'){32}else{12}
        $requestedSim=if($a.Profile -eq 'Minimum'){2}elseif($a.Profile -eq 'Maximum'){32}else{10}
        $effective=@{}
        foreach($line in [IO.File]::ReadAllLines((Join-Path $CaseDir 'effective-server.properties.txt'))){
            if($line -match '^(view-distance|simulation-distance)=([0-9]+)$'){
                if($effective.ContainsKey($Matches[1])){throw 'Duplicate effective server property.'}
                $effective[$Matches[1]]=[int]$Matches[2]
            }
        }
        $configProof=($a.RequestedMinHeapGB -eq 2 -and $a.RequestedViewDistance -eq $requestedView -and $a.RequestedSimulationDistance -eq $requestedSim -and
            $a.RequestedLowResourceMode -eq ($a.Profile -in @('Minimum','LowResource')) -and
            $effective.Count -eq 2 -and $effective['view-distance'] -ge 1 -and $effective['view-distance'] -le 32 -and
            $effective['simulation-distance'] -ge 1 -and $effective['simulation-distance'] -le 32 -and
            $a.EffectiveViewDistance -eq $effective['view-distance'] -and $a.EffectiveSimulationDistance -eq $effective['simulation-distance'])
        $configuration=($configProof -and $a.StartupPropertiesVerified -eq $true -and $heapValid -and $identity.Pid -eq $a.JavaPid -and
            @($identity.InputArguments) -ccontains '-Xms2G' -and @($identity.InputArguments) -ccontains ('-Xmx'+$a.HeapGB+'G') -and
            $null -ne $a.EffectiveViewDistance -and $null -ne $a.EffectiveSimulationDistance -and
            $tree.Count -ge 2 -and $tree[0].Pid -eq $a.JavaPid -and $tree[0].StartUtcTicks -eq $a.JavaStartUtcTicks -and
            $tree[-1].Pid -eq $s.AppProcessId -and $tree[-1].StartUtcTicks -eq $s.AppProcessStartUtcTicks)
        if(-not $configuration){$issues.Add('Actual JVM heap/identity/effective server settings were not independently established.')}
        if ($a.EffectiveViewDistance -ne $a.RequestedViewDistance -or $a.EffectiveSimulationDistance -ne $a.RequestedSimulationDistance) {$warnings.Add('Minecraft clamped or changed the requested chunk distances; compare both requested and effective values.')}
        if($samples.Count -lt [int]($a.RequestedSeconds*.9)){throw 'Insufficient in-JVM telemetry coverage.'}
        if(@($samples | Where-Object {$_.Pid -ne $a.JavaPid}).Count -gt 0){throw 'JVM telemetry identity mismatch.'}
        $jFirst=$samples[0];$jLast=$samples[-1]
        $span=([double]$jLast.MonotonicNs-$jFirst.MonotonicNs)/1e9
        if($span -lt ($a.RequestedSeconds*.9)){throw 'JVM CPU/heap time coverage below 90 percent.'}
        for($i=1;$i -lt $samples.Count;$i++){
            $monoMs=([double]$samples[$i].MonotonicNs-$samples[$i-1].MonotonicNs)/1e6
            $wallMs=[double]$samples[$i].EpochMs-$samples[$i-1].EpochMs
            if($monoMs -le 0 -or $monoMs -gt 2500){throw 'In-JVM monotonic telemetry gap exceeded 2.5 seconds or regressed.'}
            if($samples[$i].ProcessCpuNs -lt $samples[$i-1].ProcessCpuNs -or $samples[$i].GcCount -lt $samples[$i-1].GcCount -or $samples[$i].GcCollectionMs -lt $samples[$i-1].GcCollectionMs){throw 'Cumulative JVM CPU/GC counters regressed.'}
            if([Math]::Abs($wallMs-$monoMs) -gt 500){throw 'Wall clock changed during measurement; event/window alignment is unreliable.'}
            $wallSpanMs=[double]$samples[$i].EpochMs-$jFirst.EpochMs
            $monoSpanMs=([double]$samples[$i].MonotonicNs-$jFirst.MonotonicNs)/1e6
            if([Math]::Abs($wallSpanMs-$monoSpanMs) -gt 500){throw 'Cumulative wall/monotonic clock drift exceeded 500 ms; event/window alignment is unreliable.'}
        }
        $jCpu=([double]$jLast.ProcessCpuNs-$jFirst.ProcessCpuNs)/1e9/$span*100
        $osValid=@($os | Where-Object { -not [string]::IsNullOrWhiteSpace($_.JavaCpuTimeTicks) -and $_.JavaCount -eq '1' -and $_.JavaMetricsComplete -eq 'True'})
        if($osValid.Count -lt [int]($a.RequestedSeconds*.9)){throw 'Windows Java counter coverage below 90 percent.'}
        if($os.Count -ne $s.SampleCount){throw 'Monitor sample count differs from its CSV.'}
        # Independently derive the app average from every raw counter, just as
        # Java CPU is checked below. A claimed summary is not counter evidence.
        $counterRateVersion=1
        if($s.PSObject.Properties.Name -contains 'ProcessCounterRateVersion'){
            $counterRateVersion=Get-BenchFiniteNumber $s.ProcessCounterRateVersion 'process counter rate version'
            if($counterRateVersion -notin @(1,2)){throw 'Unknown process counter rate version.'}
        }
        if($counterRateVersion -eq 1){$warnings.Add('Legacy process CPU and I/O sample rates were rounded to whole numbers. The app CPU time-weighted average is independently recomputed from unrounded cumulative counters; use a fresh run for precise sample/phase rates.')}
        $previousAppTime=$null;$previousAppCpu=$null;$appRateCount=0
        foreach($sample in $os){
            $time=Get-BenchFiniteNumber $sample.AppCpuReadMonotonicTicks 'app CPU timestamp'
            $cpu=Get-BenchFiniteNumber $sample.AppCpuTimeTicks 'app CPU clock'
            $elapsed=($time-$anchor)/$frequency
            if($sample.AppPid -ne $s.AppProcessId -or $cpu -lt 0 -or $time -le 0 -or
                $elapsed -lt -.05 -or $elapsed -gt $duration+.5 -or
                [Math]::Abs((Get-BenchFiniteNumber $sample.ElapsedS 'monitor elapsed time')-$elapsed) -gt .5){throw 'App CPU sample identity/window is inconsistent.'}
            if($null -ne $previousAppTime){
                $dt=($time-$previousAppTime)/$frequency
                if($dt -le .01 -or $dt -gt 2.5 -or $cpu -lt $previousAppCpu){throw 'App CPU counters regressed, duplicated or contain a coverage gap.'}
                $rate=Get-BenchFiniteNumber $sample.AppCpuCorePct 'app CPU rate'
                $expectedRate=($cpu-$previousAppCpu)/1e7/$dt*100
                if($counterRateVersion -eq 1){$expectedRate=[Math]::Round($expectedRate)}
                if([Math]::Abs($rate-$expectedRate) -gt .000001){throw 'App CPU sample rate differs from its cumulative counters.'}
                $appRateCount++
            } elseif(-not [string]::IsNullOrWhiteSpace([string]$sample.AppCpuCorePct)){throw 'First app CPU sample has no preceding counter for its claimed rate.'}
            $previousAppTime=$time;$previousAppCpu=$cpu
        }
        $appSpan=([double]$os[-1].AppCpuReadMonotonicTicks-[double]$os[0].AppCpuReadMonotonicTicks)/$frequency
        if($appSpan -lt $duration*.9){throw 'App CPU time span covers less than 90 percent of the requested interval.'}
        $appCpu=([double]$os[-1].AppCpuTimeTicks-[double]$os[0].AppCpuTimeTicks)/1e7/$appSpan*100
        $monitorDuration=Get-BenchFiniteNumber $s.DurationSeconds 'monitor duration'
        if($monitorDuration -le 0){throw 'Monitor duration must be positive.'}
        $appCoverage=[Math]::Min(100.0,100.0*$appSpan/$monitorDuration)
        if($s.Metrics.AppCpuWeightedCounterPairs -ne $os.Count -or $s.Metrics.AppCpuCorePct.Count -ne $appRateCount -or
            [Math]::Abs((Get-BenchFiniteNumber $s.Metrics.AppCpuCorePctTimeWeighted 'app CPU average')-$appCpu) -gt .000001 -or
            [Math]::Abs((Get-BenchFiniteNumber $s.Metrics.AppCpuWeightedCoverageSeconds 'app CPU coverage seconds')-$appSpan) -gt .000001 -or
            [Math]::Abs((Get-BenchFiniteNumber $s.Metrics.AppCpuWeightedCoveragePct 'app CPU coverage percent')-$appCoverage) -gt .05){throw 'Claimed app CPU average/coverage differs from raw observations.'}
        $previousTime=$null;$previousCpu=$null
        foreach($sample in $osValid){
            $time=Get-BenchFiniteNumber $sample.JavaCpuReadMonotonicTicks 'Windows CPU timestamp'
            $cpu=Get-BenchFiniteNumber $sample.JavaCpuTimeTicks 'Windows CPU clock'
            $elapsed=($time-$anchor)/$frequency
            if($sample.JavaPid -ne $a.JavaPid -or $sample.JavaStartUtcTicks -ne $a.JavaStartUtcTicks -or
                $sample.AppPid -ne $s.AppProcessId -or $elapsed -lt -.05 -or $elapsed -gt $duration+.5 -or $cpu -lt 0){throw 'Windows sample identity/window is inconsistent.'}
            if([Math]::Abs((Get-BenchFiniteNumber $sample.ElapsedS 'monitor elapsed time')-$elapsed) -gt .5){throw 'Monitor elapsed time disagrees with CPU timestamp.'}
            if($null -ne $previousTime -and ($time -le $previousTime -or ($time-$previousTime)/$frequency -gt 2.5 -or $cpu -lt $previousCpu)){throw 'Windows CPU samples regressed, duplicated or contain a coverage gap.'}
            foreach($memory in @('JavaPrivateMB','JavaWorkingMB')){if((Get-BenchFiniteNumber $sample.$memory $memory) -lt 0){throw 'Negative process memory.'}}
            $previousTime=$time;$previousCpu=$cpu
        }
        $osSpan=([double]$osValid[-1].JavaCpuReadMonotonicTicks-[double]$osValid[0].JavaCpuReadMonotonicTicks)/[Diagnostics.Stopwatch]::Frequency
        if($osSpan -lt $duration*.9){throw 'Windows CPU time span covers less than 90 percent of the requested interval.'}
        $osCpu=([double]$osValid[-1].JavaCpuTimeTicks-[double]$osValid[0].JavaCpuTimeTicks)/1e7/$osSpan*100
        $private=Get-BenchDistribution ($osValid | ForEach-Object {[double]$_.JavaPrivateMB})
        $resident=Get-BenchDistribution ($osValid | ForEach-Object {[double]$_.JavaWorkingMB})
        $committed=Get-BenchDistribution ($samples | ForEach-Object {$_.HeapCommittedBytes/1MB})
        if(-not $heapValid -or $resident.Mean -lt 64 -or $private.Mean -lt [Math]::Max(128.0,$committed.Mean*.5)) {throw 'Implausible Windows Java memory counters relative to the independently measured heap.'}
        if($jCpu -lt 0 -or $osCpu -lt 0 -or [Math]::Abs($jCpu-$osCpu) -gt [Math]::Max(3.0,.15*$jCpu)) {throw 'Windows CPU counters disagree with the JVM OS MXBean CPU clock.'}
        $tickTimes=@($samples | ForEach-Object {$_.ObservedTickMs})
        foreach($tick in $tickTimes){if((Get-BenchFiniteNumber $tick 'tick duration') -le 0){throw 'Invalid native tick duration.'}}
        foreach($sample in $samples){
            if($sample.JfrReady -isnot [bool] -or $sample.JfrClosed -isnot [bool] -or $sample.JfrReady -ne $true -or $sample.JfrClosed -ne $false){throw 'JFR recording was not live throughout measurement.'}
        }
        if($samples[-1].JfrFlushes -le $samples[0].JfrFlushes){throw 'JFR consumer never flushed during measurement.'}
        if(@($events | Where-Object {$_.Kind -eq 'RecordingReady' -and $_.GcPauseEvent -eq $true -and $_.AllocationEvent -eq $true -and $_.Pid -eq $a.JavaPid -and $_.EpochMs -le $a.MeasureStartEpochMs}).Count -ne 1){throw 'Actual JFR metadata readiness is missing.'}
        foreach($event in $events){if($event.Pid -ne $a.JavaPid){throw 'JFR/GC event belongs to another JVM.'}}
        if($tickTimes.Count -lt [int]($a.RequestedSeconds*10)){throw 'Native Minecraft JMX tick-duration coverage is missing/insufficient for this server version.'}
        $capability=@($events | Where-Object {$_.Kind -eq 'Capability' -and $_.Jfr -eq $true}).Count -gt 0
        if(-not $capability -or @($events | Where-Object {$_.Kind -eq 'JfrError'}).Count -gt 0){throw 'JVM GC pause recording was unavailable or failed.'}
        if(@($during | Where-Object {$_.Kind -eq 'SamplerError'}).Count -gt 0){throw 'JVM diagnostics reported errors during measurement.'}
        $pauses=@($events | Where-Object {$_.Kind -eq 'GCPause' -and $_.StartEpochMs -ge $a.MeasureStartEpochMs -and $_.StartEpochMs -le $a.MeasureEndEpochMs})
        $allocated=@($events | Where-Object {$_.Kind -eq 'AllocationSample' -and $_.StartEpochMs -ge $a.MeasureStartEpochMs -and $_.StartEpochMs -le $a.MeasureEndEpochMs})
        foreach($pause in $pauses){if((Get-BenchFiniteNumber $pause.DurationMs 'JFR pause duration') -lt 0){throw 'Negative JFR pause duration.'}}
        $allocationBytes=0.0;foreach($sample in $allocated){$weight=Get-BenchFiniteNumber $sample.EstimatedBytes 'JFR allocation weight';if($weight -lt 0){throw 'Negative allocation weight.'};$allocationBytes+=$weight}
        if($a.RealCommandHandler){
            if(-not (Test-BenchDistributionEqual $a.EndToEndMs @($ops | ForEach-Object {$_.HandlerCompletedMs-$_.ReceivedMs}))){throw 'IRC handler end-to-end distribution differs from raw timestamps.'}
            foreach($stage in @(
                @{Name='ReceiveToParse';From='ReceivedMs';To='ParsedMs'},@{Name='ParseToQueue';From='ParsedMs';To='QueuedMs'},
                @{Name='QueueToDispatch';From='QueuedMs';To='DispatchedMs'},@{Name='DispatchToSubmit';From='DispatchedMs';To='SubmittedMs'},
                @{Name='SubmitToHandler';From='SubmittedMs';To='HandlerCompletedMs'})){
                $observations=@($ops | ForEach-Object {$_.($stage.To)-$_.($stage.From)})
                if(-not (Test-BenchDistributionEqual $a.LocalIRCStagesMs.($stage.Name) $observations)){throw ('IRC stage distribution differs from raw timestamps: '+$stage.Name)}
            }
            $nightProbeTimes=@($ops | Where-Object {$_.Command -ceq '!night'} | ForEach-Object {$_.AckMs-$_.HandlerCompletedMs})
            if(-not (Test-BenchDistributionEqual $a.LocalIRCStagesMs.HandlerToNightProbe $nightProbeTimes)){throw 'Night verification distribution differs from raw timestamps.'}
        }
        $uiValues=New-Object 'System.Collections.Generic.List[double]';$rawTimeouts=0;$previousQueued=-1.0;$previousTimedOut=$false
        foreach($probe in @($uiTrace)){
            $queued=Get-BenchFiniteNumber $probe.QueuedMs 'dispatcher enqueue time'
            if($queued -lt 0 -or $queued -ge $duration*1000 -or $queued -le $previousQueued){throw 'Dispatcher trace timestamps are invalid.'}
            if($previousQueued -ge 0 -and $queued-$previousQueued -gt 3500){throw 'Dispatcher probe coverage gap exceeded 3.5 seconds.'}
            if($previousTimedOut -and $queued-$previousQueued -lt 1999){throw 'Dispatcher probe began before the prior deadline could expire.'}
            $previousQueued=$queued
            $previousTimedOut=$probe.Status -ceq 'TimedOut'
            if($previousTimedOut){$rawTimeouts++;if($null -ne $probe.LatencyMs){throw 'Censored UI timeout has a fabricated latency.'}}
            elseif($probe.Status -ceq 'Completed'){$delay=Get-BenchFiniteNumber $probe.LatencyMs 'dispatcher delay';if($delay -lt 0 -or $delay -gt $a.DispatcherDeadlineMs+50){throw 'Invalid dispatcher delay.'};$uiValues.Add($delay)}
            else{throw 'Unknown dispatcher probe status.'}
        }
        if($uiTrace.Count -lt 2 -or [double]$uiTrace[0].QueuedMs -gt 1500 -or
            [double]$uiTrace[-1].QueuedMs -lt $duration*1000-3500 -or
            ([double]$uiTrace[-1].QueuedMs-[double]$uiTrace[0].QueuedMs) -lt $duration*900){throw 'Dispatcher probes do not cover the measured interval.'}
        if($a.DispatcherDeadlineMs -ne 2000 -or @($uiTrace).Count -ne $a.DispatcherProbeAttempts -or $rawTimeouts -ne $a.DispatcherProbeTimeouts -or
            -not (Test-BenchDistributionEqual $a.DispatcherLatencyMs $uiValues.ToArray()) -or
            -not (Test-BenchDistributionEqual $a.CommandLatencyMs @($ops | ForEach-Object {$_.HandlerCompletedMs-$_.SubmittedMs}))){throw 'Claimed latency distributions/counts differ from raw observations.'}
        $appMetrics=Get-BenchAppMonitorMetrics $os
        if($s.ObservedPings -ne $appMetrics.UiObserved){throw 'WM_NULL summary count differs from observed samples.'}
        # A timed-out probe takes two seconds before the usual one-second delay.
        # Count that verified coverage, but do not infer latency for a timeout.
        $dispatcherCoverage=$uiTrace.Count+2*$rawTimeouts
        $measurements=($s.JavaTargetPid -eq $a.JavaPid -and $s.JavaTargetStartUtcTicks -eq $a.JavaStartUtcTicks -and
            $s.Metrics.AppCpuCorePct.Count -ge [int]($a.RequestedSeconds*.9) -and $s.Metrics.AppCpuWeightedCoveragePct -ge 90 -and
            $s.ObservedPings -ge [int]($a.RequestedSeconds*.9) -and $dispatcherCoverage -ge [int]($a.RequestedSeconds*.8))
        if(-not $measurements){$issues.Add('Required process/UI measurements did not cover the workload.')}
        $metrics=[pscustomobject]@{
            AppResidentMiB=$appMetrics.AppResidentMiB;AppPrivateMiB=$appMetrics.AppPrivateMiB
            UiPingMs=$appMetrics.UiPingMs;UiFailureRatePct=$appMetrics.UiFailureRatePct
            DispatcherTimeouts=$rawTimeouts;DispatcherAttempts=$uiTrace.Count
            DispatcherTimeoutRatePct=(100.0*$rawTimeouts/$uiTrace.Count)
            DispatcherLatencyMs=$(if($rawTimeouts -eq 0){Get-BenchDistribution $uiValues.ToArray()}else{$null})
            JavaCpuCorePctWindows=$osCpu;JavaCpuCorePctJvm=$jCpu;JavaPrivateMiB=$private;JavaResidentMiB=$resident
            HeapUsedMiB=(Get-BenchDistribution ($samples | ForEach-Object {$_.HeapUsedBytes/1MB}));HeapCommittedMiB=$committed
            HeapMaxMiB=($jLast.HeapMaxBytes/1MB);HeapUsedPctMax=(Get-BenchDistribution ($samples | ForEach-Object {100.0*$_.HeapUsedBytes/$_.HeapMaxBytes}))
            JvmSamples=$samples.Count;JvmCoverageSeconds=$span
            JavaGCCollections=($jLast.GcCount-$jFirst.GcCount);JavaGCCollectionsPerMinute=($jLast.GcCount-$jFirst.GcCount)*60/$span
            JavaGCCollectionTimeMs=($jLast.GcCollectionMs-$jFirst.GcCollectionMs)
            JavaGCPauseMs=(Get-BenchDistribution ($pauses | ForEach-Object {$_.DurationMs}));JavaLongPausesOver200Ms=@($pauses | Where-Object {$_.DurationMs -gt 200}).Count
            AllocationEstimatedMiBPerSecond=$(if($allocated.Count -gt 0){$allocationBytes/1MB/$a.ActualSeconds}else{$null})
            TPS=(Get-BenchDistribution $tickRates.ToArray());ObservedTickMs=(Get-BenchDistribution $tickTimes)
            ObservedTickOverruns50Ms=@($tickTimes | Where-Object {$_ -gt 50}).Count;LowTpsIntervals=@($tickRates | Where-Object {$_ -lt 18}).Count
            TickMethod='Minecraft JMX long[] nanoseconds; changed ring slots, not an exhaustive trace. TPS from acknowledged game-time deltas.'
        }
        $warnings.Add('Allocation is a low-rate JFR sample estimate, not exact allocated bytes. GC collection time and JFR stop-the-world pauses are separate.')
        if($a.SchemaVersion -eq 5) {
            $playerMetrics=Test-BenchPlayerEvidence $CaseDir $a $allOps
            $metrics | Add-Member -NotePropertyName Players -NotePropertyValue $playerMetrics
            $warnings.Add('Connected creative-flight player simulation was measured. No human client rendering, combat, mining or Twitch network traffic was measured. Node.js adds separate host CPU/memory load.')
        } else {$warnings.Add('Historical console-only case: no connected player or gameplay was measured.')}
    } catch {$issues.Add($_.Exception.Message);$measurements=$false}
    return [pscustomobject]@{SchemaVersion=1;Valid=($execution -and $delivered -and $processed -and $configuration -and $measurements -and $issues.Count -eq 0);
        ExecutionSucceeded=$execution;WorkloadDelivered=$delivered;MinecraftProcessed=$processed;ConfigurationApplied=$configuration;RequiredMeasurementsValid=$measurements;
        Issues=$issues.ToArray();Warnings=$warnings.ToArray();Metrics=$metrics}
}
function Write-BenchEvidenceManifest([string]$CaseDir) {
    $names=@('audit.json','operations.json','heartbeats.json','jvm-identity.json','jvm-samples.jsonl','jvm-events.jsonl','java-process-tree.json','validation.json','effective-server.properties.txt','chat-windows.json','dispatcher-probes.json')
    $a=Get-Content -LiteralPath (Join-Path $CaseDir 'audit.json') -Raw | ConvertFrom-Json
    if($a.SchemaVersion -eq 5){$names+=@('player-plan.json','player-process.json','player-events.jsonl','player-samples.json','player-summary.json','player-stderr.txt')}
    $lines=@();foreach($name in $names){$path=Join-Path $CaseDir $name;if(Test-Path -LiteralPath $path -PathType Leaf){$lines+=((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash+'  '+$name)}}
    [IO.File]::WriteAllLines((Join-Path $CaseDir 'evidence-sha256.txt'),[string[]]$lines)
}
function Test-BenchEvidenceManifest([string]$CaseDir,[string]$ExpectedHash) {
    $manifest=Join-Path $CaseDir 'evidence-sha256.txt'
    if($ExpectedHash -notmatch '^[A-Fa-f0-9]{64}$' -or (Get-FileHash -LiteralPath $manifest -Algorithm SHA256).Hash -ine $ExpectedHash){return $false}
    $seen=@{}
    foreach($line in [IO.File]::ReadAllLines($manifest)) {
        if($line -cnotmatch '^([A-Fa-f0-9]{64})  ([a-z0-9.-]+)$'){return $false}
        $hash=$Matches[1];$name=$Matches[2]
        if($seen.ContainsKey($name)){return $false};$seen[$name]=$true
        if((Get-FileHash -LiteralPath (Join-Path $CaseDir $name) -Algorithm SHA256).Hash -ine $hash){return $false}
    }
    foreach($required in @('audit.json','operations.json','heartbeats.json','jvm-identity.json','jvm-samples.jsonl','jvm-events.jsonl','java-process-tree.json','validation.json','effective-server.properties.txt','chat-windows.json','dispatcher-probes.json')){if(-not $seen.ContainsKey($required)){return $false}}
    $a=Get-Content -LiteralPath (Join-Path $CaseDir 'audit.json') -Raw | ConvertFrom-Json
    if($a.SchemaVersion -eq 5){foreach($name in @('player-plan.json','player-process.json','player-events.jsonl','player-samples.json','player-summary.json','player-stderr.txt')){if(-not $seen.ContainsKey($name)){return $false}}}
    return $true
}
function Assert-BenchBuildFingerprint([string]$SyntheticFolder,[string]$ToolRoot) {
    $published=Join-Path $SyntheticFolder 'app'
    $saved=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $SyntheticFolder 'instrumented-build-fingerprint.json') -Raw | ConvertFrom-Json
    $entries=New-Object 'System.Collections.Generic.List[string]'
    $prefix=[IO.Path]::GetFullPath($published).TrimEnd([char[]]@('\','/'))
    foreach($file in @(Get-ChildItem -LiteralPath $published -Recurse -File -ErrorAction Stop | Sort-Object FullName)) {
        $relative=$file.FullName.Substring($prefix.Length).TrimStart([char[]]@('\','/')).Replace('\','/').ToLowerInvariant()
        $entries.Add($relative+'|'+(Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash)
    }
    foreach($name in @('Run-SyntheticBench.ps1','TwitchCraftBench.ps1','BenchInjection.cs.txt','BenchDiagnostics.cs.txt','BenchAutoHeap.cs.txt','BenchUi.cs.txt','BenchEvidence.cs.txt','BenchLocalPath.cs.txt','BenchPlayers.cs.txt','BenchPlayers.cjs','package.json','package-lock.json','BenchPlayerValidation.ps1','Setup-Players.ps1','BenchJvmAgent.jar','BenchValidation.ps1','PLAYER-RUNTIME.sha256','PLAYER-RUNTIME-SOURCES.json')) {
        $entries.Add('harness/'+$name.ToLowerInvariant()+'|'+(Get-FileHash -LiteralPath (Join-Path $ToolRoot $name) -Algorithm SHA256).Hash)
    }
    if($saved.SchemaVersion -ne 1 -or ($saved.Files -join "`n") -cne ($entries.ToArray() -join "`n")) {
        throw 'Instrumented build/harness fingerprint mismatch. Rebuild a fresh isolated copy; do not mix changed instrumentation with saved results.'
    }
}
function Assert-BenchRuntimeFingerprint([string]$CaseDir,[string]$OutputFolder) {
    $identity=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'jvm-identity.json') -Raw | ConvertFrom-Json
    $tree=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'java-process-tree.json') -Raw | ConvertFrom-Json
    if([string]$tree[0].ExecutableSha256 -notmatch '^[A-Fa-f0-9]{64}$'){throw 'Actual JVM executable fingerprint is missing.'}
    $current=[ordered]@{JavaVersion=[string]$identity.JavaVersion;JavaHome=[string]$identity.JavaHome;ExecutableSha256=[string]$tree[0].ExecutableSha256}
    $path=Join-Path $OutputFolder 'java-runtime-fingerprint.json'
    if(Test-Path -LiteralPath $path){
        $old=Get-Content -Encoding UTF8 -LiteralPath $path -Raw | ConvertFrom-Json
        if($old.JavaVersion -cne $current.JavaVersion -or $old.JavaHome -ine $current.JavaHome -or $old.ExecutableSha256 -ine $current.ExecutableSha256){throw 'Actual JVM changed between cases/resume; start a fresh run rather than mix runtimes.'}
    } else {
        [IO.File]::WriteAllText($path+'.tmp',($current | ConvertTo-Json))
        [IO.File]::Move($path+'.tmp',$path)
    }
}
function Assert-BenchAgentPackage([string]$ToolRoot) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $jar=[IO.Compression.ZipFile]::OpenRead((Join-Path $ToolRoot 'BenchJvmAgent.jar'))
    try {
        $entry=$jar.GetEntry('bench-agent-source.sha256')
        if($null -eq $entry){throw 'Agent source fingerprint is missing; rebuild the JVM agent.'}
        $reader=[IO.StreamReader]::new($entry.Open())
        try{$expected=$reader.ReadToEnd().Trim()}finally{$reader.Dispose()}
        if($expected -ine (Get-FileHash -LiteralPath (Join-Path $ToolRoot 'BenchJvmAgent.java') -Algorithm SHA256).Hash){throw 'Agent JAR and Java source do not match; rebuild before running.'}
    } finally {$jar.Dispose()}
}

function Test-SavedSyntheticCase($Row, [string]$MatrixFolder) {
    # A saved ValidRun flag is NOT evidence that the underlying measurements
    # still exist and match this case. Treat damaged or missing evidence as
    # incomplete and retry this exact case with a fresh isolated process.
    try {
        if ($null -eq $Row -or $Row.ValidRun -ne 'True') { return $false }
        $duration=[int]$Row.RequestedSeconds
        if ($duration -le 0 -or $duration % 60 -ne 0) { return $false }
        $scenario='synth_'+$Row.Profile+'_'+$Row.Window+'_'+$Row.Workload+'_m'+($duration/60)+'_r'+$Row.Repeat
        $detail=[string]$Row.DetailFolder
        if ([string]::IsNullOrWhiteSpace($detail) -or -not (Test-Path -LiteralPath $detail -PathType Container)) { return $false }
        $summaryFile=Join-Path $detail 'summary.json'
        $samplesFile=Join-Path $detail 'samples.csv'
        $auditFile=Join-Path $MatrixFolder ($scenario+'.json')
        # A completed-case flag alone cannot prove that the original process
        # exited cleanly, or that detailed evidence has not changed since capture.
        # These hashes were written AFTER measurement, not during sampling.
        if ([string]$Row.ProcessExitCode -cne '0') { return $false }
        foreach ($field in @('SummarySha256','SamplesSha256','AuditSha256')) {
            $value=[string]$Row.$field
            if ($value -notmatch '^[A-Fa-f0-9]{64}$') { return $false }
        }
        if (-not (Test-Path -LiteralPath $summaryFile -PathType Leaf) -or
            -not (Test-Path -LiteralPath $samplesFile -PathType Leaf) -or
            -not (Test-Path -LiteralPath $auditFile -PathType Leaf)) { return $false }
        if ((Get-FileHash -LiteralPath $summaryFile -Algorithm SHA256).Hash -ine $Row.SummarySha256 -or
            (Get-FileHash -LiteralPath $samplesFile -Algorithm SHA256).Hash -ine $Row.SamplesSha256 -or
            (Get-FileHash -LiteralPath $auditFile -Algorithm SHA256).Hash -ine $Row.AuditSha256) { return $false }
        $s=Get-Content -LiteralPath $summaryFile -Raw | ConvertFrom-Json
        $a=Get-Content -LiteralPath $auditFile -Raw | ConvertFrom-Json
        if ($s.Type -ne 'Monitor' -or $s.Completion -ne 'Completed duration' -or
            $s.Scenario -cne $scenario -or $s.PhaseMode -ne 'Fixed' -or
            $s.WorkloadSource -ne 'Synthetic' -or
            $s.AppProcessId -le 0 -or $s.AppProcessStartUtcTicks -le 0 -or
            [int]$s.AppProcessId -ne [int]$Row.MonitoredProcessId -or
            [string]$s.AppProcessStartUtcTicks -cne [string]$Row.MonitoredProcessStartUtcTicks -or
            $s.SampleCount -lt $duration*0.83 -or
            $s.DurationSeconds -lt ($duration-2) -or
            $s.DurationSeconds -gt ($duration+10) -or
            [Math]::Abs([double]$a.ActualSeconds-$duration) -gt 1.5 -or
            $s.Metrics.AppCpuCorePct.Count -lt $duration*0.66 -or
            $s.Metrics.AppWorkingMB.Count -lt $duration*0.83 -or
            $s.ObservedPings -lt $duration*0.66 -or
            $null -eq $s.Metrics.AppCpuCorePctTimeWeighted -or
            $null -eq $s.Metrics.AppCpuWeightedCoveragePct -or
            [double]$s.Metrics.AppCpuWeightedCoveragePct -lt 90 -or
            $a.Profile -cne $Row.Profile -or $a.Workload -cne $Row.Workload -or
            $a.Window -cne $Row.Window -or [int]$a.RequestedSeconds -ne $duration -or
            $a.StatisticsPersistenceVerified -ne $true -or
            $a.UiFlushVerified -ne $true -or $a.StatisticsExceptions -ne 0 -or
            $a.MissedMinecraftLogs -ne 0 -or $a.MissedTwitchLogs -ne 0 -or
            $a.MissedStatisticsCalls -ne 0 -or
            ($Row.Workload -in @('Stress','Cycle','Burst','Roster') -and
                ($a.MinecraftLogs -lt (400*$duration*0.985) -or
                 $a.TwitchLogs -lt (200*$duration*0.985) -or
                 $a.StatisticsCalls -lt (5*$duration*0.985) -or
                 $a.ViewerRosterUpdates -lt ($duration-2) -or
                 $a.MaximumProducerLagSeconds -gt 0.75)) -or
            ($Row.Workload -in @('Protocol','Tokens','LargeTokens','Dispatcher','Queue','Rendering') -and
                ($a.DiagnosticOperations -le 0 -or $a.DiagnosticFailures -ne 0 -or
                 $a.DiagnosticTimedBatchCount -le 0 -or $a.DiagnosticSampledBatchCount -le 0 -or
                 $a.DiagnosticSampledBatchCount -gt 8192 -or
                 $a.DiagnosticSampledBatchCount -gt $a.DiagnosticTimedBatchCount)) -or
            ($Row.Workload -eq 'LargeTokens' -and $a.DiagnosticSeededViewerAccounts -ne 5000) -or
            ($Row.Workload -eq 'Rendering' -and $a.DiagnosticWpfRenderingCallbacks -lt 30) -or
            ($Row.Workload -eq 'Queue' -and
                ($a.QueueAccepted -le 0 -or $a.QueueRejected -le 0 -or
                 $a.QueueAccepted -ne $a.QueueCompleted -or
                 $null -eq $a.QueueDrainMilliseconds)) -or
            ($Row.Workload -eq 'Cycle' -and
                $a.CompletedWindowTransitions -lt ([Math]::Floor($duration/10.0)-1)) -or
            -not [string]::IsNullOrWhiteSpace([string]$a.Error)) { return $false }
        # Check that CSV still has the underlying measurement rows rather
        # than only a summary claiming that samples were captured.
        $sampleLines=0
        $reader=[IO.File]::OpenText($samplesFile)
        try {while ($null -ne $reader.ReadLine()) {$sampleLines++}}
        finally {$reader.Dispose()}
        # Monitor CSV contains one header and exactly SampleCount data rows;
        # extra unindexed samples are not evidence of the claimed run either.
        if ($sampleLines -ne ([int]$s.SampleCount+1) -or $sampleLines -lt $duration*0.83) { return $false }
        return $true
    } catch { return $false }
}

# Shared acceptance criteria for guided real-world cases and offline comparisons.
    function Test-BenchGuidedEvidence($Record, [int]$ExpectedMinutes) {
        try {
            if ($null -eq $Record -or $Record.ValidRun -ne 'True' -or
                [string]::IsNullOrWhiteSpace([string]$Record.ResultFolder)) { return $false }
            $declaredKey=[string]$Record.Profile+'_'+[string]$Record.DeclaredServerHeapGB+'GB_'+[string]$Record.DeclaredWorkload+'_rep'+[string]$Record.Repeat
            if ([string]$Record.Key -cne $declaredKey) { return $false }
            $resultDir=[string]$Record.ResultFolder
            $summaryPath=Join-Path $resultDir 'summary.json'
            $samplesPath=Join-Path $resultDir 'samples.csv'
            if (-not (Test-Path -LiteralPath $summaryPath -PathType Leaf) -or
                -not (Test-Path -LiteralPath $samplesPath -PathType Leaf)) { return $false }
            # Check cryptographic evidence, not only CSV line counts.
            if ([string]$Record.SummarySha256 -notmatch '^[A-Fa-f0-9]{64}$' -or
                [string]$Record.SamplesSha256 -notmatch '^[A-Fa-f0-9]{64}$' -or
                [string]$Record.ProcessStamp -notmatch '^[0-9]+_[0-9]+$' -or
                (Get-FileHash -LiteralPath $summaryPath -Algorithm SHA256).Hash -ine $Record.SummarySha256 -or
                (Get-FileHash -LiteralPath $samplesPath -Algorithm SHA256).Hash -ine $Record.SamplesSha256) { return $false }
            $s=Get-Content -LiteralPath $summaryPath -Raw | ConvertFrom-Json
            if ($s.Type -ne 'Monitor' -or $s.Completion -ne 'Completed duration' -or
                $s.Scenario -cne $Record.Key -or $s.PhaseMode -ne 'Fixed' -or
                $s.WorkloadSource -ne 'Manual' -or
                [string]::IsNullOrWhiteSpace([string]$s.Machine.Sha256) -or
                [string]$Record.BinaryFingerprint -notmatch '^[A-Fa-f0-9]{64}$' -or
                [string]$s.Machine.BinaryFingerprint -cne [string]$Record.BinaryFingerprint -or
                ($s.AppProcessId.ToString()+'_'+$s.AppProcessStartUtcTicks.ToString()) -cne [string]$Record.ProcessStamp -or
                ($s.JavaTargetPid.ToString()+'_'+$s.JavaTargetStartUtcTicks.ToString()) -cne [string]$Record.JavaStamp -or
                $s.SampleCount -lt $ExpectedMinutes*54 -or
                $s.DurationSeconds -lt ($ExpectedMinutes*60-3) -or
                $s.DurationSeconds -gt ($ExpectedMinutes*60+10) -or
                $s.Metrics.AppWorkingMB.Count -lt $ExpectedMinutes*54 -or
                $s.Metrics.AppCpuCorePct.Count -lt $ExpectedMinutes*48 -or
                $s.ObservedPings -lt $ExpectedMinutes*48 -or
                $s.Metrics.JavaWorkingMB.Count -lt $ExpectedMinutes*45 -or
                $s.Metrics.JavaCpuCorePct.Count -lt $ExpectedMinutes*40 -or
                $null -eq $s.Metrics.AppCpuCorePctTimeWeighted -or
                $null -eq $s.Metrics.AppCpuWeightedCoveragePct -or
                $s.Metrics.AppCpuWeightedCoveragePct -lt 90) { return $false }
            # Count every raw sample and retain only the final ten CSV records
            # in one streaming pass. Loading the entire CSV a second time for
            # the tail needlessly allocates thousands of objects on long runs.
            $tailLines=New-Object 'System.Collections.Generic.Queue[string]'
            $reader=[IO.File]::OpenText($samplesPath)
            try {
                $header=$reader.ReadLine()
                if ([string]::IsNullOrWhiteSpace($header)) { return $false }
                $lineCount=1
                while ($null -ne ($line=$reader.ReadLine())) {
                    $lineCount++
                    $tailLines.Enqueue($line)
                    if ($tailLines.Count -gt 10) { [void]$tailLines.Dequeue() }
                }
            } finally { $reader.Dispose() }
            if ($lineCount -ne ([int]$s.SampleCount+1)) { return $false }
            # A JVM that exits at the end cannot pass based only on earlier
            # readings, even when total sample coverage is high.
            $csvTail=@([string[]](@($header)+@($tailLines.ToArray())) | ConvertFrom-Csv)
            if (@($csvTail | Where-Object { [int]$_.JavaCount -gt 0 }).Count -lt 5) { return $false }
            # Five early readings are not enough if the JVM disappeared in the
            # final seconds. Allow brief sampler jitter, but require a Java
            # observation among the final three samples of the actual run.
            if (@($csvTail | Select-Object -Last 3 | Where-Object { [int]$_.JavaCount -gt 0 }).Count -eq 0) { return $false }
            return $true
        } catch { return $false }
    }
,'$1'
    if($preferredVersion -eq '26.1'){throw 'Minecraft 26.1 is no longer supported by UltraBench. Supply -BenchmarkVersion and -BenchmarkServerJar for Minecraft 26.3 or 26.4.'}
    $configuredJava=Get-BenchConfigField (Get-BenchConfigField $server 'Java') 'ExecutablePath'
    Add-Type -AssemblyName System.IO.Compression
    $folders=if($Directory){@($Directory)}
        elseif($ServerJar){@([IO.Path]::GetDirectoryName($ServerJar),$savedDirectory,$defaultDirectory)}
        else {Get-BenchServerSearchFolders $savedDirectory $savedJar $defaultDirectory}
    $eulaMissing=$null
    $jdkMissing=$null
    $javaByMajor=@{}
    foreach($folder in $folders | Where-Object {$_} | Select-Object -Unique){
        if(-not [IO.Directory]::Exists($folder)){continue}
        $jars=if($ServerJar){@($ServerJar)}
            else {
                if($savedJar -and [IO.Path]::GetDirectoryName($savedJar) -ieq $folder){$savedJar}
                Get-ChildItem -LiteralPath $folder -Filter '*.jar' -File -ErrorAction SilentlyContinue |
                    Where-Object {$_.Name -match '^(?:twitchcraft-server|minecraft[_-]server|server)(?:[-_.][\d.]+)?\.jar$'} |
                    Sort-Object Name | ForEach-Object {$_.FullName}
            }
        foreach($jar in $jars | Select-Object -Unique){
            if(-not [IO.File]::Exists($jar)){continue}
            $info=Get-BenchServerJarInfo $jar
            if(-not $info -or ($preferredVersion -and $info.Version -cne $preferredVersion)){continue}
            if(-not (Test-BenchAcceptedEula $folder)){
                if(-not $eulaMissing){$eulaMissing=Join-Path $folder 'eula.txt'}
                continue
            }
            if(-not $javaByMajor.ContainsKey($info.JavaMajor)){
                $javaByMajor[$info.JavaMajor]=if($JavaExe){Find-BenchJava $JavaExe $info.JavaMajor -Explicit}
                    else {Find-BenchJava $configuredJava $info.JavaMajor}
            }
            $java=$javaByMajor[$info.JavaMajor]
            if(-not $java){
                if(-not $jdkMissing){
                    $jdkMissing="Minecraft $($info.Version) at $jar needs the Windows x64 JDK $($info.JavaMajor)."
                    if($JavaExe){$jdkMissing+=" The selected Java executable did not pass its version and architecture check: $JavaExe"}
                    $jdkMissing+="`nThe server JAR and accepted EULA were found. Install JDK $($info.JavaMajor) using Oracle's Windows x64 Installer, then reopen UltraBench."
                }
                continue
            }
            Write-Host ("Minecraft $($info.Version) JAR: $jar") -ForegroundColor Cyan
            Write-Host ("Accepted EULA: "+(Join-Path $folder 'eula.txt')) -ForegroundColor Cyan
            Write-Host ("Java $($info.JavaMajor) x64: $java") -ForegroundColor Cyan
            return [pscustomobject]@{Directory=$folder;Version=$info.Version;Jar=$jar;Java=$java}
        }
    }
    if($jdkMissing){throw ($jdkMissing+"`nhttps://www.oracle.com/java/technologies/downloads/")}
    $reason=if($eulaMissing){"Minecraft server JAR found. An accepted Minecraft EULA is needed at $eulaMissing."}
        elseif($ServerJar){"The selected JAR could not be read as a Minecraft $Version server: $ServerJar"}
        elseif($preferredVersion){"No matching Minecraft $preferredVersion server JAR was found for the saved TwitchCraft version."}
        else {'No usable Minecraft server JAR was found in the setup locations.'}
    throw (Get-BenchServerSetupHelp $reason)
}
function Test-BenchHeapRowIdentity($Row,$audit,$summary) {
    try {
        if([string]$Row.Repeat -cnotmatch '^(?:[1-9]|[12][0-9]|30)$'){return $false}
        if(($audit.PhaseMode -ceq 'FourPhase' -or ($audit.LocalIRCPath -and -not $audit.ChatSpikeRecovery)) -and [string]$Row.Repeat -cne '1'){return $false}
        $key=if($audit.ChatSpikeRecovery){'ChatSpike_rep'+$Row.Repeat}elseif($audit.LocalIRCPath){'LOCAL_SYNTHETIC_IRC_PATH'}elseif($audit.PhaseMode -eq 'FourPhase'){'AUTOMATED_FOUR_PHASE_MINECRAFT'}else{$audit.Profile+'_'+$audit.HeapGB+'GB_'+$audit.Workload+'_rep'+$Row.Repeat}
        if($audit.SchemaVersion -eq 5){$key+='_P'+$audit.PlayerCount;if([string]$Row.PlayerCount -cne [string]$audit.PlayerCount){return $false}}
        return ($Row.Key -ceq $key -and $summary.Scenario -ceq $key -and $Row.Profile -ceq $audit.Profile -and
            [string]$Row.HeapGB -ceq [string]$audit.HeapGB -and $Row.Workload -ceq $audit.Workload -and
            [string]$Row.AppPid -ceq [string]$summary.AppProcessId -and [string]$Row.AppStartUtcTicks -ceq [string]$summary.AppProcessStartUtcTicks -and
            $Row.JavaStamp -ceq ([string]$audit.JavaPid+'_'+[string]$audit.JavaStartUtcTicks))
    } catch {return $false}
}
function Export-BenchCsvInvariant($Objects,[string]$Path) {
    $previous=[Threading.Thread]::CurrentThread.CurrentCulture
    try {
        [Threading.Thread]::CurrentThread.CurrentCulture=[Globalization.CultureInfo]::InvariantCulture
        $Objects | Export-Csv -LiteralPath $Path -NoTypeInformation -Encoding UTF8
    } finally {[Threading.Thread]::CurrentThread.CurrentCulture=$previous}
}
function Get-BenchMinecraftCases([int[]]$Counts,[int]$Repeats,[string]$Mode) {
    foreach($count in $Counts) {
        switch($Mode) {
            'FourPhase' {
                [pscustomobject]@{Key="AUTOMATED_FOUR_PHASE_MINECRAFT_P$count";Profile='Normal';HeapGB=4;Load='FourPhase';Repeat=1;PlayerCount=$count}
            }
            'LocalPath' {
                [pscustomobject]@{Key="LOCAL_SYNTHETIC_IRC_PATH_P$count";Profile='Normal';HeapGB=4;Load='Low';Repeat=1;PlayerCount=$count}
            }
            'ChatSpike' {
                foreach($repeat in 1..$Repeats) {
                    [pscustomobject]@{Key="ChatSpike_rep${repeat}_P$count";Profile='Normal';HeapGB=4;Load='ChatSpike';Repeat=$repeat;PlayerCount=$count}
                }
            }
            'HeapMatrix' {
                foreach($repeat in 1..$Repeats) {
                    foreach($profile in @('Minimum','LowResource','Normal','Maximum')) {
                        foreach($heap in @(2,4,8,16)) {
                            foreach($load in @('Low','Normal','Heavy')) {
                                [pscustomobject]@{Key="${profile}_${heap}GB_${load}_rep${repeat}_P$count";Profile=$profile;HeapGB=$heap;Load=$load;Repeat=$repeat;PlayerCount=$count}
                            }
                        }
                    }
                }
            }
            default {throw "Unknown Minecraft benchmark mode: $Mode"}
        }
    }
}

function Get-BenchAppMonitorMetrics($Samples) {
    $resident=New-Object 'System.Collections.Generic.List[double]'
    $private=New-Object 'System.Collections.Generic.List[double]'
    $ui=New-Object 'System.Collections.Generic.List[double]'
    $observed=0
    $unresponsive=0
    foreach($sample in $Samples) {
        foreach($counter in @(@{Name='AppWorkingBytes';Values=$resident},@{Name='AppPrivateBytes';Values=$private})) {
            $bytes=Get-BenchFiniteNumber $sample.($counter.Name) $counter.Name
            if($bytes -le 0 -or $bytes -ne [Math]::Floor($bytes)){throw 'Invalid raw TwitchCraft memory counter.'}
            $counter.Values.Add($bytes/1MB)
        }
        switch -CaseSensitive ([string]$sample.UiResponsive) {
            'True' {
                $observed++
                $ms=Get-BenchFiniteNumber $sample.UiPingMs 'WM_NULL response time'
                if($ms -lt 0){throw 'Negative WM_NULL response time.'}
                $ui.Add($ms)
            }
            'False' {$observed++;$unresponsive++}
            '' {}
            default {throw 'Unknown WM_NULL observation status.'}
        }
        if($sample.UiResponsive -cne 'True' -and -not [string]::IsNullOrWhiteSpace($sample.UiPingMs)){
            throw 'A timed-out or unavailable WM_NULL probe has a reported latency.'
        }
    }
    return [pscustomobject]@{
        AppResidentMiB=(Get-BenchDistribution $resident.ToArray())
        AppPrivateMiB=(Get-BenchDistribution $private.ToArray())
        UiPingMs=(Get-BenchDistribution $ui.ToArray())
        UiObserved=$observed;UiUnresponsive=$unresponsive
        UiFailureRatePct=$(if($observed){100.0*$unresponsive/$observed}else{$null})
    }
}

function Get-BenchDistribution($Values) {
    $v=[System.Collections.Generic.List[double]]::new()
    foreach($value in $Values){
        if($null -eq $value){continue}
        $number=[double]$value
        if(-not [double]::IsNaN($number) -and -not [double]::IsInfinity($number)){$v.Add($number)}
    }
    if ($v.Count -eq 0) {return [pscustomobject]@{Count=0;Mean=$null;P50=$null;P95=$null;P99=$null;Max=$null}}
    $v.Sort()
    $sum=0.0
    foreach($number in $v){$sum+=$number}
    return [pscustomobject]@{Count=$v.Count;Mean=($sum/$v.Count);P50=$v[[Math]::Max(0,[int][Math]::Ceiling($v.Count*.5)-1)];P95=$v[[Math]::Max(0,[int][Math]::Ceiling($v.Count*.95)-1)];P99=$v[[Math]::Max(0,[int][Math]::Ceiling($v.Count*.99)-1)];Max=$v[-1]}
}

function Get-BenchFiniteNumber($Value,[string]$Name) {
    if($Value -is [int] -or $Value -is [long]){return [double]$Value}
    if($Value -is [double]){
        if([double]::IsNaN($Value) -or [double]::IsInfinity($Value)){throw ('Non-finite '+$Name)}
        return $Value
    }
    if($null -eq $Value -or $Value -is [bool] -or $Value -is [array]){throw ('Missing/non-numeric '+$Name)}
    $number=0.0
    $numericText=if($Value -is [IFormattable]){$Value.ToString($null,[Globalization.CultureInfo]::InvariantCulture)}else{[string]$Value}
    if(-not [double]::TryParse($numericText,[Globalization.NumberStyles]::Float,[Globalization.CultureInfo]::InvariantCulture,[ref]$number) -or [double]::IsNaN($number) -or [double]::IsInfinity($number)){throw ('Non-finite '+$Name)}
    return $number
}
function Test-BenchDistributionEqual($Claim,$Values) {
    $actual=Get-BenchDistribution $Values
    if($Claim.Count -ne $actual.Count){return $false}
    foreach($field in @('Mean','P50','P95','P99','Max')) {
        if($null -eq $actual.$field){if($null -ne $Claim.$field){return $false};continue}
        if([Math]::Abs((Get-BenchFiniteNumber $Claim.$field $field)-$actual.$field) -gt 0.000001){return $false}
    }
    return $true
}
function Test-BenchIndexedHashes($Row) {
    try {
        foreach($part in @(@{Name='summary.json';Hash='SummarySha256';Path=(Join-Path $Row.MonitorFolder 'summary.json')},@{Name='samples.csv';Hash='SamplesSha256';Path=(Join-Path $Row.MonitorFolder 'samples.csv')},@{Name='audit.json';Hash='AuditSha256';Path=$Row.AuditPath})){
            $expected=[string]$Row.($part.Hash)
            if($expected -notmatch '^[0-9A-Fa-f]{64}$' -or (Get-FileHash -LiteralPath $part.Path -Algorithm SHA256).Hash -ine $expected){return $false}
        }
        if(-not (Test-BenchEvidenceManifest (Split-Path -Parent $Row.AuditPath) ([string]$Row.EvidenceManifestSha256))){return $false}
        $audit=Get-Content -Encoding UTF8 -LiteralPath $Row.AuditPath -Raw | ConvertFrom-Json
        $summary=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $Row.MonitorFolder 'summary.json') -Raw | ConvertFrom-Json
        $minutes=([double]$audit.RequestedSeconds)/60.0
        # Also enforce the original autoheap runner's monitor completeness rules.
        # Reporters and comparisons must not accept a row that the runner would
        # have rejected, even if its CSV index and hashed raw files agree.
        return ((Test-BenchHeapRowIdentity $Row $audit $summary) -and
            $minutes -ge 1 -and $minutes -le 30 -and
            $summary.Type -eq 'Monitor' -and $summary.Completion -eq 'Completed duration' -and
            $summary.WorkloadSource -eq 'Synthetic' -and $summary.PhaseMode -ceq $audit.PhaseMode -and
            $summary.DurationSeconds -ge ([double]$audit.RequestedSeconds-1) -and
            $summary.DurationSeconds -le ([double]$audit.RequestedSeconds+10) -and
            $summary.Metrics.JavaWorkingMB.Count -ge $minutes*50 -and
            $summary.Metrics.JavaCpuCorePct.Count -ge $minutes*45 -and
            $summary.Metrics.AppCpuCorePct.Count -ge $minutes*45)
    } catch {return $false}
}

# Report-only reuse within one runner invocation. Cached entries contain the
# small verdict/aggregate object, never raw traces. Every lookup still checks
# the indexed hashes and the complete raw evidence manifest.
function Get-BenchValidatorFingerprint([string]$ToolRoot) {
    return ((Get-FileHash -LiteralPath (Join-Path $ToolRoot 'BenchValidation.ps1') -Algorithm SHA256).Hash+'|'+
        (Get-FileHash -LiteralPath (Join-Path $ToolRoot 'BenchPlayerValidation.ps1') -Algorithm SHA256).Hash+'|'+
        $PSVersionTable.PSVersion.ToString()+'|'+[Environment]::Version.ToString()+'|'+[Diagnostics.Stopwatch]::Frequency)
}
function Get-BenchEvidenceCacheKey($Row) {
    return (([IO.Path]::GetFullPath([string]$Row.AuditPath))+'|'+([IO.Path]::GetFullPath([string]$Row.MonitorFolder))+'|'+
        [string]$Row.EvidenceManifestSha256+'|'+[string]$Row.SummarySha256+'|'+[string]$Row.SamplesSha256+'|'+[string]$Row.AuditSha256)
}
function Get-BenchReportEvidence($Row,$Cache,[string]$ValidatorFingerprint) {
    if(-not (Test-BenchIndexedHashes $Row)){return [pscustomobject]@{HashesValid=$false;Validation=$null;FromCache=$false}}
    $validation=$null;$cached=$false
    if($null -ne $Cache -and -not [string]::IsNullOrWhiteSpace($ValidatorFingerprint)){
        try {
            $key=Get-BenchEvidenceCacheKey $Row
            if($Cache.ContainsKey($key)){
                $entry=$Cache[$key]
                if($entry.ValidatorFingerprint -ceq $ValidatorFingerprint -and $entry.Validation.Valid -eq $true){
                    $validation=$entry.Validation;$cached=$true
                }
            }
        } catch { # A malformed/stale cache is only a miss, never failed evidence.
            $validation=$null;$cached=$false
        }
    }
    if($null -eq $validation){$validation=Test-BenchHeapEvidence (Split-Path -Parent $Row.AuditPath) $Row.MonitorFolder}
    return [pscustomobject]@{HashesValid=$true;Validation=$validation;FromCache=$cached}
}

function Read-BenchJsonLines([string]$Path) {
    # Stream long JVM trace files instead of materializing every raw line.
    # All nonblank JSON records are still parsed and validated by callers.
    $reader=[IO.File]::OpenText($Path)
    try {
        while ($null -ne ($line=$reader.ReadLine())) {
            if (-not [string]::IsNullOrWhiteSpace($line)) { ConvertFrom-Json -InputObject $line -ErrorAction Stop }
        }
    } finally { $reader.Dispose() }
}
function Read-BenchJsonArray([string]$Path) {
    $json=[IO.File]::ReadAllText($Path)
    if(-not $json.TrimStart().StartsWith('[')){throw ('Expected a JSON array: '+$Path)}
    $records=ConvertFrom-Json -InputObject $json -ErrorAction Stop
    # Windows PowerShell 5.1 emits the array as one pipeline object. Explicit
    # enumeration also handles PowerShell 7, singleton arrays and empty arrays.
    foreach($record in $records){$record}
}
function Confirm-BenchJvm([string]$CaseDir,[string]$Nonce,[int]$AppPid,[long]$AppStart,[string]$Jar,[int]$HeapGB) {
    $identity=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'jvm-identity.json') -Raw | ConvertFrom-Json
    if ($identity.Nonce -cne $Nonce -or $identity.SchemaVersion -ne 1) {throw 'JVM identity nonce/schema mismatch.'}
    $actual=Get-Process -Id ([int]$identity.Pid) -ErrorAction Stop
    $stamp=$actual.StartTime.ToUniversalTime().Ticks
    $createdMs=([DateTimeOffset]$actual.StartTime.ToUniversalTime()).ToUnixTimeMilliseconds()
    if ([Math]::Abs($createdMs-[long]$identity.StartEpochMs) -gt 10000) {throw 'JVM runtime start disagrees with Windows process creation.'}
    $all=@(Get-CimInstance Win32_Process -ErrorAction Stop)
    $byId=@{};foreach($item in $all) {$byId[[int]$item.ProcessId]=$item}
    $tree=New-Object 'System.Collections.Generic.List[object]'
    $id=[int]$identity.Pid; $found=$false; $childStart=[long]::MaxValue
    for($depth=0;$depth -lt 12;$depth++) {
        if (-not $byId.ContainsKey($id)) {throw 'JVM ancestor disappeared during identity verification.'}
        $item=$byId[$id];$p=Get-Process -Id $id -ErrorAction Stop
        $start=$p.StartTime.ToUniversalTime().Ticks
        if ($start -gt $childStart) {throw 'JVM ancestor PID was reused.'}
        $childStart=$start
        $imageHash=if($depth -eq 0){(Get-FileHash -LiteralPath ([string]$item.ExecutablePath) -Algorithm SHA256).Hash}else{''}
        $tree.Add([pscustomobject]@{Pid=$id;ParentPid=[int]$item.ParentProcessId;StartUtcTicks=$start;ExecutablePath=$item.ExecutablePath;ExecutableSha256=$imageHash;CommandLine=$item.CommandLine})
        if ($id -eq $AppPid) {if($start -ne $AppStart){throw 'Application PID was reused.'};$found=$true;break}
        $id=[int]$item.ParentProcessId
    }
    if (-not $found) {throw 'Actual JVM is not descended from this isolated TwitchCraft process.'}
    $cmd=[string]$byId[[int]$identity.Pid].CommandLine
    $args=@($identity.InputArguments)
    if ($args -cnotcontains '-Xms2G' -or $args -cnotcontains ('-Xmx'+$HeapGB+'G') -or
        $cmd -notmatch ('(?i)(?:^|[\s"])\-Xmx'+$HeapGB+'G(?:$|[\s"])') -or
        $cmd -notmatch '(?i)(?:^|[\s"])\-Xms2G(?:$|[\s"])' -or
        $cmd.IndexOf([IO.Path]::GetFullPath($Jar),[StringComparison]::OrdinalIgnoreCase) -lt 0 -or
        ([string]$identity.Command).IndexOf([IO.Path]::GetFullPath($Jar),[StringComparison]::OrdinalIgnoreCase) -lt 0) {
        throw 'Actual in-JVM arguments/Windows command line do not identify the requested disposable Minecraft JVM.'
    }
    $image=[string]$byId[[int]$identity.Pid].ExecutablePath
    $javaBin=Join-Path ([string]$identity.JavaHome) 'bin'
    if (-not ([string]::Equals($image,(Join-Path $javaBin 'java.exe'),[StringComparison]::OrdinalIgnoreCase) -or
        [string]::Equals($image,(Join-Path $javaBin 'javaw.exe'),[StringComparison]::OrdinalIgnoreCase))) {throw 'JVM executable does not agree with java.home.'}
    [IO.File]::WriteAllText((Join-Path $CaseDir 'java-process-tree.json'),(ConvertTo-Json -InputObject $tree.ToArray() -Depth 6))
    return [pscustomobject]@{Pid=[int]$identity.Pid;StartTicks=$stamp;CommandLine=$cmd}
}
function Test-BenchHeapEvidence([string]$CaseDir,[string]$MonitorDir) {
    $issues=New-Object 'System.Collections.Generic.List[string]'
    $warnings=New-Object 'System.Collections.Generic.List[string]'
    $execution=$false;$delivered=$false;$processed=$false;$configuration=$false;$measurements=$false
    $metrics=$null
    try {
        $a=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'audit.json') -Raw | ConvertFrom-Json
        $s=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $MonitorDir 'summary.json') -Raw | ConvertFrom-Json
        $identity=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'jvm-identity.json') -Raw | ConvertFrom-Json
        $tree=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'java-process-tree.json') -Raw | ConvertFrom-Json
        $allOps=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'operations.json') -Raw | ConvertFrom-Json
        $ops=@($allOps | Where-Object {$_.Kind -in @('Workload','LocalIRC')})
        $beats=@(Read-BenchJsonArray (Join-Path $CaseDir 'heartbeats.json') | Sort-Object AtMs)
        $allSamples=@(Read-BenchJsonLines (Join-Path $CaseDir 'jvm-samples.jsonl'))
        $samples=@($allSamples | Where-Object {$_.EpochMs -ge $a.MeasureStartEpochMs -and $_.EpochMs -le $a.MeasureEndEpochMs})
        $events=@(Read-BenchJsonLines (Join-Path $CaseDir 'jvm-events.jsonl'))
        $during=@($events | Where-Object {$_.EpochMs -ge $a.MeasureStartEpochMs -and $_.EpochMs -le $a.MeasureEndEpochMs})
        $os=@(Import-Csv -LiteralPath (Join-Path $MonitorDir 'samples.csv'))
        $registeredMix=@('!night','!troll','!help','!playerlist','!tokens','!tokenleaderboard','!tokenrank','!anvil')
        if($a.SchemaVersion -ne 5 -or $a.RealCommandHandler -ne $true -or $a.GameplayCommand -cne 'Mixed' -or
            $a.GameplayNightCost -le 0 -or $a.GameplayTrollCost -le 0 -or $a.GameplayAnvilCost -le 0 -or
            $a.AnvilInterval -ne 64 -or $a.BenchmarkViewerCount -ne 32 -or
            $a.DaytimeQuery -cnotin @('time query daytime','time query minecraft:day') -or
            @($a.CommandMix).Count -ne $registeredMix.Count){
            throw 'Only the documented real mixed-command workload is accepted; start a fresh run.'
        }
        for($mixIndex=0;$mixIndex -lt $registeredMix.Count;$mixIndex++){
            if($a.CommandMix[$mixIndex] -cne $registeredMix[$mixIndex]){
                throw 'Recorded command mix differs from the actual workload contract.'
            }
        }
        $sampleSchemas=@{}
        foreach($sample in $allSamples){
            $sampleSchema=1
            if($sample.PSObject.Properties.Name -contains 'SampleSchemaVersion'){
                $sampleSchema=Get-BenchFiniteNumber $sample.SampleSchemaVersion 'JVM sample schema'
                if($sampleSchema -ne 2){throw 'Unknown JVM sample schema.'}
                # JFR can deliver measured events during the post-window drain.
                # Check the entire trace, including startup and drain samples.
                if((Get-BenchFiniteNumber $sample.EventWriteFailures 'JVM event write failures') -ne 0){throw 'JVM diagnostic event writes failed; missing GC/JFR events cannot be treated as zero.'}
            }
            $sampleSchemas[[string]$sampleSchema]=$true
        }
        if($sampleSchemas.Count -ne 1){throw 'JVM sample schema changed or telemetry is missing.'}
        if($sampleSchemas.ContainsKey('1')){$warnings.Add('Legacy JVM telemetry has no event-write loss counter. JFR readiness is checked, but file-specific event write loss cannot be independently excluded. Use fresh captures for stronger GC/JFR evidence.')}
        if($a.Profile -cnotin @('Minimum','LowResource','Normal','Maximum') -or $a.HeapGB -notin @(2,4,8,16) -or
            $a.PhaseMode -cnotin @('Fixed','FourPhase') -or $a.LocalIRCPath -isnot [bool] -or $a.ChatSpikeRecovery -isnot [bool]){throw 'Invalid profile/heap/workload schema.'}
        $duration=Get-BenchFiniteNumber $a.RequestedSeconds 'requested duration'
        if($duration -lt 60 -or $duration -gt 1800 -or $duration -ne [Math]::Floor($duration)){throw 'Unsupported measured duration.'}
        if($a.PhaseMode -eq 'FourPhase'){
            if($duration -ne 1200 -or $a.Workload -cne 'FourPhase' -or $a.Profile -cne 'Normal' -or $a.HeapGB -ne 4 -or $a.LocalIRCPath){throw 'Invalid four-phase configuration.'}
        } elseif($a.Workload -cnotin @('Low','Normal','Heavy','ChatSpike')){throw 'Unknown fixed workload.'}
        if ($a.ChatSpikeRecovery -ne ($a.Workload -ceq 'ChatSpike')) {throw 'Chat spike workload flag does not match the experiment.'}
        if ($a.ChatSpikeRecovery -and ($a.Profile -cne 'Normal' -or $a.HeapGB -ne 4 -or $duration -ne 120 -or -not $a.LocalIRCPath)) {throw 'Invalid chat spike experiment configuration.'}
        if($a.LocalIRCPath -and -not $a.ChatSpikeRecovery -and ($a.Profile -cne 'Normal' -or $a.HeapGB -ne 4 -or $a.Workload -cne 'Low')){throw 'Local IRC test is not the specified separate scenario.'}
        if(-not $a.LocalIRCPath -and -not $a.ChatSpikeRecovery -and $a.Workload -ceq 'Low' -and $a.Profile -cnotin @('Minimum','LowResource','Normal','Maximum')){throw 'Unexpected profile.'}
        $frequency=Get-BenchFiniteNumber $a.MonotonicFrequency 'clock frequency'
        $anchor=Get-BenchFiniteNumber $a.MeasureStartTimestamp 'measurement start clock'
        if($frequency -ne [Diagnostics.Stopwatch]::Frequency -or $s.MonotonicFrequency -ne $frequency -or $anchor -le 0 -or
            $s.MeasureStartTimestamp -ne $a.MeasureStartTimestamp -or $s.MeasureStartEpochMs -ne $a.MeasureStartEpochMs){throw 'Workload/monitor measurement clocks do not agree.'}
        if([Math]::Abs(($a.MeasureEndEpochMs-$a.MeasureStartEpochMs)-1000*(Get-BenchFiniteNumber $a.ActualSeconds 'actual duration')) -gt 2){throw 'Measured wall-clock window does not match monotonic duration.'}
        $chatTrace=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'chat-windows.json') -Raw | ConvertFrom-Json
        $uiTrace=@(Read-BenchJsonArray (Join-Path $CaseDir 'dispatcher-probes.json'))
        $execution=($a.SchemaVersion -in @(4,5) -and $a.ServerReady -eq $true -and $a.Failures -eq 0 -and
            $a.ShutdownGraceful -eq $true -and $a.JavaExitCode -eq 0 -and
            [string]::IsNullOrWhiteSpace([string]$a.Error) -and $s.Completion -eq 'Completed duration' -and
            $a.ActualSeconds -ge $a.RequestedSeconds -and $a.ActualSeconds -le ($a.RequestedSeconds+.5))
        if (-not $execution) {$issues.Add('Execution/readiness/duration or cleanup failed.')}
        $expected=if($a.ChatSpikeRecovery){320}elseif($a.PhaseMode -eq 'FourPhase'){3720}else{[int]$a.RequestedSeconds * $(if($a.Workload -eq 'Low'){1}elseif($a.Workload -eq 'Normal'){2}else{8})}
        $expectedChat=if($a.ChatSpikeRecovery){3240}elseif($a.PhaseMode -eq 'FourPhase'){44400}else{[int]$a.RequestedSeconds * $(if($a.Workload -eq 'Low'){1}elseif($a.Workload -eq 'Normal'){20}else{100})}
        $unique=@{};$badDelivery=0;$badProcessing=0
        $rate=if($a.Workload -eq 'Low'){1}elseif($a.Workload -eq 'Normal'){2}else{8}
        $chatRate=if($a.Workload -eq 'Low'){1}elseif($a.Workload -eq 'Normal'){20}else{100}
        $ops=@($ops | Sort-Object ScheduledMs)
        $verificationOps=@($allOps | Where-Object {$_.Kind -ceq 'Verification'})
        $verificationById=@{}
        foreach($verify in $verificationOps){
            if([string]$verify.ID -cnotmatch '^tcb[1-9][0-9]*$' -or $verificationById.ContainsKey([string]$verify.ID)){$badProcessing++}
            $verificationById[[string]$verify.ID]=$verify
            if($verify.TimeBasis -cne 'Measured' -or $verify.Command -cne $a.DaytimeQuery -or $verify.Status -cne 'Executed' -or
                (Get-BenchFiniteNumber $verify.Result 'server verification') -lt 0 -or $verify.Result -ge 24000 -or
                (Get-BenchFiniteNumber $verify.SubmittedMs 'verification submitted') -gt (Get-BenchFiniteNumber $verify.WrittenMs 'verification written') -or
                $verify.AckMs -lt $verify.SubmittedMs -or $verify.AckMs -gt $duration*1000){$badProcessing++}
        }
        $linkedVerification=@{}
        $expectedVerifications=0
        $expectedTokenSpend=0
        $expectedPerViewer=[int[]]::new([int]$a.BenchmarkViewerCount)
        $chargeMethod=if($a.PSObject.Properties.Name -contains 'ChargeObservationMethod'){[string]$a.ChargeObservationMethod}else{''}
        $paidObserver=$chargeMethod -ceq 'PaidCommitObserver-v1'
        if($chargeMethod -and -not $paidObserver){throw 'Unknown token-charge measurement method.'}
        for($index=0;$index -lt $ops.Count;$index++) {
            $op=$ops[$index]
            if([string]$op.ID -cnotmatch '^tcb[1-9][0-9]*$' -or $unique.ContainsKey([string]$op.ID)){$badDelivery++};$unique[[string]$op.ID]=$true
            $due=if($a.ChatSpikeRecovery){
                $cycle=[int][Math]::Floor($index / 80);$position=$index % 80
                if($position -lt 30){(30000.0*$cycle)+($position*500.0)}
                elseif($position -lt 70){(30000.0*$cycle)+15000+(($position-30)*125.0)}
                else{(30000.0*$cycle)+20000+(($position-70)*1000.0)}
            }elseif($a.PhaseMode -eq 'FourPhase'){if($index -lt 840){240000+$index*500.0}else{660000+($index-840)*125.0}}else{$index*1000.0/$rate}
            $scheduled=Get-BenchFiniteNumber $op.ScheduledMs 'scheduled command time'
            $attempt=Get-BenchFiniteNumber $op.AttemptMs 'command attempt time'
            $submitted=Get-BenchFiniteNumber $op.SubmittedMs 'command submission time'
            $written=Get-BenchFiniteNumber $op.WrittenMs 'handler completion/write time'
            $handler=Get-BenchFiniteNumber $op.HandlerCompletedMs 'handler completion time'
            $latency=Get-BenchFiniteNumber $op.LatencyMs 'registered handler latency'
            $expectedKind=if($a.LocalIRCPath){'LocalIRC'}else{'Workload'}
            $expectedCommand=if($index%$a.AnvilInterval -eq ($a.AnvilInterval-1)){'!anvil'}else{$registeredMix[$index%($registeredMix.Count-1)]}
            $expectedCharge=if($expectedCommand -ceq '!night'){$a.GameplayNightCost}elseif($expectedCommand -ceq '!troll'){$a.GameplayTrollCost}elseif($expectedCommand -ceq '!anvil'){$a.GameplayAnvilCost}else{0}
            $expectedViewer='benchviewer'+(($index%$a.BenchmarkViewerCount)+1).ToString('00')
            $expectedTokenSpend+=$expectedCharge
            $expectedPerViewer[$index%$a.BenchmarkViewerCount]+=$expectedCharge
            if($paidObserver -and $op.TokenChargeEvents -ne $(if($expectedCharge -gt 0){1}else{0})){$badProcessing++}
            if($op.TimeBasis -cne 'Measured' -or $op.Kind -cne $expectedKind -or $op.Command -cne $expectedCommand -or
                $op.Viewer -cne $expectedViewer -or $op.HandlerSucceeded -isnot [bool] -or $op.HandlerSucceeded -ne $true -or
                [Math]::Abs($scheduled-$due) -gt .001 -or $attempt -lt $due-.001 -or $submitted -lt $attempt -or
                $written -ne $handler -or $written -lt $submitted -or
                $written-$due -gt 250 -or $written -ge $duration*1000 -or $written -lt 0){$badDelivery++}
            if($a.PhaseMode -eq 'FourPhase' -and (($index -lt 840 -and $written -ge 660000) -or $written -ge 1020000)){$badDelivery++}
            if ($op.Status -cne 'Executed' -or $op.Result -ne 1 -or
                [Math]::Abs($latency-($handler-$submitted)) -gt .000001 -or
                (Get-BenchFiniteNumber $op.TokensCharged 'paid tokens') -ne $expectedCharge){$badProcessing++}
            $verificationId=[string]$op.VerificationId
            if($expectedCommand -ceq '!night'){
                $expectedVerifications++
                $ack=Get-BenchFiniteNumber $op.AckMs 'night verification acknowledgment'
                if(-not $verificationById.ContainsKey($verificationId) -or $linkedVerification.ContainsKey($verificationId)){$badProcessing++}
                else {
                    $linkedVerification[$verificationId]=$true
                    $verification=$verificationById[$verificationId]
                    if($ack -ne (Get-BenchFiniteNumber $verification.AckMs 'verification ack') -or
                        (Get-BenchFiniteNumber $verification.SubmittedMs 'verification submitted') -lt $handler -or
                        $ack -lt $handler -or $ack -gt $duration*1000 -or
                        [Math]::Abs((Get-BenchFiniteNumber $op.VerificationLatencyMs 'night verification latency')-($ack-$handler)) -gt .000001 -or
                        $verification.Result -lt 13000 -or $verification.Result -ge 14000){$badProcessing++}
                }
            } elseif ($verificationId.Length -ne 0 -or $null -ne $op.AckMs -or $null -ne $op.VerificationLatencyMs){$badProcessing++}
            if($a.RealCommandHandler){
                $stages=@($attempt,(Get-BenchFiniteNumber $op.ReceivedMs 'IRC receive time'),(Get-BenchFiniteNumber $op.ParsedMs 'IRC parse time'),(Get-BenchFiniteNumber $op.QueuedMs 'IRC queue time'),(Get-BenchFiniteNumber $op.DispatchedMs 'IRC dispatch time'),$submitted,$handler)
                for($stage=1;$stage -lt $stages.Count;$stage++){if($stages[$stage] -lt $stages[$stage-1]){$badProcessing++}}
                if([Math]::Abs((Get-BenchFiniteNumber $op.EndToEndMs 'IRC-to-handler latency')-($handler-$stages[1])) -gt .000001){$badProcessing++}
            }
        }
        if(@($allOps | Where-Object {$_.Kind -cnotin @('Setup','Heartbeat','Boundary','Workload','LocalIRC','Verification','PlayerSetup','PlayerProbe')}).Count){$badDelivery++}
        if($verificationOps.Count -ne $expectedVerifications -or $linkedVerification.Count -ne $expectedVerifications -or
            $a.ExpectedGameplayTokenSpend -ne $expectedTokenSpend -or
            (Get-BenchFiniteNumber $a.InitialGameplayTokens 'initial gameplay tokens') -
            (Get-BenchFiniteNumber $a.FinalGameplayTokens 'final gameplay tokens') -ne $expectedTokenSpend){$badProcessing++}
        if($paidObserver){
            $initialViewer=@($a.InitialViewerBalances)
            $finalViewer=@($a.FinalViewerBalances)
            if($initialViewer.Count -ne $a.BenchmarkViewerCount -or $finalViewer.Count -ne $a.BenchmarkViewerCount){
                throw 'Native observer lacks complete per-viewer token evidence.'
            }
            $startTotal=0.0;$endTotal=0.0
            for($viewerIndex=0;$viewerIndex -lt $a.BenchmarkViewerCount;$viewerIndex++){
                $before=Get-BenchFiniteNumber $initialViewer[$viewerIndex] 'initial viewer tokens'
                $after=Get-BenchFiniteNumber $finalViewer[$viewerIndex] 'final viewer tokens'
                if($before -lt 0 -or $after -lt 0 -or $before-$after -ne $expectedPerViewer[$viewerIndex]){$badProcessing++}
                $startTotal+=$before;$endTotal+=$after
            }
            if($startTotal -ne $a.InitialGameplayTokens -or $endTotal -ne $a.FinalGameplayTokens){$badProcessing++}
        }
        if(@($chatTrace).Count -ne $duration){$badDelivery++}
        $chatTotal=0;$chatLate=0
        for($second=0;$second -lt @($chatTrace).Count;$second++){
            $window=$chatTrace[$second]
            $needed=if($a.ChatSpikeRecovery){$part=$second % 30;if($part -lt 15){20}elseif($part -lt 20){100}else{1}}elseif($a.PhaseMode -eq 'FourPhase'){if($second -lt 240 -or $second -ge 1020){0}elseif($second -lt 660){20}else{100}}else{$chatRate}
            if($window.Second -ne $second -or $window.Count -ne $needed){$badDelivery++}
            $chatTotal+=$window.Count;$chatLate+=$window.LateCount
            if($needed -eq 0){if($null -ne $window.FirstMs -or $null -ne $window.LastMs -or $window.LateCount -ne 0){$badDelivery++};continue}
            $first=Get-BenchFiniteNumber $window.FirstMs 'first chat time';$last=Get-BenchFiniteNumber $window.LastMs 'last chat time'
            $minimum=Get-BenchFiniteNumber $window.MinLatenessMs 'minimum chat lateness';$maximum=Get-BenchFiniteNumber $window.MaxLatenessMs 'maximum chat lateness'
            if($a.PhaseMode -eq 'FourPhase' -and (($second -lt 660 -and $last -ge 660000) -or $last -ge 1020000)){$badDelivery++}
            if($minimum -lt -.001 -or $maximum -lt $minimum -or $maximum -gt 250 -or $first -lt $second*1000-.001 -or
                $last -lt ($second*1000+($needed-1)*1000.0/$needed)-.001 -or $last -lt $first -or
                $last -gt ($second+1)*1000+250 -or $last -ge $duration*1000 -or $window.LateCount -ne 0){$badDelivery++}
        }
        if($chatTotal -ne $expectedChat -or $chatLate -ne $a.MissedChatDeadlines){$badDelivery++}
        $delivered=($ops.Count -eq $expected -and $badDelivery -eq 0 -and $a.ExpectedConsoleCommands -eq $expected -and
            $a.ExpectedSyntheticChatLines -eq $expectedChat -and $a.SyntheticChatLines -eq $expectedChat -and
            $a.ScheduledCommands -eq $expected -and $a.AttemptedCommands -eq $expected -and $a.WrittenCommands -eq $expected -and
            $a.MissedDeadlines -eq 0 -and $a.MissedChatDeadlines -eq 0)
        if(-not $delivered){$issues.Add('Workload scheduling/write/chat count, interval or deadline check failed.')}
        $tickRates=New-Object 'System.Collections.Generic.List[double]';$tickGaps=0
        foreach($beat in $beats){
            $at=Get-BenchFiniteNumber $beat.AtMs 'heartbeat acknowledgment time'
            $gameTick=Get-BenchFiniteNumber $beat.GameTick 'heartbeat game tick'
            if($beat.Status -cne 'Executed' -or $at -lt 0 -or $at -gt $duration*1000+2500 -or
                $gameTick -lt 0 -or $gameTick -ne [Math]::Floor($gameTick)){$tickGaps++}
        }
        for($i=1;$i -lt $beats.Count;$i++) {
            $dt=([double]$beats[$i].AtMs-[double]$beats[$i-1].AtMs)/1000
            $ticks=[double]$beats[$i].GameTick-[double]$beats[$i-1].GameTick
            if($dt -le 0 -or $dt -gt 2.5 -or $ticks -le 0 -or $beats[$i].Status -ne 'Executed') {$tickGaps++;continue}
            $tickRates.Add($ticks/$dt)
        }
        $processed=($delivered -and $badProcessing -eq 0 -and $a.ExecutedCommands -eq $expected -and $a.ConsoleCommands -eq $expected -and
            $a.FailedCommands -eq 0 -and $a.TimedOutCommands -eq 0 -and $a.PendingCommands -eq 0 -and
            $a.PauseLines -eq 0 -and $a.ForcedChunkVerified -eq $true -and
            $beats.Count -ge [int]($a.RequestedSeconds*.8) -and $tickGaps -eq 0 -and
            $beats[0].AtMs -le 1500 -and $beats[-1].AtMs -ge ($a.RequestedSeconds-1)*1000)
        if(-not $processed){$issues.Add('Minecraft acknowledgment/ticking/forced-chunk coverage failed or a pause was detected.')}
        $heapValid=$true
        foreach($j in $samples) {
            foreach($field in @('EpochMs','MonotonicNs','ProcessCpuNs','GcCount','GcCollectionMs','HeapUsedBytes','HeapCommittedBytes','HeapMaxBytes','JfrFlushes')){
                if((Get-BenchFiniteNumber $j.$field ('JVM '+$field)) -lt 0){throw ('Negative JVM '+$field)}
            }
            if($j.GcCount -lt 0 -or $j.GcCollectionMs -lt 0 -or $j.ProcessCpuNs -lt 0){throw 'Required JVM CPU/GC counters are undefined; missing data is not zero.'}
            if ($j.Pid -ne $a.JavaPid -or $j.HeapUsedBytes -lt 0 -or $j.HeapUsedBytes -gt $j.HeapCommittedBytes -or
                $j.HeapCommittedBytes -gt $j.HeapMaxBytes -or $j.HeapMaxBytes -lt ($a.HeapGB*1GB*.98) -or
                $j.HeapMaxBytes -gt ($a.HeapGB*1GB*1.02) -or $j.HeapCommittedBytes -lt (2GB*.98)) {$heapValid=$false}
        }
        $requestedView=if($a.Profile -eq 'Minimum'){2}elseif($a.Profile -eq 'Maximum'){32}else{12}
        $requestedSim=if($a.Profile -eq 'Minimum'){2}elseif($a.Profile -eq 'Maximum'){32}else{10}
        $effective=@{}
        foreach($line in [IO.File]::ReadAllLines((Join-Path $CaseDir 'effective-server.properties.txt'))){
            if($line -match '^(view-distance|simulation-distance)=([0-9]+)$'){
                if($effective.ContainsKey($Matches[1])){throw 'Duplicate effective server property.'}
                $effective[$Matches[1]]=[int]$Matches[2]
            }
        }
        $configProof=($a.RequestedMinHeapGB -eq 2 -and $a.RequestedViewDistance -eq $requestedView -and $a.RequestedSimulationDistance -eq $requestedSim -and
            $a.RequestedLowResourceMode -eq ($a.Profile -in @('Minimum','LowResource')) -and
            $effective.Count -eq 2 -and $effective['view-distance'] -ge 1 -and $effective['view-distance'] -le 32 -and
            $effective['simulation-distance'] -ge 1 -and $effective['simulation-distance'] -le 32 -and
            $a.EffectiveViewDistance -eq $effective['view-distance'] -and $a.EffectiveSimulationDistance -eq $effective['simulation-distance'])
        $configuration=($configProof -and $a.StartupPropertiesVerified -eq $true -and $heapValid -and $identity.Pid -eq $a.JavaPid -and
            @($identity.InputArguments) -ccontains '-Xms2G' -and @($identity.InputArguments) -ccontains ('-Xmx'+$a.HeapGB+'G') -and
            $null -ne $a.EffectiveViewDistance -and $null -ne $a.EffectiveSimulationDistance -and
            $tree.Count -ge 2 -and $tree[0].Pid -eq $a.JavaPid -and $tree[0].StartUtcTicks -eq $a.JavaStartUtcTicks -and
            $tree[-1].Pid -eq $s.AppProcessId -and $tree[-1].StartUtcTicks -eq $s.AppProcessStartUtcTicks)
        if(-not $configuration){$issues.Add('Actual JVM heap/identity/effective server settings were not independently established.')}
        if ($a.EffectiveViewDistance -ne $a.RequestedViewDistance -or $a.EffectiveSimulationDistance -ne $a.RequestedSimulationDistance) {$warnings.Add('Minecraft clamped or changed the requested chunk distances; compare both requested and effective values.')}
        if($samples.Count -lt [int]($a.RequestedSeconds*.9)){throw 'Insufficient in-JVM telemetry coverage.'}
        if(@($samples | Where-Object {$_.Pid -ne $a.JavaPid}).Count -gt 0){throw 'JVM telemetry identity mismatch.'}
        $jFirst=$samples[0];$jLast=$samples[-1]
        $span=([double]$jLast.MonotonicNs-$jFirst.MonotonicNs)/1e9
        if($span -lt ($a.RequestedSeconds*.9)){throw 'JVM CPU/heap time coverage below 90 percent.'}
        for($i=1;$i -lt $samples.Count;$i++){
            $monoMs=([double]$samples[$i].MonotonicNs-$samples[$i-1].MonotonicNs)/1e6
            $wallMs=[double]$samples[$i].EpochMs-$samples[$i-1].EpochMs
            if($monoMs -le 0 -or $monoMs -gt 2500){throw 'In-JVM monotonic telemetry gap exceeded 2.5 seconds or regressed.'}
            if($samples[$i].ProcessCpuNs -lt $samples[$i-1].ProcessCpuNs -or $samples[$i].GcCount -lt $samples[$i-1].GcCount -or $samples[$i].GcCollectionMs -lt $samples[$i-1].GcCollectionMs){throw 'Cumulative JVM CPU/GC counters regressed.'}
            if([Math]::Abs($wallMs-$monoMs) -gt 500){throw 'Wall clock changed during measurement; event/window alignment is unreliable.'}
            $wallSpanMs=[double]$samples[$i].EpochMs-$jFirst.EpochMs
            $monoSpanMs=([double]$samples[$i].MonotonicNs-$jFirst.MonotonicNs)/1e6
            if([Math]::Abs($wallSpanMs-$monoSpanMs) -gt 500){throw 'Cumulative wall/monotonic clock drift exceeded 500 ms; event/window alignment is unreliable.'}
        }
        $jCpu=([double]$jLast.ProcessCpuNs-$jFirst.ProcessCpuNs)/1e9/$span*100
        $osValid=@($os | Where-Object { -not [string]::IsNullOrWhiteSpace($_.JavaCpuTimeTicks) -and $_.JavaCount -eq '1' -and $_.JavaMetricsComplete -eq 'True'})
        if($osValid.Count -lt [int]($a.RequestedSeconds*.9)){throw 'Windows Java counter coverage below 90 percent.'}
        if($os.Count -ne $s.SampleCount){throw 'Monitor sample count differs from its CSV.'}
        # Independently derive the app average from every raw counter, just as
        # Java CPU is checked below. A claimed summary is not counter evidence.
        $counterRateVersion=1
        if($s.PSObject.Properties.Name -contains 'ProcessCounterRateVersion'){
            $counterRateVersion=Get-BenchFiniteNumber $s.ProcessCounterRateVersion 'process counter rate version'
            if($counterRateVersion -notin @(1,2)){throw 'Unknown process counter rate version.'}
        }
        if($counterRateVersion -eq 1){$warnings.Add('Legacy process CPU and I/O sample rates were rounded to whole numbers. The app CPU time-weighted average is independently recomputed from unrounded cumulative counters; use a fresh run for precise sample/phase rates.')}
        $previousAppTime=$null;$previousAppCpu=$null;$appRateCount=0
        foreach($sample in $os){
            $time=Get-BenchFiniteNumber $sample.AppCpuReadMonotonicTicks 'app CPU timestamp'
            $cpu=Get-BenchFiniteNumber $sample.AppCpuTimeTicks 'app CPU clock'
            $elapsed=($time-$anchor)/$frequency
            if($sample.AppPid -ne $s.AppProcessId -or $cpu -lt 0 -or $time -le 0 -or
                $elapsed -lt -.05 -or $elapsed -gt $duration+.5 -or
                [Math]::Abs((Get-BenchFiniteNumber $sample.ElapsedS 'monitor elapsed time')-$elapsed) -gt .5){throw 'App CPU sample identity/window is inconsistent.'}
            if($null -ne $previousAppTime){
                $dt=($time-$previousAppTime)/$frequency
                if($dt -le .01 -or $dt -gt 2.5 -or $cpu -lt $previousAppCpu){throw 'App CPU counters regressed, duplicated or contain a coverage gap.'}
                $rate=Get-BenchFiniteNumber $sample.AppCpuCorePct 'app CPU rate'
                $expectedRate=($cpu-$previousAppCpu)/1e7/$dt*100
                if($counterRateVersion -eq 1){$expectedRate=[Math]::Round($expectedRate)}
                if([Math]::Abs($rate-$expectedRate) -gt .000001){throw 'App CPU sample rate differs from its cumulative counters.'}
                $appRateCount++
            } elseif(-not [string]::IsNullOrWhiteSpace([string]$sample.AppCpuCorePct)){throw 'First app CPU sample has no preceding counter for its claimed rate.'}
            $previousAppTime=$time;$previousAppCpu=$cpu
        }
        $appSpan=([double]$os[-1].AppCpuReadMonotonicTicks-[double]$os[0].AppCpuReadMonotonicTicks)/$frequency
        if($appSpan -lt $duration*.9){throw 'App CPU time span covers less than 90 percent of the requested interval.'}
        $appCpu=([double]$os[-1].AppCpuTimeTicks-[double]$os[0].AppCpuTimeTicks)/1e7/$appSpan*100
        $monitorDuration=Get-BenchFiniteNumber $s.DurationSeconds 'monitor duration'
        if($monitorDuration -le 0){throw 'Monitor duration must be positive.'}
        $appCoverage=[Math]::Min(100.0,100.0*$appSpan/$monitorDuration)
        if($s.Metrics.AppCpuWeightedCounterPairs -ne $os.Count -or $s.Metrics.AppCpuCorePct.Count -ne $appRateCount -or
            [Math]::Abs((Get-BenchFiniteNumber $s.Metrics.AppCpuCorePctTimeWeighted 'app CPU average')-$appCpu) -gt .000001 -or
            [Math]::Abs((Get-BenchFiniteNumber $s.Metrics.AppCpuWeightedCoverageSeconds 'app CPU coverage seconds')-$appSpan) -gt .000001 -or
            [Math]::Abs((Get-BenchFiniteNumber $s.Metrics.AppCpuWeightedCoveragePct 'app CPU coverage percent')-$appCoverage) -gt .05){throw 'Claimed app CPU average/coverage differs from raw observations.'}
        $previousTime=$null;$previousCpu=$null
        foreach($sample in $osValid){
            $time=Get-BenchFiniteNumber $sample.JavaCpuReadMonotonicTicks 'Windows CPU timestamp'
            $cpu=Get-BenchFiniteNumber $sample.JavaCpuTimeTicks 'Windows CPU clock'
            $elapsed=($time-$anchor)/$frequency
            if($sample.JavaPid -ne $a.JavaPid -or $sample.JavaStartUtcTicks -ne $a.JavaStartUtcTicks -or
                $sample.AppPid -ne $s.AppProcessId -or $elapsed -lt -.05 -or $elapsed -gt $duration+.5 -or $cpu -lt 0){throw 'Windows sample identity/window is inconsistent.'}
            if([Math]::Abs((Get-BenchFiniteNumber $sample.ElapsedS 'monitor elapsed time')-$elapsed) -gt .5){throw 'Monitor elapsed time disagrees with CPU timestamp.'}
            if($null -ne $previousTime -and ($time -le $previousTime -or ($time-$previousTime)/$frequency -gt 2.5 -or $cpu -lt $previousCpu)){throw 'Windows CPU samples regressed, duplicated or contain a coverage gap.'}
            foreach($memory in @('JavaPrivateMB','JavaWorkingMB')){if((Get-BenchFiniteNumber $sample.$memory $memory) -lt 0){throw 'Negative process memory.'}}
            $previousTime=$time;$previousCpu=$cpu
        }
        $osSpan=([double]$osValid[-1].JavaCpuReadMonotonicTicks-[double]$osValid[0].JavaCpuReadMonotonicTicks)/[Diagnostics.Stopwatch]::Frequency
        if($osSpan -lt $duration*.9){throw 'Windows CPU time span covers less than 90 percent of the requested interval.'}
        $osCpu=([double]$osValid[-1].JavaCpuTimeTicks-[double]$osValid[0].JavaCpuTimeTicks)/1e7/$osSpan*100
        $private=Get-BenchDistribution ($osValid | ForEach-Object {[double]$_.JavaPrivateMB})
        $resident=Get-BenchDistribution ($osValid | ForEach-Object {[double]$_.JavaWorkingMB})
        $committed=Get-BenchDistribution ($samples | ForEach-Object {$_.HeapCommittedBytes/1MB})
        if(-not $heapValid -or $resident.Mean -lt 64 -or $private.Mean -lt [Math]::Max(128.0,$committed.Mean*.5)) {throw 'Implausible Windows Java memory counters relative to the independently measured heap.'}
        if($jCpu -lt 0 -or $osCpu -lt 0 -or [Math]::Abs($jCpu-$osCpu) -gt [Math]::Max(3.0,.15*$jCpu)) {throw 'Windows CPU counters disagree with the JVM OS MXBean CPU clock.'}
        $tickTimes=@($samples | ForEach-Object {$_.ObservedTickMs})
        foreach($tick in $tickTimes){if((Get-BenchFiniteNumber $tick 'tick duration') -le 0){throw 'Invalid native tick duration.'}}
        foreach($sample in $samples){
            if($sample.JfrReady -isnot [bool] -or $sample.JfrClosed -isnot [bool] -or $sample.JfrReady -ne $true -or $sample.JfrClosed -ne $false){throw 'JFR recording was not live throughout measurement.'}
        }
        if($samples[-1].JfrFlushes -le $samples[0].JfrFlushes){throw 'JFR consumer never flushed during measurement.'}
        if(@($events | Where-Object {$_.Kind -eq 'RecordingReady' -and $_.GcPauseEvent -eq $true -and $_.AllocationEvent -eq $true -and $_.Pid -eq $a.JavaPid -and $_.EpochMs -le $a.MeasureStartEpochMs}).Count -ne 1){throw 'Actual JFR metadata readiness is missing.'}
        foreach($event in $events){if($event.Pid -ne $a.JavaPid){throw 'JFR/GC event belongs to another JVM.'}}
        if($tickTimes.Count -lt [int]($a.RequestedSeconds*10)){throw 'Native Minecraft JMX tick-duration coverage is missing/insufficient for this server version.'}
        $capability=@($events | Where-Object {$_.Kind -eq 'Capability' -and $_.Jfr -eq $true}).Count -gt 0
        if(-not $capability -or @($events | Where-Object {$_.Kind -eq 'JfrError'}).Count -gt 0){throw 'JVM GC pause recording was unavailable or failed.'}
        if(@($during | Where-Object {$_.Kind -eq 'SamplerError'}).Count -gt 0){throw 'JVM diagnostics reported errors during measurement.'}
        $pauses=@($events | Where-Object {$_.Kind -eq 'GCPause' -and $_.StartEpochMs -ge $a.MeasureStartEpochMs -and $_.StartEpochMs -le $a.MeasureEndEpochMs})
        $allocated=@($events | Where-Object {$_.Kind -eq 'AllocationSample' -and $_.StartEpochMs -ge $a.MeasureStartEpochMs -and $_.StartEpochMs -le $a.MeasureEndEpochMs})
        foreach($pause in $pauses){if((Get-BenchFiniteNumber $pause.DurationMs 'JFR pause duration') -lt 0){throw 'Negative JFR pause duration.'}}
        $allocationBytes=0.0;foreach($sample in $allocated){$weight=Get-BenchFiniteNumber $sample.EstimatedBytes 'JFR allocation weight';if($weight -lt 0){throw 'Negative allocation weight.'};$allocationBytes+=$weight}
        if($a.RealCommandHandler){
            if(-not (Test-BenchDistributionEqual $a.EndToEndMs @($ops | ForEach-Object {$_.HandlerCompletedMs-$_.ReceivedMs}))){throw 'IRC handler end-to-end distribution differs from raw timestamps.'}
            foreach($stage in @(
                @{Name='ReceiveToParse';From='ReceivedMs';To='ParsedMs'},@{Name='ParseToQueue';From='ParsedMs';To='QueuedMs'},
                @{Name='QueueToDispatch';From='QueuedMs';To='DispatchedMs'},@{Name='DispatchToSubmit';From='DispatchedMs';To='SubmittedMs'},
                @{Name='SubmitToHandler';From='SubmittedMs';To='HandlerCompletedMs'})){
                $observations=@($ops | ForEach-Object {$_.($stage.To)-$_.($stage.From)})
                if(-not (Test-BenchDistributionEqual $a.LocalIRCStagesMs.($stage.Name) $observations)){throw ('IRC stage distribution differs from raw timestamps: '+$stage.Name)}
            }
            $nightProbeTimes=@($ops | Where-Object {$_.Command -ceq '!night'} | ForEach-Object {$_.AckMs-$_.HandlerCompletedMs})
            if(-not (Test-BenchDistributionEqual $a.LocalIRCStagesMs.HandlerToNightProbe $nightProbeTimes)){throw 'Night verification distribution differs from raw timestamps.'}
        }
        $uiValues=New-Object 'System.Collections.Generic.List[double]';$rawTimeouts=0;$previousQueued=-1.0;$previousTimedOut=$false
        foreach($probe in @($uiTrace)){
            $queued=Get-BenchFiniteNumber $probe.QueuedMs 'dispatcher enqueue time'
            if($queued -lt 0 -or $queued -ge $duration*1000 -or $queued -le $previousQueued){throw 'Dispatcher trace timestamps are invalid.'}
            if($previousQueued -ge 0 -and $queued-$previousQueued -gt 3500){throw 'Dispatcher probe coverage gap exceeded 3.5 seconds.'}
            if($previousTimedOut -and $queued-$previousQueued -lt 1999){throw 'Dispatcher probe began before the prior deadline could expire.'}
            $previousQueued=$queued
            $previousTimedOut=$probe.Status -ceq 'TimedOut'
            if($previousTimedOut){$rawTimeouts++;if($null -ne $probe.LatencyMs){throw 'Censored UI timeout has a fabricated latency.'}}
            elseif($probe.Status -ceq 'Completed'){$delay=Get-BenchFiniteNumber $probe.LatencyMs 'dispatcher delay';if($delay -lt 0 -or $delay -gt $a.DispatcherDeadlineMs+50){throw 'Invalid dispatcher delay.'};$uiValues.Add($delay)}
            else{throw 'Unknown dispatcher probe status.'}
        }
        if($uiTrace.Count -lt 2 -or [double]$uiTrace[0].QueuedMs -gt 1500 -or
            [double]$uiTrace[-1].QueuedMs -lt $duration*1000-3500 -or
            ([double]$uiTrace[-1].QueuedMs-[double]$uiTrace[0].QueuedMs) -lt $duration*900){throw 'Dispatcher probes do not cover the measured interval.'}
        if($a.DispatcherDeadlineMs -ne 2000 -or @($uiTrace).Count -ne $a.DispatcherProbeAttempts -or $rawTimeouts -ne $a.DispatcherProbeTimeouts -or
            -not (Test-BenchDistributionEqual $a.DispatcherLatencyMs $uiValues.ToArray()) -or
            -not (Test-BenchDistributionEqual $a.CommandLatencyMs @($ops | ForEach-Object {$_.HandlerCompletedMs-$_.SubmittedMs}))){throw 'Claimed latency distributions/counts differ from raw observations.'}
        $appMetrics=Get-BenchAppMonitorMetrics $os
        if($s.ObservedPings -ne $appMetrics.UiObserved){throw 'WM_NULL summary count differs from observed samples.'}
        # A timed-out probe takes two seconds before the usual one-second delay.
        # Count that verified coverage, but do not infer latency for a timeout.
        $dispatcherCoverage=$uiTrace.Count+2*$rawTimeouts
        $measurements=($s.JavaTargetPid -eq $a.JavaPid -and $s.JavaTargetStartUtcTicks -eq $a.JavaStartUtcTicks -and
            $s.Metrics.AppCpuCorePct.Count -ge [int]($a.RequestedSeconds*.9) -and $s.Metrics.AppCpuWeightedCoveragePct -ge 90 -and
            $s.ObservedPings -ge [int]($a.RequestedSeconds*.9) -and $dispatcherCoverage -ge [int]($a.RequestedSeconds*.8))
        if(-not $measurements){$issues.Add('Required process/UI measurements did not cover the workload.')}
        $metrics=[pscustomobject]@{
            AppResidentMiB=$appMetrics.AppResidentMiB;AppPrivateMiB=$appMetrics.AppPrivateMiB
            UiPingMs=$appMetrics.UiPingMs;UiFailureRatePct=$appMetrics.UiFailureRatePct
            DispatcherTimeouts=$rawTimeouts;DispatcherAttempts=$uiTrace.Count
            DispatcherTimeoutRatePct=(100.0*$rawTimeouts/$uiTrace.Count)
            DispatcherLatencyMs=$(if($rawTimeouts -eq 0){Get-BenchDistribution $uiValues.ToArray()}else{$null})
            JavaCpuCorePctWindows=$osCpu;JavaCpuCorePctJvm=$jCpu;JavaPrivateMiB=$private;JavaResidentMiB=$resident
            HeapUsedMiB=(Get-BenchDistribution ($samples | ForEach-Object {$_.HeapUsedBytes/1MB}));HeapCommittedMiB=$committed
            HeapMaxMiB=($jLast.HeapMaxBytes/1MB);HeapUsedPctMax=(Get-BenchDistribution ($samples | ForEach-Object {100.0*$_.HeapUsedBytes/$_.HeapMaxBytes}))
            JvmSamples=$samples.Count;JvmCoverageSeconds=$span
            JavaGCCollections=($jLast.GcCount-$jFirst.GcCount);JavaGCCollectionsPerMinute=($jLast.GcCount-$jFirst.GcCount)*60/$span
            JavaGCCollectionTimeMs=($jLast.GcCollectionMs-$jFirst.GcCollectionMs)
            JavaGCPauseMs=(Get-BenchDistribution ($pauses | ForEach-Object {$_.DurationMs}));JavaLongPausesOver200Ms=@($pauses | Where-Object {$_.DurationMs -gt 200}).Count
            AllocationEstimatedMiBPerSecond=$(if($allocated.Count -gt 0){$allocationBytes/1MB/$a.ActualSeconds}else{$null})
            TPS=(Get-BenchDistribution $tickRates.ToArray());ObservedTickMs=(Get-BenchDistribution $tickTimes)
            ObservedTickOverruns50Ms=@($tickTimes | Where-Object {$_ -gt 50}).Count;LowTpsIntervals=@($tickRates | Where-Object {$_ -lt 18}).Count
            TickMethod='Minecraft JMX long[] nanoseconds; changed ring slots, not an exhaustive trace. TPS from acknowledged game-time deltas.'
        }
        $warnings.Add('Allocation is a low-rate JFR sample estimate, not exact allocated bytes. GC collection time and JFR stop-the-world pauses are separate.')
        if($a.SchemaVersion -eq 5) {
            $playerMetrics=Test-BenchPlayerEvidence $CaseDir $a $allOps
            $metrics | Add-Member -NotePropertyName Players -NotePropertyValue $playerMetrics
            $warnings.Add('Connected creative-flight player simulation was measured. No human client rendering, combat, mining or Twitch network traffic was measured. Node.js adds separate host CPU/memory load.')
        } else {$warnings.Add('Historical console-only case: no connected player or gameplay was measured.')}
    } catch {$issues.Add($_.Exception.Message);$measurements=$false}
    return [pscustomobject]@{SchemaVersion=1;Valid=($execution -and $delivered -and $processed -and $configuration -and $measurements -and $issues.Count -eq 0);
        ExecutionSucceeded=$execution;WorkloadDelivered=$delivered;MinecraftProcessed=$processed;ConfigurationApplied=$configuration;RequiredMeasurementsValid=$measurements;
        Issues=$issues.ToArray();Warnings=$warnings.ToArray();Metrics=$metrics}
}
function Write-BenchEvidenceManifest([string]$CaseDir) {
    $names=@('audit.json','operations.json','heartbeats.json','jvm-identity.json','jvm-samples.jsonl','jvm-events.jsonl','java-process-tree.json','validation.json','effective-server.properties.txt','chat-windows.json','dispatcher-probes.json')
    $a=Get-Content -LiteralPath (Join-Path $CaseDir 'audit.json') -Raw | ConvertFrom-Json
    if($a.SchemaVersion -eq 5){$names+=@('player-plan.json','player-process.json','player-events.jsonl','player-samples.json','player-summary.json','player-stderr.txt')}
    $lines=@();foreach($name in $names){$path=Join-Path $CaseDir $name;if(Test-Path -LiteralPath $path -PathType Leaf){$lines+=((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash+'  '+$name)}}
    [IO.File]::WriteAllLines((Join-Path $CaseDir 'evidence-sha256.txt'),[string[]]$lines)
}
function Test-BenchEvidenceManifest([string]$CaseDir,[string]$ExpectedHash) {
    $manifest=Join-Path $CaseDir 'evidence-sha256.txt'
    if($ExpectedHash -notmatch '^[A-Fa-f0-9]{64}$' -or (Get-FileHash -LiteralPath $manifest -Algorithm SHA256).Hash -ine $ExpectedHash){return $false}
    $seen=@{}
    foreach($line in [IO.File]::ReadAllLines($manifest)) {
        if($line -cnotmatch '^([A-Fa-f0-9]{64})  ([a-z0-9.-]+)$'){return $false}
        $hash=$Matches[1];$name=$Matches[2]
        if($seen.ContainsKey($name)){return $false};$seen[$name]=$true
        if((Get-FileHash -LiteralPath (Join-Path $CaseDir $name) -Algorithm SHA256).Hash -ine $hash){return $false}
    }
    foreach($required in @('audit.json','operations.json','heartbeats.json','jvm-identity.json','jvm-samples.jsonl','jvm-events.jsonl','java-process-tree.json','validation.json','effective-server.properties.txt','chat-windows.json','dispatcher-probes.json')){if(-not $seen.ContainsKey($required)){return $false}}
    $a=Get-Content -LiteralPath (Join-Path $CaseDir 'audit.json') -Raw | ConvertFrom-Json
    if($a.SchemaVersion -eq 5){foreach($name in @('player-plan.json','player-process.json','player-events.jsonl','player-samples.json','player-summary.json','player-stderr.txt')){if(-not $seen.ContainsKey($name)){return $false}}}
    return $true
}
function Assert-BenchBuildFingerprint([string]$SyntheticFolder,[string]$ToolRoot) {
    $published=Join-Path $SyntheticFolder 'app'
    $saved=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $SyntheticFolder 'instrumented-build-fingerprint.json') -Raw | ConvertFrom-Json
    $entries=New-Object 'System.Collections.Generic.List[string]'
    $prefix=[IO.Path]::GetFullPath($published).TrimEnd([char[]]@('\','/'))
    foreach($file in @(Get-ChildItem -LiteralPath $published -Recurse -File -ErrorAction Stop | Sort-Object FullName)) {
        $relative=$file.FullName.Substring($prefix.Length).TrimStart([char[]]@('\','/')).Replace('\','/').ToLowerInvariant()
        $entries.Add($relative+'|'+(Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash)
    }
    foreach($name in @('Run-SyntheticBench.ps1','TwitchCraftBench.ps1','BenchInjection.cs.txt','BenchDiagnostics.cs.txt','BenchAutoHeap.cs.txt','BenchUi.cs.txt','BenchEvidence.cs.txt','BenchLocalPath.cs.txt','BenchPlayers.cs.txt','BenchPlayers.cjs','package.json','package-lock.json','BenchPlayerValidation.ps1','Setup-Players.ps1','BenchJvmAgent.jar','BenchValidation.ps1','PLAYER-RUNTIME.sha256','PLAYER-RUNTIME-SOURCES.json')) {
        $entries.Add('harness/'+$name.ToLowerInvariant()+'|'+(Get-FileHash -LiteralPath (Join-Path $ToolRoot $name) -Algorithm SHA256).Hash)
    }
    if($saved.SchemaVersion -ne 1 -or ($saved.Files -join "`n") -cne ($entries.ToArray() -join "`n")) {
        throw 'Instrumented build/harness fingerprint mismatch. Rebuild a fresh isolated copy; do not mix changed instrumentation with saved results.'
    }
}
function Assert-BenchRuntimeFingerprint([string]$CaseDir,[string]$OutputFolder) {
    $identity=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'jvm-identity.json') -Raw | ConvertFrom-Json
    $tree=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'java-process-tree.json') -Raw | ConvertFrom-Json
    if([string]$tree[0].ExecutableSha256 -notmatch '^[A-Fa-f0-9]{64}$'){throw 'Actual JVM executable fingerprint is missing.'}
    $current=[ordered]@{JavaVersion=[string]$identity.JavaVersion;JavaHome=[string]$identity.JavaHome;ExecutableSha256=[string]$tree[0].ExecutableSha256}
    $path=Join-Path $OutputFolder 'java-runtime-fingerprint.json'
    if(Test-Path -LiteralPath $path){
        $old=Get-Content -Encoding UTF8 -LiteralPath $path -Raw | ConvertFrom-Json
        if($old.JavaVersion -cne $current.JavaVersion -or $old.JavaHome -ine $current.JavaHome -or $old.ExecutableSha256 -ine $current.ExecutableSha256){throw 'Actual JVM changed between cases/resume; start a fresh run rather than mix runtimes.'}
    } else {
        [IO.File]::WriteAllText($path+'.tmp',($current | ConvertTo-Json))
        [IO.File]::Move($path+'.tmp',$path)
    }
}
function Assert-BenchAgentPackage([string]$ToolRoot) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $jar=[IO.Compression.ZipFile]::OpenRead((Join-Path $ToolRoot 'BenchJvmAgent.jar'))
    try {
        $entry=$jar.GetEntry('bench-agent-source.sha256')
        if($null -eq $entry){throw 'Agent source fingerprint is missing; rebuild the JVM agent.'}
        $reader=[IO.StreamReader]::new($entry.Open())
        try{$expected=$reader.ReadToEnd().Trim()}finally{$reader.Dispose()}
        if($expected -ine (Get-FileHash -LiteralPath (Join-Path $ToolRoot 'BenchJvmAgent.java') -Algorithm SHA256).Hash){throw 'Agent JAR and Java source do not match; rebuild before running.'}
    } finally {$jar.Dispose()}
}

function Test-SavedSyntheticCase($Row, [string]$MatrixFolder) {
    # A saved ValidRun flag is NOT evidence that the underlying measurements
    # still exist and match this case. Treat damaged or missing evidence as
    # incomplete and retry this exact case with a fresh isolated process.
    try {
        if ($null -eq $Row -or $Row.ValidRun -ne 'True') { return $false }
        $duration=[int]$Row.RequestedSeconds
        if ($duration -le 0 -or $duration % 60 -ne 0) { return $false }
        $scenario='synth_'+$Row.Profile+'_'+$Row.Window+'_'+$Row.Workload+'_m'+($duration/60)+'_r'+$Row.Repeat
        $detail=[string]$Row.DetailFolder
        if ([string]::IsNullOrWhiteSpace($detail) -or -not (Test-Path -LiteralPath $detail -PathType Container)) { return $false }
        $summaryFile=Join-Path $detail 'summary.json'
        $samplesFile=Join-Path $detail 'samples.csv'
        $auditFile=Join-Path $MatrixFolder ($scenario+'.json')
        # A completed-case flag alone cannot prove that the original process
        # exited cleanly, or that detailed evidence has not changed since capture.
        # These hashes were written AFTER measurement, not during sampling.
        if ([string]$Row.ProcessExitCode -cne '0') { return $false }
        foreach ($field in @('SummarySha256','SamplesSha256','AuditSha256')) {
            $value=[string]$Row.$field
            if ($value -notmatch '^[A-Fa-f0-9]{64}$') { return $false }
        }
        if (-not (Test-Path -LiteralPath $summaryFile -PathType Leaf) -or
            -not (Test-Path -LiteralPath $samplesFile -PathType Leaf) -or
            -not (Test-Path -LiteralPath $auditFile -PathType Leaf)) { return $false }
        if ((Get-FileHash -LiteralPath $summaryFile -Algorithm SHA256).Hash -ine $Row.SummarySha256 -or
            (Get-FileHash -LiteralPath $samplesFile -Algorithm SHA256).Hash -ine $Row.SamplesSha256 -or
            (Get-FileHash -LiteralPath $auditFile -Algorithm SHA256).Hash -ine $Row.AuditSha256) { return $false }
        $s=Get-Content -LiteralPath $summaryFile -Raw | ConvertFrom-Json
        $a=Get-Content -LiteralPath $auditFile -Raw | ConvertFrom-Json
        if ($s.Type -ne 'Monitor' -or $s.Completion -ne 'Completed duration' -or
            $s.Scenario -cne $scenario -or $s.PhaseMode -ne 'Fixed' -or
            $s.WorkloadSource -ne 'Synthetic' -or
            $s.AppProcessId -le 0 -or $s.AppProcessStartUtcTicks -le 0 -or
            [int]$s.AppProcessId -ne [int]$Row.MonitoredProcessId -or
            [string]$s.AppProcessStartUtcTicks -cne [string]$Row.MonitoredProcessStartUtcTicks -or
            $s.SampleCount -lt $duration*0.83 -or
            $s.DurationSeconds -lt ($duration-2) -or
            $s.DurationSeconds -gt ($duration+10) -or
            [Math]::Abs([double]$a.ActualSeconds-$duration) -gt 1.5 -or
            $s.Metrics.AppCpuCorePct.Count -lt $duration*0.66 -or
            $s.Metrics.AppWorkingMB.Count -lt $duration*0.83 -or
            $s.ObservedPings -lt $duration*0.66 -or
            $null -eq $s.Metrics.AppCpuCorePctTimeWeighted -or
            $null -eq $s.Metrics.AppCpuWeightedCoveragePct -or
            [double]$s.Metrics.AppCpuWeightedCoveragePct -lt 90 -or
            $a.Profile -cne $Row.Profile -or $a.Workload -cne $Row.Workload -or
            $a.Window -cne $Row.Window -or [int]$a.RequestedSeconds -ne $duration -or
            $a.StatisticsPersistenceVerified -ne $true -or
            $a.UiFlushVerified -ne $true -or $a.StatisticsExceptions -ne 0 -or
            $a.MissedMinecraftLogs -ne 0 -or $a.MissedTwitchLogs -ne 0 -or
            $a.MissedStatisticsCalls -ne 0 -or
            ($Row.Workload -in @('Stress','Cycle','Burst','Roster') -and
                ($a.MinecraftLogs -lt (400*$duration*0.985) -or
                 $a.TwitchLogs -lt (200*$duration*0.985) -or
                 $a.StatisticsCalls -lt (5*$duration*0.985) -or
                 $a.ViewerRosterUpdates -lt ($duration-2) -or
                 $a.MaximumProducerLagSeconds -gt 0.75)) -or
            ($Row.Workload -in @('Protocol','Tokens','LargeTokens','Dispatcher','Queue','Rendering') -and
                ($a.DiagnosticOperations -le 0 -or $a.DiagnosticFailures -ne 0 -or
                 $a.DiagnosticTimedBatchCount -le 0 -or $a.DiagnosticSampledBatchCount -le 0 -or
                 $a.DiagnosticSampledBatchCount -gt 8192 -or
                 $a.DiagnosticSampledBatchCount -gt $a.DiagnosticTimedBatchCount)) -or
            ($Row.Workload -eq 'LargeTokens' -and $a.DiagnosticSeededViewerAccounts -ne 5000) -or
            ($Row.Workload -eq 'Rendering' -and $a.DiagnosticWpfRenderingCallbacks -lt 30) -or
            ($Row.Workload -eq 'Queue' -and
                ($a.QueueAccepted -le 0 -or $a.QueueRejected -le 0 -or
                 $a.QueueAccepted -ne $a.QueueCompleted -or
                 $null -eq $a.QueueDrainMilliseconds)) -or
            ($Row.Workload -eq 'Cycle' -and
                $a.CompletedWindowTransitions -lt ([Math]::Floor($duration/10.0)-1)) -or
            -not [string]::IsNullOrWhiteSpace([string]$a.Error)) { return $false }
        # Check that CSV still has the underlying measurement rows rather
        # than only a summary claiming that samples were captured.
        $sampleLines=0
        $reader=[IO.File]::OpenText($samplesFile)
        try {while ($null -ne $reader.ReadLine()) {$sampleLines++}}
        finally {$reader.Dispose()}
        # Monitor CSV contains one header and exactly SampleCount data rows;
        # extra unindexed samples are not evidence of the claimed run either.
        if ($sampleLines -ne ([int]$s.SampleCount+1) -or $sampleLines -lt $duration*0.83) { return $false }
        return $true
    } catch { return $false }
}

# Shared acceptance criteria for guided real-world cases and offline comparisons.
    function Test-BenchGuidedEvidence($Record, [int]$ExpectedMinutes) {
        try {
            if ($null -eq $Record -or $Record.ValidRun -ne 'True' -or
                [string]::IsNullOrWhiteSpace([string]$Record.ResultFolder)) { return $false }
            $declaredKey=[string]$Record.Profile+'_'+[string]$Record.DeclaredServerHeapGB+'GB_'+[string]$Record.DeclaredWorkload+'_rep'+[string]$Record.Repeat
            if ([string]$Record.Key -cne $declaredKey) { return $false }
            $resultDir=[string]$Record.ResultFolder
            $summaryPath=Join-Path $resultDir 'summary.json'
            $samplesPath=Join-Path $resultDir 'samples.csv'
            if (-not (Test-Path -LiteralPath $summaryPath -PathType Leaf) -or
                -not (Test-Path -LiteralPath $samplesPath -PathType Leaf)) { return $false }
            # Check cryptographic evidence, not only CSV line counts.
            if ([string]$Record.SummarySha256 -notmatch '^[A-Fa-f0-9]{64}$' -or
                [string]$Record.SamplesSha256 -notmatch '^[A-Fa-f0-9]{64}$' -or
                [string]$Record.ProcessStamp -notmatch '^[0-9]+_[0-9]+$' -or
                (Get-FileHash -LiteralPath $summaryPath -Algorithm SHA256).Hash -ine $Record.SummarySha256 -or
                (Get-FileHash -LiteralPath $samplesPath -Algorithm SHA256).Hash -ine $Record.SamplesSha256) { return $false }
            $s=Get-Content -LiteralPath $summaryPath -Raw | ConvertFrom-Json
            if ($s.Type -ne 'Monitor' -or $s.Completion -ne 'Completed duration' -or
                $s.Scenario -cne $Record.Key -or $s.PhaseMode -ne 'Fixed' -or
                $s.WorkloadSource -ne 'Manual' -or
                [string]::IsNullOrWhiteSpace([string]$s.Machine.Sha256) -or
                [string]$Record.BinaryFingerprint -notmatch '^[A-Fa-f0-9]{64}$' -or
                [string]$s.Machine.BinaryFingerprint -cne [string]$Record.BinaryFingerprint -or
                ($s.AppProcessId.ToString()+'_'+$s.AppProcessStartUtcTicks.ToString()) -cne [string]$Record.ProcessStamp -or
                ($s.JavaTargetPid.ToString()+'_'+$s.JavaTargetStartUtcTicks.ToString()) -cne [string]$Record.JavaStamp -or
                $s.SampleCount -lt $ExpectedMinutes*54 -or
                $s.DurationSeconds -lt ($ExpectedMinutes*60-3) -or
                $s.DurationSeconds -gt ($ExpectedMinutes*60+10) -or
                $s.Metrics.AppWorkingMB.Count -lt $ExpectedMinutes*54 -or
                $s.Metrics.AppCpuCorePct.Count -lt $ExpectedMinutes*48 -or
                $s.ObservedPings -lt $ExpectedMinutes*48 -or
                $s.Metrics.JavaWorkingMB.Count -lt $ExpectedMinutes*45 -or
                $s.Metrics.JavaCpuCorePct.Count -lt $ExpectedMinutes*40 -or
                $null -eq $s.Metrics.AppCpuCorePctTimeWeighted -or
                $null -eq $s.Metrics.AppCpuWeightedCoveragePct -or
                $s.Metrics.AppCpuWeightedCoveragePct -lt 90) { return $false }
            # Count every raw sample and retain only the final ten CSV records
            # in one streaming pass. Loading the entire CSV a second time for
            # the tail needlessly allocates thousands of objects on long runs.
            $tailLines=New-Object 'System.Collections.Generic.Queue[string]'
            $reader=[IO.File]::OpenText($samplesPath)
            try {
                $header=$reader.ReadLine()
                if ([string]::IsNullOrWhiteSpace($header)) { return $false }
                $lineCount=1
                while ($null -ne ($line=$reader.ReadLine())) {
                    $lineCount++
                    $tailLines.Enqueue($line)
                    if ($tailLines.Count -gt 10) { [void]$tailLines.Dequeue() }
                }
            } finally { $reader.Dispose() }
            if ($lineCount -ne ([int]$s.SampleCount+1)) { return $false }
            # A JVM that exits at the end cannot pass based only on earlier
            # readings, even when total sample coverage is high.
            $csvTail=@([string[]](@($header)+@($tailLines.ToArray())) | ConvertFrom-Csv)
            if (@($csvTail | Where-Object { [int]$_.JavaCount -gt 0 }).Count -lt 5) { return $false }
            # Five early readings are not enough if the JVM disappeared in the
            # final seconds. Allow brief sampler jitter, but require a Java
            # observation among the final three samples of the actual run.
            if (@($csvTail | Select-Object -Last 3 | Where-Object { [int]$_.JavaCount -gt 0 }).Count -eq 0) { return $false }
            return $true
        } catch { return $false }
    }
){throw 'Minecraft 26.1 is no longer supported by UltraBench. Select Minecraft 26.3 or 26.4.'}
    if($ServerJar){$ServerJar=[IO.Path]::GetFullPath($ServerJar)}
    if($Directory){$Directory=[IO.Path]::GetFullPath($Directory)}
    if($JavaExe){$JavaExe=[IO.Path]::GetFullPath($JavaExe)}
    # In-process stages receive the complete selection verified by the master.
    # They still check EULA, isolation, hashes and the actual JVM independently.
    if($Version -and $ServerJar -and $JavaExe -and $Directory -and -not $VerifyRuntime){
        return [pscustomobject]@{Directory=$Directory;Version=$Version;Jar=$ServerJar;Java=$JavaExe}
    }
    $defaultDirectory=''
    $server=$null
    if($env:APPDATA){
        $appFolder=Join-Path $env:APPDATA 'TwitchCraft'
        $defaultDirectory=Join-Path $appFolder 'MCServer'
        $configFile=Join-Path $appFolder 'config.json'
        if([IO.File]::Exists($configFile)){
            try {$server=Get-BenchConfigField ([IO.File]::ReadAllText($configFile) | ConvertFrom-Json) 'Server'}
            catch {Write-Warning 'TwitchCraft saved settings could not be read. Searching for an existing local server.'}
        }
    }
    $savedDirectory=Get-BenchLocalPath (Get-BenchConfigField $server 'ServerDirectory')
    $savedJar=Get-BenchLocalPath (Get-BenchConfigField $server 'JarPath')
    $preferredVersion=$Version
    if(-not $preferredVersion -and -not $Directory){$preferredVersion=Get-BenchConfigField $server 'MinecraftVersion'}
    $preferredVersion=$preferredVersion -replace '^(26\.\d+)\.0$','$1'
    $configuredJava=Get-BenchConfigField (Get-BenchConfigField $server 'Java') 'ExecutablePath'
    Add-Type -AssemblyName System.IO.Compression
    $folders=if($Directory){@($Directory)}
        elseif($ServerJar){@([IO.Path]::GetDirectoryName($ServerJar),$savedDirectory,$defaultDirectory)}
        else {Get-BenchServerSearchFolders $savedDirectory $savedJar $defaultDirectory}
    $eulaMissing=$null
    $jdkMissing=$null
    $javaByMajor=@{}
    foreach($folder in $folders | Where-Object {$_} | Select-Object -Unique){
        if(-not [IO.Directory]::Exists($folder)){continue}
        $jars=if($ServerJar){@($ServerJar)}
            else {
                if($savedJar -and [IO.Path]::GetDirectoryName($savedJar) -ieq $folder){$savedJar}
                Get-ChildItem -LiteralPath $folder -Filter '*.jar' -File -ErrorAction SilentlyContinue |
                    Where-Object {$_.Name -match '^(?:twitchcraft-server|minecraft[_-]server|server)(?:[-_.][\d.]+)?\.jar$'} |
                    Sort-Object Name | ForEach-Object {$_.FullName}
            }
        foreach($jar in $jars | Select-Object -Unique){
            if(-not [IO.File]::Exists($jar)){continue}
            $info=Get-BenchServerJarInfo $jar
            if(-not $info -or ($preferredVersion -and $info.Version -cne $preferredVersion)){continue}
            if(-not (Test-BenchAcceptedEula $folder)){
                if(-not $eulaMissing){$eulaMissing=Join-Path $folder 'eula.txt'}
                continue
            }
            if(-not $javaByMajor.ContainsKey($info.JavaMajor)){
                $javaByMajor[$info.JavaMajor]=if($JavaExe){Find-BenchJava $JavaExe $info.JavaMajor -Explicit}
                    else {Find-BenchJava $configuredJava $info.JavaMajor}
            }
            $java=$javaByMajor[$info.JavaMajor]
            if(-not $java){
                if(-not $jdkMissing){
                    $jdkMissing="Minecraft $($info.Version) at $jar needs the Windows x64 JDK $($info.JavaMajor)."
                    if($JavaExe){$jdkMissing+=" The selected Java executable did not pass its version and architecture check: $JavaExe"}
                    $jdkMissing+="`nThe server JAR and accepted EULA were found. Install JDK $($info.JavaMajor) using Oracle's Windows x64 Installer, then reopen UltraBench."
                }
                continue
            }
            Write-Host ("Minecraft $($info.Version) JAR: $jar") -ForegroundColor Cyan
            Write-Host ("Accepted EULA: "+(Join-Path $folder 'eula.txt')) -ForegroundColor Cyan
            Write-Host ("Java $($info.JavaMajor) x64: $java") -ForegroundColor Cyan
            return [pscustomobject]@{Directory=$folder;Version=$info.Version;Jar=$jar;Java=$java}
        }
    }
    if($jdkMissing){throw ($jdkMissing+"`nhttps://www.oracle.com/java/technologies/downloads/")}
    $reason=if($eulaMissing){"Minecraft server JAR found. An accepted Minecraft EULA is needed at $eulaMissing."}
        elseif($ServerJar){"The selected JAR could not be read as a Minecraft $Version server: $ServerJar"}
        elseif($preferredVersion){"No matching Minecraft $preferredVersion server JAR was found for the saved TwitchCraft version."}
        else {'No usable Minecraft server JAR was found in the setup locations.'}
    throw (Get-BenchServerSetupHelp $reason)
}
function Test-BenchHeapRowIdentity($Row,$audit,$summary) {
    try {
        if([string]$Row.Repeat -cnotmatch '^(?:[1-9]|[12][0-9]|30)$'){return $false}
        if(($audit.PhaseMode -ceq 'FourPhase' -or ($audit.LocalIRCPath -and -not $audit.ChatSpikeRecovery)) -and [string]$Row.Repeat -cne '1'){return $false}
        $key=if($audit.ChatSpikeRecovery){'ChatSpike_rep'+$Row.Repeat}elseif($audit.LocalIRCPath){'LOCAL_SYNTHETIC_IRC_PATH'}elseif($audit.PhaseMode -eq 'FourPhase'){'AUTOMATED_FOUR_PHASE_MINECRAFT'}else{$audit.Profile+'_'+$audit.HeapGB+'GB_'+$audit.Workload+'_rep'+$Row.Repeat}
        if($audit.SchemaVersion -eq 5){$key+='_P'+$audit.PlayerCount;if([string]$Row.PlayerCount -cne [string]$audit.PlayerCount){return $false}}
        return ($Row.Key -ceq $key -and $summary.Scenario -ceq $key -and $Row.Profile -ceq $audit.Profile -and
            [string]$Row.HeapGB -ceq [string]$audit.HeapGB -and $Row.Workload -ceq $audit.Workload -and
            [string]$Row.AppPid -ceq [string]$summary.AppProcessId -and [string]$Row.AppStartUtcTicks -ceq [string]$summary.AppProcessStartUtcTicks -and
            $Row.JavaStamp -ceq ([string]$audit.JavaPid+'_'+[string]$audit.JavaStartUtcTicks))
    } catch {return $false}
}
function Export-BenchCsvInvariant($Objects,[string]$Path) {
    $previous=[Threading.Thread]::CurrentThread.CurrentCulture
    try {
        [Threading.Thread]::CurrentThread.CurrentCulture=[Globalization.CultureInfo]::InvariantCulture
        $Objects | Export-Csv -LiteralPath $Path -NoTypeInformation -Encoding UTF8
    } finally {[Threading.Thread]::CurrentThread.CurrentCulture=$previous}
}
function Get-BenchMinecraftCases([int[]]$Counts,[int]$Repeats,[string]$Mode) {
    foreach($count in $Counts) {
        switch($Mode) {
            'FourPhase' {
                [pscustomobject]@{Key="AUTOMATED_FOUR_PHASE_MINECRAFT_P$count";Profile='Normal';HeapGB=4;Load='FourPhase';Repeat=1;PlayerCount=$count}
            }
            'LocalPath' {
                [pscustomobject]@{Key="LOCAL_SYNTHETIC_IRC_PATH_P$count";Profile='Normal';HeapGB=4;Load='Low';Repeat=1;PlayerCount=$count}
            }
            'ChatSpike' {
                foreach($repeat in 1..$Repeats) {
                    [pscustomobject]@{Key="ChatSpike_rep${repeat}_P$count";Profile='Normal';HeapGB=4;Load='ChatSpike';Repeat=$repeat;PlayerCount=$count}
                }
            }
            'HeapMatrix' {
                foreach($repeat in 1..$Repeats) {
                    foreach($profile in @('Minimum','LowResource','Normal','Maximum')) {
                        foreach($heap in @(2,4,8,16)) {
                            foreach($load in @('Low','Normal','Heavy')) {
                                [pscustomobject]@{Key="${profile}_${heap}GB_${load}_rep${repeat}_P$count";Profile=$profile;HeapGB=$heap;Load=$load;Repeat=$repeat;PlayerCount=$count}
                            }
                        }
                    }
                }
            }
            default {throw "Unknown Minecraft benchmark mode: $Mode"}
        }
    }
}

function Get-BenchAppMonitorMetrics($Samples) {
    $resident=New-Object 'System.Collections.Generic.List[double]'
    $private=New-Object 'System.Collections.Generic.List[double]'
    $ui=New-Object 'System.Collections.Generic.List[double]'
    $observed=0
    $unresponsive=0
    foreach($sample in $Samples) {
        foreach($counter in @(@{Name='AppWorkingBytes';Values=$resident},@{Name='AppPrivateBytes';Values=$private})) {
            $bytes=Get-BenchFiniteNumber $sample.($counter.Name) $counter.Name
            if($bytes -le 0 -or $bytes -ne [Math]::Floor($bytes)){throw 'Invalid raw TwitchCraft memory counter.'}
            $counter.Values.Add($bytes/1MB)
        }
        switch -CaseSensitive ([string]$sample.UiResponsive) {
            'True' {
                $observed++
                $ms=Get-BenchFiniteNumber $sample.UiPingMs 'WM_NULL response time'
                if($ms -lt 0){throw 'Negative WM_NULL response time.'}
                $ui.Add($ms)
            }
            'False' {$observed++;$unresponsive++}
            '' {}
            default {throw 'Unknown WM_NULL observation status.'}
        }
        if($sample.UiResponsive -cne 'True' -and -not [string]::IsNullOrWhiteSpace($sample.UiPingMs)){
            throw 'A timed-out or unavailable WM_NULL probe has a reported latency.'
        }
    }
    return [pscustomobject]@{
        AppResidentMiB=(Get-BenchDistribution $resident.ToArray())
        AppPrivateMiB=(Get-BenchDistribution $private.ToArray())
        UiPingMs=(Get-BenchDistribution $ui.ToArray())
        UiObserved=$observed;UiUnresponsive=$unresponsive
        UiFailureRatePct=$(if($observed){100.0*$unresponsive/$observed}else{$null})
    }
}

function Get-BenchDistribution($Values) {
    $v=[System.Collections.Generic.List[double]]::new()
    foreach($value in $Values){
        if($null -eq $value){continue}
        $number=[double]$value
        if(-not [double]::IsNaN($number) -and -not [double]::IsInfinity($number)){$v.Add($number)}
    }
    if ($v.Count -eq 0) {return [pscustomobject]@{Count=0;Mean=$null;P50=$null;P95=$null;P99=$null;Max=$null}}
    $v.Sort()
    $sum=0.0
    foreach($number in $v){$sum+=$number}
    return [pscustomobject]@{Count=$v.Count;Mean=($sum/$v.Count);P50=$v[[Math]::Max(0,[int][Math]::Ceiling($v.Count*.5)-1)];P95=$v[[Math]::Max(0,[int][Math]::Ceiling($v.Count*.95)-1)];P99=$v[[Math]::Max(0,[int][Math]::Ceiling($v.Count*.99)-1)];Max=$v[-1]}
}

function Get-BenchFiniteNumber($Value,[string]$Name) {
    if($Value -is [int] -or $Value -is [long]){return [double]$Value}
    if($Value -is [double]){
        if([double]::IsNaN($Value) -or [double]::IsInfinity($Value)){throw ('Non-finite '+$Name)}
        return $Value
    }
    if($null -eq $Value -or $Value -is [bool] -or $Value -is [array]){throw ('Missing/non-numeric '+$Name)}
    $number=0.0
    $numericText=if($Value -is [IFormattable]){$Value.ToString($null,[Globalization.CultureInfo]::InvariantCulture)}else{[string]$Value}
    if(-not [double]::TryParse($numericText,[Globalization.NumberStyles]::Float,[Globalization.CultureInfo]::InvariantCulture,[ref]$number) -or [double]::IsNaN($number) -or [double]::IsInfinity($number)){throw ('Non-finite '+$Name)}
    return $number
}
function Test-BenchDistributionEqual($Claim,$Values) {
    $actual=Get-BenchDistribution $Values
    if($Claim.Count -ne $actual.Count){return $false}
    foreach($field in @('Mean','P50','P95','P99','Max')) {
        if($null -eq $actual.$field){if($null -ne $Claim.$field){return $false};continue}
        if([Math]::Abs((Get-BenchFiniteNumber $Claim.$field $field)-$actual.$field) -gt 0.000001){return $false}
    }
    return $true
}
function Test-BenchIndexedHashes($Row) {
    try {
        foreach($part in @(@{Name='summary.json';Hash='SummarySha256';Path=(Join-Path $Row.MonitorFolder 'summary.json')},@{Name='samples.csv';Hash='SamplesSha256';Path=(Join-Path $Row.MonitorFolder 'samples.csv')},@{Name='audit.json';Hash='AuditSha256';Path=$Row.AuditPath})){
            $expected=[string]$Row.($part.Hash)
            if($expected -notmatch '^[0-9A-Fa-f]{64}$' -or (Get-FileHash -LiteralPath $part.Path -Algorithm SHA256).Hash -ine $expected){return $false}
        }
        if(-not (Test-BenchEvidenceManifest (Split-Path -Parent $Row.AuditPath) ([string]$Row.EvidenceManifestSha256))){return $false}
        $audit=Get-Content -Encoding UTF8 -LiteralPath $Row.AuditPath -Raw | ConvertFrom-Json
        $summary=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $Row.MonitorFolder 'summary.json') -Raw | ConvertFrom-Json
        $minutes=([double]$audit.RequestedSeconds)/60.0
        # Also enforce the original autoheap runner's monitor completeness rules.
        # Reporters and comparisons must not accept a row that the runner would
        # have rejected, even if its CSV index and hashed raw files agree.
        return ((Test-BenchHeapRowIdentity $Row $audit $summary) -and
            $minutes -ge 1 -and $minutes -le 30 -and
            $summary.Type -eq 'Monitor' -and $summary.Completion -eq 'Completed duration' -and
            $summary.WorkloadSource -eq 'Synthetic' -and $summary.PhaseMode -ceq $audit.PhaseMode -and
            $summary.DurationSeconds -ge ([double]$audit.RequestedSeconds-1) -and
            $summary.DurationSeconds -le ([double]$audit.RequestedSeconds+10) -and
            $summary.Metrics.JavaWorkingMB.Count -ge $minutes*50 -and
            $summary.Metrics.JavaCpuCorePct.Count -ge $minutes*45 -and
            $summary.Metrics.AppCpuCorePct.Count -ge $minutes*45)
    } catch {return $false}
}

# Report-only reuse within one runner invocation. Cached entries contain the
# small verdict/aggregate object, never raw traces. Every lookup still checks
# the indexed hashes and the complete raw evidence manifest.
function Get-BenchValidatorFingerprint([string]$ToolRoot) {
    return ((Get-FileHash -LiteralPath (Join-Path $ToolRoot 'BenchValidation.ps1') -Algorithm SHA256).Hash+'|'+
        (Get-FileHash -LiteralPath (Join-Path $ToolRoot 'BenchPlayerValidation.ps1') -Algorithm SHA256).Hash+'|'+
        $PSVersionTable.PSVersion.ToString()+'|'+[Environment]::Version.ToString()+'|'+[Diagnostics.Stopwatch]::Frequency)
}
function Get-BenchEvidenceCacheKey($Row) {
    return (([IO.Path]::GetFullPath([string]$Row.AuditPath))+'|'+([IO.Path]::GetFullPath([string]$Row.MonitorFolder))+'|'+
        [string]$Row.EvidenceManifestSha256+'|'+[string]$Row.SummarySha256+'|'+[string]$Row.SamplesSha256+'|'+[string]$Row.AuditSha256)
}
function Get-BenchReportEvidence($Row,$Cache,[string]$ValidatorFingerprint) {
    if(-not (Test-BenchIndexedHashes $Row)){return [pscustomobject]@{HashesValid=$false;Validation=$null;FromCache=$false}}
    $validation=$null;$cached=$false
    if($null -ne $Cache -and -not [string]::IsNullOrWhiteSpace($ValidatorFingerprint)){
        try {
            $key=Get-BenchEvidenceCacheKey $Row
            if($Cache.ContainsKey($key)){
                $entry=$Cache[$key]
                if($entry.ValidatorFingerprint -ceq $ValidatorFingerprint -and $entry.Validation.Valid -eq $true){
                    $validation=$entry.Validation;$cached=$true
                }
            }
        } catch { # A malformed/stale cache is only a miss, never failed evidence.
            $validation=$null;$cached=$false
        }
    }
    if($null -eq $validation){$validation=Test-BenchHeapEvidence (Split-Path -Parent $Row.AuditPath) $Row.MonitorFolder}
    return [pscustomobject]@{HashesValid=$true;Validation=$validation;FromCache=$cached}
}

function Read-BenchJsonLines([string]$Path) {
    # Stream long JVM trace files instead of materializing every raw line.
    # All nonblank JSON records are still parsed and validated by callers.
    $reader=[IO.File]::OpenText($Path)
    try {
        while ($null -ne ($line=$reader.ReadLine())) {
            if (-not [string]::IsNullOrWhiteSpace($line)) { ConvertFrom-Json -InputObject $line -ErrorAction Stop }
        }
    } finally { $reader.Dispose() }
}
function Read-BenchJsonArray([string]$Path) {
    $json=[IO.File]::ReadAllText($Path)
    if(-not $json.TrimStart().StartsWith('[')){throw ('Expected a JSON array: '+$Path)}
    $records=ConvertFrom-Json -InputObject $json -ErrorAction Stop
    # Windows PowerShell 5.1 emits the array as one pipeline object. Explicit
    # enumeration also handles PowerShell 7, singleton arrays and empty arrays.
    foreach($record in $records){$record}
}
function Confirm-BenchJvm([string]$CaseDir,[string]$Nonce,[int]$AppPid,[long]$AppStart,[string]$Jar,[int]$HeapGB) {
    $identity=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'jvm-identity.json') -Raw | ConvertFrom-Json
    if ($identity.Nonce -cne $Nonce -or $identity.SchemaVersion -ne 1) {throw 'JVM identity nonce/schema mismatch.'}
    $actual=Get-Process -Id ([int]$identity.Pid) -ErrorAction Stop
    $stamp=$actual.StartTime.ToUniversalTime().Ticks
    $createdMs=([DateTimeOffset]$actual.StartTime.ToUniversalTime()).ToUnixTimeMilliseconds()
    if ([Math]::Abs($createdMs-[long]$identity.StartEpochMs) -gt 10000) {throw 'JVM runtime start disagrees with Windows process creation.'}
    $all=@(Get-CimInstance Win32_Process -ErrorAction Stop)
    $byId=@{};foreach($item in $all) {$byId[[int]$item.ProcessId]=$item}
    $tree=New-Object 'System.Collections.Generic.List[object]'
    $id=[int]$identity.Pid; $found=$false; $childStart=[long]::MaxValue
    for($depth=0;$depth -lt 12;$depth++) {
        if (-not $byId.ContainsKey($id)) {throw 'JVM ancestor disappeared during identity verification.'}
        $item=$byId[$id];$p=Get-Process -Id $id -ErrorAction Stop
        $start=$p.StartTime.ToUniversalTime().Ticks
        if ($start -gt $childStart) {throw 'JVM ancestor PID was reused.'}
        $childStart=$start
        $imageHash=if($depth -eq 0){(Get-FileHash -LiteralPath ([string]$item.ExecutablePath) -Algorithm SHA256).Hash}else{''}
        $tree.Add([pscustomobject]@{Pid=$id;ParentPid=[int]$item.ParentProcessId;StartUtcTicks=$start;ExecutablePath=$item.ExecutablePath;ExecutableSha256=$imageHash;CommandLine=$item.CommandLine})
        if ($id -eq $AppPid) {if($start -ne $AppStart){throw 'Application PID was reused.'};$found=$true;break}
        $id=[int]$item.ParentProcessId
    }
    if (-not $found) {throw 'Actual JVM is not descended from this isolated TwitchCraft process.'}
    $cmd=[string]$byId[[int]$identity.Pid].CommandLine
    $args=@($identity.InputArguments)
    if ($args -cnotcontains '-Xms2G' -or $args -cnotcontains ('-Xmx'+$HeapGB+'G') -or
        $cmd -notmatch ('(?i)(?:^|[\s"])\-Xmx'+$HeapGB+'G(?:$|[\s"])') -or
        $cmd -notmatch '(?i)(?:^|[\s"])\-Xms2G(?:$|[\s"])' -or
        $cmd.IndexOf([IO.Path]::GetFullPath($Jar),[StringComparison]::OrdinalIgnoreCase) -lt 0 -or
        ([string]$identity.Command).IndexOf([IO.Path]::GetFullPath($Jar),[StringComparison]::OrdinalIgnoreCase) -lt 0) {
        throw 'Actual in-JVM arguments/Windows command line do not identify the requested disposable Minecraft JVM.'
    }
    $image=[string]$byId[[int]$identity.Pid].ExecutablePath
    $javaBin=Join-Path ([string]$identity.JavaHome) 'bin'
    if (-not ([string]::Equals($image,(Join-Path $javaBin 'java.exe'),[StringComparison]::OrdinalIgnoreCase) -or
        [string]::Equals($image,(Join-Path $javaBin 'javaw.exe'),[StringComparison]::OrdinalIgnoreCase))) {throw 'JVM executable does not agree with java.home.'}
    [IO.File]::WriteAllText((Join-Path $CaseDir 'java-process-tree.json'),(ConvertTo-Json -InputObject $tree.ToArray() -Depth 6))
    return [pscustomobject]@{Pid=[int]$identity.Pid;StartTicks=$stamp;CommandLine=$cmd}
}
function Test-BenchHeapEvidence([string]$CaseDir,[string]$MonitorDir) {
    $issues=New-Object 'System.Collections.Generic.List[string]'
    $warnings=New-Object 'System.Collections.Generic.List[string]'
    $execution=$false;$delivered=$false;$processed=$false;$configuration=$false;$measurements=$false
    $metrics=$null
    try {
        $a=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'audit.json') -Raw | ConvertFrom-Json
        $s=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $MonitorDir 'summary.json') -Raw | ConvertFrom-Json
        $identity=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'jvm-identity.json') -Raw | ConvertFrom-Json
        $tree=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'java-process-tree.json') -Raw | ConvertFrom-Json
        $allOps=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'operations.json') -Raw | ConvertFrom-Json
        $ops=@($allOps | Where-Object {$_.Kind -in @('Workload','LocalIRC')})
        $beats=@(Read-BenchJsonArray (Join-Path $CaseDir 'heartbeats.json') | Sort-Object AtMs)
        $allSamples=@(Read-BenchJsonLines (Join-Path $CaseDir 'jvm-samples.jsonl'))
        $samples=@($allSamples | Where-Object {$_.EpochMs -ge $a.MeasureStartEpochMs -and $_.EpochMs -le $a.MeasureEndEpochMs})
        $events=@(Read-BenchJsonLines (Join-Path $CaseDir 'jvm-events.jsonl'))
        $during=@($events | Where-Object {$_.EpochMs -ge $a.MeasureStartEpochMs -and $_.EpochMs -le $a.MeasureEndEpochMs})
        $os=@(Import-Csv -LiteralPath (Join-Path $MonitorDir 'samples.csv'))
        $registeredMix=@('!night','!troll','!help','!playerlist','!tokens','!tokenleaderboard','!tokenrank','!anvil')
        if($a.SchemaVersion -ne 5 -or $a.RealCommandHandler -ne $true -or $a.GameplayCommand -cne 'Mixed' -or
            $a.GameplayNightCost -le 0 -or $a.GameplayTrollCost -le 0 -or $a.GameplayAnvilCost -le 0 -or
            $a.AnvilInterval -ne 64 -or $a.BenchmarkViewerCount -ne 32 -or
            $a.DaytimeQuery -cnotin @('time query daytime','time query minecraft:day') -or
            @($a.CommandMix).Count -ne $registeredMix.Count){
            throw 'Only the documented real mixed-command workload is accepted; start a fresh run.'
        }
        for($mixIndex=0;$mixIndex -lt $registeredMix.Count;$mixIndex++){
            if($a.CommandMix[$mixIndex] -cne $registeredMix[$mixIndex]){
                throw 'Recorded command mix differs from the actual workload contract.'
            }
        }
        $sampleSchemas=@{}
        foreach($sample in $allSamples){
            $sampleSchema=1
            if($sample.PSObject.Properties.Name -contains 'SampleSchemaVersion'){
                $sampleSchema=Get-BenchFiniteNumber $sample.SampleSchemaVersion 'JVM sample schema'
                if($sampleSchema -ne 2){throw 'Unknown JVM sample schema.'}
                # JFR can deliver measured events during the post-window drain.
                # Check the entire trace, including startup and drain samples.
                if((Get-BenchFiniteNumber $sample.EventWriteFailures 'JVM event write failures') -ne 0){throw 'JVM diagnostic event writes failed; missing GC/JFR events cannot be treated as zero.'}
            }
            $sampleSchemas[[string]$sampleSchema]=$true
        }
        if($sampleSchemas.Count -ne 1){throw 'JVM sample schema changed or telemetry is missing.'}
        if($sampleSchemas.ContainsKey('1')){$warnings.Add('Legacy JVM telemetry has no event-write loss counter. JFR readiness is checked, but file-specific event write loss cannot be independently excluded. Use fresh captures for stronger GC/JFR evidence.')}
        if($a.Profile -cnotin @('Minimum','LowResource','Normal','Maximum') -or $a.HeapGB -notin @(2,4,8,16) -or
            $a.PhaseMode -cnotin @('Fixed','FourPhase') -or $a.LocalIRCPath -isnot [bool] -or $a.ChatSpikeRecovery -isnot [bool]){throw 'Invalid profile/heap/workload schema.'}
        $duration=Get-BenchFiniteNumber $a.RequestedSeconds 'requested duration'
        if($duration -lt 60 -or $duration -gt 1800 -or $duration -ne [Math]::Floor($duration)){throw 'Unsupported measured duration.'}
        if($a.PhaseMode -eq 'FourPhase'){
            if($duration -ne 1200 -or $a.Workload -cne 'FourPhase' -or $a.Profile -cne 'Normal' -or $a.HeapGB -ne 4 -or $a.LocalIRCPath){throw 'Invalid four-phase configuration.'}
        } elseif($a.Workload -cnotin @('Low','Normal','Heavy','ChatSpike')){throw 'Unknown fixed workload.'}
        if ($a.ChatSpikeRecovery -ne ($a.Workload -ceq 'ChatSpike')) {throw 'Chat spike workload flag does not match the experiment.'}
        if ($a.ChatSpikeRecovery -and ($a.Profile -cne 'Normal' -or $a.HeapGB -ne 4 -or $duration -ne 120 -or -not $a.LocalIRCPath)) {throw 'Invalid chat spike experiment configuration.'}
        if($a.LocalIRCPath -and -not $a.ChatSpikeRecovery -and ($a.Profile -cne 'Normal' -or $a.HeapGB -ne 4 -or $a.Workload -cne 'Low')){throw 'Local IRC test is not the specified separate scenario.'}
        if(-not $a.LocalIRCPath -and -not $a.ChatSpikeRecovery -and $a.Workload -ceq 'Low' -and $a.Profile -cnotin @('Minimum','LowResource','Normal','Maximum')){throw 'Unexpected profile.'}
        $frequency=Get-BenchFiniteNumber $a.MonotonicFrequency 'clock frequency'
        $anchor=Get-BenchFiniteNumber $a.MeasureStartTimestamp 'measurement start clock'
        if($frequency -ne [Diagnostics.Stopwatch]::Frequency -or $s.MonotonicFrequency -ne $frequency -or $anchor -le 0 -or
            $s.MeasureStartTimestamp -ne $a.MeasureStartTimestamp -or $s.MeasureStartEpochMs -ne $a.MeasureStartEpochMs){throw 'Workload/monitor measurement clocks do not agree.'}
        if([Math]::Abs(($a.MeasureEndEpochMs-$a.MeasureStartEpochMs)-1000*(Get-BenchFiniteNumber $a.ActualSeconds 'actual duration')) -gt 2){throw 'Measured wall-clock window does not match monotonic duration.'}
        $chatTrace=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'chat-windows.json') -Raw | ConvertFrom-Json
        $uiTrace=@(Read-BenchJsonArray (Join-Path $CaseDir 'dispatcher-probes.json'))
        $execution=($a.SchemaVersion -in @(4,5) -and $a.ServerReady -eq $true -and $a.Failures -eq 0 -and
            $a.ShutdownGraceful -eq $true -and $a.JavaExitCode -eq 0 -and
            [string]::IsNullOrWhiteSpace([string]$a.Error) -and $s.Completion -eq 'Completed duration' -and
            $a.ActualSeconds -ge $a.RequestedSeconds -and $a.ActualSeconds -le ($a.RequestedSeconds+.5))
        if (-not $execution) {$issues.Add('Execution/readiness/duration or cleanup failed.')}
        $expected=if($a.ChatSpikeRecovery){320}elseif($a.PhaseMode -eq 'FourPhase'){3720}else{[int]$a.RequestedSeconds * $(if($a.Workload -eq 'Low'){1}elseif($a.Workload -eq 'Normal'){2}else{8})}
        $expectedChat=if($a.ChatSpikeRecovery){3240}elseif($a.PhaseMode -eq 'FourPhase'){44400}else{[int]$a.RequestedSeconds * $(if($a.Workload -eq 'Low'){1}elseif($a.Workload -eq 'Normal'){20}else{100})}
        $unique=@{};$badDelivery=0;$badProcessing=0
        $rate=if($a.Workload -eq 'Low'){1}elseif($a.Workload -eq 'Normal'){2}else{8}
        $chatRate=if($a.Workload -eq 'Low'){1}elseif($a.Workload -eq 'Normal'){20}else{100}
        $ops=@($ops | Sort-Object ScheduledMs)
        $verificationOps=@($allOps | Where-Object {$_.Kind -ceq 'Verification'})
        $verificationById=@{}
        foreach($verify in $verificationOps){
            if([string]$verify.ID -cnotmatch '^tcb[1-9][0-9]*$' -or $verificationById.ContainsKey([string]$verify.ID)){$badProcessing++}
            $verificationById[[string]$verify.ID]=$verify
            if($verify.TimeBasis -cne 'Measured' -or $verify.Command -cne $a.DaytimeQuery -or $verify.Status -cne 'Executed' -or
                (Get-BenchFiniteNumber $verify.Result 'server verification') -lt 0 -or $verify.Result -ge 24000 -or
                (Get-BenchFiniteNumber $verify.SubmittedMs 'verification submitted') -gt (Get-BenchFiniteNumber $verify.WrittenMs 'verification written') -or
                $verify.AckMs -lt $verify.SubmittedMs -or $verify.AckMs -gt $duration*1000){$badProcessing++}
        }
        $linkedVerification=@{}
        $expectedVerifications=0
        $expectedTokenSpend=0
        $expectedPerViewer=[int[]]::new([int]$a.BenchmarkViewerCount)
        $chargeMethod=if($a.PSObject.Properties.Name -contains 'ChargeObservationMethod'){[string]$a.ChargeObservationMethod}else{''}
        $paidObserver=$chargeMethod -ceq 'PaidCommitObserver-v1'
        if($chargeMethod -and -not $paidObserver){throw 'Unknown token-charge measurement method.'}
        for($index=0;$index -lt $ops.Count;$index++) {
            $op=$ops[$index]
            if([string]$op.ID -cnotmatch '^tcb[1-9][0-9]*$' -or $unique.ContainsKey([string]$op.ID)){$badDelivery++};$unique[[string]$op.ID]=$true
            $due=if($a.ChatSpikeRecovery){
                $cycle=[int][Math]::Floor($index / 80);$position=$index % 80
                if($position -lt 30){(30000.0*$cycle)+($position*500.0)}
                elseif($position -lt 70){(30000.0*$cycle)+15000+(($position-30)*125.0)}
                else{(30000.0*$cycle)+20000+(($position-70)*1000.0)}
            }elseif($a.PhaseMode -eq 'FourPhase'){if($index -lt 840){240000+$index*500.0}else{660000+($index-840)*125.0}}else{$index*1000.0/$rate}
            $scheduled=Get-BenchFiniteNumber $op.ScheduledMs 'scheduled command time'
            $attempt=Get-BenchFiniteNumber $op.AttemptMs 'command attempt time'
            $submitted=Get-BenchFiniteNumber $op.SubmittedMs 'command submission time'
            $written=Get-BenchFiniteNumber $op.WrittenMs 'handler completion/write time'
            $handler=Get-BenchFiniteNumber $op.HandlerCompletedMs 'handler completion time'
            $latency=Get-BenchFiniteNumber $op.LatencyMs 'registered handler latency'
            $expectedKind=if($a.LocalIRCPath){'LocalIRC'}else{'Workload'}
            $expectedCommand=if($index%$a.AnvilInterval -eq ($a.AnvilInterval-1)){'!anvil'}else{$registeredMix[$index%($registeredMix.Count-1)]}
            $expectedCharge=if($expectedCommand -ceq '!night'){$a.GameplayNightCost}elseif($expectedCommand -ceq '!troll'){$a.GameplayTrollCost}elseif($expectedCommand -ceq '!anvil'){$a.GameplayAnvilCost}else{0}
            $expectedViewer='benchviewer'+(($index%$a.BenchmarkViewerCount)+1).ToString('00')
            $expectedTokenSpend+=$expectedCharge
            $expectedPerViewer[$index%$a.BenchmarkViewerCount]+=$expectedCharge
            if($paidObserver -and $op.TokenChargeEvents -ne $(if($expectedCharge -gt 0){1}else{0})){$badProcessing++}
            if($op.TimeBasis -cne 'Measured' -or $op.Kind -cne $expectedKind -or $op.Command -cne $expectedCommand -or
                $op.Viewer -cne $expectedViewer -or $op.HandlerSucceeded -isnot [bool] -or $op.HandlerSucceeded -ne $true -or
                [Math]::Abs($scheduled-$due) -gt .001 -or $attempt -lt $due-.001 -or $submitted -lt $attempt -or
                $written -ne $handler -or $written -lt $submitted -or
                $written-$due -gt 250 -or $written -ge $duration*1000 -or $written -lt 0){$badDelivery++}
            if($a.PhaseMode -eq 'FourPhase' -and (($index -lt 840 -and $written -ge 660000) -or $written -ge 1020000)){$badDelivery++}
            if ($op.Status -cne 'Executed' -or $op.Result -ne 1 -or
                [Math]::Abs($latency-($handler-$submitted)) -gt .000001 -or
                (Get-BenchFiniteNumber $op.TokensCharged 'paid tokens') -ne $expectedCharge){$badProcessing++}
            $verificationId=[string]$op.VerificationId
            if($expectedCommand -ceq '!night'){
                $expectedVerifications++
                $ack=Get-BenchFiniteNumber $op.AckMs 'night verification acknowledgment'
                if(-not $verificationById.ContainsKey($verificationId) -or $linkedVerification.ContainsKey($verificationId)){$badProcessing++}
                else {
                    $linkedVerification[$verificationId]=$true
                    $verification=$verificationById[$verificationId]
                    if($ack -ne (Get-BenchFiniteNumber $verification.AckMs 'verification ack') -or
                        (Get-BenchFiniteNumber $verification.SubmittedMs 'verification submitted') -lt $handler -or
                        $ack -lt $handler -or $ack -gt $duration*1000 -or
                        [Math]::Abs((Get-BenchFiniteNumber $op.VerificationLatencyMs 'night verification latency')-($ack-$handler)) -gt .000001 -or
                        $verification.Result -lt 13000 -or $verification.Result -ge 14000){$badProcessing++}
                }
            } elseif ($verificationId.Length -ne 0 -or $null -ne $op.AckMs -or $null -ne $op.VerificationLatencyMs){$badProcessing++}
            if($a.RealCommandHandler){
                $stages=@($attempt,(Get-BenchFiniteNumber $op.ReceivedMs 'IRC receive time'),(Get-BenchFiniteNumber $op.ParsedMs 'IRC parse time'),(Get-BenchFiniteNumber $op.QueuedMs 'IRC queue time'),(Get-BenchFiniteNumber $op.DispatchedMs 'IRC dispatch time'),$submitted,$handler)
                for($stage=1;$stage -lt $stages.Count;$stage++){if($stages[$stage] -lt $stages[$stage-1]){$badProcessing++}}
                if([Math]::Abs((Get-BenchFiniteNumber $op.EndToEndMs 'IRC-to-handler latency')-($handler-$stages[1])) -gt .000001){$badProcessing++}
            }
        }
        if(@($allOps | Where-Object {$_.Kind -cnotin @('Setup','Heartbeat','Boundary','Workload','LocalIRC','Verification','PlayerSetup','PlayerProbe')}).Count){$badDelivery++}
        if($verificationOps.Count -ne $expectedVerifications -or $linkedVerification.Count -ne $expectedVerifications -or
            $a.ExpectedGameplayTokenSpend -ne $expectedTokenSpend -or
            (Get-BenchFiniteNumber $a.InitialGameplayTokens 'initial gameplay tokens') -
            (Get-BenchFiniteNumber $a.FinalGameplayTokens 'final gameplay tokens') -ne $expectedTokenSpend){$badProcessing++}
        if($paidObserver){
            $initialViewer=@($a.InitialViewerBalances)
            $finalViewer=@($a.FinalViewerBalances)
            if($initialViewer.Count -ne $a.BenchmarkViewerCount -or $finalViewer.Count -ne $a.BenchmarkViewerCount){
                throw 'Native observer lacks complete per-viewer token evidence.'
            }
            $startTotal=0.0;$endTotal=0.0
            for($viewerIndex=0;$viewerIndex -lt $a.BenchmarkViewerCount;$viewerIndex++){
                $before=Get-BenchFiniteNumber $initialViewer[$viewerIndex] 'initial viewer tokens'
                $after=Get-BenchFiniteNumber $finalViewer[$viewerIndex] 'final viewer tokens'
                if($before -lt 0 -or $after -lt 0 -or $before-$after -ne $expectedPerViewer[$viewerIndex]){$badProcessing++}
                $startTotal+=$before;$endTotal+=$after
            }
            if($startTotal -ne $a.InitialGameplayTokens -or $endTotal -ne $a.FinalGameplayTokens){$badProcessing++}
        }
        if(@($chatTrace).Count -ne $duration){$badDelivery++}
        $chatTotal=0;$chatLate=0
        for($second=0;$second -lt @($chatTrace).Count;$second++){
            $window=$chatTrace[$second]
            $needed=if($a.ChatSpikeRecovery){$part=$second % 30;if($part -lt 15){20}elseif($part -lt 20){100}else{1}}elseif($a.PhaseMode -eq 'FourPhase'){if($second -lt 240 -or $second -ge 1020){0}elseif($second -lt 660){20}else{100}}else{$chatRate}
            if($window.Second -ne $second -or $window.Count -ne $needed){$badDelivery++}
            $chatTotal+=$window.Count;$chatLate+=$window.LateCount
            if($needed -eq 0){if($null -ne $window.FirstMs -or $null -ne $window.LastMs -or $window.LateCount -ne 0){$badDelivery++};continue}
            $first=Get-BenchFiniteNumber $window.FirstMs 'first chat time';$last=Get-BenchFiniteNumber $window.LastMs 'last chat time'
            $minimum=Get-BenchFiniteNumber $window.MinLatenessMs 'minimum chat lateness';$maximum=Get-BenchFiniteNumber $window.MaxLatenessMs 'maximum chat lateness'
            if($a.PhaseMode -eq 'FourPhase' -and (($second -lt 660 -and $last -ge 660000) -or $last -ge 1020000)){$badDelivery++}
            if($minimum -lt -.001 -or $maximum -lt $minimum -or $maximum -gt 250 -or $first -lt $second*1000-.001 -or
                $last -lt ($second*1000+($needed-1)*1000.0/$needed)-.001 -or $last -lt $first -or
                $last -gt ($second+1)*1000+250 -or $last -ge $duration*1000 -or $window.LateCount -ne 0){$badDelivery++}
        }
        if($chatTotal -ne $expectedChat -or $chatLate -ne $a.MissedChatDeadlines){$badDelivery++}
        $delivered=($ops.Count -eq $expected -and $badDelivery -eq 0 -and $a.ExpectedConsoleCommands -eq $expected -and
            $a.ExpectedSyntheticChatLines -eq $expectedChat -and $a.SyntheticChatLines -eq $expectedChat -and
            $a.ScheduledCommands -eq $expected -and $a.AttemptedCommands -eq $expected -and $a.WrittenCommands -eq $expected -and
            $a.MissedDeadlines -eq 0 -and $a.MissedChatDeadlines -eq 0)
        if(-not $delivered){$issues.Add('Workload scheduling/write/chat count, interval or deadline check failed.')}
        $tickRates=New-Object 'System.Collections.Generic.List[double]';$tickGaps=0
        foreach($beat in $beats){
            $at=Get-BenchFiniteNumber $beat.AtMs 'heartbeat acknowledgment time'
            $gameTick=Get-BenchFiniteNumber $beat.GameTick 'heartbeat game tick'
            if($beat.Status -cne 'Executed' -or $at -lt 0 -or $at -gt $duration*1000+2500 -or
                $gameTick -lt 0 -or $gameTick -ne [Math]::Floor($gameTick)){$tickGaps++}
        }
        for($i=1;$i -lt $beats.Count;$i++) {
            $dt=([double]$beats[$i].AtMs-[double]$beats[$i-1].AtMs)/1000
            $ticks=[double]$beats[$i].GameTick-[double]$beats[$i-1].GameTick
            if($dt -le 0 -or $dt -gt 2.5 -or $ticks -le 0 -or $beats[$i].Status -ne 'Executed') {$tickGaps++;continue}
            $tickRates.Add($ticks/$dt)
        }
        $processed=($delivered -and $badProcessing -eq 0 -and $a.ExecutedCommands -eq $expected -and $a.ConsoleCommands -eq $expected -and
            $a.FailedCommands -eq 0 -and $a.TimedOutCommands -eq 0 -and $a.PendingCommands -eq 0 -and
            $a.PauseLines -eq 0 -and $a.ForcedChunkVerified -eq $true -and
            $beats.Count -ge [int]($a.RequestedSeconds*.8) -and $tickGaps -eq 0 -and
            $beats[0].AtMs -le 1500 -and $beats[-1].AtMs -ge ($a.RequestedSeconds-1)*1000)
        if(-not $processed){$issues.Add('Minecraft acknowledgment/ticking/forced-chunk coverage failed or a pause was detected.')}
        $heapValid=$true
        foreach($j in $samples) {
            foreach($field in @('EpochMs','MonotonicNs','ProcessCpuNs','GcCount','GcCollectionMs','HeapUsedBytes','HeapCommittedBytes','HeapMaxBytes','JfrFlushes')){
                if((Get-BenchFiniteNumber $j.$field ('JVM '+$field)) -lt 0){throw ('Negative JVM '+$field)}
            }
            if($j.GcCount -lt 0 -or $j.GcCollectionMs -lt 0 -or $j.ProcessCpuNs -lt 0){throw 'Required JVM CPU/GC counters are undefined; missing data is not zero.'}
            if ($j.Pid -ne $a.JavaPid -or $j.HeapUsedBytes -lt 0 -or $j.HeapUsedBytes -gt $j.HeapCommittedBytes -or
                $j.HeapCommittedBytes -gt $j.HeapMaxBytes -or $j.HeapMaxBytes -lt ($a.HeapGB*1GB*.98) -or
                $j.HeapMaxBytes -gt ($a.HeapGB*1GB*1.02) -or $j.HeapCommittedBytes -lt (2GB*.98)) {$heapValid=$false}
        }
        $requestedView=if($a.Profile -eq 'Minimum'){2}elseif($a.Profile -eq 'Maximum'){32}else{12}
        $requestedSim=if($a.Profile -eq 'Minimum'){2}elseif($a.Profile -eq 'Maximum'){32}else{10}
        $effective=@{}
        foreach($line in [IO.File]::ReadAllLines((Join-Path $CaseDir 'effective-server.properties.txt'))){
            if($line -match '^(view-distance|simulation-distance)=([0-9]+)$'){
                if($effective.ContainsKey($Matches[1])){throw 'Duplicate effective server property.'}
                $effective[$Matches[1]]=[int]$Matches[2]
            }
        }
        $configProof=($a.RequestedMinHeapGB -eq 2 -and $a.RequestedViewDistance -eq $requestedView -and $a.RequestedSimulationDistance -eq $requestedSim -and
            $a.RequestedLowResourceMode -eq ($a.Profile -in @('Minimum','LowResource')) -and
            $effective.Count -eq 2 -and $effective['view-distance'] -ge 1 -and $effective['view-distance'] -le 32 -and
            $effective['simulation-distance'] -ge 1 -and $effective['simulation-distance'] -le 32 -and
            $a.EffectiveViewDistance -eq $effective['view-distance'] -and $a.EffectiveSimulationDistance -eq $effective['simulation-distance'])
        $configuration=($configProof -and $a.StartupPropertiesVerified -eq $true -and $heapValid -and $identity.Pid -eq $a.JavaPid -and
            @($identity.InputArguments) -ccontains '-Xms2G' -and @($identity.InputArguments) -ccontains ('-Xmx'+$a.HeapGB+'G') -and
            $null -ne $a.EffectiveViewDistance -and $null -ne $a.EffectiveSimulationDistance -and
            $tree.Count -ge 2 -and $tree[0].Pid -eq $a.JavaPid -and $tree[0].StartUtcTicks -eq $a.JavaStartUtcTicks -and
            $tree[-1].Pid -eq $s.AppProcessId -and $tree[-1].StartUtcTicks -eq $s.AppProcessStartUtcTicks)
        if(-not $configuration){$issues.Add('Actual JVM heap/identity/effective server settings were not independently established.')}
        if ($a.EffectiveViewDistance -ne $a.RequestedViewDistance -or $a.EffectiveSimulationDistance -ne $a.RequestedSimulationDistance) {$warnings.Add('Minecraft clamped or changed the requested chunk distances; compare both requested and effective values.')}
        if($samples.Count -lt [int]($a.RequestedSeconds*.9)){throw 'Insufficient in-JVM telemetry coverage.'}
        if(@($samples | Where-Object {$_.Pid -ne $a.JavaPid}).Count -gt 0){throw 'JVM telemetry identity mismatch.'}
        $jFirst=$samples[0];$jLast=$samples[-1]
        $span=([double]$jLast.MonotonicNs-$jFirst.MonotonicNs)/1e9
        if($span -lt ($a.RequestedSeconds*.9)){throw 'JVM CPU/heap time coverage below 90 percent.'}
        for($i=1;$i -lt $samples.Count;$i++){
            $monoMs=([double]$samples[$i].MonotonicNs-$samples[$i-1].MonotonicNs)/1e6
            $wallMs=[double]$samples[$i].EpochMs-$samples[$i-1].EpochMs
            if($monoMs -le 0 -or $monoMs -gt 2500){throw 'In-JVM monotonic telemetry gap exceeded 2.5 seconds or regressed.'}
            if($samples[$i].ProcessCpuNs -lt $samples[$i-1].ProcessCpuNs -or $samples[$i].GcCount -lt $samples[$i-1].GcCount -or $samples[$i].GcCollectionMs -lt $samples[$i-1].GcCollectionMs){throw 'Cumulative JVM CPU/GC counters regressed.'}
            if([Math]::Abs($wallMs-$monoMs) -gt 500){throw 'Wall clock changed during measurement; event/window alignment is unreliable.'}
            $wallSpanMs=[double]$samples[$i].EpochMs-$jFirst.EpochMs
            $monoSpanMs=([double]$samples[$i].MonotonicNs-$jFirst.MonotonicNs)/1e6
            if([Math]::Abs($wallSpanMs-$monoSpanMs) -gt 500){throw 'Cumulative wall/monotonic clock drift exceeded 500 ms; event/window alignment is unreliable.'}
        }
        $jCpu=([double]$jLast.ProcessCpuNs-$jFirst.ProcessCpuNs)/1e9/$span*100
        $osValid=@($os | Where-Object { -not [string]::IsNullOrWhiteSpace($_.JavaCpuTimeTicks) -and $_.JavaCount -eq '1' -and $_.JavaMetricsComplete -eq 'True'})
        if($osValid.Count -lt [int]($a.RequestedSeconds*.9)){throw 'Windows Java counter coverage below 90 percent.'}
        if($os.Count -ne $s.SampleCount){throw 'Monitor sample count differs from its CSV.'}
        # Independently derive the app average from every raw counter, just as
        # Java CPU is checked below. A claimed summary is not counter evidence.
        $counterRateVersion=1
        if($s.PSObject.Properties.Name -contains 'ProcessCounterRateVersion'){
            $counterRateVersion=Get-BenchFiniteNumber $s.ProcessCounterRateVersion 'process counter rate version'
            if($counterRateVersion -notin @(1,2)){throw 'Unknown process counter rate version.'}
        }
        if($counterRateVersion -eq 1){$warnings.Add('Legacy process CPU and I/O sample rates were rounded to whole numbers. The app CPU time-weighted average is independently recomputed from unrounded cumulative counters; use a fresh run for precise sample/phase rates.')}
        $previousAppTime=$null;$previousAppCpu=$null;$appRateCount=0
        foreach($sample in $os){
            $time=Get-BenchFiniteNumber $sample.AppCpuReadMonotonicTicks 'app CPU timestamp'
            $cpu=Get-BenchFiniteNumber $sample.AppCpuTimeTicks 'app CPU clock'
            $elapsed=($time-$anchor)/$frequency
            if($sample.AppPid -ne $s.AppProcessId -or $cpu -lt 0 -or $time -le 0 -or
                $elapsed -lt -.05 -or $elapsed -gt $duration+.5 -or
                [Math]::Abs((Get-BenchFiniteNumber $sample.ElapsedS 'monitor elapsed time')-$elapsed) -gt .5){throw 'App CPU sample identity/window is inconsistent.'}
            if($null -ne $previousAppTime){
                $dt=($time-$previousAppTime)/$frequency
                if($dt -le .01 -or $dt -gt 2.5 -or $cpu -lt $previousAppCpu){throw 'App CPU counters regressed, duplicated or contain a coverage gap.'}
                $rate=Get-BenchFiniteNumber $sample.AppCpuCorePct 'app CPU rate'
                $expectedRate=($cpu-$previousAppCpu)/1e7/$dt*100
                if($counterRateVersion -eq 1){$expectedRate=[Math]::Round($expectedRate)}
                if([Math]::Abs($rate-$expectedRate) -gt .000001){throw 'App CPU sample rate differs from its cumulative counters.'}
                $appRateCount++
            } elseif(-not [string]::IsNullOrWhiteSpace([string]$sample.AppCpuCorePct)){throw 'First app CPU sample has no preceding counter for its claimed rate.'}
            $previousAppTime=$time;$previousAppCpu=$cpu
        }
        $appSpan=([double]$os[-1].AppCpuReadMonotonicTicks-[double]$os[0].AppCpuReadMonotonicTicks)/$frequency
        if($appSpan -lt $duration*.9){throw 'App CPU time span covers less than 90 percent of the requested interval.'}
        $appCpu=([double]$os[-1].AppCpuTimeTicks-[double]$os[0].AppCpuTimeTicks)/1e7/$appSpan*100
        $monitorDuration=Get-BenchFiniteNumber $s.DurationSeconds 'monitor duration'
        if($monitorDuration -le 0){throw 'Monitor duration must be positive.'}
        $appCoverage=[Math]::Min(100.0,100.0*$appSpan/$monitorDuration)
        if($s.Metrics.AppCpuWeightedCounterPairs -ne $os.Count -or $s.Metrics.AppCpuCorePct.Count -ne $appRateCount -or
            [Math]::Abs((Get-BenchFiniteNumber $s.Metrics.AppCpuCorePctTimeWeighted 'app CPU average')-$appCpu) -gt .000001 -or
            [Math]::Abs((Get-BenchFiniteNumber $s.Metrics.AppCpuWeightedCoverageSeconds 'app CPU coverage seconds')-$appSpan) -gt .000001 -or
            [Math]::Abs((Get-BenchFiniteNumber $s.Metrics.AppCpuWeightedCoveragePct 'app CPU coverage percent')-$appCoverage) -gt .05){throw 'Claimed app CPU average/coverage differs from raw observations.'}
        $previousTime=$null;$previousCpu=$null
        foreach($sample in $osValid){
            $time=Get-BenchFiniteNumber $sample.JavaCpuReadMonotonicTicks 'Windows CPU timestamp'
            $cpu=Get-BenchFiniteNumber $sample.JavaCpuTimeTicks 'Windows CPU clock'
            $elapsed=($time-$anchor)/$frequency
            if($sample.JavaPid -ne $a.JavaPid -or $sample.JavaStartUtcTicks -ne $a.JavaStartUtcTicks -or
                $sample.AppPid -ne $s.AppProcessId -or $elapsed -lt -.05 -or $elapsed -gt $duration+.5 -or $cpu -lt 0){throw 'Windows sample identity/window is inconsistent.'}
            if([Math]::Abs((Get-BenchFiniteNumber $sample.ElapsedS 'monitor elapsed time')-$elapsed) -gt .5){throw 'Monitor elapsed time disagrees with CPU timestamp.'}
            if($null -ne $previousTime -and ($time -le $previousTime -or ($time-$previousTime)/$frequency -gt 2.5 -or $cpu -lt $previousCpu)){throw 'Windows CPU samples regressed, duplicated or contain a coverage gap.'}
            foreach($memory in @('JavaPrivateMB','JavaWorkingMB')){if((Get-BenchFiniteNumber $sample.$memory $memory) -lt 0){throw 'Negative process memory.'}}
            $previousTime=$time;$previousCpu=$cpu
        }
        $osSpan=([double]$osValid[-1].JavaCpuReadMonotonicTicks-[double]$osValid[0].JavaCpuReadMonotonicTicks)/[Diagnostics.Stopwatch]::Frequency
        if($osSpan -lt $duration*.9){throw 'Windows CPU time span covers less than 90 percent of the requested interval.'}
        $osCpu=([double]$osValid[-1].JavaCpuTimeTicks-[double]$osValid[0].JavaCpuTimeTicks)/1e7/$osSpan*100
        $private=Get-BenchDistribution ($osValid | ForEach-Object {[double]$_.JavaPrivateMB})
        $resident=Get-BenchDistribution ($osValid | ForEach-Object {[double]$_.JavaWorkingMB})
        $committed=Get-BenchDistribution ($samples | ForEach-Object {$_.HeapCommittedBytes/1MB})
        if(-not $heapValid -or $resident.Mean -lt 64 -or $private.Mean -lt [Math]::Max(128.0,$committed.Mean*.5)) {throw 'Implausible Windows Java memory counters relative to the independently measured heap.'}
        if($jCpu -lt 0 -or $osCpu -lt 0 -or [Math]::Abs($jCpu-$osCpu) -gt [Math]::Max(3.0,.15*$jCpu)) {throw 'Windows CPU counters disagree with the JVM OS MXBean CPU clock.'}
        $tickTimes=@($samples | ForEach-Object {$_.ObservedTickMs})
        foreach($tick in $tickTimes){if((Get-BenchFiniteNumber $tick 'tick duration') -le 0){throw 'Invalid native tick duration.'}}
        foreach($sample in $samples){
            if($sample.JfrReady -isnot [bool] -or $sample.JfrClosed -isnot [bool] -or $sample.JfrReady -ne $true -or $sample.JfrClosed -ne $false){throw 'JFR recording was not live throughout measurement.'}
        }
        if($samples[-1].JfrFlushes -le $samples[0].JfrFlushes){throw 'JFR consumer never flushed during measurement.'}
        if(@($events | Where-Object {$_.Kind -eq 'RecordingReady' -and $_.GcPauseEvent -eq $true -and $_.AllocationEvent -eq $true -and $_.Pid -eq $a.JavaPid -and $_.EpochMs -le $a.MeasureStartEpochMs}).Count -ne 1){throw 'Actual JFR metadata readiness is missing.'}
        foreach($event in $events){if($event.Pid -ne $a.JavaPid){throw 'JFR/GC event belongs to another JVM.'}}
        if($tickTimes.Count -lt [int]($a.RequestedSeconds*10)){throw 'Native Minecraft JMX tick-duration coverage is missing/insufficient for this server version.'}
        $capability=@($events | Where-Object {$_.Kind -eq 'Capability' -and $_.Jfr -eq $true}).Count -gt 0
        if(-not $capability -or @($events | Where-Object {$_.Kind -eq 'JfrError'}).Count -gt 0){throw 'JVM GC pause recording was unavailable or failed.'}
        if(@($during | Where-Object {$_.Kind -eq 'SamplerError'}).Count -gt 0){throw 'JVM diagnostics reported errors during measurement.'}
        $pauses=@($events | Where-Object {$_.Kind -eq 'GCPause' -and $_.StartEpochMs -ge $a.MeasureStartEpochMs -and $_.StartEpochMs -le $a.MeasureEndEpochMs})
        $allocated=@($events | Where-Object {$_.Kind -eq 'AllocationSample' -and $_.StartEpochMs -ge $a.MeasureStartEpochMs -and $_.StartEpochMs -le $a.MeasureEndEpochMs})
        foreach($pause in $pauses){if((Get-BenchFiniteNumber $pause.DurationMs 'JFR pause duration') -lt 0){throw 'Negative JFR pause duration.'}}
        $allocationBytes=0.0;foreach($sample in $allocated){$weight=Get-BenchFiniteNumber $sample.EstimatedBytes 'JFR allocation weight';if($weight -lt 0){throw 'Negative allocation weight.'};$allocationBytes+=$weight}
        if($a.RealCommandHandler){
            if(-not (Test-BenchDistributionEqual $a.EndToEndMs @($ops | ForEach-Object {$_.HandlerCompletedMs-$_.ReceivedMs}))){throw 'IRC handler end-to-end distribution differs from raw timestamps.'}
            foreach($stage in @(
                @{Name='ReceiveToParse';From='ReceivedMs';To='ParsedMs'},@{Name='ParseToQueue';From='ParsedMs';To='QueuedMs'},
                @{Name='QueueToDispatch';From='QueuedMs';To='DispatchedMs'},@{Name='DispatchToSubmit';From='DispatchedMs';To='SubmittedMs'},
                @{Name='SubmitToHandler';From='SubmittedMs';To='HandlerCompletedMs'})){
                $observations=@($ops | ForEach-Object {$_.($stage.To)-$_.($stage.From)})
                if(-not (Test-BenchDistributionEqual $a.LocalIRCStagesMs.($stage.Name) $observations)){throw ('IRC stage distribution differs from raw timestamps: '+$stage.Name)}
            }
            $nightProbeTimes=@($ops | Where-Object {$_.Command -ceq '!night'} | ForEach-Object {$_.AckMs-$_.HandlerCompletedMs})
            if(-not (Test-BenchDistributionEqual $a.LocalIRCStagesMs.HandlerToNightProbe $nightProbeTimes)){throw 'Night verification distribution differs from raw timestamps.'}
        }
        $uiValues=New-Object 'System.Collections.Generic.List[double]';$rawTimeouts=0;$previousQueued=-1.0;$previousTimedOut=$false
        foreach($probe in @($uiTrace)){
            $queued=Get-BenchFiniteNumber $probe.QueuedMs 'dispatcher enqueue time'
            if($queued -lt 0 -or $queued -ge $duration*1000 -or $queued -le $previousQueued){throw 'Dispatcher trace timestamps are invalid.'}
            if($previousQueued -ge 0 -and $queued-$previousQueued -gt 3500){throw 'Dispatcher probe coverage gap exceeded 3.5 seconds.'}
            if($previousTimedOut -and $queued-$previousQueued -lt 1999){throw 'Dispatcher probe began before the prior deadline could expire.'}
            $previousQueued=$queued
            $previousTimedOut=$probe.Status -ceq 'TimedOut'
            if($previousTimedOut){$rawTimeouts++;if($null -ne $probe.LatencyMs){throw 'Censored UI timeout has a fabricated latency.'}}
            elseif($probe.Status -ceq 'Completed'){$delay=Get-BenchFiniteNumber $probe.LatencyMs 'dispatcher delay';if($delay -lt 0 -or $delay -gt $a.DispatcherDeadlineMs+50){throw 'Invalid dispatcher delay.'};$uiValues.Add($delay)}
            else{throw 'Unknown dispatcher probe status.'}
        }
        if($uiTrace.Count -lt 2 -or [double]$uiTrace[0].QueuedMs -gt 1500 -or
            [double]$uiTrace[-1].QueuedMs -lt $duration*1000-3500 -or
            ([double]$uiTrace[-1].QueuedMs-[double]$uiTrace[0].QueuedMs) -lt $duration*900){throw 'Dispatcher probes do not cover the measured interval.'}
        if($a.DispatcherDeadlineMs -ne 2000 -or @($uiTrace).Count -ne $a.DispatcherProbeAttempts -or $rawTimeouts -ne $a.DispatcherProbeTimeouts -or
            -not (Test-BenchDistributionEqual $a.DispatcherLatencyMs $uiValues.ToArray()) -or
            -not (Test-BenchDistributionEqual $a.CommandLatencyMs @($ops | ForEach-Object {$_.HandlerCompletedMs-$_.SubmittedMs}))){throw 'Claimed latency distributions/counts differ from raw observations.'}
        $appMetrics=Get-BenchAppMonitorMetrics $os
        if($s.ObservedPings -ne $appMetrics.UiObserved){throw 'WM_NULL summary count differs from observed samples.'}
        # A timed-out probe takes two seconds before the usual one-second delay.
        # Count that verified coverage, but do not infer latency for a timeout.
        $dispatcherCoverage=$uiTrace.Count+2*$rawTimeouts
        $measurements=($s.JavaTargetPid -eq $a.JavaPid -and $s.JavaTargetStartUtcTicks -eq $a.JavaStartUtcTicks -and
            $s.Metrics.AppCpuCorePct.Count -ge [int]($a.RequestedSeconds*.9) -and $s.Metrics.AppCpuWeightedCoveragePct -ge 90 -and
            $s.ObservedPings -ge [int]($a.RequestedSeconds*.9) -and $dispatcherCoverage -ge [int]($a.RequestedSeconds*.8))
        if(-not $measurements){$issues.Add('Required process/UI measurements did not cover the workload.')}
        $metrics=[pscustomobject]@{
            AppResidentMiB=$appMetrics.AppResidentMiB;AppPrivateMiB=$appMetrics.AppPrivateMiB
            UiPingMs=$appMetrics.UiPingMs;UiFailureRatePct=$appMetrics.UiFailureRatePct
            DispatcherTimeouts=$rawTimeouts;DispatcherAttempts=$uiTrace.Count
            DispatcherTimeoutRatePct=(100.0*$rawTimeouts/$uiTrace.Count)
            DispatcherLatencyMs=$(if($rawTimeouts -eq 0){Get-BenchDistribution $uiValues.ToArray()}else{$null})
            JavaCpuCorePctWindows=$osCpu;JavaCpuCorePctJvm=$jCpu;JavaPrivateMiB=$private;JavaResidentMiB=$resident
            HeapUsedMiB=(Get-BenchDistribution ($samples | ForEach-Object {$_.HeapUsedBytes/1MB}));HeapCommittedMiB=$committed
            HeapMaxMiB=($jLast.HeapMaxBytes/1MB);HeapUsedPctMax=(Get-BenchDistribution ($samples | ForEach-Object {100.0*$_.HeapUsedBytes/$_.HeapMaxBytes}))
            JvmSamples=$samples.Count;JvmCoverageSeconds=$span
            JavaGCCollections=($jLast.GcCount-$jFirst.GcCount);JavaGCCollectionsPerMinute=($jLast.GcCount-$jFirst.GcCount)*60/$span
            JavaGCCollectionTimeMs=($jLast.GcCollectionMs-$jFirst.GcCollectionMs)
            JavaGCPauseMs=(Get-BenchDistribution ($pauses | ForEach-Object {$_.DurationMs}));JavaLongPausesOver200Ms=@($pauses | Where-Object {$_.DurationMs -gt 200}).Count
            AllocationEstimatedMiBPerSecond=$(if($allocated.Count -gt 0){$allocationBytes/1MB/$a.ActualSeconds}else{$null})
            TPS=(Get-BenchDistribution $tickRates.ToArray());ObservedTickMs=(Get-BenchDistribution $tickTimes)
            ObservedTickOverruns50Ms=@($tickTimes | Where-Object {$_ -gt 50}).Count;LowTpsIntervals=@($tickRates | Where-Object {$_ -lt 18}).Count
            TickMethod='Minecraft JMX long[] nanoseconds; changed ring slots, not an exhaustive trace. TPS from acknowledged game-time deltas.'
        }
        $warnings.Add('Allocation is a low-rate JFR sample estimate, not exact allocated bytes. GC collection time and JFR stop-the-world pauses are separate.')
        if($a.SchemaVersion -eq 5) {
            $playerMetrics=Test-BenchPlayerEvidence $CaseDir $a $allOps
            $metrics | Add-Member -NotePropertyName Players -NotePropertyValue $playerMetrics
            $warnings.Add('Connected creative-flight player simulation was measured. No human client rendering, combat, mining or Twitch network traffic was measured. Node.js adds separate host CPU/memory load.')
        } else {$warnings.Add('Historical console-only case: no connected player or gameplay was measured.')}
    } catch {$issues.Add($_.Exception.Message);$measurements=$false}
    return [pscustomobject]@{SchemaVersion=1;Valid=($execution -and $delivered -and $processed -and $configuration -and $measurements -and $issues.Count -eq 0);
        ExecutionSucceeded=$execution;WorkloadDelivered=$delivered;MinecraftProcessed=$processed;ConfigurationApplied=$configuration;RequiredMeasurementsValid=$measurements;
        Issues=$issues.ToArray();Warnings=$warnings.ToArray();Metrics=$metrics}
}
function Write-BenchEvidenceManifest([string]$CaseDir) {
    $names=@('audit.json','operations.json','heartbeats.json','jvm-identity.json','jvm-samples.jsonl','jvm-events.jsonl','java-process-tree.json','validation.json','effective-server.properties.txt','chat-windows.json','dispatcher-probes.json')
    $a=Get-Content -LiteralPath (Join-Path $CaseDir 'audit.json') -Raw | ConvertFrom-Json
    if($a.SchemaVersion -eq 5){$names+=@('player-plan.json','player-process.json','player-events.jsonl','player-samples.json','player-summary.json','player-stderr.txt')}
    $lines=@();foreach($name in $names){$path=Join-Path $CaseDir $name;if(Test-Path -LiteralPath $path -PathType Leaf){$lines+=((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash+'  '+$name)}}
    [IO.File]::WriteAllLines((Join-Path $CaseDir 'evidence-sha256.txt'),[string[]]$lines)
}
function Test-BenchEvidenceManifest([string]$CaseDir,[string]$ExpectedHash) {
    $manifest=Join-Path $CaseDir 'evidence-sha256.txt'
    if($ExpectedHash -notmatch '^[A-Fa-f0-9]{64}$' -or (Get-FileHash -LiteralPath $manifest -Algorithm SHA256).Hash -ine $ExpectedHash){return $false}
    $seen=@{}
    foreach($line in [IO.File]::ReadAllLines($manifest)) {
        if($line -cnotmatch '^([A-Fa-f0-9]{64})  ([a-z0-9.-]+)$'){return $false}
        $hash=$Matches[1];$name=$Matches[2]
        if($seen.ContainsKey($name)){return $false};$seen[$name]=$true
        if((Get-FileHash -LiteralPath (Join-Path $CaseDir $name) -Algorithm SHA256).Hash -ine $hash){return $false}
    }
    foreach($required in @('audit.json','operations.json','heartbeats.json','jvm-identity.json','jvm-samples.jsonl','jvm-events.jsonl','java-process-tree.json','validation.json','effective-server.properties.txt','chat-windows.json','dispatcher-probes.json')){if(-not $seen.ContainsKey($required)){return $false}}
    $a=Get-Content -LiteralPath (Join-Path $CaseDir 'audit.json') -Raw | ConvertFrom-Json
    if($a.SchemaVersion -eq 5){foreach($name in @('player-plan.json','player-process.json','player-events.jsonl','player-samples.json','player-summary.json','player-stderr.txt')){if(-not $seen.ContainsKey($name)){return $false}}}
    return $true
}
function Assert-BenchBuildFingerprint([string]$SyntheticFolder,[string]$ToolRoot) {
    $published=Join-Path $SyntheticFolder 'app'
    $saved=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $SyntheticFolder 'instrumented-build-fingerprint.json') -Raw | ConvertFrom-Json
    $entries=New-Object 'System.Collections.Generic.List[string]'
    $prefix=[IO.Path]::GetFullPath($published).TrimEnd([char[]]@('\','/'))
    foreach($file in @(Get-ChildItem -LiteralPath $published -Recurse -File -ErrorAction Stop | Sort-Object FullName)) {
        $relative=$file.FullName.Substring($prefix.Length).TrimStart([char[]]@('\','/')).Replace('\','/').ToLowerInvariant()
        $entries.Add($relative+'|'+(Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash)
    }
    foreach($name in @('Run-SyntheticBench.ps1','TwitchCraftBench.ps1','BenchInjection.cs.txt','BenchDiagnostics.cs.txt','BenchAutoHeap.cs.txt','BenchUi.cs.txt','BenchEvidence.cs.txt','BenchLocalPath.cs.txt','BenchPlayers.cs.txt','BenchPlayers.cjs','package.json','package-lock.json','BenchPlayerValidation.ps1','Setup-Players.ps1','BenchJvmAgent.jar','BenchValidation.ps1','PLAYER-RUNTIME.sha256','PLAYER-RUNTIME-SOURCES.json')) {
        $entries.Add('harness/'+$name.ToLowerInvariant()+'|'+(Get-FileHash -LiteralPath (Join-Path $ToolRoot $name) -Algorithm SHA256).Hash)
    }
    if($saved.SchemaVersion -ne 1 -or ($saved.Files -join "`n") -cne ($entries.ToArray() -join "`n")) {
        throw 'Instrumented build/harness fingerprint mismatch. Rebuild a fresh isolated copy; do not mix changed instrumentation with saved results.'
    }
}
function Assert-BenchRuntimeFingerprint([string]$CaseDir,[string]$OutputFolder) {
    $identity=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'jvm-identity.json') -Raw | ConvertFrom-Json
    $tree=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $CaseDir 'java-process-tree.json') -Raw | ConvertFrom-Json
    if([string]$tree[0].ExecutableSha256 -notmatch '^[A-Fa-f0-9]{64}$'){throw 'Actual JVM executable fingerprint is missing.'}
    $current=[ordered]@{JavaVersion=[string]$identity.JavaVersion;JavaHome=[string]$identity.JavaHome;ExecutableSha256=[string]$tree[0].ExecutableSha256}
    $path=Join-Path $OutputFolder 'java-runtime-fingerprint.json'
    if(Test-Path -LiteralPath $path){
        $old=Get-Content -Encoding UTF8 -LiteralPath $path -Raw | ConvertFrom-Json
        if($old.JavaVersion -cne $current.JavaVersion -or $old.JavaHome -ine $current.JavaHome -or $old.ExecutableSha256 -ine $current.ExecutableSha256){throw 'Actual JVM changed between cases/resume; start a fresh run rather than mix runtimes.'}
    } else {
        [IO.File]::WriteAllText($path+'.tmp',($current | ConvertTo-Json))
        [IO.File]::Move($path+'.tmp',$path)
    }
}
function Assert-BenchAgentPackage([string]$ToolRoot) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $jar=[IO.Compression.ZipFile]::OpenRead((Join-Path $ToolRoot 'BenchJvmAgent.jar'))
    try {
        $entry=$jar.GetEntry('bench-agent-source.sha256')
        if($null -eq $entry){throw 'Agent source fingerprint is missing; rebuild the JVM agent.'}
        $reader=[IO.StreamReader]::new($entry.Open())
        try{$expected=$reader.ReadToEnd().Trim()}finally{$reader.Dispose()}
        if($expected -ine (Get-FileHash -LiteralPath (Join-Path $ToolRoot 'BenchJvmAgent.java') -Algorithm SHA256).Hash){throw 'Agent JAR and Java source do not match; rebuild before running.'}
    } finally {$jar.Dispose()}
}

function Test-SavedSyntheticCase($Row, [string]$MatrixFolder) {
    # A saved ValidRun flag is NOT evidence that the underlying measurements
    # still exist and match this case. Treat damaged or missing evidence as
    # incomplete and retry this exact case with a fresh isolated process.
    try {
        if ($null -eq $Row -or $Row.ValidRun -ne 'True') { return $false }
        $duration=[int]$Row.RequestedSeconds
        if ($duration -le 0 -or $duration % 60 -ne 0) { return $false }
        $scenario='synth_'+$Row.Profile+'_'+$Row.Window+'_'+$Row.Workload+'_m'+($duration/60)+'_r'+$Row.Repeat
        $detail=[string]$Row.DetailFolder
        if ([string]::IsNullOrWhiteSpace($detail) -or -not (Test-Path -LiteralPath $detail -PathType Container)) { return $false }
        $summaryFile=Join-Path $detail 'summary.json'
        $samplesFile=Join-Path $detail 'samples.csv'
        $auditFile=Join-Path $MatrixFolder ($scenario+'.json')
        # A completed-case flag alone cannot prove that the original process
        # exited cleanly, or that detailed evidence has not changed since capture.
        # These hashes were written AFTER measurement, not during sampling.
        if ([string]$Row.ProcessExitCode -cne '0') { return $false }
        foreach ($field in @('SummarySha256','SamplesSha256','AuditSha256')) {
            $value=[string]$Row.$field
            if ($value -notmatch '^[A-Fa-f0-9]{64}$') { return $false }
        }
        if (-not (Test-Path -LiteralPath $summaryFile -PathType Leaf) -or
            -not (Test-Path -LiteralPath $samplesFile -PathType Leaf) -or
            -not (Test-Path -LiteralPath $auditFile -PathType Leaf)) { return $false }
        if ((Get-FileHash -LiteralPath $summaryFile -Algorithm SHA256).Hash -ine $Row.SummarySha256 -or
            (Get-FileHash -LiteralPath $samplesFile -Algorithm SHA256).Hash -ine $Row.SamplesSha256 -or
            (Get-FileHash -LiteralPath $auditFile -Algorithm SHA256).Hash -ine $Row.AuditSha256) { return $false }
        $s=Get-Content -LiteralPath $summaryFile -Raw | ConvertFrom-Json
        $a=Get-Content -LiteralPath $auditFile -Raw | ConvertFrom-Json
        if ($s.Type -ne 'Monitor' -or $s.Completion -ne 'Completed duration' -or
            $s.Scenario -cne $scenario -or $s.PhaseMode -ne 'Fixed' -or
            $s.WorkloadSource -ne 'Synthetic' -or
            $s.AppProcessId -le 0 -or $s.AppProcessStartUtcTicks -le 0 -or
            [int]$s.AppProcessId -ne [int]$Row.MonitoredProcessId -or
            [string]$s.AppProcessStartUtcTicks -cne [string]$Row.MonitoredProcessStartUtcTicks -or
            $s.SampleCount -lt $duration*0.83 -or
            $s.DurationSeconds -lt ($duration-2) -or
            $s.DurationSeconds -gt ($duration+10) -or
            [Math]::Abs([double]$a.ActualSeconds-$duration) -gt 1.5 -or
            $s.Metrics.AppCpuCorePct.Count -lt $duration*0.66 -or
            $s.Metrics.AppWorkingMB.Count -lt $duration*0.83 -or
            $s.ObservedPings -lt $duration*0.66 -or
            $null -eq $s.Metrics.AppCpuCorePctTimeWeighted -or
            $null -eq $s.Metrics.AppCpuWeightedCoveragePct -or
            [double]$s.Metrics.AppCpuWeightedCoveragePct -lt 90 -or
            $a.Profile -cne $Row.Profile -or $a.Workload -cne $Row.Workload -or
            $a.Window -cne $Row.Window -or [int]$a.RequestedSeconds -ne $duration -or
            $a.StatisticsPersistenceVerified -ne $true -or
            $a.UiFlushVerified -ne $true -or $a.StatisticsExceptions -ne 0 -or
            $a.MissedMinecraftLogs -ne 0 -or $a.MissedTwitchLogs -ne 0 -or
            $a.MissedStatisticsCalls -ne 0 -or
            ($Row.Workload -in @('Stress','Cycle','Burst','Roster') -and
                ($a.MinecraftLogs -lt (400*$duration*0.985) -or
                 $a.TwitchLogs -lt (200*$duration*0.985) -or
                 $a.StatisticsCalls -lt (5*$duration*0.985) -or
                 $a.ViewerRosterUpdates -lt ($duration-2) -or
                 $a.MaximumProducerLagSeconds -gt 0.75)) -or
            ($Row.Workload -in @('Protocol','Tokens','LargeTokens','Dispatcher','Queue','Rendering') -and
                ($a.DiagnosticOperations -le 0 -or $a.DiagnosticFailures -ne 0 -or
                 $a.DiagnosticTimedBatchCount -le 0 -or $a.DiagnosticSampledBatchCount -le 0 -or
                 $a.DiagnosticSampledBatchCount -gt 8192 -or
                 $a.DiagnosticSampledBatchCount -gt $a.DiagnosticTimedBatchCount)) -or
            ($Row.Workload -eq 'LargeTokens' -and $a.DiagnosticSeededViewerAccounts -ne 5000) -or
            ($Row.Workload -eq 'Rendering' -and $a.DiagnosticWpfRenderingCallbacks -lt 30) -or
            ($Row.Workload -eq 'Queue' -and
                ($a.QueueAccepted -le 0 -or $a.QueueRejected -le 0 -or
                 $a.QueueAccepted -ne $a.QueueCompleted -or
                 $null -eq $a.QueueDrainMilliseconds)) -or
            ($Row.Workload -eq 'Cycle' -and
                $a.CompletedWindowTransitions -lt ([Math]::Floor($duration/10.0)-1)) -or
            -not [string]::IsNullOrWhiteSpace([string]$a.Error)) { return $false }
        # Check that CSV still has the underlying measurement rows rather
        # than only a summary claiming that samples were captured.
        $sampleLines=0
        $reader=[IO.File]::OpenText($samplesFile)
        try {while ($null -ne $reader.ReadLine()) {$sampleLines++}}
        finally {$reader.Dispose()}
        # Monitor CSV contains one header and exactly SampleCount data rows;
        # extra unindexed samples are not evidence of the claimed run either.
        if ($sampleLines -ne ([int]$s.SampleCount+1) -or $sampleLines -lt $duration*0.83) { return $false }
        return $true
    } catch { return $false }
}

# Shared acceptance criteria for guided real-world cases and offline comparisons.
    function Test-BenchGuidedEvidence($Record, [int]$ExpectedMinutes) {
        try {
            if ($null -eq $Record -or $Record.ValidRun -ne 'True' -or
                [string]::IsNullOrWhiteSpace([string]$Record.ResultFolder)) { return $false }
            $declaredKey=[string]$Record.Profile+'_'+[string]$Record.DeclaredServerHeapGB+'GB_'+[string]$Record.DeclaredWorkload+'_rep'+[string]$Record.Repeat
            if ([string]$Record.Key -cne $declaredKey) { return $false }
            $resultDir=[string]$Record.ResultFolder
            $summaryPath=Join-Path $resultDir 'summary.json'
            $samplesPath=Join-Path $resultDir 'samples.csv'
            if (-not (Test-Path -LiteralPath $summaryPath -PathType Leaf) -or
                -not (Test-Path -LiteralPath $samplesPath -PathType Leaf)) { return $false }
            # Check cryptographic evidence, not only CSV line counts.
            if ([string]$Record.SummarySha256 -notmatch '^[A-Fa-f0-9]{64}$' -or
                [string]$Record.SamplesSha256 -notmatch '^[A-Fa-f0-9]{64}$' -or
                [string]$Record.ProcessStamp -notmatch '^[0-9]+_[0-9]+$' -or
                (Get-FileHash -LiteralPath $summaryPath -Algorithm SHA256).Hash -ine $Record.SummarySha256 -or
                (Get-FileHash -LiteralPath $samplesPath -Algorithm SHA256).Hash -ine $Record.SamplesSha256) { return $false }
            $s=Get-Content -LiteralPath $summaryPath -Raw | ConvertFrom-Json
            if ($s.Type -ne 'Monitor' -or $s.Completion -ne 'Completed duration' -or
                $s.Scenario -cne $Record.Key -or $s.PhaseMode -ne 'Fixed' -or
                $s.WorkloadSource -ne 'Manual' -or
                [string]::IsNullOrWhiteSpace([string]$s.Machine.Sha256) -or
                [string]$Record.BinaryFingerprint -notmatch '^[A-Fa-f0-9]{64}$' -or
                [string]$s.Machine.BinaryFingerprint -cne [string]$Record.BinaryFingerprint -or
                ($s.AppProcessId.ToString()+'_'+$s.AppProcessStartUtcTicks.ToString()) -cne [string]$Record.ProcessStamp -or
                ($s.JavaTargetPid.ToString()+'_'+$s.JavaTargetStartUtcTicks.ToString()) -cne [string]$Record.JavaStamp -or
                $s.SampleCount -lt $ExpectedMinutes*54 -or
                $s.DurationSeconds -lt ($ExpectedMinutes*60-3) -or
                $s.DurationSeconds -gt ($ExpectedMinutes*60+10) -or
                $s.Metrics.AppWorkingMB.Count -lt $ExpectedMinutes*54 -or
                $s.Metrics.AppCpuCorePct.Count -lt $ExpectedMinutes*48 -or
                $s.ObservedPings -lt $ExpectedMinutes*48 -or
                $s.Metrics.JavaWorkingMB.Count -lt $ExpectedMinutes*45 -or
                $s.Metrics.JavaCpuCorePct.Count -lt $ExpectedMinutes*40 -or
                $null -eq $s.Metrics.AppCpuCorePctTimeWeighted -or
                $null -eq $s.Metrics.AppCpuWeightedCoveragePct -or
                $s.Metrics.AppCpuWeightedCoveragePct -lt 90) { return $false }
            # Count every raw sample and retain only the final ten CSV records
            # in one streaming pass. Loading the entire CSV a second time for
            # the tail needlessly allocates thousands of objects on long runs.
            $tailLines=New-Object 'System.Collections.Generic.Queue[string]'
            $reader=[IO.File]::OpenText($samplesPath)
            try {
                $header=$reader.ReadLine()
                if ([string]::IsNullOrWhiteSpace($header)) { return $false }
                $lineCount=1
                while ($null -ne ($line=$reader.ReadLine())) {
                    $lineCount++
                    $tailLines.Enqueue($line)
                    if ($tailLines.Count -gt 10) { [void]$tailLines.Dequeue() }
                }
            } finally { $reader.Dispose() }
            if ($lineCount -ne ([int]$s.SampleCount+1)) { return $false }
            # A JVM that exits at the end cannot pass based only on earlier
            # readings, even when total sample coverage is high.
            $csvTail=@([string[]](@($header)+@($tailLines.ToArray())) | ConvertFrom-Csv)
            if (@($csvTail | Where-Object { [int]$_.JavaCount -gt 0 }).Count -lt 5) { return $false }
            # Five early readings are not enough if the JVM disappeared in the
            # final seconds. Allow brief sampler jitter, but require a Java
            # observation among the final three samples of the actual run.
            if (@($csvTail | Select-Object -Last 3 | Where-Object { [int]$_.JavaCount -gt 0 }).Count -eq 0) { return $false }
            return $true
        } catch { return $false }
    }
