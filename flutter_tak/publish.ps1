# ==================================================
# TEXTTALK E2EE - FLUTTER AUTOMATED BUILD ORCHESTRATOR
# ==================================================
param(
    [string]$VersionChoice = "",
    [switch]$SkipTor,
    [switch]$SkipVersionUpdate
)

$ErrorActionPreference = "Stop"

Write-Host "==================================================" -ForegroundColor Cyan
Write-Host "   TEXTTALK E2EE - FLUTTER BUILD ORCHESTRATOR      " -ForegroundColor Cyan
Write-Host "==================================================" -ForegroundColor Cyan
Write-Host ""

$SCRIPT_DIR = Split-Path -Parent $MyInvocation.MyCommand.Path
$FLUTTER_SDK_DIR = "C:\src\flutter"
$BIN_OUT = Join-Path (Split-Path -Parent $SCRIPT_DIR) "bin"
$PUBSPEC_PATH = Join-Path $SCRIPT_DIR "pubspec.yaml"
$LOCAL_PROPS_PATH = Join-Path $SCRIPT_DIR "android\local.properties"

# 0. Interactive Version Update Prompt
$pubspecContent = Get-Content -Path $PUBSPEC_PATH -Raw
if ($pubspecContent -notmatch '(?m)^version:\s*(\d+)\.(\d+)\.(\d+)\+(\d+)\s*$') {
    throw "Could not parse 'version: X.Y.Z+B' in $PUBSPEC_PATH"
}
$verMajor = [int]$Matches[1]
$verMinor = [int]$Matches[2]
$verPatch = [int]$Matches[3]
$verBuild = [int]$Matches[4]
$currentVersionStr = "$verMajor.$verMinor.$verPatch+$verBuild"
$APP_VERSION = "$verMajor.$verMinor.$verPatch"
$APP_BUILD = $verBuild

Write-Host "Would you like to update versions? (Current: $currentVersionStr)" -ForegroundColor Yellow
Write-Host "  [1] Incremental (Patch): $currentVersionStr -> $verMajor.$verMinor.$($verPatch + 1)+$($verBuild + 1)"
Write-Host "  [2] Minor:               $currentVersionStr -> $verMajor.$($verMinor + 1).0+$($verBuild + 1)"
Write-Host "  [3] Major:               $currentVersionStr -> $($verMajor + 1).0.0+$($verBuild + 1)"
Write-Host "  [Enter] No version update (keep $currentVersionStr)"
Write-Host ""

$choice = $VersionChoice.Trim()
if (-not $SkipVersionUpdate -and [string]::IsNullOrEmpty($VersionChoice)) {
    while ($true) {
        $inputVal = Read-Host "Select 1-3 or press Enter to skip"
        $trimmed = if ($null -eq $inputVal) { "" } else { $inputVal.Trim() }
        if ($trimmed -eq "" -or $trimmed -eq "1" -or $trimmed -eq "2" -or $trimmed -eq "3") {
            $choice = $trimmed
            break
        }
        Write-Host "Invalid choice '$trimmed'. Enter 1, 2, 3, or press Enter to keep $currentVersionStr." -ForegroundColor Red
    }
}
if ($SkipVersionUpdate -or $choice -eq "keep" -or $choice -eq "0") {
    $choice = ""
}

if ($choice -eq "1") {
    $verPatch += 1
    $verBuild += 1
} elseif ($choice -eq "2") {
    $verMinor += 1
    $verPatch = 0
    $verBuild += 1
} elseif ($choice -eq "3") {
    $verMajor += 1
    $verMinor = 0
    $verPatch = 0
    $verBuild += 1
}

