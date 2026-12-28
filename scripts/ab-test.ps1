# A/B optimisation harness for DBHOptimizer.
# For each candidate CVar test: sample baseline, apply the change, sample again, restore the
# original value, and print a table of results (avg ms, fps, p50/p99, hitches).
#
# Usage (game must be running):
#   powershell -File scripts\ab-test.ps1 [-Seconds 12] [-Tests all|render|physics|pcg]
#
# It drives the mod through the file bridge (logs\console_cmd.txt), so the UE4SS debug window
# is not needed. Results are also written to logs\ab_<timestamp>.txt.
param(
    [int]$Seconds = 12,
    [string]$Group = 'all',
    [switch]$KeepBaseline
)
. "$PSScriptRoot\common.ps1"

$logsDir = Get-LogsDir
Initialize-LogsDir
$cmdPath = Join-Path $logsDir 'console_cmd.txt'
$resPath = Join-Path $logsDir 'console_result.txt'
$utf8 = New-Object System.Text.UTF8Encoding($false)

function Send-Bridge {
    param([string]$Cmd, [int]$WaitMs = 4000, [int]$TimeoutSec = 20)
    $before = 0
    if (Test-Path $resPath) { $before = (Get-Item $resPath).Length }
    [System.IO.File]::WriteAllText($cmdPath, ($Cmd + "`n"), $utf8)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 150
        if ((Test-Path $resPath) -and ((Get-Item $resPath).Length -gt $before)) {
            Start-Sleep -Milliseconds 200
            $b = [System.IO.File]::ReadAllBytes($resPath)
            $text = [System.Text.Encoding]::UTF8.GetString($b, $before, $b.Length - $before)
            if ($WaitMs -gt 0) { Start-Sleep -Milliseconds $WaitMs }
            return $text
        }
    }
    throw "bridge timeout for: $Cmd"
}

function Get-Cvar {
    param([string]$Name)
    $out = Send-Bridge -Cmd "dbh.cvar $Name" -WaitMs 0
    $m = [regex]::Match($out, [regex]::Escape("$Name=") + '([^\r\n]*)')
    if ($m.Success) { return $m.Groups[1].Value.Trim() } else { return $null }
}

function Invoke-Perf {
    param([string]$Label)
    $before = @{}
    foreach ($f in (Get-ChildItem $logsDir -Filter 'perf_*.txt' -ErrorAction SilentlyContinue)) { $before[$f.Name] = $true }
    Send-Bridge -Cmd "dbh.perf $Seconds $Label" -WaitMs 500 -TimeoutSec 15 | Out-Null

    # wait for the new perf file
    $deadline = (Get-Date).AddSeconds($Seconds + 20)
    $file = $null
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 500
        $cand = Get-ChildItem $logsDir -Filter 'perf_*.txt' -ErrorAction SilentlyContinue |
            Where-Object { -not $before.ContainsKey($_.Name) } |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($cand) { $file = $cand; break }
    }
    if (-not $file) { throw "no perf summary produced for $Label" }
    Start-Sleep -Milliseconds 200
    $text = Get-Content $file.FullName -Raw
    $res = @{ file = $file.Name; label = $Label; avgMs = 0.0; fps = 0.0; p99 = 0.0; p95 = 0.0; hitch50 = 0 }

    $m = [regex]::Match($text, 'avg fps\s*:\s*([0-9.]+)')
    if ($m.Success) { $res.fps = [double]$m.Groups[1].Value }
    $m = [regex]::Match($text, '\(avg frame ([0-9.]+) ms\)')
    if ($m.Success) { $res.avgMs = [double]$m.Groups[1].Value }
    $m = [regex]::Match($text, 'p95 ([0-9.]+) \| p99 ([0-9.]+)')
    if ($m.Success) { $res.p95 = [double]$m.Groups[1].Value; $res.p99 = [double]$m.Groups[2].Value }
    $m = [regex]::Match($text, '>50ms (\d+)')
    if ($m.Success) { $res.hitch50 = [int]$m.Groups[1].Value }
    return $res
}

$TestCases = @(
    @{ name = 'aa-off';        cvars = @{ 'r.AntiAliasingMethod' = '0'; 'r.PostProcessAAQuality' = '0' }; group = 'render' },
    @{ name = 'res-67';        cvars = @{ 'r.ScreenPercentage' = '67' }; group = 'render' },
    @{ name = 'res-50';        cvars = @{ 'r.ScreenPercentage' = '50' }; group = 'render' },
    @{ name = 'ssr-off';       cvars = @{ 'r.SSR.Quality' = '0' }; group = 'render' },
    @{ name = 'ao-off';        cvars = @{ 'r.AmbientOcclusionLevels' = '0' }; group = 'render' },
    @{ name = 'bloom-mb-off';  cvars = @{ 'r.BloomQuality' = '0'; 'r.MotionBlurQuality' = '0'; 'r.DepthOfFieldQuality' = '0' }; group = 'render' },
    @{ name = 'cloud-fog-off'; cvars = @{ 'r.VolumetricCloud' = '0'; 'r.VolumetricFog' = '0' }; group = 'render' },
    @{ name = 'df-off';        cvars = @{ 'r.DistanceFieldAO' = '0'; 'r.DistanceFieldShadowing' = '0' }; group = 'render' },
    @{ name = 'shadow-512';    cvars = @{ 'r.Shadow.MaxCSMResolution' = '512'; 'r.Shadow.MaxResolution' = '512' }; group = 'render' },
    @{ name = 'shadow-1casc';  cvars = @{ 'r.Shadow.CSM.MaxCascades' = '1'; 'r.Shadow.DistanceScale' = '0.3' }; group = 'render' },
    @{ name = 'grass-off';     cvars = @{ 'grass.DensityScale' = '0'; 'grass.DisableDynamicShadows' = '1' }; group = 'render' },
    @{ name = 'foliage-low';   cvars = @{ 'foliage.DensityScale' = '0.1'; 'foliage.LODDistanceScale' = '0.5' }; group = 'render' },
    @{ name = 'detail-0';      cvars = @{ 'r.DetailMode' = '0' }; group = 'render' },
    @{ name = 'view-0.5';      cvars = @{ 'r.ViewDistanceScale' = '0.5' }; group = 'render' },
    @{ name = 'physics-light'; cvars = @{ 'p.Chaos.Solver.Iterations.Position' = '2'; 'p.Chaos.Solver.Iterations.Velocity' = '1'; 'p.Chaos.Solver.Collision.PositionFrictionIterations' = '0'; 'p.Chaos.Solver.Collision.VelocityFrictionIterations' = '0'; 'p.MaxPhysicsDeltaTime' = '0.05' }; group = 'physics' },
    @{ name = 'pcg-fast';      cvars = @{ 'pcg.GraphMultithreading' = '1'; 'pcg.MaxConcurrentTasks' = '8'; 'pcg.AsyncOverrideChunkSize' = '8192' }; group = 'pcg' }
)

