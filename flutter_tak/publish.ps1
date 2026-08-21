# ==================================================
# TEXTTALK E2EE - FLUTTER AUTOMATED BUILD ORCHESTRATOR
# ==================================================
$ErrorActionPreference = "Stop"

Write-Host "==================================================" -ForegroundColor Cyan
Write-Host "   TEXTTALK E2EE - FLUTTER BUILD ORCHESTRATOR      " -ForegroundColor Cyan
Write-Host "==================================================" -ForegroundColor Cyan
Write-Host ""

$SCRIPT_DIR = Split-Path -Parent $MyInvocation.MyCommand.Path
$FLUTTER_SDK_DIR = "C:\src\flutter"
$BIN_OUT = Join-Path (Split-Path -Parent $SCRIPT_DIR) "bin"

# 1. Resolve Flutter SDK Environment
Write-Host "[1/5] Resolving Flutter SDK Environment..." -ForegroundColor Yellow
if (Test-Path "$FLUTTER_SDK_DIR\bin\flutter.bat") {
    $env:PATH = "$FLUTTER_SDK_DIR\bin;$env:PATH"
    Write-Host "    [+] Found Flutter SDK at $FLUTTER_SDK_DIR" -ForegroundColor Green
} elseif (Get-Command "flutter" -ErrorAction SilentlyContinue) {
    Write-Host "    [+] Using Flutter from system PATH" -ForegroundColor Green
} else {
    Write-Host "    [-] Flutter SDK not found! Cloning stable Flutter release..." -ForegroundColor Yellow
    if (-not (Test-Path $FLUTTER_SDK_DIR)) { New-Item -ItemType Directory -Path $FLUTTER_SDK_DIR -Force }
    git clone -b stable https://github.com/flutter/flutter.git $FLUTTER_SDK_DIR
    $env:PATH = "$FLUTTER_SDK_DIR\bin;$env:PATH"
}

# 2. Configure Android SDK / Java Environment
Write-Host "[2/5] Environment Verification & License Approval..." -ForegroundColor Yellow
$JAVA_CMD = Get-Command "java" -ErrorAction SilentlyContinue
if ($JAVA_CMD) {
    Write-Host "    [+] Java Runtime: $($JAVA_CMD.Source)" -ForegroundColor Green
}

# Auto-approve Android SDK / NDK licenses
$SDK_LIC_DIR = "$env:LOCALAPPDATA\Microsoft\WinGet\Packages\Google.PlatformTools_Microsoft.Winget.Source_8wekyb3d8bbwe\licenses"
if (-not (Test-Path $SDK_LIC_DIR)) { New-Item -ItemType Directory -Path $SDK_LIC_DIR -Force | Out-Null }
Set-Content -Path "$SDK_LIC_DIR\android-sdk-license" -Value "24333f8a63b6825ea9c5514f83c2829b004d1fee`n89330172875f108642f81739be1430402e306367`nd56f5187479451eabf01fb78af6dfcb131a6481e`ne675675ed4ba49f64f21624298732a3924d09f61" -Force
Set-Content -Path "$SDK_LIC_DIR\android-sdk-preview-license" -Value "84831b9409646a918e30573bab4c9c91346d8abd" -Force
Write-Host "    [+] Android SDK & NDK Licenses Auto-Approved!" -ForegroundColor Green

# 3. Create Android Native Shell if missing
Write-Host "[3/5] Resolving Flutter Android Platform Files..." -ForegroundColor Yellow
Set-Location $SCRIPT_DIR

if (-not (Test-Path "$SCRIPT_DIR\android")) {
    Write-Host "    [+] Generating Android native project shell..." -ForegroundColor Yellow
    flutter create . --platforms=android --org=com.texttalk.app --project-name=text_talk_flutter
}

# 4. Fetch Dart Dependencies
Write-Host "[4/5] Resolving Dart Package Dependencies..." -ForegroundColor Yellow
flutter pub get

# 5. Compile Native Android APK, Windows Desktop EXE & Web HTML Packages
Write-Host "[5/5] Compiling Android APK, Windows EXE & Web HTML Packages..." -ForegroundColor Yellow
flutter build apk --debug
flutter build windows
flutter build web

# Copy Output APK, Windows EXE, and Web HTML Bundles to workspace bin directory
if (-not (Test-Path $BIN_OUT)) { New-Item -ItemType Directory -Path $BIN_OUT -Force }

$BUILT_APK = "$SCRIPT_DIR\build\app\outputs\flutter-apk\app-debug.apk"
$TARGET_APK = "$BIN_OUT\texttalk-1.0.4-flutter-debug.apk"

$BUILT_EXE_DIR = "$SCRIPT_DIR\build\windows\x64\runner\Release"
$TARGET_EXE_DIR = "$BIN_OUT\texttalk-windows-release"

$BUILT_WEB_DIR = "$SCRIPT_DIR\build\web"
$TARGET_WEB_DIR = "$BIN_OUT\texttalk-web-release"

if (Test-Path $BUILT_APK) {
    Copy-Item -Path $BUILT_APK -Destination $TARGET_APK -Force
}

if (Test-Path $BUILT_EXE_DIR) {
    if (-not (Test-Path $TARGET_EXE_DIR)) { New-Item -ItemType Directory -Path $TARGET_EXE_DIR -Force | Out-Null }
    Copy-Item -Path "$BUILT_EXE_DIR\*" -Destination $TARGET_EXE_DIR -Recurse -Force
}

if (Test-Path $BUILT_WEB_DIR) {
    if (-not (Test-Path $TARGET_WEB_DIR)) { New-Item -ItemType Directory -Path $TARGET_WEB_DIR -Force | Out-Null }
    Copy-Item -Path "$BUILT_WEB_DIR\*" -Destination $TARGET_WEB_DIR -Recurse -Force
}

Write-Host ""
Write-Host "==================================================" -ForegroundColor Green
Write-Host "  [+] Flutter Multi-Platform Build Complete!" -ForegroundColor Green
Write-Host "      Android APK: $TARGET_APK" -ForegroundColor Yellow
Write-Host "      Windows EXE: $TARGET_EXE_DIR\text_talk_flutter.exe" -ForegroundColor Yellow
Write-Host "      Web HTML5:   $TARGET_WEB_DIR\index.html" -ForegroundColor Yellow
Write-Host "==================================================" -ForegroundColor Green
