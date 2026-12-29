# Quick interleaved A/B: caches off vs caches on, in the same spot.
# Usage: powershell -File scripts\quick-ab.ps1 [-Seconds 10] [-Label qa]
param([int]$Seconds = 10, [string]$Label = 'qa')
. "$PSScriptRoot\common.ps1"

Initialize-LogsDir
$d = $script:LogsDir
$native = Join-Path $PSScriptRoot 'native.ps1'
$bridge = Join-Path $PSScriptRoot 'bridge.ps1'

if (-not (Get-GameProcess)) { throw 'Game is not running.' }

function Set-Policy([string]$observe) {
    $p = if ($observe -eq '1') {
        'enabled=1,observe_only=1,cache_functions=0,cache_components=0,cache_attached=0'
    } else {
        'enabled=1,observe_only=0,cache_functions=1,cache_components=1,cache_attached=1'
    }
    & $native -Set $p | Out-Null
    Start-Sleep -Seconds 2
}

function Invoke-Perf([string]$name) {
    $before = @(Get-ChildItem $d -Filter 'perf_*.txt' -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })
    & $bridge -Cmd ("dbh.perf {0} {1}" -f $Seconds, $name) -TimeoutSec 15 | Out-Null
    $deadline = (Get-Date).AddSeconds($Seconds + 25)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 2
        $c = Get-ChildItem $d -Filter 'perf_*.txt' | Where-Object { $before -notcontains $_.Name } |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($c) {
            $t = Get-Content $c.FullName
            $avg = ($t | Select-String '^avg fps' | Select-Object -First 1).Line.Trim()
            $ms = ($t | Select-String '^frame ms' | Select-Object -First 1).Line.Trim()
            $hit = ($t | Select-String '^hitches' | Select-Object -First 1).Line.Trim()
            $fps = if ($avg -match '([\d.]+)') { [double]$Matches[1] } else { 0 }
            $fms = if ($avg -match 'avg frame ([\d.]+) ms') { [double]$Matches[1] } else { 0 }
            $p50 = if ($ms -match 'p50 ([\d.]+)') { [double]$Matches[1] } else { 0 }
            $p99 = if ($ms -match 'p99 ([\d.]+)') { [double]$Matches[1] } else { 0 }
            $h33 = if ($hit -match '>33.4ms (\d+)') { [int]$Matches[1] } else { 0 }
            Write-Host ("  {0,-16} {1,5:F1} fps  avg {2,5:F2} ms  p50 {3,4:F0}  p99 {4,4:F0}  hitch>33ms {5}" -f $name, $fps, $fms, $p50, $p99, $h33)
            return [pscustomobject]@{ name = $name; fps = $fps; avg = $fms; p50 = $p50; p99 = $p99; h33 = $h33 }
        }
    }
    Write-Host "  $name  NO REPORT"
    return $null
}

$r = @()
Write-Host 'A/B: caches OFF (observe) vs ON (functions+components+attached)'
Set-Policy '1'; $r += Invoke-Perf ("{0}-1-off" -f $Label)
Set-Policy '0'; $r += Invoke-Perf ("{0}-2-on" -f $Label)
Set-Policy '1'; $r += Invoke-Perf ("{0}-3-off" -f $Label)
Set-Policy '0'; $r += Invoke-Perf ("{0}-4-on" -f $Label)

Set-Policy '0'   # leave caches ON (that's what the user wants running)
''
'--- summary ---'
$off = $r | Where-Object { $_.name -like '*-off' }
$on  = $r | Where-Object { $_.name -like '*-on' }
if ($off -and $on) {
    $offAvg = ($off | Measure-Object avg -Average).Average
    $onAvg  = ($on  | Measure-Object avg -Average).Average
    $offFps = ($off | Measure-Object fps -Average).Average
    $onFps  = ($on  | Measure-Object fps -Average).Average
    "caches OFF : {0:F1} fps  ({1:F2} ms/frame)" -f $offFps, $offAvg
    "caches ON  : {0:F1} fps  ({1:F2} ms/frame)" -f $onFps, $onAvg
    "delta      : {0:+0.00;-0.00} ms  ({1:+0.0;-0.0} fps)" -f ($onAvg - $offAvg), ($onFps - $offFps)
}
''
'--- native.log tail ---'
Get-Content (Join-Path $d 'native.log') -Tail 14
