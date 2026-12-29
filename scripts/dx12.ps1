# Switches Drive Beyond Horizons between DirectX 11 (Steam default: "-dx11") and DirectX 12.
# The launch argument lives in Steam's userdata\<id>\config\localconfig.vdf
#   Software > Valve > Steam > apps > 2625420 > LaunchOptions
# Steam must be CLOSED while this script edits the file (otherwise Steam overwrites it on exit).
#
# Usage:
#   powershell -File scripts\dx12.ps1 -Status     # current launch options + live RHI (if the game runs)
#   powershell -File scripts\dx12.ps1 -Enable     # set LaunchOptions = "-dx12"   (Steam closed)
#   powershell -File scripts\dx12.ps1 -Disable    # clear LaunchOptions           (Steam closed)
param([switch]$Status, [switch]$Enable, [switch]$Disable)
. "$PSScriptRoot\common.ps1"

$appId = '2625420'
$rhi   = '-dx12'

function Get-SteamLocalConfigs {
    $reg = Get-ItemProperty 'HKCU:\Software\Valve\Steam' -Name SteamPath -ErrorAction SilentlyContinue
    if (-not $reg.SteamPath) { throw 'Steam not found in the registry (HKCU\Software\Valve\Steam\SteamPath).' }
    $root = ($reg.SteamPath -replace '/', '\')
    return Get-ChildItem (Join-Path $root 'userdata\*\config\localconfig.vdf') -ErrorAction SilentlyContinue
}

# Depth-aware scan of the tiny VDF subset Steam writes: returns block ranges keyed by "A/B/C".
function Get-VdfBlocks([string[]]$lines) {
    $blocks = @{}
    $path = New-Object System.Collections.Generic.List[string]
    $pending = $null
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $t = $lines[$i].Trim()
        if ($t -eq '{') {
            if ($null -ne $pending) { $path.Add($pending) }
            $key = ($path -join '/')
            $blocks[$key] = @{ open = $i; close = -1 }
            $pending = $null
        }
        elseif ($t -eq '}') {
            if ($path.Count -gt 0) {
                $key = ($path -join '/')
                if ($blocks.ContainsKey($key) -and $blocks[$key].close -lt 0) { $blocks[$key].close = $i }
                $path.RemoveAt($path.Count - 1)
            }
        }
        elseif ($t -match '^"(?<k>[^"]+)"\s*$') {
            $pending = $Matches.k
        }
        else {
            $pending = $null   # a "key" "value" line resets the block-name candidate
        }
    }
    return $blocks
}

function Get-LaunchOptions([string]$path) {
    $lines = Get-Content $path
    $blocks = Get-VdfBlocks $lines
    $suffix = "Software/Valve/Steam/apps/$appId"
    $match = $blocks.Keys | Where-Object { $_ -eq $suffix -or $_.EndsWith('/' + $suffix) } | Select-Object -First 1
    if (-not $match) { return '' }
    $b = $blocks[$match]
    for ($i = $b.open + 1; $i -lt $b.close; $i++) {
        if ($lines[$i].Trim() -match '^"LaunchOptions"\s+"(?<v>[^"]*)"') { return $Matches.v }
    }
    return ''
}

function Get-RhiState {
    $p = Get-GameProcess
    if (-not $p) { return 'game not running' }
    $cmd = (Get-CimInstance Win32_Process -Filter "ProcessId=$($p.Id)" -ErrorAction SilentlyContinue).CommandLine
    $mods = ($p.Modules | Where-Object { $_.ModuleName -match '^(d3d11|dxgi|d3d12|d3d12core)\.dll$' } | ForEach-Object { $_.ModuleName }) -join ','
    return ("cmdline: $cmd`n              modules: $mods")
}

$vdfs = @(Get-SteamLocalConfigs)
if (-not $vdfs) { throw 'No Steam localconfig.vdf found under userdata\.' }

if ($Status -or (-not $Enable -and -not $Disable)) {
    foreach ($v in $vdfs) {
        "localconfig : $($v.FullName)"
        "launch opts : '$(Get-LaunchOptions $v.FullName)'"
    }
    "game        : $(Get-RhiState)"
    exit 0
}

if (Get-Process -Name steam -ErrorAction SilentlyContinue) {
    throw 'Steam is running: it would overwrite localconfig.vdf on exit. Close Steam first (Steam menu -> Exit), then re-run this script. You can also set it in the Steam UI: Library -> right-click Drive Beyond Horizons -> Properties -> Launch Options.'
}

$value = if ($Enable) { $rhi } else { '' }
Initialize-LogsDir

foreach ($v in $vdfs) {
    $path = $v.FullName
    $lines = Get-Content $path
    $blocks = Get-VdfBlocks $lines
    $suffix = "Software/Valve/Steam/apps/$appId"
    $appKey = $blocks.Keys | Where-Object { $_ -eq $suffix -or $_.EndsWith('/' + $suffix) } | Select-Object -First 1
    if (-not $appKey) {
        throw "The block $suffix was not found in $path - set the launch option from the Steam UI instead."
    }
    $b = $blocks[$appKey]
    $backup = Join-Path $script:LogsDir ('backup_localconfig_{0}.vdf' -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
    Copy-Item $path $backup -Force

    $out = New-Object System.Collections.Generic.List[string]
    $found = $false
    $inserted = $false
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($i -gt $b.open -and $i -lt $b.close -and $lines[$i].Trim() -match '^"LaunchOptions"\s+') {
            $found = $true
            if ($value -ne '') { $out.Add('                                        "LaunchOptions"         "' + $value + '"') }
            continue
        }
        $out.Add($lines[$i])
        if ($i -eq $b.open -and -not $inserted -and $value -ne '') {
            $out.Add('                                        "LaunchOptions"         "' + $value + '"')
            $inserted = $true
        }
    }

    Set-Content -Path $path -Value $out -Encoding ASCII
    "updated $path (backup: $backup)"
    "launch opts now: '$(Get-LaunchOptions $path)'"
}
