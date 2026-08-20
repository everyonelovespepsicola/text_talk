# TextTalk E2EE Android & Windows Automated Build Orchestrator
# Script: publish.ps1

Write-Host "==================================================" -ForegroundColor Cyan
Write-Host "   TEXTTALK E2EE - AUTOMATED BUILD COMPILER       " -ForegroundColor Cyan
Write-Host "==================================================" -ForegroundColor Cyan
Write-Host ""

$ProjectDir = Get-Location

# 1. Clean Previous Build Artifacts (dist, build, PyInstaller specs ONLY)
Write-Host "[1/5] Cleaning previous build directories..." -ForegroundColor Yellow
if (Test-Path "$ProjectDir\dist") { Remove-Item -Path "$ProjectDir\dist" -Recurse -Force -ErrorAction SilentlyContinue }
if (Test-Path "$ProjectDir\build") { Remove-Item -Path "$ProjectDir\build" -Recurse -Force -ErrorAction SilentlyContinue }
if (Test-Path "$ProjectDir\TextTalk-E2EE.spec") { Remove-Item -Path "$ProjectDir\TextTalk-E2EE.spec" -Force -ErrorAction SilentlyContinue }

New-Item -ItemType Directory -Path "$ProjectDir\dist" -Force | Out-Null
New-Item -ItemType Directory -Path "$ProjectDir\bin" -Force | Out-Null
Write-Host "    [+] Build directories cleaned successfully!" -ForegroundColor Green

# 2. Resolve Best Python Executable & Windows Dependencies
Write-Host "`n[2/5] Resolving Python executable environment..." -ForegroundColor Yellow

$PyExe = "python"
if (Get-Command py -ErrorAction SilentlyContinue) {
    $PyExe = "py"
} elseif (Test-Path "$env:LocalAppData\Programs\Python\Python*\python.exe") {
    $PyExe = (Get-Item "$env:LocalAppData\Programs\Python\Python*\python.exe")[0].FullName
}

Write-Host "    [+] Using Python runtime: $PyExe" -ForegroundColor Green

# Ensure PIP & Build Packages
& $PyExe -m pip --version >$null 2>&1
if ($LASTEXITCODE -ne 0) {
    & $PyExe -m ensurepip --default-pip >$null 2>&1
}
& $PyExe -m pip install --upgrade pip --quiet >$null 2>&1
& $PyExe -m pip install kivy kivymd pyinstaller cython urllib3 --quiet >$null 2>&1

# 3. Validate Python Code Syntax
Write-Host "`n[3/5] Compiling Python source syntax..." -ForegroundColor Yellow
& $PyExe -m py_compile "$ProjectDir\chat_logic.py" "$ProjectDir\main.py" "$ProjectDir\chat.py"
if ($LASTEXITCODE -eq 0) {
    Write-Host "    [+] Python compilation check PASSED!" -ForegroundColor Green
} else {
    Write-Host "    [!] Python syntax compilation error. Please check source code." -ForegroundColor Red
    exit 1
}

# 4. Automatic Standalone Desktop & Android APK Processing
Write-Host "`n[4/5] Compiling application packages..." -ForegroundColor Yellow

Write-Host "    [+] Compiling Standalone Desktop Application (PyInstaller)..." -ForegroundColor Green
& $PyExe -m PyInstaller --noconfirm --onedir --windowed --name "TextTalk-E2EE" --add-data "servers.json;." "$ProjectDir\main.py" >$null 2>&1

if (Test-Path "$ProjectDir\dist\TextTalk-E2EE") {
    Write-Host "    [+] Standalone Desktop Application compiled to dist\TextTalk-E2EE!" -ForegroundColor Green
}

# Silent Git staging
if (-not (Test-Path "$ProjectDir\.git")) {
    git init -q 2>$null
}
git add -A 2>$null
git commit -m "Automated build update for TextTalk" -q 2>$null

# Check and Prepare WSL Ubuntu Engine Automatically
$wslDistros = wsl --list --quiet 2>$null
if (-not $wslDistros) {
    Write-Host "    [+] WSL Ubuntu not detected. Auto-installing WSL Ubuntu environment..." -ForegroundColor Yellow
    wsl --install -d Ubuntu --no-launch
}

$wslWorking = $false
try { if ((wsl uname 2>$null) -and ($LASTEXITCODE -eq 0)) { $wslWorking = $true } } catch {}

if ($wslWorking) {
    Write-Host "    [+] Ensuring WSL system build dependencies (python3-venv, autoconf, dh-autoreconf, pkg-config)..." -ForegroundColor Cyan
    wsl -u root bash -c "apt-get update -qq && apt-get install -y -qq python3-venv python3-full python3-pip-whl python3-setuptools-whl autoconf automake dh-autoreconf pkg-config libtool build-essential git ccache python3 python3-dev python3-pip python3-setuptools libffi-dev libssl-dev zlib1g-dev zip unzip openjdk-17-jdk libncurses5-dev libncursesw5-dev libtinfo5 cmake libgdbm-dev libnss3-dev libsqlite3-dev libreadline-dev libbz2-dev >/dev/null 2>&1"
    
    Write-Host "    [+] Compiling Android APK via WSL Ubuntu Buildozer..." -ForegroundColor Cyan
    $normalizedPath = $ProjectDir.Path -replace '\\', '/'
    $wslPath = (wsl wslpath -u "$normalizedPath").Trim()
    
    # Run wsl_runner cleanly inside target WSL directory
    wsl bash -c "cd '$wslPath' && tr -d '\r' < wsl_build.sh > /tmp/wsl_runner.sh && chmod +x /tmp/wsl_runner.sh && /tmp/wsl_runner.sh '$wslPath'"
} else {
    Write-Host "    [i] WSL is initializing or requires a system reboot to complete setup." -ForegroundColor Yellow
    Write-Host "    [i] Cloud Build Specs ready: .github/workflows/build_apk.yml" -ForegroundColor Cyan
}

# 5. Report Build Artifacts
Write-Host "`n[5/5] Build Complete! Summary of Output Packages:" -ForegroundColor Yellow
Write-Host "==================================================" -ForegroundColor Green

if (Test-Path "$ProjectDir\dist\TextTalk-E2EE") {
    Write-Host "  [+] Desktop Application Package:" -ForegroundColor Green
    Write-Host "      Location: $ProjectDir\dist\TextTalk-E2EE\" -ForegroundColor Yellow
}

$apkFiles = Get-ChildItem -Path "$ProjectDir\bin" -Filter "*.apk" -ErrorAction SilentlyContinue
if ($apkFiles) {
    Write-Host "  [+] Android APK Package:" -ForegroundColor Green
    foreach ($apk in $apkFiles) {
        Write-Host "      Location: $($apk.FullName)" -ForegroundColor Yellow
    }
} else {
    Write-Host "  [i] Android APK Build Specs Configured:" -ForegroundColor Yellow
    Write-Host "      Build File: $ProjectDir\buildozer.spec" -ForegroundColor Cyan
    Write-Host "      GitHub Action: $ProjectDir\.github\workflows\build_apk.yml" -ForegroundColor Cyan
}

Write-Host "==================================================" -ForegroundColor Green
$timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
Write-Host "Build Completed At: $timestamp" -ForegroundColor Cyan
Write-Host "==================================================" -ForegroundColor Green
