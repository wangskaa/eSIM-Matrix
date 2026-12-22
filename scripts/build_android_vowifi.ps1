param(
    [string]$Targets = "android/arm64,android/arm,android/amd64",
    [int]$AndroidApi = 24
)

$ErrorActionPreference = "Stop"
$ProjectDir = Split-Path -Parent $PSScriptRoot
$MobilecoreDir = Join-Path $ProjectDir "mobilecore"
$BuildDir = Join-Path $MobilecoreDir "build"
$OutDir = Join-Path $ProjectDir "local_packages\proletarius_vowifi\android\libs"
$OutAar = Join-Path $OutDir "mobilecore.aar"

New-Item -ItemType Directory -Force -Path $BuildDir, $OutDir | Out-Null

Push-Location $MobilecoreDir
try {
    & gomobile bind -v "-target=$Targets" "-androidapi=$AndroidApi" "-javapkg=io.github.hg552.esimmatrix.vowifi" -o "build/mobilecore.aar" .
    if ($LASTEXITCODE -ne 0) {
        throw "gomobile bind failed with exit code $LASTEXITCODE"
    }
} finally {
    Pop-Location
}

Copy-Item -Force (Join-Path $BuildDir "mobilecore.aar") $OutAar
Write-Host "Android VoWiFi mobilecore.aar built -> $OutAar"
