# Builds native\DBHNative\build\DBHNative.dll (a UE4SS C++ mod DLL).
# Usage: powershell -NoProfile -ExecutionPolicy Bypass -File native\DBHNative\build.ps1 [-Clean]
# After building, run scripts\deploy-mod.ps1 to copy it into ue4ss\Mods\DBHNative\dlls\main.dll.
param([switch]$Clean)

$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$root = Split-Path -Parent (Split-Path -Parent $here)
$buildDir = Join-Path $here 'build'
$objDir = Join-Path $buildDir 'obj'
$dll = Join-Path $buildDir 'DBHNative.dll'

if ($Clean -and (Test-Path $buildDir)) { Remove-Item $buildDir -Recurse -Force }
New-Item -ItemType Directory -Force -Path $objDir | Out-Null

# locate vcvars64.bat (MSVC build environment)
$vcvars = $env:DBHNATIVE_VCVARS
if (-not $vcvars -or -not (Test-Path $vcvars)) {
    $candidates = @(
        'C:\Program Files\Microsoft Visual Studio\18\Community\VC\Auxiliary\Build\vcvars64.bat',
        'C:\Program Files\Microsoft Visual Studio\2022\Community\VC\Auxiliary\Build\vcvars64.bat',
        'C:\Program Files\Microsoft Visual Studio\2022\Professional\VC\Auxiliary\Build\vcvars64.bat'
    )
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (Test-Path $vswhere) {
        $vsPath = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
        if ($vsPath) { $candidates = @((Join-Path $vsPath 'VC\Auxiliary\Build\vcvars64.bat')) + $candidates }
    }
    $vcvars = $candidates | Where-Object { Test-Path $_ } | Select-Object -First 1
}
if (-not $vcvars) { throw 'vcvars64.bat not found. Set DBHNATIVE_VCVARS to the full path.' }

$cppSources = @('main.cpp', 'config.cpp', 'logging.cpp', 'hooks.cpp') | ForEach-Object { Join-Path $here "src\$_" }
$cSources = @(
    'third_party\minhook\src\buffer.c',
    'third_party\minhook\src\hook.c',
    'third_party\minhook\src\trampoline.c',
    'third_party\minhook\src\hde\hde32.c',
    'third_party\minhook\src\hde\hde64.c'
) | ForEach-Object { Join-Path $here $_ }

$cppObjDir = Join-Path $objDir 'cpp'
$cObjDir = Join-Path $objDir 'c'
New-Item -ItemType Directory -Force -Path $cppObjDir, $cObjDir | Out-Null

$q = $cppSources | ForEach-Object { '"' + $_ + '"' }
# note the doubled trailing backslash: cl parses /Fo"dir\" as an escaped quote
$qObj = $cppObjDir + '\\'
$cQ = $cSources | ForEach-Object { '"' + $_ + '"' }
$cQObj = $cObjDir + '\\'

$bat = @"
@echo off
call "$vcvars" >nul
if errorlevel 1 exit /b 1
cl /nologo /O2 /MD /std:c++17 /utf-8 /EHsc /DNDEBUG /D_CRT_SECURE_NO_WARNINGS /D_WINDOWS /DWIN32 /D_USRDLL /I"$here\src" /I"$here\third_party\minhook\include" /c /Fo"$qObj" $($q -join ' ')
if errorlevel 1 exit /b 1
cl /nologo /O2 /MD /DNDEBUG /D_CRT_SECURE_NO_WARNINGS /D_WINDOWS /DWIN32 /D_USRDLL /I"$here\third_party\minhook\include" /c /Fo"$cQObj" $($cQ -join ' ')
if errorlevel 1 exit /b 1
link /nologo /DLL /OUT:"$dll" /IMPLIB:"$buildDir\DBHNative.lib" "$qObj"*.obj "$cQObj"*.obj kernel32.lib user32.lib
if errorlevel 1 exit /b 1
echo BUILD_OK
"@

$batPath = Join-Path $buildDir 'build.bat'
Set-Content -Path $batPath -Value $bat -Encoding ASCII

$out = & cmd.exe /c "`"$batPath`"" 2>&1
if ($LASTEXITCODE -ne 0 -or -not (Test-Path $dll)) {
    $out | ForEach-Object { Write-Host $_ }
    throw "build failed (exit $LASTEXITCODE)"
}

$dllInfo = Get-Item $dll
Write-Host ("Built {0} ({1:N0} bytes)" -f $dllInfo.FullName, $dllInfo.Length)
# show warnings if any
$warnings = $out | Where-Object { $_ -match 'warning' }
if ($warnings) { $warnings | ForEach-Object { Write-Host $_ } }
