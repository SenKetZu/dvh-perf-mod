# Resolves RVA for DBH hook target symbols from the game's PDB using llvm-pdbutil.
# Usage: powershell -File scripts\resolve-rvas.ps1 [-OutFile logs\target_rvas.json] [-RebuildDump]
# The publics dump is big (~158 MB) and cached at $env:TEMP\dbh_publics.txt unless -PdbPublicsDump is given.
param(
    [string]$OutFile = '',
    [string]$PdbPublicsDump = '',
    [string]$Pdb = 'C:\Program Files (x86)\Steam\steamapps\common\Drive Beyond Horizons\DriveBeyondHorizons\Binaries\Win64\DriveBeyondHorizons-Win64-Shipping.pdb',
    [string]$PdbUtil = 'C:\blood-ci-tools\llvm-21.1.8\bin\llvm-pdbutil.exe',
    [switch]$RebuildDump
)
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
if (-not $OutFile) { $OutFile = Join-Path $repoRoot 'logs\target_rvas.json' }
if (-not $PdbPublicsDump) { $PdbPublicsDump = Join-Path $env:TEMP 'dbh_publics.txt' }

if ($RebuildDump -or -not (Test-Path $PdbPublicsDump)) {
    Write-Host "Dumping PDB publics (may take ~1 min) -> $PdbPublicsDump"
    & $PdbUtil dump -publics $Pdb | Out-File -Encoding ascii $PdbPublicsDump
}

# ---- section table: map section number -> RVA ----
$hdr = & $PdbUtil dump -section-headers $Pdb 2>&1
$secVa = @{}
$idx = 0
foreach ($line in $hdr) {
    if ($line -match 'SECTION HEADER #(\d+)') { $idx = [int]$Matches[1]; continue }
    if ($idx -gt 0 -and $line -match '^\s*([0-9A-Fa-f]+)\s+virtual address') {
        $secVa[$idx] = [Convert]::ToInt64($Matches[1], 16)
    }
}
Write-Host "Sections: $($secVa.Keys -join ',')"

# ---- symbols we care about ----
# name -> regex matched against the public symbol name
$targets = [ordered]@{
    'FindFunctionByName@UClass'                 = '\?FindFunctionByName@UClass@@QEBAPEAVUFunction@@VFName@@W4Type@EIncludeSuperFlag@@@Z'
    'ImplementsInterface@UClass'                = '\?ImplementsInterface@UClass@@QEBA_NPEBV1@@Z'
    'GetComponentsByInterface@AActor'           = '\?GetComponentsByInterface@AActor@@QEBA\?AV\?'
    'ForEachAttachedActors@AActor'              = '\?ForEachAttachedActors@AActor@@QEBAXV\?'
    'FindComponentByClass@AActor'               = '\?FindComponentByClass@AActor@@UEBAPEAVUActorComponent@@V\?'
    'GetQuadTreeAtLocation@USLLandscapeComponent' = '\?GetQuadTreeAtLocation@USLLandscapeComponent@@'
    'TickComponent@USLLandscapeComponent'       = '\?TickComponent@USLLandscapeComponent@@UEAAXMW4ELevelTick@@'
    'ForEachComponent_Internal<UVehicleWheelBase>' = '\?\?\$ForEachComponent_Internal@VUVehicleWheelBase@'
    'ForEachComponent_Internal<USplineComponent>'  = '\?\?\$ForEachComponent_Internal@VUSplineComponent@'
    'ForEachComponent_Internal<UStaticMeshComponent>' = '\?\?\$ForEachComponent_Internal@VUStaticMeshComponent@'
    'FindFunctionByName@UStruct'                = '\?FindFunctionByName@UStruct@@'
    'StaticFindObjectFastInternalThreadSafe'    = 'StaticFindObjectFastInternal'
}

$found = @{}
foreach ($k in $targets.Keys) { $found[$k] = New-Object System.Collections.Generic.List[object] }
$rxs = @{}
foreach ($k in $targets.Keys) { $rxs[$k] = [regex]::new($targets[$k]) }

$curName = $null
foreach ($l in (Get-Content $PdbPublicsDump)) {
    if ($l -match 'S_PUB32') {
        if ($l -match '`(.+)`\s*$') { $curName = $Matches[1] } else { $curName = $null }
    }
    elseif ($curName -and $l -match 'addr = (\d+):(\d+)') {
        $sec = [int]$Matches[1]; $off = [long]$Matches[2]
        foreach ($k in $targets.Keys) {
            if ($rxs[$k].IsMatch($curName)) {
                $rva = 0L
                if ($secVa.ContainsKey($sec)) { $rva = $secVa[$sec] + $off }
                $found[$k].Add([pscustomobject]@{ name=$curName; section=$sec; offset=$off; rva=$rva }) | Out-Null
            }
        }
        $curName = $null
    }
}

$out = [ordered]@{}
foreach ($k in $targets.Keys) {
    $list = $found[$k]
    $out[$k] = @($list | Sort-Object rva | ForEach-Object { [ordered]@{ symbol=$_.name; rva=('0x{0:X8}' -f $_.rva); section=$_.section; offset=$_.offset } })
}

$out | ConvertTo-Json -Depth 5 | Set-Content -Encoding UTF8 $OutFile
Write-Host "Wrote $OutFile"
foreach ($k in $out.Keys) {
    $n = $out[$k].Count
    Write-Host ("{0,-45} {1} hit(s)" -f $k, $n)
    if ($n -gt 0) { Write-Host ("    " + $out[$k][0].rva + "  " + $out[$k][0].symbol) }
}
