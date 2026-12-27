# A guided *real-world* 96-cell matrix. The tool DOES NOT set Minecraft heap,
# alter your TwitchCraft config, or generate deterministic IRC traffic.
[CmdletBinding()]
param(
  [ValidateRange(1,30)][int]$Repeats = 2,
  [ValidateRange(1,60)][int]$Minutes = 2,
  [string]$ResumeFolder = ''
)
Set-StrictMode -Version 2
. (Join-Path $PSScriptRoot 'BenchValidation.ps1')
$ErrorActionPreference='Stop'
$root=Split-Path -Parent $MyInvocation.MyCommand.Path
$outRoot=Join-Path $root 'Results'
function Save-GuidedMatrix($Records,[string]$Path) {
    $pending=$Path+'.tmp'
    Export-BenchCsvInvariant $Records $pending
    Publish-BenchCheckpoint $pending $Path
}
$guidedLock=$null
try {
    if ($ResumeFolder) {
        if (-not (Test-Path -LiteralPath $ResumeFolder -PathType Container)) { throw 'ResumeFolder not found.' }
        $folder=(Resolve-Path -LiteralPath $ResumeFolder).Path
    } else {
        $folder=Join-Path $outRoot ('guided96_'+(Get-Date -Format 'yyyyMMdd_HHmmss')+'_'+[Guid]::NewGuid().ToString('N').Substring(0,6))
        New-Item -Path $folder -ItemType Directory -Force | Out-Null
    }
    $guidedLock=Enter-BenchRunLock (Join-Path $folder 'guided-running.lock') 'Cannot acquire exclusive access to this guided run.'
    $csv=Join-Path $folder 'guided-matrix.csv'
    $planFile=Join-Path $folder 'guided-plan.json'
    $heapLevels=@(2,4,8,16)
    if (Test-Path -LiteralPath $planFile -PathType Leaf) {
        $plan=Get-Content -LiteralPath $planFile -Raw | ConvertFrom-Json
        if ([int]$plan.Minutes -ne $Minutes -or [int]$plan.Repeats -ne $Repeats) {
            throw 'Guided benchmark duration or repetitions differ from the saved plan; refusing to mix incompatible results.'
        }
        if ([int]$plan.SchemaVersion -eq 1) {
            # Schema 1 represented 4/8/16 GB. Preserve completed valid cases
            # and extend the same run with 2 GB, rather than discarding results.
            if (Test-Path -LiteralPath $csv -PathType Leaf) {
                foreach ($oldRow in @(Import-Csv -LiteralPath $csv)) {
                    if ([string]$oldRow.DeclaredServerHeapGB -notin @('4','8','16')) {
                        throw 'Legacy guided plan has an unexpected heap level; refusing an unsafe plan upgrade.'
                    }
                }
            }
            $upgrade=[pscustomobject]@{
                SchemaVersion=2; Minutes=$Minutes; Repeats=$Repeats;
                HeapGB=$heapLevels; CreatedUtc=[string]$plan.CreatedUtc
            }
            $tempPlan=$planFile+'.tmp'
            [IO.File]::WriteAllText($tempPlan,($upgrade | ConvertTo-Json -Depth 4),(New-Object Text.UTF8Encoding($false)))
            Publish-BenchCheckpoint $tempPlan $planFile
            Write-Host 'Extended existing guided 4/8/16 GB plan to include 2 GB; retaining saved results.' -ForegroundColor Cyan
        } elseif ([int]$plan.SchemaVersion -ne 2 -or ($plan.HeapGB -join ',') -cne '2,4,8,16') {
            throw 'Saved guided plan does not match the required 2/4/8/16 GB matrix; refusing to mix incompatible results.'
        }
    } elseif (Test-Path -LiteralPath $csv -PathType Leaf) {
        # Older runs without a plan cannot prove their requested duration.
        throw 'Legacy guided results have no duration/repetition plan. Resume them with the original toolkit, or begin a NEW guided run.'
    } else {
        $newPlan=[pscustomobject]@{
            SchemaVersion=2; Minutes=$Minutes; Repeats=$Repeats;
            HeapGB=$heapLevels; CreatedUtc=[DateTime]::UtcNow.ToString('o')
        }
        [IO.File]::WriteAllText($planFile+'.tmp',($newPlan | ConvertTo-Json -Depth 4),(New-Object Text.UTF8Encoding($false)))
        Publish-BenchCheckpoint ($planFile+'.tmp') $planFile
    }
    $rows=New-Object 'System.Collections.Generic.List[object]'
    if (Test-Path -LiteralPath $csv) {
        foreach($r in @(Import-Csv -LiteralPath $csv)) {
            # Preserve a stable CSV column schema when an older incomplete
            # matrix is resumed. Export-Csv takes columns from its first row.
            if (-not $r.PSObject.Properties['BinaryFingerprint']) {
                $r | Add-Member -NotePropertyName BinaryFingerprint -NotePropertyValue ''
            }
            $rows.Add($r)
        }
    }
    $profiles=@('Minimum','LowResource','Normal','Maximum')
    $ram=$heapLevels
    $workloads=@('Low','Normal','Heavy')
    # Persist the last used PID + birth time across restarts of THIS runner.
    # A fresh TwitchCraft process is required for each matrix cell, including
    # after a paused, failed or interrupted measurement.
    $sessionPath=Join-Path $folder 'guided-process-state.json'
    $priorStart=''
    if (Test-Path -LiteralPath $sessionPath -PathType Leaf) {
        $session=Get-Content -LiteralPath $sessionPath -Raw | ConvertFrom-Json
        $priorStart=[string]$session.LastProcessStamp
    }
    $validExisting=@{}
    $usedStamps=@{}
    # A Java process cannot change its -Xmx allocation while running.
    # Repeating the same Java birth identity under a different declared heap
    # would make at least one heap-size label incorrect.
    $javaHeapByStamp=@{}
    $referenceBinaryFingerprint=''
    $changedSavedRecords=$false
    foreach($record in $rows) {
        $recordJavaStamp=[string]$record.JavaStamp
        $recordHeap=[string]$record.DeclaredServerHeapGB
        $heapChangedWithoutJavaRestart=($recordJavaStamp -ne '0_0' -and
            $javaHeapByStamp.ContainsKey($recordJavaStamp) -and
            $javaHeapByStamp[$recordJavaStamp] -cne $recordHeap)
        if ((Test-BenchGuidedEvidence $record $Minutes) -and
            -not $heapChangedWithoutJavaRestart -and
            -not $validExisting.ContainsKey([string]$record.Key) -and
            -not $usedStamps.ContainsKey([string]$record.ProcessStamp) -and
            ($referenceBinaryFingerprint -eq '' -or
             [string]$record.BinaryFingerprint -ceq $referenceBinaryFingerprint)) {
            if ($referenceBinaryFingerprint -eq '') { $referenceBinaryFingerprint=[string]$record.BinaryFingerprint }
            $validExisting[$record.Key]=$true
            $usedStamps[[string]$record.ProcessStamp]=$true
            if ($recordJavaStamp -ne '0_0') { $javaHeapByStamp[$recordJavaStamp]=$recordHeap }
        }
        elseif ($record.ValidRun -eq 'True') {
            Write-Warning ('Saved guided result has missing/inconsistent detailed evidence and will be retried: '+$record.Key)
            $record.ValidRun='False'
            $changedSavedRecords=$true
        }
    }
    # Drop stale invalid CSV rows when that same scenario already has a
    # validated successful record. Retain the original detailed reports on
    # disk, but don't let duplicate stale rows defeat the exact 96-cell check.
    for ($i=$rows.Count-1; $i -ge 0; $i--) {
        if ($rows[$i].ValidRun -ne 'True' -and
            $validExisting.ContainsKey([string]$rows[$i].Key)) {
            $rows.RemoveAt($i)
            $changedSavedRecords=$true
        }
    }
    if ($changedSavedRecords) {
        # Persist invalidated records before any new measurement. Never
        # count a damaged saved record as completed on a later resume.
        Save-GuidedMatrix $rows $csv
    }
    $total=$profiles.Count*$ram.Count*$workloads.Count*$Repeats
    $idx=0
    foreach($profile in $profiles) {
      foreach($gb in $ram) {
        foreach($load in $workloads) {
          for($rep=1;$rep -le $Repeats;$rep++) {
            $idx++
            $key=$profile+'_'+$gb+'GB_'+$load+'_rep'+$rep
            if ($validExisting.ContainsKey($key)) { Write-Host ('SKIP previously valid: '+$key) -ForegroundColor DarkGreen;continue }
            Write-Host "`n[$idx/$total] $key" -ForegroundColor Cyan
            Write-Host '1) Configure the matching TwitchCraft settings (see PROFILE-GUIDE.md).'
            Write-Host "2) Set Java server heap to $gb GB (both minimum and maximum as desired)."
            Write-Host '3) Close and RESTART TwitchCraft; launch a matching local Minecraft world/server.'
            Write-Host "4) Provide a consistent $load workload for $Minutes minutes. This program does NOT generate Twitch traffic."
            Write-Host '5) Keep stream, players, world, JDK, ambient conditions and Twitch connection consistent.'
            $a=Read-Host 'Type READY after verifying this run configuration; S to skip; Q to quit'
            if ($a -match '^(q|quit)$') { Write-Host ('Saved '+$rows.Count+' completed runs in '+$csv); exit 0 }
            if ($a -match '^(s|skip)$') {continue}
            if ($a -cne 'READY') { Write-Host 'Skipped: confirmation must be READY.';continue }
            $freeBefore=Assert-BenchSpace $folder
            $candidates=@(Get-Process -Name TwitchCraft -ErrorAction SilentlyContinue)
            if ($candidates.Count -ne 1) { Write-Warning 'Exactly one TwitchCraft process must be running.';continue }
            $p=$candidates[0]
            # A diagnostic executable must never be counted as a real Twitch/Minecraft run.
            try {
                $resolvedExe=[IO.Path]::GetFullPath($p.Path)
                if ($resolvedExe -match '[\\/]synthetic[\\/]app[\\/]TwitchCraft\.exe$') {
                    Write-Warning 'This is the isolated synthetic TwitchCraft executable; start your normal TwitchCraft build instead.'
                    continue
                }
            } catch {
                Write-Warning ('Cannot verify TwitchCraft executable path; this cell cannot establish which binary was tested: '+$_.Exception.Message)
                continue
            }
            $javaCandidates=@(Get-Process -Name java,javaw -ErrorAction SilentlyContinue | Sort-Object Id)
            if ($javaCandidates.Count -gt 0) {
                Write-Host 'Local Java processes (select your Minecraft server):'
                foreach ($candidate in $javaCandidates) {Write-Host ('  PID '+$candidate.Id+'  '+$candidate.ProcessName+'  started '+$candidate.StartTime)}
            }
            # Explicit Java identity is mandatory for NEW guided runs. Child
            # discovery can aggregate multiple Java processes and does not
            # establish the identity of the heap-size comparison target.
            # Already valid old child-discovery records remain reusable.
            $javaPid=0
            $selection=(Read-Host 'Minecraft server Java PID (required for guided heap-size comparisons)').Trim()
            if (-not $selection -or -not [int]::TryParse($selection,[ref]$javaPid) -or $javaPid -le 0 -or
                @($javaCandidates | Where-Object {$_.Id -eq $javaPid}).Count -ne 1) {
                Write-Warning 'Choose the running Minecraft Java PID. This guided cell cannot measure a declared heap without identifying the server.'
                continue
            }
            $javaStartTicks=if ($javaPid -gt 0) {(Get-Process -Id $javaPid).StartTime.ToUniversalTime().Ticks} else {0L}
            $javaStamp=$javaPid.ToString()+'_'+$javaStartTicks.ToString()
            if ($javaPid -gt 0 -and $javaHeapByStamp.ContainsKey($javaStamp) -and
                $javaHeapByStamp[$javaStamp] -cne [string]$gb) {
                Write-Warning ('This Java server was previously measured at '+$javaHeapByStamp[$javaStamp]+
                    ' GB. A running Java process cannot switch to '+$gb+' GB. Restart the Minecraft server and select its NEW PID before recording this case.')
                continue
            }
            if ($javaPid -eq 0) {
                Write-Warning 'Automatic descendant discovery cannot prove that Java restarted after a heap change. Prefer selecting the actual Java PID for each guided test.'
            }
            $stamp=$p.Id.ToString()+'_'+$p.StartTime.ToUniversalTime().Ticks.ToString()
            if ($stamp -eq $priorStart -or $usedStamps.ContainsKey($stamp)) {
                Write-Warning 'This TwitchCraft process was already used for a previous matrix cell. Restart before the next run.'
                continue
            }
            $priorStart=$stamp
            # Save BEFORE monitoring so stopping the launcher mid-test does not
            # permit reusing the same process for a different matrix cell.
            $stampRecord=[pscustomobject]@{LastProcessStamp=$stamp;LastCell=$key;UpdatedUtc=[DateTime]::UtcNow.ToString('o')}
            $stampTmp=$sessionPath+'.tmp'
            [IO.File]::WriteAllText($stampTmp,($stampRecord | ConvertTo-Json), (New-Object Text.UTF8Encoding($false)))
            Publish-BenchCheckpoint $stampTmp $sessionPath
            $monitorFolder=Join-Path $folder ('monitor_'+$key+'_'+[Guid]::NewGuid().ToString('N').Substring(0,8))
            & (Join-Path $root 'TwitchCraftBench.ps1') -Mode Attach -TargetPid $p.Id -JavaPid $javaPid -Exe $resolvedExe -Minutes $Minutes -IntervalSeconds 1 -Scenario $key -WorkloadSource Manual -PhaseMode Fixed -NoReportOpen -OutputFolder $monitorFolder
            if ($LASTEXITCODE -eq 3) {exit 3}
            if ($LASTEXITCODE -ne 0) { Write-Warning 'Monitor exited with an error; cell not recorded.';continue }
            $sumPath=Join-Path $monitorFolder 'summary.json'
            if (-not (Test-Path -LiteralPath $sumPath)) {Write-Warning 'Missing summary: run not recorded.'; continue}
            $r=Get-Content -LiteralPath $sumPath -Raw | ConvertFrom-Json
            $valid=($r.Type -eq 'Monitor' -and $r.Completion -eq 'Completed duration' -and
                $r.Scenario -ceq $key -and $r.WorkloadSource -eq 'Manual' -and
                $r.Machine.Sha256 -ieq (Get-FileHash -LiteralPath $resolvedExe -Algorithm SHA256).Hash -and
                [string]$r.Machine.BinaryFingerprint -match '^[A-Fa-f0-9]{64}$' -and
                ($referenceBinaryFingerprint -eq '' -or $r.Machine.BinaryFingerprint -ceq $referenceBinaryFingerprint) -and
                $r.PhaseMode -eq 'Fixed' -and
                $r.JavaCollectionMode -eq 'ExplicitPid' -and
                $r.JavaTargetPid -eq $javaPid -and $r.JavaTargetStartUtcTicks -eq $javaStartTicks -and
                $r.AppProcessId -gt 0 -and $r.AppProcessStartUtcTicks -gt 0 -and
                ($r.AppProcessId.ToString()+'_'+$r.AppProcessStartUtcTicks.ToString()) -ceq $stamp -and
                ($r.JavaTargetPid.ToString()+'_'+$r.JavaTargetStartUtcTicks.ToString()) -ceq $javaStamp -and
                $r.DurationSeconds -ge ($Minutes*60-3) -and
                $r.DurationSeconds -le ($Minutes*60+10) -and
                (Test-Path -LiteralPath (Join-Path $monitorFolder 'samples.csv') -PathType Leaf) -and
                $r.SampleCount -ge $Minutes*54 -and
                $r.Metrics.AppWorkingMB.Count -ge $Minutes*54 -and
                $r.Metrics.AppCpuCorePct.Count -ge $Minutes*48 -and
                $null -ne $r.Metrics.AppCpuCorePctTimeWeighted -and
                $null -ne $r.Metrics.AppCpuWeightedCoveragePct -and
                $r.Metrics.AppCpuWeightedCoveragePct -ge 90 -and
                $r.ObservedPings -ge $Minutes*48 -and
                $r.Metrics.JavaWorkingMB.Count -ge $Minutes*45 -and
                $r.Metrics.JavaCpuCorePct.Count -ge $Minutes*40)
            if (-not $valid) {
                Write-Warning ('INVALID: '+$key+'. Report kept; restart TwitchCraft before retrying. Sufficient app/Java CPU, RAM and UI samples are required.')
                continue
            }
            # A successful summary is insufficient if raw samples were truncated.
            # Use exactly the same cryptographic/CSV validation as a resumed cell
            # before recording success for this first run.
            $candidateEvidence=[pscustomobject]@{
                Key=$key;ValidRun='True';ResultFolder=$monitorFolder;ProcessStamp=$stamp;JavaStamp=$javaStamp
                Profile=$profile;DeclaredServerHeapGB=$gb;DeclaredWorkload=$load;Repeat=$rep
                BinaryFingerprint=[string]$r.Machine.BinaryFingerprint
                SummarySha256=(Get-FileHash -LiteralPath $sumPath -Algorithm SHA256).Hash
                SamplesSha256=(Get-FileHash -LiteralPath (Join-Path $monitorFolder 'samples.csv') -Algorithm SHA256).Hash
            }
            if (-not (Test-BenchGuidedEvidence $candidateEvidence $Minutes)) {
                Write-Warning ('INVALID raw guided evidence for '+$key+'. Restart TwitchCraft before retrying; reports preserved.')
                continue
            }
            # Remove only a prior invalid record for this exact key, preserving valid ones.
            for ($j=$rows.Count-1;$j -ge 0;$j--) {if ($rows[$j].Key -eq $key) {$rows.RemoveAt($j)}}
            $rows.Add([pscustomobject]@{
                Key=$key;ValidRun=$true;Profile=$profile;DeclaredServerHeapGB=$gb;DeclaredWorkload=$load;Repeat=$rep
                DateUtc=[DateTime]::UtcNow.ToString('o');SampleCount=$r.SampleCount
                Completion=$r.Completion;AppCpuMean=$r.Metrics.AppCpuCorePct.Mean
                AppWorkingMeanMB=$r.Metrics.AppWorkingMB.Mean;AppWorkingPeakMB=$r.Metrics.AppWorkingMB.Max
                JavaWorkingMeanMB=$r.Metrics.JavaWorkingMB.Mean;JavaCpuMean=$r.Metrics.JavaCpuCorePct.Mean
                UiFailureRatePct=$r.UiFailureRatePct;ResultFolder=$monitorFolder
                ProcessStamp=$stamp;JavaStamp=$javaStamp
                BinaryFingerprint=$candidateEvidence.BinaryFingerprint
                SummarySha256=$candidateEvidence.SummarySha256
                SamplesSha256=$candidateEvidence.SamplesSha256
                Caveat='Profile/heap/traffic declared by operator; not externally verified.'
            })
            if ($referenceBinaryFingerprint -eq '') { $referenceBinaryFingerprint=[string]$r.Machine.BinaryFingerprint }
            $validExisting[$key]=$true
            $usedStamps[$stamp]=$true
            if ($javaPid -gt 0) { $javaHeapByStamp[$javaStamp]=[string]$gb }
            Save-GuidedMatrix $rows $csv
            Write-BenchSpaceChange $folder $freeBefore
            Write-Host 'Saved run. Close and restart TwitchCraft for next cell.' -ForegroundColor Green
          }
        }
      }
    }
    Write-Host "Completed/stored $($validExisting.Count) of $total scenarios. Results: $csv" -ForegroundColor Cyan
} catch {
    Write-Host ('Guided matrix error: '+$_.Exception.Message) -ForegroundColor Yellow
    if(Test-BenchStorageError $_.Exception){exit 3}
    exit 1
}
finally {if($null -ne $guidedLock){$guidedLock.Dispose()}}
exit 0
