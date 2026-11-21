# The benchmark package includes the Windows x64 player runtime and its modules.
Set-StrictMode -Version 2

function Assert-BenchPlayerBundle {
    $bundleManifest=Join-Path $PSScriptRoot 'PLAYER-RUNTIME.sha256'
    $expected=@{}
    foreach($line in [IO.File]::ReadLines($bundleManifest)){
        if($line -cnotmatch '^([0-9a-f]{64})  ((?:player-runtime|node_modules)/[^\\]+)$'){
            throw 'Invalid entry in the bundled player-runtime manifest.'
        }
        $digest=$Matches[1]
        $relative=$Matches[2]
        if($relative -match '(^|/)\.{1,2}(/|$)' -or $expected.ContainsKey($relative)){
            throw 'Unsafe or duplicate path in the bundled player-runtime manifest.'
        }
        $expected[$relative]=$digest
    }

    $sha=[Security.Cryptography.SHA256]::Create()
    try {
        foreach($part in @('player-runtime','node_modules')){
            $directory=Join-Path $PSScriptRoot $part
            foreach($file in [IO.Directory]::EnumerateFiles($directory,'*',[IO.SearchOption]::AllDirectories)){
                $relative=$file.Substring($PSScriptRoot.Length+1).Replace('\','/')
                if(-not $expected.ContainsKey($relative)){throw ('Unexpected bundled player file: '+$relative)}
                $stream=[IO.File]::OpenRead($file)
                try {$digest=([BitConverter]::ToString($sha.ComputeHash($stream))).Replace('-','')}
                finally {$stream.Dispose()}
                if($digest -ine $expected[$relative]){throw ('Bundled player file failed SHA-256 verification: '+$relative)}
                $expected.Remove($relative)
            }
        }
    } finally {$sha.Dispose()}
    if($expected.Count){throw ('Bundled player files are missing: '+(($expected.Keys | Select-Object -First 3) -join ', '))}
}

function Get-BenchPlayerProtocol([string]$Version) {
    $node=Join-Path $PSScriptRoot 'player-runtime\node.exe'
    $script=Join-Path $PSScriptRoot 'BenchPlayers.cjs'
    $manifest=Join-Path $PSScriptRoot 'PLAYER-RUNTIME.sha256'
    if(-not (Test-Path -LiteralPath $node -PathType Leaf) -or -not (Test-Path -LiteralPath $manifest -PathType Leaf)){
        throw 'The bundled player runtime is missing. Extract the complete UltraBench archive.'
    }
    $check=@(& $node $script --check $Version 2>&1)
    if($LASTEXITCODE -ne 0){throw ($check -join [Environment]::NewLine)}
    return (($check -join '') | ConvertFrom-Json)
}
function Initialize-BenchPlayers([string]$Version) {
    $info=Get-BenchPlayerProtocol $Version
    $node=Join-Path $PSScriptRoot 'player-runtime\node.exe'
    $manifest=Join-Path $PSScriptRoot 'PLAYER-RUNTIME.sha256'
    return [pscustomobject]@{
        Node=$node;NodeVersion=$info.node;Mineflayer=$info.mineflayer;Protocol=$info.protocol
        BundleSha256=(Get-FileHash -LiteralPath $manifest -Algorithm SHA256).Hash
        NodeSha256=(Get-FileHash -LiteralPath $node -Algorithm SHA256).Hash
    }
}