if ($choice -in @("1", "2", "3")) {
    $APP_VERSION = "$verMajor.$verMinor.$verPatch"
    $APP_BUILD = $verBuild
    $newVersionStr = "$APP_VERSION+$APP_BUILD"
    $updatedPubspec = [regex]::Replace(
        $pubspecContent,
        '(?m)^version:\s*\d+\.\d+\.\d+\+\d+\s*$',
        "version: $newVersionStr"
    )
    Set-Content -Path $PUBSPEC_PATH -Value $updatedPubspec -NoNewline

    if (Test-Path $LOCAL_PROPS_PATH) {
        $localProps = Get-Content -Path $LOCAL_PROPS_PATH -Raw
        $localProps = [regex]::Replace($localProps, '(?m)^flutter\.versionName=.*$', "flutter.versionName=$APP_VERSION")
        $localProps = [regex]::Replace($localProps, '(?m)^flutter\.versionCode=.*$', "flutter.versionCode=$APP_BUILD")
        Set-Content -Path $LOCAL_PROPS_PATH -Value $localProps -NoNewline
    }
    Write-Host "    [+] Updated version to $newVersionStr in pubspec.yaml (and android/local.properties)." -ForegroundColor Green
} else {
    Write-Host "    [-] No version update applied. Keeping $currentVersionStr." -ForegroundColor DarkGray
}
Write-Host ""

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

# 4.5 Build & Stage Tor Daemon Binaries into .tor-cache/staged/ (non-GPL, gitignored)
$FETCH_TOR_PS1 = Join-Path $SCRIPT_DIR "fetch_tor.ps1"
$REPO_ROOT_DIR = Split-Path -Parent $SCRIPT_DIR
$STAGED_TOR_EXE = Join-Path $REPO_ROOT_DIR ".tor-cache\staged\windows\tor.exe"
$STAGED_ANDROID_DIR = Join-Path $REPO_ROOT_DIR ".tor-cache\staged\android"
$ANDROID_JNILIBS_DIR = Join-Path $SCRIPT_DIR "android\app\src\main\jniLibs"

if (-not $SkipTor -and (Test-Path $FETCH_TOR_PS1)) {
    Write-Host "[4.5/5] Staging Tor Daemon Binaries into .tor-cache/staged/..." -ForegroundColor Yellow
    & $FETCH_TOR_PS1 -Target all

    foreach ($abi in @("arm64-v8a", "armeabi-v7a")) {
        $stagedSo = Join-Path $STAGED_ANDROID_DIR "$abi\libTor.so"
        $destDir = Join-Path $ANDROID_JNILIBS_DIR $abi
        if (Test-Path $stagedSo) {
            New-Item -ItemType Directory -Path $destDir -Force | Out-Null
            Copy-Item -Path $stagedSo -Destination (Join-Path $destDir "libTor.so") -Force
            Write-Host "    [+] Staged Android $abi libTor.so into jniLibs" -ForegroundColor Green
        }
    }
} elseif ($SkipTor -and (Test-Path $ANDROID_JNILIBS_DIR)) {
    Get-ChildItem -Path $ANDROID_JNILIBS_DIR -Filter "libTor.so" -Recurse -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
}

# 5. Compile Native Android APK (Release AOT + ABI Splits), Windows EXE & Web HTML Packages
Write-Host "[5/5] Compiling Android Release APKs, Windows EXE & Web HTML Packages..." -ForegroundColor Yellow
if (-not (Test-Path $BIN_OUT)) { New-Item -ItemType Directory -Path $BIN_OUT -Force }

$BUILT_APK = "$SCRIPT_DIR\build\app\outputs\flutter-apk\app-release.apk"
$TARGET_APK = "$BIN_OUT\texttalk-$APP_VERSION-flutter-release.apk"
$BUILT_ARM32_APK = "$SCRIPT_DIR\build\app\outputs\flutter-apk\app-armeabi-v7a-release.apk"
$TARGET_ARM32_APK = "$BIN_OUT\texttalk-$APP_VERSION-arm32-release.apk"
$BUILT_ARM64_APK = "$SCRIPT_DIR\build\app\outputs\flutter-apk\app-arm64-v8a-release.apk"
$TARGET_ARM64_APK = "$BIN_OUT\texttalk-$APP_VERSION-arm64-release.apk"

