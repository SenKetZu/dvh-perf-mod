# Enumerates visible top-level windows (title, pid, rect, foreground flag).
# Usage: powershell -File scripts\list-windows.ps1 [-Match <regex>]
param([string]$Match = '.*')

Add-Type @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class WinEnum {
    public delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr lParam);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowText(IntPtr hWnd, StringBuilder sb, int max);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT r);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
    public struct RECT { public int L, T, R, B; }
}
'@

$fg = [WinEnum]::GetForegroundWindow()
$rows = New-Object System.Collections.ArrayList
$cb = [WinEnum+EnumProc]{
    param($h, $l)
    if ([WinEnum]::IsWindowVisible($h)) {
        $sb = New-Object System.Text.StringBuilder 256
        [void][WinEnum]::GetWindowText($h, $sb, 256)
        $t = $sb.ToString()
        if ($t -match $Match) {
            $r = New-Object WinEnum+RECT
            [void][WinEnum]::GetWindowRect($h, [ref]$r)
            $procId = [uint32]0
            [void][WinEnum]::GetWindowThreadProcessId($h, [ref]$procId)
            $pname = (Get-Process -Id $procId -ErrorAction SilentlyContinue).ProcessName
            [void]$rows.Add([pscustomobject]@{
                Handle = ('0x{0:X}' -f [int64]$h); Title = $t; ProcId = $procId; Proc = $pname
                L = $r.L; T = $r.T; W = ($r.R - $r.L); H = ($r.B - $r.T); FG = ($h -eq $fg)
            })
        }
    }
    return $true
}
[void][WinEnum]::EnumWindows($cb, [IntPtr]::Zero)
$rows | Format-Table -AutoSize | Out-String -Width 300
