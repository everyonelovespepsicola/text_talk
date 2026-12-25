<#
.SYNOPSIS
    Builds a test-instrumented version of TextTalk (TEXTTALK_TEST_MODE=true)
    with the internal test harness enabled, runs Flutter static analysis and
    widget/unit tests, and executes the compiled app's self-test suite.
#>
param(
    [ValidateSet("windows", "apk", "windows+apk", "web", "all")]
    [string]$Platform = "windows+apk",

    [ValidateSet("Debug", "Release")]
    [string]$BuildMode = "Debug",

    [switch]$SkipAnalyze,
    [switch]$SkipFlutterTest,
    [switch]$SkipSelfTest,
    [switch]$SkipTor,
    [switch]$InstallApk
)

$ErrorActionPreference = "Stop"

$REPO_ROOT = $PSScriptRoot
$FLUTTER_DIR = Join-Path $REPO_ROOT "flutter_tak"
$BIN_OUT = Join-Path $REPO_ROOT "bin"
$FLUTTER_SDK_DIR = "C:\src\flutter"

Write-Host "==================================================" -ForegroundColor Cyan
Write-Host "   TEXTTALK E2EE - TEST-ONLY BUILD & HARNESS      " -ForegroundColor Cyan
Write-Host "==================================================" -ForegroundColor Cyan

# 1. Resolve Flutter SDK
if (Test-Path "$FLUTTER_SDK_DIR\bin\flutter.bat") {
    $env:PATH = "$FLUTTER_SDK_DIR\bin;$env:PATH"
    Write-Host "[+] Using Flutter SDK at $FLUTTER_SDK_DIR" -ForegroundColor Green
} elseif (Get-Command "flutter" -ErrorAction SilentlyContinue) {
    Write-Host "[+] Using Flutter from system PATH" -ForegroundColor Green
} else {
    throw "Flutter SDK not found at $FLUTTER_SDK_DIR or on PATH."
}