flutter build apk --release
if (Test-Path $BUILT_APK) {
    Copy-Item -Path $BUILT_APK -Destination $TARGET_APK -Force
}

flutter build apk --release --split-per-abi
if (Test-Path $BUILT_ARM32_APK) {
    Copy-Item -Path $BUILT_ARM32_APK -Destination $TARGET_ARM32_APK -Force
}
if (Test-Path $BUILT_ARM64_APK) {
    Copy-Item -Path $BUILT_ARM64_APK -Destination $TARGET_ARM64_APK -Force
}

$BUILT_EXE_DIR = "$SCRIPT_DIR\build\windows\x64\runner\Release"
$TARGET_EXE_DIR = "$BIN_OUT\texttalk-windows-release"

# Clear cached flutter_assets before building Windows so incremental CMake/flutter_assemble
# never reuses a stale tree-shaken MaterialIcons-Regular.otf from an earlier build.
$WIN_STALE_ASSETS = "$SCRIPT_DIR\build\flutter_assets"
if (Test-Path $WIN_STALE_ASSETS) { Remove-Item -Path $WIN_STALE_ASSETS -Recurse -Force }
if (Test-Path "$BUILT_EXE_DIR\data\flutter_assets") {
    Remove-Item -Path "$BUILT_EXE_DIR\data\flutter_assets" -Recurse -Force
}

flutter build windows --no-tree-shake-icons
flutter build web

$BUILT_WEB_DIR = "$SCRIPT_DIR\build\web"
$TARGET_WEB_DIR = "$BIN_OUT\texttalk-web-release"

if (Test-Path $BUILT_EXE_DIR) {
    # Stop any running text_talk_flutter.exe or bundled tor.exe launched from bin/ so locked binaries can be overwritten.
    $runningFromBin = Get-Process -Name "text_talk_flutter", "tor" -ErrorAction SilentlyContinue | Where-Object {
        $_.Path -and $_.Path.StartsWith($BIN_OUT, [System.StringComparison]::OrdinalIgnoreCase)
    }
    foreach ($proc in $runningFromBin) {
        Write-Host "    [!] Stopping running instance from bin/ (PID $($proc.Id))..." -ForegroundColor Yellow
        Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
        $proc.WaitForExit(3000) | Out-Null
    }
    if ($runningFromBin) {
        Start-Sleep -Milliseconds 300
    }

    if (-not (Test-Path $TARGET_EXE_DIR)) { New-Item -ItemType Directory -Path $TARGET_EXE_DIR -Force | Out-Null }
    if (Test-Path "$TARGET_EXE_DIR\data\flutter_assets") {
        Remove-Item -Path "$TARGET_EXE_DIR\data\flutter_assets" -Recurse -Force
    }
    Copy-Item -Path "$BUILT_EXE_DIR\*" -Destination $TARGET_EXE_DIR -Recurse -Force
    if (-not $SkipTor -and (Test-Path $STAGED_TOR_EXE)) {
        Copy-Item -Path $STAGED_TOR_EXE -Destination (Join-Path $TARGET_EXE_DIR "tor.exe") -Force
        Write-Host "    [+] Bundled Windows tor.exe alongside text_talk_flutter.exe" -ForegroundColor Green
    }
}

