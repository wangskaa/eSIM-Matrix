# Builds the signed multi-flavor Android APK on this machine, without CI.
#
# One-time setup this expects:
#   - Flutter SDK            $env:FLUTTER_ROOT / E:\dev\flutter / C:\dev\flutter
#   - JDK 17                 $env:JAVA_HOME / E:\dev\jdk17 / C:\Program Files\Eclipse Adoptium\jdk-17*
#   - Rust + android target  $env:CARGO_HOME (rustup target add aarch64-linux-android)
#                            Supports both *-windows-gnu (bundled rust-mingw, no VS Build Tools)
#                            and *-windows-msvc (auto-loads vcvars64.bat)
#   - Android SDK + NDK      $env:ANDROID_HOME / E:\dev\android-sdk / %LOCALAPPDATA%\Android\Sdk
#
# Usage:
#   powershell -ExecutionPolicy Bypass -File scripts\build_local_apk.ps1
#   powershell -ExecutionPolicy Bypass -File scripts\build_local_apk.ps1 -SkipSign
#   powershell -ExecutionPolicy Bypass -File scripts\build_local_apk.ps1 -Install
#
# The signed APK lands in dist\eSIM-Matrix-v<version>.apk.

param(
    [switch]$SkipSign,
    [switch]$Install,
    [switch]$RunPubGet,
    [string]$FlutterRoot = '',
    [string]$JdkRoot = '',
    [string]$AndroidSdk = '',
    # android-arm64 ships to phones; android-x64 is what the x86_64 redroid
    # sandbox can actually run (its native bridge refuses libflutter.so).
    [ValidateSet('android-arm64', 'android-x64')]
    [string]$TargetPlatform = 'android-arm64'
)

$abiDir = if ($TargetPlatform -eq 'android-x64') { 'x86_64' } else { 'arm64-v8a' }
$abiSuffix = if ($TargetPlatform -eq 'android-x64') { '-x64' } else { '' }

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
Set-Location $repo

function Resolve-ToolDir([string]$Explicit, [string[]]$Candidates, [string]$CheckRelative) {
    if ($Explicit) { return $Explicit }
    foreach ($c in $Candidates) {
        if (-not $c) { continue }
        $target = if ($CheckRelative) { Join-Path $c $CheckRelative } else { $c }
        if (Test-Path $target) { return $c }
    }
    return ''
}

$flutterCmd = Get-Command flutter -ErrorAction SilentlyContinue
$flutterFromPath = if ($flutterCmd) { Split-Path -Parent (Split-Path -Parent $flutterCmd.Source) } else { '' }
$FlutterRoot = Resolve-ToolDir $FlutterRoot @(
    $env:FLUTTER_ROOT,
    $flutterFromPath,
    'E:\dev\flutter',
    'C:\dev\flutter'
) 'bin\flutter.bat'
if (-not $FlutterRoot) { throw 'Flutter SDK not found. Pass -FlutterRoot or add flutter\bin to PATH.' }

$adoptiumJdk = Get-ChildItem 'C:\Program Files\Eclipse Adoptium\jdk-17*' -Directory -ErrorAction SilentlyContinue |
    Sort-Object Name -Descending | Select-Object -First 1 -ExpandProperty FullName
$JdkRoot = Resolve-ToolDir $JdkRoot @(
    $env:JAVA_HOME,
    'E:\dev\jdk17',
    $adoptiumJdk
) 'bin\java.exe'
if (-not $JdkRoot) { throw 'JDK 17 not found. Pass -JdkRoot or set JAVA_HOME.' }

$AndroidSdk = Resolve-ToolDir $AndroidSdk @(
    $env:ANDROID_HOME,
    $env:ANDROID_SDK_ROOT,
    'E:\dev\android-sdk',
    "$env:LOCALAPPDATA\Android\Sdk"
) 'platform-tools'
if (-not $AndroidSdk) { throw 'Android SDK not found. Pass -AndroidSdk or set ANDROID_HOME.' }

$CargoHome = Resolve-ToolDir $env:CARGO_HOME @('E:\dev\rust\cargo', "$env:USERPROFILE\.cargo") 'bin\cargo.exe'
if (-not $CargoHome) { throw 'Cargo not found. Set CARGO_HOME or install Rust.' }
$RustupHome = Resolve-ToolDir $env:RUSTUP_HOME @('E:\dev\rust\rustup', "$env:USERPROFILE\.rustup") ''

