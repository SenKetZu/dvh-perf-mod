# A/B test of the DBHNative caches while the game is running (no restart needed:
# the plugin re-reads native.ini every ~250 ms and dbh.perf samples frame times).
#
# Steps: observe only -> +cache_functions -> +cache_components -> +cache_attached
# and back to observe only. Each step samples <Seconds> of frame times through the
# file bridge and parses the perf report the Lua mod writes.
#
# Usage:  powershell -File scripts\native-ab.ps1 [-Seconds 15] [-Label base] [-SkipAttached]
param(
    [int]$Seconds = 15,
    [string]$Tag = 'ab',
    [switch]$SkipComponents,
    [switch]$SkipAttached,
    [switch]$KeepEnabled
)
. "$PSScriptRoot\common.ps1"

Initialize-LogsDir
$ini = Join-Path $script:LogsDir 'native.ini'
$log = Join-Path $script:LogsDir 'native.log'
$bridge = Join-Path $PSScriptRoot 'bridge.ps1'
$native = Join-Path $PSScriptRoot 'native.ps1'
$dll = Join-Path (Get-Ue4ssModsDir -GameRoot (Get-GameRoot)) 'DBHNative\dlls\main.dll'

if (-not (Test-Path $dll)) { throw "DBHNative is not installed ($dll). Run scripts\deploy-mod.ps1 -IncludeNative." }
if (-not (Get-GameProcess)) { throw 'Drive Beyond Horizons is not running. Start it first.' }
if (-not (Test-Path $log)) { throw "No $log yet - the game must be running with DBHNative loaded and native.ini enabled=1." }
$bootLine = Select-String -Path $log -Pattern 'DBHNative 0\.' | Select-Object -Last 1
if (-not $bootLine) { throw "DBHNative did not log a load line in $log (check Mods\mods.txt: DBHNative : 1)." }

function Set-Policy([string]$policy) {
    & $native -Set $policy | Out-Null
    Start-Sleep -Seconds 2
}

function Invoke-Perf([int]$secs, [string]$label) {
    $before = @(Get-ChildItem $script:LogsDir -Filter 'perf_*.txt' -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })
    & $bridge -Cmd ("dbh.perf {0} {1}" -f $secs, $label) -TimeoutSec 15 | Out-Null
    $deadline = (Get-Date).AddSeconds($secs + 25)
    $file = $null
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 2
        $cand = Get-ChildItem $script:LogsDir -Filter 'perf_*.txt' |
            Where-Object { $before -notcontains $_.Name } |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($cand) { $file = $cand; break }
    }
    if (-not $file) { return $null }
    $txt = Get-Content $file.FullName
    $get = { param($re) $m = $txt | Select-String -Pattern $re | Select-Object -First 1; if ($m) { $m.Line.Trim() } else { '' } }
    $avg = & $get '^avg fps'
    $ms = & $get '^frame ms'
    $hit = & $get '^hitches'
    return [pscustomobject]@{
        Label   = $label
        Fps     = if ($avg -match '([\d.]+)') { [double]$Matches[1] } else { 0 }
        AvgMs   = if ($avg -match 'avg frame ([\d.]+) ms') { [double]$Matches[1] } else { 0 }
        P50     = if ($ms -match 'p50 ([\d.]+)') { [double]$Matches[1] } else { 0 }
        P99     = if ($ms -match 'p99 ([\d.]+)') { [double]$Matches[1] } else { 0 }
        Hitches = if ($hit -match '>33.4ms (\d+)') { [int]$Matches[1] } else { 0 }
        File    = $file.Name
    }
}

$policies = [ordered]@{
    'A-observe'        = 'enabled=1,observe_only=1,cache_functions=0,cache_components=0,cache_attached=0'
    'B-functions'      = 'enabled=1,observe_only=0,cache_functions=1,cache_components=0,cache_attached=0'
    'C-components'     = 'enabled=1,observe_only=0,cache_functions=1,cache_components=1,cache_attached=0'
    'D-attached'       = 'enabled=1,observe_only=0,cache_functions=1,cache_components=1,cache_attached=1'
}
if ($SkipComponents) { $policies.Remove('C-components'); $policies.Remove('D-attached') }
if ($SkipAttached)   { $policies.Remove('D-attached') }

$results = @()
$i = 0
foreach ($name in $policies.Keys) {
    $i++
    Write-Host ("[{0}] {1}" -f $i, $name)
    Set-Policy $policies[$name]
    Start-Sleep -Seconds 5   # let the config settle + native.log flush one stats window
    $r = Invoke-Perf $Seconds ("{0}-{1}" -f $Tag, $name)
    if ($r) { $results += $r; Write-Host ("    avg {0,5:F1} fps  p50 {1,5:F0} ms  p99 {2,5:F0} ms  hitches>33ms {3}" -f $r.Fps, $r.P50, $r.P99, $r.Hitches) }
    else { Write-Warning '    no perf report produced (bridge busy?)' }
    Start-Sleep -Seconds 3
}

if (-not $KeepEnabled) {
    Set-Policy 'enabled=1,observe_only=1,cache_functions=0,cache_components=0,cache_attached=0'
    Write-Host 'restored observe_only=1 (all caches off).'
}

''
'--- summary ---'
$results | Format-Table Label, Fps, AvgMs, P50, P99, Hitches, File -AutoSize

$base = $results | Where-Object { $_.Label -like '*-A-observe' } | Select-Object -First 1
if ($base) {
    $results | ForEach-Object {
        $d = $_.AvgMs - $base.AvgMs
        "  {0,-14} {1,6:F1} fps  {2,6:F2} ms  delta {3,+6:F2} ms" -f $_.Label, $_.Fps, $_.AvgMs, $d
    }
}

''
'--- last native.log stats (hit% per function) ---'
Get-Content $log -Tail 16
