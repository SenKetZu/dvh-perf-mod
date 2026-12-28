# Installs RE-UE4SS + config templates + the DBHOptimizer mod into the game's Binaries\Win64 folder.
param([switch]$SkipModDeploy)
. "$PSScriptRoot\common.ps1"

$gameRoot  = Get-GameRoot
$binDir    = Get-GameBinaries -GameRoot $gameRoot
$ue4ssDst  = Get-Ue4ssDir -GameRoot $gameRoot

if (-not (Test-Path (Join-Path $script:Ue4ssExtracted 'dwmapi.dll'))) {
    & "$PSScriptRoot\fetch-ue4ss.ps1"
}

$running = Get-GameProcess
if ($running) {
    Write-Warning ("Drive Beyond Horizons is running (PID {0}). Files are updated, but UE4SS only loads on the NEXT game launch." -f (($running | ForEach-Object { $_.Id }) -join ','))
}

Write-Host "Game folder : $gameRoot"
Write-Host "Binaries    : $binDir"

# 1. dwmapi.dll proxy (UE4SS injector)
Copy-Item (Join-Path $script:Ue4ssExtracted 'dwmapi.dll') (Join-Path $binDir 'dwmapi.dll') -Force

# 2. Fresh copy of the ue4ss folder (UE4SS.dll, built-in Mods, SDK backends)
if (Test-Path $ue4ssDst) { Remove-Item $ue4ssDst -Recurse -Force }
Copy-Item (Join-Path $script:Ue4ssExtracted 'ue4ss') $ue4ssDst -Recurse -Force

# 3. Our tuned UE4SS settings
Copy-Item (Join-Path $script:ConfigDir 'UE4SS-settings.ini') (Join-Path $ue4ssDst 'UE4SS-settings.ini') -Force

# 4. Mods list + DBHOptimizer
if (-not $SkipModDeploy) { & "$PSScriptRoot\deploy-mod.ps1" } else { Initialize-LogsDir }

Write-Host ''
Write-Host 'UE4SS + DBHOptimizer installed.'
Write-Host ("Logs/reports folder: {0}" -f $script:LogsDir)
Write-Host 'Next: launch the game (the UE4SS debug window is off by default; the mod still loads).'
