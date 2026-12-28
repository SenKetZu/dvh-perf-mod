# Copies mods\DBHOptimizer and config\mods.txt into the installed UE4SS Mods folder.
. "$PSScriptRoot\common.ps1"

$gameRoot = Get-GameRoot
$modsDst  = Get-Ue4ssModsDir -GameRoot $gameRoot

if (-not (Test-Path (Join-Path (Get-Ue4ssDir -GameRoot $gameRoot) 'UE4SS.dll'))) {
    throw 'UE4SS is not installed in the game folder yet. Run scripts\install-ue4ss.ps1 first.'
}

$src = Join-Path $script:ModsSourceDir 'DBHOptimizer'
$dst = Join-Path $modsDst 'DBHOptimizer'

if (Test-Path $dst) { Remove-Item $dst -Recurse -Force }
Copy-Item $src $dst -Recurse -Force

# mods.txt is the single source of truth from config\mods.txt
Copy-Item (Join-Path $script:ConfigDir 'mods.txt') (Join-Path $modsDst 'mods.txt') -Force

# the Lua mod writes its reports here (Lua cannot create directories)
New-Item -ItemType Directory -Force -Path $script:LogsDir | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $script:LogsDir 'traces') | Out-Null

Write-Host "Deployed DBHOptimizer -> $dst"
Write-Host "Reports folder           -> $($script:LogsDir)"
