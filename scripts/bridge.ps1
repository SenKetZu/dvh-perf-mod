# Sends one command through the DBHOptimizer file bridge (logs\console_cmd.txt) and prints the result.
# Usage:  powershell -File scripts\bridge.ps1 -Cmd "dbh.status"
param(
    [Parameter(Mandatory = $true)][string]$Cmd,
    [int]$TimeoutSec = 10
)
. "$PSScriptRoot\common.ps1"

$cmdPath    = Join-Path $script:LogsDir 'console_cmd.txt'
$resultPath = Join-Path $script:LogsDir 'console_result.txt'
$utf8NoBom  = New-Object System.Text.UTF8Encoding($false)

$before = 0
if (Test-Path $resultPath) { $before = (Get-Item $resultPath).Length }

[System.IO.File]::WriteAllText($cmdPath, ($Cmd + "`n"), $utf8NoBom)

$deadline = (Get-Date).AddSeconds($TimeoutSec)
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 150
    if ((Test-Path $resultPath) -and ((Get-Item $resultPath).Length -gt $before)) {
        Start-Sleep -Milliseconds 200
        $bytes = [System.IO.File]::ReadAllBytes($resultPath)
        $text  = [System.Text.Encoding]::UTF8.GetString($bytes, $before, $bytes.Length - $before)
        Write-Output $text.TrimEnd()
        exit 0
    }
}
Write-Error "No bridge result within $TimeoutSec s for: $Cmd"
exit 1