Push-Location $FLUTTER_DIR
try {
    Write-Host "`n[1/5] Fetching Dart dependencies..." -ForegroundColor Yellow
    flutter pub get
    if ($LASTEXITCODE -ne 0) { throw "flutter pub get failed." }

    if (-not $SkipAnalyze) {
        Write-Host "`n[2/5] Running Flutter static analyzer..." -ForegroundColor Yellow
        flutter analyze --no-fatal-infos
        if ($LASTEXITCODE -ne 0) { throw "flutter analyze reported warnings or errors." }
    } else {
        Write-Host "`n[2/5] Skipping flutter analyze." -ForegroundColor DarkGray
    }

    if (-not $SkipFlutterTest) {
        Write-Host "`n[3/5] Running Flutter unit & widget tests (including internal harness)..." -ForegroundColor Yellow
        flutter test
        if ($LASTEXITCODE -ne 0) { throw "flutter test failed." }
    } else {
        Write-Host "`n[3/5] Skipping flutter test." -ForegroundColor DarkGray
    }

    if (-not (Test-Path $BIN_OUT)) {
        New-Item -ItemType Directory -Path $BIN_OUT -Force | Out-Null
    }

    $modeFlag = if ($BuildMode -eq "Debug") { "--debug" } else { "--release" }
    $testDefines = @("--dart-define=TEXTTALK_TEST_MODE=true")

    $buildWindows = $Platform -in @("windows", "windows+apk", "all")
    $buildApk = $Platform -in @("apk", "windows+apk", "all")
    $buildWeb = $Platform -in @("web", "all")

    $stagedAndroidDir = Join-Path $REPO_ROOT ".tor-cache\staged\android"
    $androidJniLibsDir = Join-Path $FLUTTER_DIR "android\app\src\main\jniLibs"

    if (-not $SkipTor -and ($buildWindows -or $buildApk)) {
        $fetchTorScript = Join-Path $FLUTTER_DIR "fetch_tor.ps1"
        if (Test-Path $fetchTorScript) {
            $torTarget = if ($buildWindows -and $buildApk) { "all" } elseif ($buildApk) { "android" } else { "windows" }
            & $fetchTorScript -Target $torTarget
            if ($LASTEXITCODE -ne 0) { throw "fetch_tor.ps1 failed." }
        }
        if ($buildApk) {
            foreach ($abi in @("arm64-v8a", "armeabi-v7a")) {
                $stagedSo = Join-Path $stagedAndroidDir "$abi\libTor.so"
                $destDir = Join-Path $androidJniLibsDir $abi
                if (Test-Path $stagedSo) {
                    New-Item -ItemType Directory -Path $destDir -Force | Out-Null
                    Copy-Item -Path $stagedSo -Destination (Join-Path $destDir "libTor.so") -Force
                }
            }
        }
    } elseif ($SkipTor -and (Test-Path $androidJniLibsDir)) {
        Get-ChildItem -Path $androidJniLibsDir -Filter "libTor.so" -Recurse -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
    }

    Write-Host "`n[4/5] Building test-instrumented app ($Platform, $BuildMode, TEXTTALK_TEST_MODE=true)..." -ForegroundColor Yellow

    if ($buildWindows) {
        $builtWinDir = Join-Path $FLUTTER_DIR "build\windows\x64\runner\$BuildMode"
        $staleFlutterAssets = Join-Path $FLUTTER_DIR "build\flutter_assets"
        if (Test-Path $staleFlutterAssets) { Remove-Item -Path $staleFlutterAssets -Recurse -Force }
        $builtRunnerAssets = Join-Path $builtWinDir "data\flutter_assets"
        if (Test-Path $builtRunnerAssets) { Remove-Item -Path $builtRunnerAssets -Recurse -Force }

        $winExtraFlags = if ($BuildMode -eq "Release") { @("--no-tree-shake-icons") } else { @() }
        flutter build windows $modeFlag @winExtraFlags @testDefines
        if ($LASTEXITCODE -ne 0) { throw "Windows test build failed." }

        $targetWinDir = Join-Path $BIN_OUT "texttalk-test-windows"
        $runningTestBin = Get-Process -Name "text_talk_flutter", "tor" -ErrorAction SilentlyContinue | Where-Object {
            $_.Path -and $_.Path.StartsWith($targetWinDir, [System.StringComparison]::OrdinalIgnoreCase)
        }
        foreach ($proc in $runningTestBin) {
            Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
            $proc.WaitForExit(3000) | Out-Null
        }
        if (Test-Path $targetWinDir) { Remove-Item -Path $targetWinDir -Recurse -Force }
        New-Item -ItemType Directory -Path $targetWinDir -Force | Out-Null
        Copy-Item -Path "$builtWinDir\*" -Destination $targetWinDir -Recurse -Force
        $stagedTorExe = Join-Path $REPO_ROOT ".tor-cache\staged\windows\tor.exe"
        if (-not $SkipTor -and (Test-Path $stagedTorExe)) {
            Copy-Item -Path $stagedTorExe -Destination (Join-Path $targetWinDir "tor.exe") -Force
        }
        Write-Host "    [+] Windows Test Build: $targetWinDir\text_talk_flutter.exe" -ForegroundColor Green
    }

    $targetApk = $null
    if ($buildApk) {
        $apkExtraFlags = if ($BuildMode -eq "Release") { @("--no-tree-shake-icons") } else { @() }
        flutter build apk $modeFlag @apkExtraFlags @testDefines
        if ($LASTEXITCODE -ne 0) { throw "Android Universal APK test build failed." }

        $apkSubPath = if ($BuildMode -eq "Debug") { "app-debug.apk" } else { "app-release.apk" }
        $builtApk = Join-Path $FLUTTER_DIR "build\app\outputs\flutter-apk\$apkSubPath"
        $targetApkDir = Join-Path $BIN_OUT "texttalk-test-apk"
        if (-not (Test-Path $targetApkDir)) { New-Item -ItemType Directory -Path $targetApkDir -Force | Out-Null }
        $targetApk = Join-Path $targetApkDir "texttalk-test-universal-$($BuildMode.ToLower()).apk"
        Copy-Item -Path $builtApk -Destination $targetApk -Force
        Write-Host "    [+] Android Test APK (Universal): $targetApk" -ForegroundColor Green

        if ($InstallApk) {
            if (-not (Get-Command "adb" -ErrorAction SilentlyContinue)) {
                throw "-InstallApk specified, but adb was not found on PATH."
            }
            $adbLines = adb devices | Select-String -Pattern '^([^\s]+)\s+device$'
            if (-not $adbLines) {
                Write-Host "    [!] No online ADB devices detected for -InstallApk." -ForegroundColor Yellow
            } else {
                foreach ($m in $adbLines) {
                    $serial = $m.Matches[0].Groups[1].Value
                    Write-Host "    [+] Installing test APK on $serial..." -ForegroundColor Cyan
                    adb -s $serial install -r $targetApk
                    if ($LASTEXITCODE -ne 0) { throw "adb install failed on device $serial." }
                }
            }
        }
    }

    if ($buildWeb) {
        flutter build web @testDefines
        if ($LASTEXITCODE -ne 0) { throw "Web test build failed." }

        $builtWebDir = Join-Path $FLUTTER_DIR "build\web"
        $targetWebDir = Join-Path $BIN_OUT "texttalk-test-web"
        if (Test-Path $targetWebDir) { Remove-Item -Path $targetWebDir -Recurse -Force }
        New-Item -ItemType Directory -Path $targetWebDir -Force | Out-Null
        Copy-Item -Path "$builtWebDir\*" -Destination $targetWebDir -Recurse -Force
        Write-Host "    [+] Web Test Bundle:    $targetWebDir\index.html" -ForegroundColor Green
    }

    if ($buildWindows -and (-not $SkipSelfTest)) {
        Write-Host "`n[5/5] Executing compiled test binary inside-app self-test suite..." -ForegroundColor Yellow
        $exePath = Join-Path $BIN_OUT "texttalk-test-windows\text_talk_flutter.exe"
        $reportPath = Join-Path $BIN_OUT "texttalk-test-windows\test_report.txt"
        if (Test-Path $reportPath) { Remove-Item -Path $reportPath -Force }

        $proc = Start-Process -FilePath $exePath -ArgumentList @("--auto-test", "--report=$reportPath") -Wait -PassThru
        if (Test-Path $reportPath) {
            Write-Host ""
            Get-Content -Path $reportPath | ForEach-Object { Write-Host "    $_" }
        } else {
            throw "Self-test did not produce report at $reportPath"
        }

        if ($proc.ExitCode -ne 0) {
            throw "Compiled app self-test failed with exit code $($proc.ExitCode)."
        }
        Write-Host "`n[+] Inside-app self-test suite PASSED!" -ForegroundColor Green
    } else {
        Write-Host "`n[5/5] Skipping headless binary self-test." -ForegroundColor DarkGray
    }
} finally {
    Pop-Location
}

Write-Host "`n==================================================" -ForegroundColor Green
Write-Host "  test-only.ps1 completed successfully!           " -ForegroundColor Green
Write-Host "==================================================" -ForegroundColor Green