if (Test-Path $BUILT_WEB_DIR) {
    if (-not (Test-Path $TARGET_WEB_DIR)) { New-Item -ItemType Directory -Path $TARGET_WEB_DIR -Force | Out-Null }
    Copy-Item -Path "$BUILT_WEB_DIR\*" -Destination $TARGET_WEB_DIR -Recurse -Force

    # Generate interactive Start/Stop Web Server Batch Script inside Web Release folder
    $BAT_SCRIPT = @"
@echo off
title TextTalk Web Server Manager
color 0A

:MENU
cls
echo ==================================================
echo   TEXTTALK E2EE WEB SERVER MANAGER
echo ==================================================
echo.
echo  [1] Start Web Server and Open Browser (Port 8080)
echo  [2] Stop / Kill Web Server (Port 8080)
echo  [3] Exit
echo.
set /p choice="Select an option (1-3): "

if "%choice%"=="1" goto START_SERVER
if "%choice%"=="2" goto STOP_SERVER
if "%choice%"=="3" goto END

goto MENU

:START_SERVER
cls
echo ==================================================
echo   STARTING WEB SERVER...
echo ==================================================
echo.
echo  [+] Launching local HTTP server on http://localhost:8080
start "" "http://localhost:8080"
python -m http.server 8080
if %ERRORLEVEL% NEQ 0 (
    echo.
    echo  [-] Python not found on PATH. Trying PowerShell HTTP Server...
    powershell -Command "Start-Process 'http://localhost:8080'; `$listener = New-Object System.Net.HttpListener; `$listener.Prefixes.Add('http://localhost:8080/'); `$listener.Start(); Write-Host 'Server running at http://localhost:8080...'; while (`$listener.IsListening) { `$context = `$listener.GetContext(); `$reqPath = `$context.Request.Url.AbsolutePath.TrimStart('/'); if (`$reqPath -eq '') { `$reqPath = 'index.html' }; `$file = Join-Path (Get-Location) `$reqPath; if (-not (Test-Path `$file)) { `$file = 'index.html' }; `$bytes = [System.IO.File]::ReadAllBytes(`$file); `$context.Response.ContentLength64 = `$bytes.Length; `$context.Response.OutputStream.Write(`$bytes, 0, `$bytes.Length); `$context.Response.Close() }"
)
pause
goto MENU

:STOP_SERVER
cls
echo ==================================================
echo   STOPPING WEB SERVER...
echo ==================================================
echo.
for /f "tokens=5" %%a in ('netstat -aon ^| findstr ":8080" ^| findstr "LISTENING"') do (
    echo  [+] Killing process PID: %%a listening on port 8080...
    taskkill /F /PID %%a >nul 2>&1
)
echo.
echo  [+] Web Server Stopped successfully!
pause
goto MENU

:END
exit
"@
    Set-Content -Path "$TARGET_WEB_DIR\run_web_server.bat" -Value $BAT_SCRIPT -Force

    # Generate PowerShell web launcher right beside index.html
    $LAUNCH_PS1 = @'
param(
    [int]$Port = 8080,
    [switch]$NoBrowser
)

$ErrorActionPreference = "Stop"
$WebRoot = [System.IO.Path]::GetFullPath($PSScriptRoot)
$Url = "http://localhost:$Port/"

$MimeTypes = @{
    ".html"  = "text/html; charset=utf-8"
    ".js"    = "application/javascript; charset=utf-8"
    ".mjs"   = "application/javascript; charset=utf-8"
    ".css"   = "text/css; charset=utf-8"
    ".json"  = "application/json; charset=utf-8"
    ".wasm"  = "application/wasm"
    ".svg"   = "image/svg+xml"
    ".png"   = "image/png"
    ".jpg"   = "image/jpeg"
    ".jpeg"  = "image/jpeg"
    ".ico"   = "image/x-icon"
    ".otf"   = "font/otf"
    ".ttf"   = "font/ttf"
    ".woff"  = "font/woff"
    ".woff2" = "font/woff2"
    ".bin"   = "application/octet-stream"
    ".dat"   = "application/octet-stream"
}

Write-Host "==================================================" -ForegroundColor Cyan
Write-Host "   TEXTTALK E2EE - LOCAL WEB LAUNCHER" -ForegroundColor Cyan
Write-Host "==================================================" -ForegroundColor Cyan
Write-Host "Serving: $WebRoot" -ForegroundColor DarkGray
Write-Host "URL:     $Url" -ForegroundColor Green
Write-Host "Press Ctrl+C to stop the web server." -ForegroundColor Yellow
Write-Host ""

$pyCmd = Get-Command "python" -ErrorAction SilentlyContinue
if (-not $pyCmd) { $pyCmd = Get-Command "py" -ErrorAction SilentlyContinue }

if (-not $NoBrowser) {
    Start-Job -ScriptBlock {
        param($TargetUrl)
        Start-Sleep -Milliseconds 700
        Start-Process $TargetUrl
    } -ArgumentList $Url | Out-Null
}

if ($pyCmd) {
    Push-Location $WebRoot
    try {
        if ($pyCmd.Name -eq "py") {
            & $pyCmd.Source -3 -m http.server $Port --bind 127.0.0.1
        } else {
            & $pyCmd.Source -m http.server $Port --bind 127.0.0.1
        }
    } finally {
        Pop-Location
    }
    exit 0
}

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add($Url)
try {
    $listener.Start()
} catch {
    Write-Host "Failed to start server on $Url : $_" -ForegroundColor Red
    Write-Host "Try another port: .\launch.ps1 -Port 8081" -ForegroundColor Yellow
    exit 1
}

try {
    while ($listener.IsListening) {
        $context = $listener.GetContext()
        $reqPath = $context.Request.Url.AbsolutePath.TrimStart('/')
        if ([string]::IsNullOrEmpty($reqPath)) { $reqPath = "index.html" }
        $safeRel = $reqPath.Replace('/', [System.IO.Path]::DirectorySeparatorChar)
        $candidate = [System.IO.Path]::GetFullPath((Join-Path $WebRoot $safeRel))

        if (-not $candidate.StartsWith($WebRoot, [System.StringComparison]::OrdinalIgnoreCase) -or -not (Test-Path $candidate -PathType Leaf)) {
            $candidate = Join-Path $WebRoot "index.html"
        }

        $ext = [System.IO.Path]::GetExtension($candidate).ToLowerInvariant()
        $contentType = if ($MimeTypes.ContainsKey($ext)) { $MimeTypes[$ext] } else { "application/octet-stream" }
        $bytes = [System.IO.File]::ReadAllBytes($candidate)

        $context.Response.StatusCode = 200
        $context.Response.ContentType = $contentType
        $context.Response.Headers["Cache-Control"] = "no-store"
        $context.Response.ContentLength64 = $bytes.Length
        $context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
        $context.Response.Close()
    }
} finally {
    $listener.Stop()
    $listener.Close()
}
'@
    Set-Content -Path "$TARGET_WEB_DIR\launch.ps1" -Value $LAUNCH_PS1 -Force
}

Write-Host ""
Write-Host "==================================================" -ForegroundColor Green
Write-Host "  [+] Flutter Multi-Platform Build Complete!" -ForegroundColor Green
Write-Host "      Android APK (Universal): $TARGET_APK" -ForegroundColor Yellow
Write-Host "      Android APK (32-bit):    $TARGET_ARM32_APK" -ForegroundColor Yellow
Write-Host "      Android APK (64-bit):    $TARGET_ARM64_APK" -ForegroundColor Yellow
Write-Host "      Windows EXE: $TARGET_EXE_DIR\text_talk_flutter.exe" -ForegroundColor Yellow
Write-Host "      Web HTML5:   $TARGET_WEB_DIR\index.html" -ForegroundColor Yellow
Write-Host "      Web Launch:  $TARGET_WEB_DIR\launch.ps1" -ForegroundColor Green
Write-Host "      Web Manager: $TARGET_WEB_DIR\run_web_server.bat" -ForegroundColor Green
Write-Host "      Completed:   $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz')" -ForegroundColor Cyan
Write-Host "==================================================" -ForegroundColor Green