if ($Group -ne 'all') { $TestCases = @($TestCases | Where-Object { $_.group -eq $Group }) }

$proc = Get-GameProcess
if (-not $proc) { throw 'Drive Beyond Horizons is not running.' }

$stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$reportPath = Join-Path $logsDir ("ab_{0}.txt" -f $stamp)
$lines = New-Object System.Collections.Generic.List[string]

function Add-Line([string]$s) { $lines.Add($s); Write-Host $s }

Add-Line "== DBH A/B test $stamp (sample ${Seconds}s each, baseline interleaved B1/T/B2) =="

# --- interleaved baseline ----------------------------------------------------
# The host drifts a lot over time (world streaming / player activity), so a single baseline
# at the start produced false results in the first run. Now every test is bracketed by a
# baseline sample:   delta = test - (B1 + B2) / 2   and B2 is reused as the next B1.
$b1 = Invoke-Perf -Label 'ab-base0'
Add-Line ("base0     : fps={0:N1} avg={1:N2}ms p99={2:N1} hitch>50={3}" -f $b1.fps, $b1.avgMs, $b1.p99, $b1.hitch50)
Add-Line ""

$results = @()
$baselineStart = $b1

foreach ($tc in $TestCases) {
    $old = @{}
    foreach ($k in $tc.cvars.Keys) {
        $old[$k] = Get-Cvar -Name $k
    }

    $applied = @()
    foreach ($k in $tc.cvars.Keys) {
        Send-Bridge -Cmd ("dbh.cmd {0} {1}" -f $k, $tc.cvars[$k]) -WaitMs 300 -TimeoutSec 12 | Out-Null
        $applied += $k
    }
    Start-Sleep -Milliseconds 700

    $r = Invoke-Perf -Label ("ab-" + $tc.name)

    # restore original values
    foreach ($k in $tc.cvars.Keys) {
        $oldVal = $old[$k]
        if (-not [string]::IsNullOrWhiteSpace($oldVal)) {
            Send-Bridge -Cmd ("dbh.cmd {0} {1}" -f $k, $oldVal) -WaitMs 250 -TimeoutSec 12 | Out-Null
        }
    }
    Start-Sleep -Milliseconds 400

    $b2 = Invoke-Perf -Label ("ab-base-" + $tc.name)
    $baseAvgMs = ($b1.avgMs + $b2.avgMs) / 2.0
    $baseFps = ($b1.fps + $b2.fps) / 2.0

    $deltaMs = $r.avgMs - $baseAvgMs
    $deltaFps = $r.fps - $baseFps
    $results += [pscustomobject]@{
        name = $tc.name; fps = $r.fps; avgMs = $r.avgMs; p99 = $r.p99; hitch50 = $r.hitch50
        deltaMs = [math]::Round($deltaMs, 2); deltaFps = [math]::Round($deltaFps, 1)
        baseFps = [math]::Round($baseFps, 1)
        old = ($old.Keys | ForEach-Object { "$_=$($old[$_])" }) -join ' '
    }
    Add-Line ("{0,-14} fps={1,5:N1} (base {2,5:N1}) avg={3,5:N2}ms p99={4,4:N1} d={5,6:N2}ms dFps={6,5:N1}  [{7}]" -f `
        $tc.name, $r.fps, $baseFps, $r.avgMs, $r.p99, $deltaMs, $deltaFps, (($old.Keys | ForEach-Object { "$_=$($old[$_])" }) -join ' '))

    $b1 = $b2
}

Add-Line ""
Add-Line "--- sorted by ms saved (biggest first) ---"
$results | Sort-Object -Property deltaMs | ForEach-Object {
    Add-Line ("{0,-14} {1,6:N2} ms saved  ({2,5:N1} fps vs base {3,5:N1})" -f $_.name, (-$_.deltaMs), $_.fps, $_.baseFps)
}

# restore baseline presets unless asked not to
if (-not $KeepBaseline) {
    Send-Bridge -Cmd 'dbh.apply' -WaitMs 300 -TimeoutSec 12 | Out-Null
}

[System.IO.File]::WriteAllText($reportPath, ($lines -join "`r`n") + "`r`n", $utf8)
Write-Host ""
Write-Host "Report: $reportPath"
