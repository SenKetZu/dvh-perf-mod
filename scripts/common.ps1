# Shared helpers for the dvh-perf-mod scripts (PowerShell 5.1+, ASCII only).
# Dot-source from scripts:  . "$PSScriptRoot\common.ps1"
$ErrorActionPreference = 'Stop'

$script:RepoRoot       = Split-Path -Parent $PSScriptRoot
$script:Ue4ssVersion   = '4.0.0'
$script:VendorDir      = Join-Path $script:RepoRoot 'vendor\ue4ss'
$script:Ue4ssZip       = Join-Path $script:VendorDir ('UE4SS_v{0}.zip' -f $script:Ue4ssVersion)
$script:ConfigsZip     = Join-Path $script:VendorDir 'zCustomGameConfigs.zip'
$script:Ue4ssExtracted = Join-Path $script:VendorDir 'extracted'
$script:ConfigDir      = Join-Path $script:RepoRoot 'config'
$script:ModsSourceDir  = Join-Path $script:RepoRoot 'mods'

function Get-LogsDir {
    if ($env:DBHOPT_LOG_DIR -and $env:DBHOPT_LOG_DIR -ne '') { return $env:DBHOPT_LOG_DIR }
    return (Join-Path $env:LOCALAPPDATA 'DriveBeyondHorizons\Saved\DBHOptimizer')
}
$script:LogsDir = Get-LogsDir

function Initialize-LogsDir {
    New-Item -ItemType Directory -Force -Path $script:LogsDir | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $script:LogsDir 'traces') | Out-Null
}

function Get-GameRoot {
    if ($env:DBH_GAME_DIR -and (Test-Path $env:DBH_GAME_DIR)) {
        return (Resolve-Path $env:DBH_GAME_DIR).Path
    }

    $steamRoots = New-Object System.Collections.Generic.List[string]
    foreach ($base in @('C:\Program Files (x86)\Steam', 'C:\Program Files\Steam')) {
        $vdf = Join-Path $base 'steamapps\libraryfolders.vdf'
        if (Test-Path $vdf) {
            if (-not $steamRoots.Contains($base)) { $steamRoots.Add($base) }
            $raw = Get-Content $vdf -Raw
            foreach ($m in [regex]::Matches($raw, '"path"\s+"([^"]+)"')) {
                $p = $m.Groups[1].Value -replace '\\\\', '\'
                if (-not $steamRoots.Contains($p)) { $steamRoots.Add($p) }
            }
        }
    }

    foreach ($s in $steamRoots) {
        $game = Join-Path $s 'steamapps\common\Drive Beyond Horizons'
        if (Test-Path (Join-Path $game 'DriveBeyondHorizons\Binaries\Win64\DriveBeyondHorizons-Win64-Shipping.exe')) {
            return (Resolve-Path $game).Path
        }
    }
    throw 'Drive Beyond Horizons was not found. Set the DBH_GAME_DIR environment variable to the game folder.'
}

function Get-GameBinaries { param([string]$GameRoot) Join-Path $GameRoot 'DriveBeyondHorizons\Binaries\Win64' }
function Get-Ue4ssDir { param([string]$GameRoot) Join-Path (Get-GameBinaries -GameRoot $GameRoot) 'ue4ss' }
function Get-Ue4ssModsDir { param([string]$GameRoot) Join-Path (Get-Ue4ssDir -GameRoot $GameRoot) 'Mods' }

function Get-GameProcess {
    Get-Process -Name 'DriveBeyondHorizons-Win64-Shipping' -ErrorAction SilentlyContinue
}

function Get-UserConfigDir {
    Join-Path $env:LOCALAPPDATA 'DriveBeyondHorizons\Saved\Config\Windows'
}
