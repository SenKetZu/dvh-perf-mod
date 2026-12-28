# Downloads and extracts RE-UE4SS (pinned version) into vendor\ue4ss.
param([switch]$Force)
. "$PSScriptRoot\common.ps1"

New-Item -ItemType Directory -Force -Path $script:VendorDir | Out-Null

$downloads = @(
    @{ Url = ('https://github.com/UE4SS-RE/RE-UE4SS/releases/download/v{0}/UE4SS_v{0}.zip' -f $script:Ue4ssVersion); Path = $script:Ue4ssZip },
    @{ Url = ('https://github.com/UE4SS-RE/RE-UE4SS/releases/download/v{0}/zCustomGameConfigs.zip' -f $script:Ue4ssVersion); Path = $script:ConfigsZip }
)

foreach ($d in $downloads) {
    if ($Force -or -not (Test-Path $d.Path)) {
        Write-Host "Downloading $($d.Url)"
        Invoke-WebRequest -Uri $d.Url -OutFile $d.Path -UseBasicParsing
    } else {
        Write-Host "Cached: $($d.Path)"
    }
}

if ($Force -or -not (Test-Path (Join-Path $script:Ue4ssExtracted 'dwmapi.dll'))) {
    if (Test-Path $script:Ue4ssExtracted) { Remove-Item $script:Ue4ssExtracted -Recurse -Force }
    Expand-Archive -Path $script:Ue4ssZip -DestinationPath $script:Ue4ssExtracted -Force
    Write-Host "Extracted UE4SS to $script:Ue4ssExtracted"
} else {
    Write-Host "Already extracted: $script:Ue4ssExtracted"
}
