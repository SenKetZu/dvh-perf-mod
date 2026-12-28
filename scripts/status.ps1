# Shows UE4SS install state and tails the logs.
. "$PSScriptRoot\common.ps1"

$gameRoot = Get-GameRoot
$binDir   = Get-GameBinaries -GameRoot $gameRoot
$ue4ssDir = Get-Ue4ssDir -GameRoot $gameRoot
$modsDir  = Get-Ue4ssModsDir -GameRoot $gameRoot

"Game folder   : $gameRoot"
"dwmapi.dll    : $(Test-Path (Join-Path $binDir 'dwmapi.dll'))"
"UE4SS.dll     : $(Test-Path (Join-Path $ue4ssDir 'UE4SS.dll'))"
"mod deployed  : $(Test-Path (Join-Path $modsDir 'DBHOptimizer\Scripts\main.lua'))"
"game running  : $([bool](Get-GameProcess))"
""

$logCandidates = @(
    (Join-Path $binDir 'UE4SS.log'),
    (Join-Path $ue4ssDir 'UE4SS.log'),
    (Join-Path $script:LogsDir 'DBHOptimizer.log'),
    (Join-Path $script:LogsDir 'last_boot.txt')
)
foreach ($log in $logCandidates) {
    if (Test-Path $log) {
        "--- tail $log ---"
        Get-Content $log -Tail 25
        ""
    }
}