$env:JAVA_HOME = $JdkRoot
$env:ANDROID_HOME = $AndroidSdk
$env:ANDROID_SDK_ROOT = $AndroidSdk
$env:CARGO_HOME = $CargoHome
if ($RustupHome) { $env:RUSTUP_HOME = $RustupHome }
if (-not $env:GRADLE_USER_HOME -and (Test-Path 'E:\dev\cache\gradle')) { $env:GRADLE_USER_HOME = 'E:\dev\cache\gradle' }
if (-not $env:PUB_CACHE -and (Test-Path 'E:\dev\cache\pub')) { $env:PUB_CACHE = 'E:\dev\cache\pub' }
$ndkDir = Get-ChildItem "$AndroidSdk\ndk" -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1
if (-not $ndkDir) { throw "No NDK installed under $AndroidSdk\ndk" }
$env:ANDROID_NDK_HOME = $ndkDir.FullName
$env:PATH = "$FlutterRoot\bin;$JdkRoot\bin;$CargoHome\bin;$AndroidSdk\platform-tools;$env:PATH"

# Check active Rust host toolchain:
# - *-windows-gnu bundles rust-mingw and does not need Visual Studio Build Tools.
# - *-windows-msvc compiles host build scripts / proc-macros with MSVC link.exe,
#   so we invoke vcvars64.bat before starting flutter -> gradle -> cargokit -> cargo.
$activeToolchain = (& "$CargoHome\bin\rustup.exe" show active-toolchain 2>$null | Select-Object -First 1)
$vcvarsCall = ''
if ($activeToolchain -and $activeToolchain -match 'windows-gnu') {
    Write-Host "==> Using Rust GNU toolchain ($activeToolchain)" -ForegroundColor DarkCyan
} else {
    $vcvars = Get-ChildItem 'C:\Program Files (x86)\Microsoft Visual Studio\*\*\VC\Auxiliary\Build\vcvars64.bat',
                            'C:\Program Files\Microsoft Visual Studio\*\*\VC\Auxiliary\Build\vcvars64.bat' -ErrorAction SilentlyContinue |
        Sort-Object FullName -Descending | Select-Object -First 1
    if (-not $vcvars) { throw 'vcvars64.bat not found: install VS C++ Build Tools or switch Rust to stable-x86_64-pc-windows-gnu' }
    $vcvarsCall = "call `"$($vcvars.FullName)`" >nul 2>&1"
}

# Version comes from pubspec so the APK name cannot drift from the build.
$versionLine = Select-String -Path 'pubspec.yaml' -Pattern '^version:\s*(\S+)' | Select-Object -First 1
if (-not $versionLine) { throw 'pubspec.yaml has no version line' }
$versionParts = $versionLine.Matches[0].Groups[1].Value.Split('+')
$version = $versionParts[0]
$buildNumber = if ($versionParts.Count -gt 1 -and $versionParts[1]) { $versionParts[1] } else { '1' }

$needPubGet = $RunPubGet -or (-not (Test-Path '.dart_tool\package_config.json'))
$pubArg = if ($needPubGet) { '' } else { '--no-pub' }

# Restore pre-cached sqlite3 native asset (avoids GitHub release download failures in CN)
$sqliteCache = 'E:\dev\cache\sqlite3'
if (Test-Path $sqliteCache) {
    $sqliteDest = '.dart_tool\hooks_runner\shared\sqlite3\build'
    New-Item -ItemType Directory -Force -Path $sqliteDest | Out-Null
    Copy-Item -Path "$sqliteCache\*" -Destination $sqliteDest -Recurse -Force
}

$wrapper = Join-Path $env:TEMP ("esim_matrix_local_build_" + [guid]::NewGuid().ToString('N') + ".cmd")
@"
@echo off
$vcvarsCall
set "JAVA_HOME=$JdkRoot"
set "ANDROID_HOME=$AndroidSdk"
set "ANDROID_SDK_ROOT=$AndroidSdk"
set "ANDROID_NDK_HOME=$($env:ANDROID_NDK_HOME)"
set "CARGO_HOME=$CargoHome"
$(if ($RustupHome) { "set `"RUSTUP_HOME=$RustupHome`"" })
$(if ($env:GRADLE_USER_HOME) { "set `"GRADLE_USER_HOME=$($env:GRADLE_USER_HOME)`"" })
$(if ($env:PUB_CACHE) { "set `"PUB_CACHE=$($env:PUB_CACHE)`"" })
set "PATH=$FlutterRoot\bin;%JAVA_HOME%\bin;$CargoHome\bin;$AndroidSdk\platform-tools;%PATH%"
cd /d "$repo"
call "$FlutterRoot\bin\flutter.bat" build apk --release --flavor m --target-platform $TargetPlatform $pubArg --build-name=$version --build-number=$buildNumber --dart-define=APP_VARIANT=multi --dart-define=APP_DISPLAY_NAME=eSIM-Matrix --dart-define=GM_PSK_URL=https://key.9esim.com/psk --dart-define=APP_UPDATE_FEED_URL=https://esim-cdn.758777.xyz/update_feed.json
exit /b %ERRORLEVEL%
"@ | Set-Content -Path $wrapper -Encoding ASCII

Write-Host "==> flutter build apk (multi, $TargetPlatform, v$version+$buildNumber)" -ForegroundColor Cyan
# Gradle prints ordinary warnings (a deprecated Gradle version, ICU plural
# warnings from the ARB files) on stderr. With ErrorActionPreference=Stop,
# PowerShell turns the first such line into a terminating NativeCommandError and
# kills the script *after* a successful build, so the exit code is the only
# signal that counts here.
$previousPreference = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
try {
    & cmd /c $wrapper
    $buildExit = $LASTEXITCODE
} finally {
    $ErrorActionPreference = $previousPreference
    Remove-Item -LiteralPath $wrapper -Force -ErrorAction SilentlyContinue
}
if ($buildExit -ne 0) { throw "flutter build failed ($buildExit)" }

$unsigned = 'build\app\outputs\flutter-apk\app-m-release.apk'
if (-not (Test-Path $unsigned)) { throw "missing $unsigned" }

# Cargokit can fail (a host linker missing, say) and Gradle still emits an APK
# without the Rust library; the app then installs and loses QRTR/SE HAL at
# runtime. Refuse to hand out such a build.
$entries = & 'C:\Windows\System32\tar.exe' -tf $unsigned
if ($LASTEXITCODE -ne 0) { throw 'could not list the built APK' }
if (-not ($entries | Select-String -SimpleMatch "lib/$abiDir/librust_lib_nlpa2.so")) {
    throw "the APK has no lib/$abiDir/librust_lib_nlpa2.so: the Rust build failed (see the cargokit output above)"
}

if ($SkipSign) {
    Write-Host "==> unsigned APK: $unsigned" -ForegroundColor Yellow
    exit 0
}

New-Item -ItemType Directory -Force -Path 'dist' | Out-Null
$out = "dist\eSIM-Matrix-v$version$abiSuffix.apk"

# Same three certificates as the published builds, so this installs over them.
$apksigner = Get-ChildItem "$AndroidSdk\build-tools" -Directory |
    Sort-Object Name -Descending |
    ForEach-Object { Join-Path $_.FullName 'apksigner.bat' } |
    Where-Object { Test-Path $_ } |
    Select-Object -First 1
if (-not $apksigner) { throw 'apksigner not found in the Android SDK build-tools' }

Write-Host "==> signing with the three release certificates" -ForegroundColor Cyan
& $apksigner sign `
    --v1-signing-enabled false --v2-signing-enabled true --v3-signing-enabled false `
    --ks android\app\community.jks --ks-pass pass:CommunityKey --ks-key-alias communitykey --key-pass pass:CommunityKey `
    --next-signer `
    --ks android\app\9eSIMCommunityKey.jks --ks-pass pass:147258369 --ks-key-alias key0 --key-pass pass:147258369 `
    --next-signer `
    --ks android\app\sakurasim.jks --ks-pass pass:sakurasim --ks-key-alias sakurasim --key-pass pass:sakurasim `
    --out $out $unsigned
if ($LASTEXITCODE -ne 0) { throw "apksigner failed ($LASTEXITCODE)" }

$verifyOut = & $apksigner verify --print-certs $out
if ($LASTEXITCODE -ne 0) { throw "apksigner verify failed ($LASTEXITCODE)" }
$verifyOut | Select-String 'SHA-1 digest'
$hash = (Get-FileHash $out -Algorithm SHA256).Hash
$size = [math]::Round((Get-Item $out).Length / 1MB, 2)
Write-Host "==> $out  ($size MB)" -ForegroundColor Green
Write-Host "==> SHA-256 $hash" -ForegroundColor Green

if ($Install) {
    $adb = Join-Path $AndroidSdk 'platform-tools\adb.exe'
    if (-not (Test-Path $adb)) { $adb = 'adb' }
    Write-Host "==> installing to connected ADB device..." -ForegroundColor Cyan
    & $adb install -r $out
    if ($LASTEXITCODE -ne 0) { throw "adb install failed ($LASTEXITCODE)" }
    Write-Host "==> installed $out" -ForegroundColor Green
}
