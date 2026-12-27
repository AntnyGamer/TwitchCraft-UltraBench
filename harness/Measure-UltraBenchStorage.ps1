<#
.SYNOPSIS
Summarize logical file sizes in an UltraBench results folder using metadata only.
.DESCRIPTION
Takes a results root, an individual run or a stage folder. Use on a quiescent
local folder. Skips linked children. Aborts on access errors instead of reporting
a misleading total. Hard links count per path. No contents are read or changed.
Categories are path-based estimates. They do not establish whether a file is
safe to discard. An installed toolkit folder can also include runtime caches.
.EXAMPLE
.\Measure-UltraBenchStorage.ps1 -Path 'D:\Bench\Results' | Format-Table -AutoSize
#>
[CmdletBinding()]
param([Parameter(Mandatory=$true,Position=0)][string]$Path)
$ErrorActionPreference='Stop'
Set-StrictMode -Version 2
$root=Get-Item -LiteralPath $Path -Force
if($root -isnot [IO.DirectoryInfo]){throw 'Select a filesystem directory.'}
for($parent=$root;$null -ne $parent;$parent=$parent.Parent){
    if($parent.Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Choose a physical folder with no linked ancestors.'}
}
$offset=$root.FullName.TrimEnd([char[]]@('/','\')).Length+1
$pending=[Collections.Generic.Stack[IO.DirectoryInfo]]::new()
$pending.Push($root)
$groups=@{}
$skipped=0
[long]$bytes=0
[long]$files=0
while($pending.Count -gt 0){
    $folder=$pending.Pop()
    foreach($item in $folder.EnumerateFileSystemInfos()){
        if($item.Attributes -band [IO.FileAttributes]::ReparsePoint){$skipped++;continue}
        if($item -is [IO.DirectoryInfo]){$pending.Push($item);continue}
        $relative=$item.FullName.Substring($offset).Replace('\','/')
        $kind=switch -Regex ($relative){
            '(^|/)source-cache/' {'Imported source cache';break}
            '(^|/)source_copy/' {'Source and build work tree';break}
            '(^|/)server-work/server\.jar$' {'Private server JARs';break}
            '(^|/)server-work/' {'Private server worlds and files';break}
            '(^|/)(case_\d+_[a-f0-9]+/data|data_\d+_[a-f0-9]+|startup(-preflight)?-data)/' {'Isolated application data';break}
            '(^|/)app/' {'Published application';break}
            '(^|/)(node_modules|player-runtime)/' {'Bundled player runtime';break}
            '(^|/)operations\.json(\.gz)?$' {'Operation traces';break}
            '(^|/)player-.*\.(jsonl?|txt)(\.gz)?$' {'Player evidence';break}
            '(^|/)(jvm-.*\.jsonl?|java-process-tree\.json)(\.gz)?$' {'JVM evidence';break}
            '(^|/)(samples|startups|events)\.csv$' {'Monitor CSVs';break}
            '(^|/)report\.html$' {'Standalone HTML reports';break}
            '(^|/)(.*matrix\.(csv|json)|.*-plan\.json|run-state\.json|local-irc-path\.csv|.*fingerprint\.json|evidence-sha256\.txt)$' {'Indexes, manifests and plans';break}
            '\.tmp$' {'Temporary files';break}
            '\.log$' {'Logs';break}
            '\.jsonl?$' {'Other JSON evidence and settings';break}
            default {'Other files'}
        }
        if(-not $groups.ContainsKey($kind)){$groups[$kind]=@{Files=0L;Bytes=0L}}
        $size=$item.Length
        $groups[$kind].Files++
        $groups[$kind].Bytes+=$size
        $bytes+=$size
        $files++
    }
}
if($skipped){Write-Warning "Skipped $skipped linked entries. Totals exclude their targets."}
foreach($group in ($groups.GetEnumerator() | Sort-Object {$_.Value.Bytes} -Descending)){
    [pscustomobject]@{Category=$group.Key;Files=$group.Value.Files;Bytes=$group.Value.Bytes
        MiB=[Math]::Round($group.Value.Bytes/1MB,2)
        Percent=if($bytes){[Math]::Round(100.0*$group.Value.Bytes/$bytes,2)}else{0}}
}
[pscustomobject]@{Category='TOTAL';Files=$files;Bytes=$bytes;MiB=[Math]::Round($bytes/1MB,2);Percent=if($bytes){100}else{0}}
