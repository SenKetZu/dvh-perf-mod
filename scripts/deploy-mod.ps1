# Copies mods\DBHOptimizer, the native plugin (if built) and config\mods.txt into the
# installed UE4SS Mods folder.
# Usage: powershell -File scripts\deploy-mod.ps1 [-BuildNative] [-SkipNative]
param([switch]$BuildNative, [switch]$SkipNative)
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

# native plugin (optional: only when it has been built)
if (-not $SkipNative) {
    $nativeBuild = Join-Path $script:RepoRoot 'native\DBHNative\build.ps1'
    $nativeDll = Join-Path $script:RepoRoot 'native\DBHNative\build\DBHNative.dll'
    if ($BuildNative) { & $nativeBuild }
    if (Test-Path $nativeDll) {
        $nativeDst = Join-Path $modsDst 'DBHNative\dlls'
        New-Item -ItemType Directory -Force -Path $nativeDst | Out-Null
        $nativeTarget = Join-Path $nativeDst 'main.dll'
        try {
            Copy-Item $nativeDll $nativeTarget -Force -ErrorAction Stop
            Write-Host "Deployed DBHNative          -> $nativeTarget"
            $pending = "$nativeTarget.pending"
            if (Test-Path $pending) { Remove-Item $pending -Force }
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

# the Lua mod writes its reports here (Lua cannot create directories)
Initialize-LogsDir

Write-Host "Deployed DBHOptimizer -> $dst"
Write-Host "Reports folder           -> $($script:LogsDir)"
