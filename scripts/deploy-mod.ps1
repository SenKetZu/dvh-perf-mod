# Copies mods\DBHOptimizer and config\mods.txt into the installed UE4SS Mods folder.
# DBHNative (the experimental native plugin) is NOT deployed unless -IncludeNative is passed;
# without it, an already-installed Mods\DBHNative folder is removed.
# Usage: powershell -File scripts\deploy-mod.ps1 [-IncludeNative] [-BuildNative]
param([switch]$IncludeNative, [switch]$BuildNative)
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

# native plugin: opt-in only (experimental, see docs\NATIVE-PLUGIN-PLAN.md)
$nativeDst = Join-Path $modsDst 'DBHNative'
if ($IncludeNative) {
    $nativeBuild = Join-Path $script:RepoRoot 'native\DBHNative\build.ps1'
    $nativeDll = Join-Path $script:RepoRoot 'native\DBHNative\build\DBHNative.dll'
    if ($BuildNative) { & $nativeBuild }
    if (Test-Path $nativeDll) {
        New-Item -ItemType Directory -Force -Path (Join-Path $nativeDst 'dlls') | Out-Null
        $nativeTarget = Join-Path $nativeDst 'dlls\main.dll'
        try {
            Copy-Item $nativeDll $nativeTarget -Force -ErrorAction Stop
            Write-Host "Deployed DBHNative          -> $nativeTarget"
        }
        catch {
            # the game has main.dll loaded: keep the new build next to it and retry later
            Copy-Item $nativeDll "$nativeTarget.pending" -Force
            Write-Warning "DBHNative is loaded by the running game - new build saved as main.dll.pending. Close the game and re-run scripts\deploy-mod.ps1."
        }
    }
    else {
        Write-Host 'DBHNative not built yet (run native\DBHNative\build.ps1 or pass -BuildNative); skipping.'
    }
}
elseif (Test-Path $nativeDst) {
    try {
        Remove-Item $nativeDst -Recurse -Force -ErrorAction Stop
        Write-Host 'Removed DBHNative (not included in this deploy).'
    }
    catch {
        Write-Warning "Could not remove $nativeDst (game running / DLL loaded). Close the game and re-run scripts\deploy-mod.ps1."
    }
}

# the Lua mod writes its reports here (Lua cannot create directories)
Initialize-LogsDir

Write-Host "Deployed DBHOptimizer -> $dst"
Write-Host "Reports folder           -> $($script:LogsDir)"
