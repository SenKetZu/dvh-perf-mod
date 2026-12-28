# Captures a screen region to a PNG (no downscale).
# Usage: powershell -File scripts\capture-region.ps1 -X -1080 -Y 1170 -W 1080 -H 800 -Out captures\ue4ss.png
param(
    [int]$X, [int]$Y, [int]$W, [int]$H,
    [Parameter(Mandatory = $true)][string]$Out
)
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$vs = [System.Windows.Forms.SystemInformation]::VirtualScreen
# clip to virtual screen
$x0 = [Math]::Max($X, $vs.Left)
$y0 = [Math]::Max($Y, $vs.Top)
$x1 = [Math]::Min($X + $W, $vs.Right)
$y1 = [Math]::Min($Y + $H, $vs.Bottom)
$cw = $x1 - $x0
$ch = $y1 - $y0
if ($cw -le 0 -or $ch -le 0) { throw "region outside virtual screen" }

$bmp = New-Object System.Drawing.Bitmap $cw, $ch
$g = [System.Drawing.Graphics]::FromImage($bmp)
$g.CopyFromScreen($x0, $y0, 0, 0, (New-Object System.Drawing.Size($cw, $ch)), [System.Drawing.CopyPixelOperation]::SourceCopy)
$g.Dispose()
$dir = Split-Path -Parent $Out
if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
$bmp.Save($Out, [System.Drawing.Imaging.ImageFormat]::Png)
$bmp.Dispose()
"captured region ($x0,$y0) ${cw}x${ch} -> $Out"
