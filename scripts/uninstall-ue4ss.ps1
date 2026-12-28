# Removes UE4SS (dwmapi.dll + ue4ss folder) from the game folder.
param([switch]$Force)
. "$PSScriptRoot\common.ps1"

$gameRoot = Get-GameRoot
$binDir   = Get-GameBinaries -GameRoot $gameRoot

if (-not $Force) {
    $answer = Read-Host 'Remove UE4SS (dwmapi.dll + ue4ss folder) from the game folder? [y/N]'
    if ($answer -notmatch '^[Yy]') { Write-Host 'Aborted.'; return }
}

foreach ($p in @((Join-Path $binDir 'ue4ss'), (Join-Path $binDir 'dwmapi.dll'))) {
    if (Test-Path $p) { Remove-Item $p -Recurse -Force; Write-Host "Removed $p" }
}
Write-Host 'UE4SS uninstalled.'
