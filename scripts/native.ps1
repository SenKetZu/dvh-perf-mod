# Inspects or toggles the DBHNative native plugin without restarting the game.
# Usage:
#   powershell -File scripts\native.ps1                                        # show native.ini + tail native.log
#   powershell -File scripts\native.ps1 -Set "observe_only=0,cache_functions=1"
#   powershell -File scripts\native.ps1 -Set "observe_only=0,cache_components=1,cache_attached=1"
#   powershell -File scripts\native.ps1 -Reset                                  # rewrite native.ini (observe mode defaults)
# The plugin re-reads native.ini every stats_interval_seconds (default 5 s);
# only "enabled" and the first-run creation need a game restart.
param(
    # key=value pairs, comma separated: -Set "observe_only=0,cache_functions=1"
    [string]$Set = '',
    [switch]$Reset,
    [int]$Tail = 40
)
. "$PSScriptRoot\common.ps1"

Initialize-LogsDir
$ini = Join-Path $script:LogsDir 'native.ini'
$log = Join-Path $script:LogsDir 'native.log'
$dll = Join-Path (Get-Ue4ssModsDir -GameRoot (Get-GameRoot)) 'DBHNative\dlls\main.dll'

"native dll : $dll ($(if (Test-Path $dll) { 'present' } else { 'MISSING' }))"
"native.ini : $ini ($(if (Test-Path $ini) { 'present' } else { 'not created yet (written by the plugin on first load)' }))"

$defaults = [ordered]@{
    enabled                = '1'
    observe_only           = '1'
    cache_functions        = '0'
    cache_components       = '0'
    cache_attached         = '0'
    log                    = '1'
    stats_interval_seconds = '5'
    cache_ttl_seconds      = '30'
}

if ($Reset) {
    $lines = @('# DBHNative - written by scripts\native.ps1 -Reset (observe mode defaults)')
    foreach ($k in $defaults.Keys) { $lines += ('{0}={1}' -f $k, $defaults[$k]) }
    Set-Content -Path $ini -Value $lines -Encoding ASCII
    "native.ini reset to observe defaults."
}
elseif ($Set -ne '') {
    $cur = [ordered]@{}
    foreach ($k in $defaults.Keys) { $cur[$k] = $defaults[$k] }
    if (Test-Path $ini) {
        foreach ($line in (Get-Content $ini)) {
            $t = $line.Trim()
            if ($t -eq '' -or $t.StartsWith(';') -or $t.StartsWith('#')) { continue }
            $eq = $t.IndexOf('=')
            if ($eq -lt 1) { continue }
            $cur[$t.Substring(0, $eq).Trim()] = $t.Substring($eq + 1).Trim()
        }
    }
    foreach ($pair in ($Set -split '[,;]')) {
        $p = $pair.Trim()
        if ($p -eq '') { continue }
        $eq = $p.IndexOf('=')
        if ($eq -lt 1) { throw "bad -Set value '$p' (expected key=value)" }
        $k = $p.Substring(0, $eq).Trim()
        if (-not $cur.Contains($k)) { throw "unknown native.ini key '$k' (known: $($cur.Keys -join ', '))" }
        $cur[$k] = $p.Substring($eq + 1).Trim()
    }
    $lines = @('# DBHNative - edited by scripts\native.ps1; the plugin re-reads this file every stats_interval_seconds')
    foreach ($k in $cur.Keys) { $lines += ('{0}={1}' -f $k, $cur[$k]) }
    Set-Content -Path $ini -Value $lines -Encoding ASCII
    "native.ini updated (effective within ~5 s, cache changes take effect immediately)."
}

if (Test-Path $ini) {
    '--- native.ini ---'
    Get-Content $ini
}
if (Test-Path $log) {
    "--- tail $log ---"
    Get-Content $log -Tail $Tail
}
