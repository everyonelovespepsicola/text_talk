<#
.SYNOPSIS
    Downloads verified C-Tor source code (3-clause BSD, NO --enable-gpl) and
    its permissive dependencies (zlib, OpenSSL, libevent) from official upstream
    mirrors, compiles standalone tor.exe (Windows) and libTor.so (Android),
    and verifies the resulting binaries contain no GPL license configuration.
#>
param(
    [ValidateSet("all", "windows", "android")]
    [string]$Target = "all",
    [switch]$ForceDownload,
    [switch]$ForceRebuild
)

$ErrorActionPreference = "Stop"

$FLUTTER_DIR = $PSScriptRoot
$REPO_ROOT = Split-Path -Parent $FLUTTER_DIR
$CACHE_DIR = Join-Path $REPO_ROOT ".tor-cache"
$SRC_DIR = Join-Path $CACHE_DIR "src"
$BUILD_ROOT = Join-Path $CACHE_DIR "build"
$DEPS_ROOT = Join-Path $CACHE_DIR "deps"
$STAGED_WIN_DIR = Join-Path $CACHE_DIR "staged\windows"
$STAGED_ANDROID_DIR = Join-Path $CACHE_DIR "staged\android"

$PINNED_TOR_VERSION = "0.4.9.18"
$ZLIB_VERSION = "1.3.1"
$ZLIB_SHA256 = "9a93b2b7dfdac77ceba5a558a580e74667dd6fede4585b91eefb60f03b72df23"
$LIBEVENT_VERSION = "2.1.12-stable"
$LIBEVENT_SHA256 = "92e6de1be9ec176428fd2367677e61ceffc2ee1cb119035037a27d346b0403bb"
$OPENSSL_VERSION = "3.5.0"
$OPENSSL_SHA256 = "344d0a79f1a9b08029b0744e2cc401a43f9c90acd1044d09a530b4885a8e9fc0"

New-Item -ItemType Directory -Path $CACHE_DIR, $SRC_DIR, $BUILD_ROOT, $DEPS_ROOT, $STAGED_WIN_DIR, $STAGED_ANDROID_DIR -Force | Out-Null

function Convert-ToMsysPath {
    param([string]$WinPath)
    $full = [System.IO.Path]::GetFullPath($WinPath).Replace('\', '/')
    if ($full -match '^([A-Za-z]):/(.*)$') {
        return "/$($Matches[1].ToLowerInvariant())/$($Matches[2])"
    }
    return $full
}

function Resolve-Msys2Bash {
    $candidates = @()
    if (-not [string]::IsNullOrWhiteSpace($env:MSYS2_DIR)) {
        $candidates += (Join-Path $env:MSYS2_DIR "usr\bin\bash.exe")
    }
    $candidates += @(
        "C:\msys64\usr\bin\bash.exe",
        "C:\msys32\usr\bin\bash.exe"
    )
    foreach ($c in $candidates) {
        if (Test-Path $c) { return $c }
    }
    throw "MSYS2 bash.exe not found (checked MSYS2_DIR, C:\msys64, C:\msys32). Install MSYS2 to compile Tor from source."
}

function Resolve-AndroidNdkDir {
    if (-not [string]::IsNullOrWhiteSpace($env:ANDROID_NDK_HOME) -and (Test-Path $env:ANDROID_NDK_HOME)) {
        return $env:ANDROID_NDK_HOME
    }
    if (-not [string]::IsNullOrWhiteSpace($env:ANDROID_NDK_ROOT) -and (Test-Path $env:ANDROID_NDK_ROOT)) {
        return $env:ANDROID_NDK_ROOT
    }

    $sdkDir = $env:ANDROID_HOME
    if ([string]::IsNullOrWhiteSpace($sdkDir)) { $sdkDir = $env:ANDROID_SDK_ROOT }
    if ([string]::IsNullOrWhiteSpace($sdkDir)) {
        $localProps = Join-Path $FLUTTER_DIR "android\local.properties"
        if (Test-Path $localProps) {
            foreach ($line in (Get-Content $localProps)) {
                if ($line -match '^sdk\.dir=(.+)$') {
                    $sdkDir = $Matches[1].Replace('\\', '\').Replace('\:', ':')
                    break
                }
            }
        }
    }
    if ([string]::IsNullOrWhiteSpace($sdkDir)) {
        $sdkDir = Join-Path $env:LOCALAPPDATA "Android\Sdk"
    }

    $ndkBase = Join-Path $sdkDir "ndk"
    if (Test-Path $ndkBase) {
        $latest = Get-ChildItem -Path $ndkBase -Directory | Sort-Object Name -Descending | Select-Object -First 1
        if ($null -ne $latest) {
            return $latest.FullName
        }
    }
    throw "Android NDK not found under $ndkBase. Install Android NDK via Android Studio / sdkmanager."
}

function Invoke-MsysBash {
    param(
        [string]$BashExe,
        [string]$ScriptText,
        [string]$Msystem = "UCRT64"
    )
    $tmpScript = Join-Path $BUILD_ROOT ("run_" + [guid]::NewGuid().ToString("N") + ".sh")
    try {
        # Ensure LF line endings for bash
        $lfText = $ScriptText.Replace("`r`n", "`n")
        [System.IO.File]::WriteAllText($tmpScript, $lfText, [System.Text.UTF8Encoding]::new($false))
        $msysScript = Convert-ToMsysPath $tmpScript

        $prevMsystem = $env:MSYSTEM
        $prevChere = $env:CHERE_INVOKING
        $env:MSYSTEM = $Msystem
        $env:CHERE_INVOKING = "1"
        try {
            & $BashExe -lc "bash '$msysScript'"
            if ($LASTEXITCODE -ne 0) {
                throw "MSYS2 build command failed with exit code $LASTEXITCODE"
            }
        } finally {
            $env:MSYSTEM = $prevMsystem
            $env:CHERE_INVOKING = $prevChere
        }
    } finally {
        if (Test-Path $tmpScript) { Remove-Item $tmpScript -Force -ErrorAction SilentlyContinue }
    }
}

function Resolve-LatestTorSourceVersion {
    try {
        $page = Invoke-WebRequest -Uri "https://www.torproject.org/download/tor/" -UseBasicParsing -TimeoutSec 12
        foreach ($link in $page.Links) {
            if ($link.href -match "tor-(\d+\.\d+\.\d+)\.tar\.gz$") {
                return $Matches[1]
            }
        }
    } catch {}
    return $PINNED_TOR_VERSION
}

function Verify-TorSourceSha256 {
    param(
        [string]$ArchivePath,
        [string]$Version
    )
    $fileName = Split-Path -Leaf $ArchivePath
    $sumUrls = @(
        "https://dist.torproject.org/$fileName.sha256sum",
        "https://archive.torproject.org/tor-package-archive/$fileName.sha256sum"
    )
    foreach ($sumUrl in $sumUrls) {
        try {
            $resp = Invoke-WebRequest -Uri $sumUrl -UseBasicParsing -TimeoutSec 10
            $content = if ($resp.Content -is [byte[]]) {
                [System.Text.Encoding]::UTF8.GetString($resp.Content)
            } else {
                [string]$resp.Content
            }
            foreach ($line in ($content -split "`r?`n")) {
                if ($line -match "^([0-9a-fA-F]{64})\s+\*?$([regex]::Escape($fileName))\s*$") {
                    $expected = $Matches[1].ToLowerInvariant()
                    $actual = (Get-FileHash -Path $ArchivePath -Algorithm SHA256).Hash.ToLowerInvariant()
                    if ($actual -ne $expected) {
                        throw "SHA-256 mismatch for $fileName! Expected $expected, got $actual"
                    }
                    Write-Host "    [+] SHA-256 verified for $fileName" -ForegroundColor Green
                    return $true
                }
            }
        } catch {
            if ($_.Exception.Message -match "SHA-256 mismatch") { throw }
        }
    }
    throw "Could not verify SHA-256 checksum for $fileName from torproject.org mirrors."
}

function Ensure-Tarball {
    param(
        [string[]]$Urls,
        [string]$DestPath,
        [string]$ExpectedSha256 = ""
    )
    if ((Test-Path $DestPath) -and (-not $ForceDownload)) {
        if ([string]::IsNullOrEmpty($ExpectedSha256)) {
            return $DestPath
        }
        $actual = (Get-FileHash -Path $DestPath -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actual -eq $ExpectedSha256.ToLowerInvariant()) {
            return $DestPath
        }
        Write-Host "    [!] Cached $(Split-Path -Leaf $DestPath) hash mismatch, re-downloading..." -ForegroundColor Yellow
    }

    foreach ($url in $Urls) {
        $tmpFile = "$DestPath.part"
        try {
            Write-Host "    [+] Downloading $url" -ForegroundColor Cyan
            if (Test-Path $tmpFile) { Remove-Item $tmpFile -Force }
            Invoke-WebRequest -Uri $url -OutFile $tmpFile -UseBasicParsing -TimeoutSec 180
            if (-not [string]::IsNullOrEmpty($ExpectedSha256)) {
                $actual = (Get-FileHash -Path $tmpFile -Algorithm SHA256).Hash.ToLowerInvariant()
                if ($actual -ne $ExpectedSha256.ToLowerInvariant()) {
                    throw "SHA-256 mismatch for $url (expected $ExpectedSha256, got $actual)"
                }
                Write-Host "    [+] SHA-256 verified for $(Split-Path -Leaf $DestPath)" -ForegroundColor Green
            }
            Move-Item -Path $tmpFile -Destination $DestPath -Force
            return $DestPath
        } catch {
            Write-Host "    [!] Mirror failed ($url): $($_.Exception.Message)" -ForegroundColor Yellow
            if (Test-Path $tmpFile) { Remove-Item $tmpFile -Force -ErrorAction SilentlyContinue }
        }
    }
    throw "All download mirrors failed for $(Split-Path -Leaf $DestPath)."
}

function Ensure-TorSourceTarball {
    param([string]$Version)
    $versionsToTry = @($Version)
    if ($Version -ne $PINNED_TOR_VERSION) {
        $versionsToTry += $PINNED_TOR_VERSION
    }
    foreach ($ver in $versionsToTry) {
        $fileName = "tor-$ver.tar.gz"
        $destPath = Join-Path $SRC_DIR $fileName
        if ((Test-Path $destPath) -and (-not $ForceDownload)) {
            try {
                Verify-TorSourceSha256 -ArchivePath $destPath -Version $ver | Out-Null
                return @{ Archive = $destPath; Version = $ver }
            } catch {
                Write-Host "    [!] Cached $fileName failed verification, re-downloading..." -ForegroundColor Yellow
            }
        }
        $urls = @(
            "https://dist.torproject.org/$fileName",
            "https://archive.torproject.org/tor-package-archive/$fileName"
        )
        try {
            Ensure-Tarball -Urls $urls -DestPath $destPath | Out-Null
            Verify-TorSourceSha256 -ArchivePath $destPath -Version $ver | Out-Null
            return @{ Archive = $destPath; Version = $ver }
        } catch {
            Write-Host "    [!] Failed Tor $ver source: $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
    throw "Unable to download and verify Tor source tarball."
}

function Test-BinaryIsNonGpl {
    param([string]$Path)
    if (-not (Test-Path $Path)) { return $false }
    $match = Select-String -Path $Path -Pattern "covered by the GNU General Public License" -SimpleMatch -Quiet
    return (-not $match)
}

function Assert-NonGplTorBinary {
    param(
        [string]$Path,
        [switch]$RunVersionCheck
    )
    if (-not (Test-Path $Path)) {
        throw "Built Tor binary missing at $Path"
    }
    if (-not (Test-BinaryIsNonGpl -Path $Path)) {
        throw "GPL license banner detected in $Path! Refusing to stage GPL Tor binary."
    }
    if ($RunVersionCheck) {
        $verOut = (& $Path --version 2>&1) -join "`n"
        if ($LASTEXITCODE -ne 0) {
            throw "$Path --version exited with code $LASTEXITCODE"
        }
        if ($verOut -match "GNU General Public License") {
            throw "$Path --version reported GPL license!`n$verOut"
        }
        Write-Host "    [+] Verified non-GPL Tor binary:`n$verOut" -ForegroundColor Green
    } else {
        Write-Host "    [+] Verified non-GPL Tor binary (no GPL banner): $Path" -ForegroundColor Green
    }
}

function Build-WindowsTorFromSource {
    param(
        [string]$TorArchive,
        [string]$TorVersion,
        [string]$ZlibArchive,
        [string]$LibeventArchive,
        [string]$OpensslArchive,
        [string]$BashExe
    )
    $stagedExe = Join-Path $STAGED_WIN_DIR "tor.exe"
    if ((Test-Path $stagedExe) -and (-not $ForceDownload) -and (-not $ForceRebuild)) {
        if (Test-BinaryIsNonGpl -Path $stagedExe) {
            Write-Host "    [+] Using cached non-GPL Windows tor.exe: $stagedExe" -ForegroundColor Green
            return
        }
        Write-Host "    [!] Existing tor.exe is GPL-licensed; rebuilding from source without --enable-gpl..." -ForegroundColor Yellow
    }

    $prefix = Join-Path $DEPS_ROOT "win-x86_64"
    $work = Join-Path $BUILD_ROOT "win-x86_64"
    New-Item -ItemType Directory -Path $prefix, $work -Force | Out-Null

    $mPrefix = Convert-ToMsysPath $prefix
    $mWork = Convert-ToMsysPath $work
    $mZlib = Convert-ToMsysPath $ZlibArchive
    $mLibevent = Convert-ToMsysPath $LibeventArchive
    $mOpenssl = Convert-ToMsysPath $OpensslArchive
    $mTor = Convert-ToMsysPath $TorArchive
    $mStaged = Convert-ToMsysPath $stagedExe

    $cpuCount = [Math]::Max(2, [Environment]::ProcessorCount)
    Write-Host "    [+] Compiling static zlib, OpenSSL, libevent, and Tor $TorVersion for Windows x86_64 (NO --enable-gpl)..." -ForegroundColor Cyan

    $sh = @"
set -euo pipefail
export PATH="/ucrt64/bin:/usr/bin:`$PATH"
JOBS=$cpuCount
PREFIX="$mPrefix"
WORK="$mWork"
mkdir -p "`$PREFIX/include" "`$PREFIX/lib" "`$WORK"

# 1. zlib (static)
if [ ! -f "`$PREFIX/lib/libz.a" ]; then
  echo "[win] Building zlib $ZLIB_VERSION..."
  rm -rf "`$WORK/zlib-$ZLIB_VERSION"
  tar -xzf "$mZlib" -C "`$WORK"
  cd "`$WORK/zlib-$ZLIB_VERSION"
  make -f win32/Makefile.gcc -j"`$JOBS" PREFIX="" CC=gcc AR=ar RC=windres libz.a
  cp -f zlib.h zconf.h "`$PREFIX/include/"
  cp -f libz.a "`$PREFIX/lib/"
fi

# 2. OpenSSL (static)
if [ ! -f "`$PREFIX/lib/libssl.a" ] || [ ! -f "`$PREFIX/lib/libcrypto.a" ]; then
  echo "[win] Building OpenSSL $OPENSSL_VERSION..."
  rm -rf "`$WORK/openssl-$OPENSSL_VERSION"
  tar -xzf "$mOpenssl" -C "`$WORK"
  cd "`$WORK/openssl-$OPENSSL_VERSION"
  ./Configure mingw64 no-shared no-tests no-apps no-docs --prefix="`$PREFIX" --libdir=lib
  make -j"`$JOBS" build_libs
  make install_dev
fi

# 3. libevent (static)
if [ ! -f "`$PREFIX/lib/libevent.a" ]; then
  echo "[win] Building libevent $LIBEVENT_VERSION..."
  rm -rf "`$WORK/libevent-$LIBEVENT_VERSION"
  tar -xzf "$mLibevent" -C "`$WORK"
  cd "`$WORK/libevent-$LIBEVENT_VERSION"
  # MinGW-w64 14+ iphlpapi.h requires _WIN32_WINNT >= 0x0600 for TCP_ESTATS_TYPE
  sed -i 's/#define _WIN32_WINNT 0x0501/#define _WIN32_WINNT 0x0601/' evutil.c
  ./configure \
    --host=x86_64-w64-mingw32 \
    --prefix="`$PREFIX" \
    --disable-shared \
    --enable-static \
    --disable-openssl \
    --disable-samples \
    --disable-libevent-regress \
    --disable-doxygen-doc
  make -j"`$JOBS"
  make install
fi

# 4. Tor (3-clause BSD, NO --enable-gpl, --disable-module-pow)
echo "[win] Building Tor $TorVersion without --enable-gpl..."
rm -rf "`$WORK/tor-$TorVersion"
tar -xzf "$mTor" -C "`$WORK"
cd "`$WORK/tor-$TorVersion"
./configure \
  --host=x86_64-w64-mingw32 \
  --prefix="`$PREFIX" \
  --enable-static-tor \
  --with-openssl-dir="`$PREFIX" \
  --with-libevent-dir="`$PREFIX" \
  --with-zlib-dir="`$PREFIX" \
  --disable-module-pow \
  --disable-module-relay \
  --disable-unittests \
  --disable-asciidoc \
  --disable-manpage \
  --disable-html-manual \
  --disable-system-torrc \
  CFLAGS="-O2" \
  LDFLAGS="-static -static-libgcc"
make -j"`$JOBS" src/app/tor.exe
strip src/app/tor.exe
cp -f src/app/tor.exe "$mStaged"
"@

    Invoke-MsysBash -BashExe $BashExe -ScriptText $sh -Msystem "UCRT64"
    Assert-NonGplTorBinary -Path $stagedExe -RunVersionCheck
    Write-Host "    [+] Built Windows tor.exe ($((Get-Item $stagedExe).Length) bytes)" -ForegroundColor Green
}

function Build-AndroidTorFromSource {
    param(
        [string]$TorArchive,
        [string]$TorVersion,
        [string]$ZlibArchive,
        [string]$LibeventArchive,
        [string]$OpensslArchive,
        [string]$BashExe,
        [string]$NdkDir,
        [string]$AndroidAbi,
        [string]$HostTriple,
        [string]$ClangTriple,
        [string]$OpenSslTarget,
        [string]$OpenSslExtraFlags = ""
    )
    $abiDir = Join-Path $STAGED_ANDROID_DIR $AndroidAbi
    New-Item -ItemType Directory -Path $abiDir -Force | Out-Null
    $destSo = Join-Path $abiDir "libTor.so"

    if ((Test-Path $destSo) -and (-not $ForceDownload) -and (-not $ForceRebuild)) {
        if (Test-BinaryIsNonGpl -Path $destSo) {
            Write-Host "    [+] Using cached non-GPL Android $AndroidAbi libTor.so" -ForegroundColor Green
            return
        }
        Write-Host "    [!] Existing Android $AndroidAbi libTor.so is GPL-licensed; rebuilding from source without --enable-gpl..." -ForegroundColor Yellow
    }

    $prefix = Join-Path $DEPS_ROOT "android-$AndroidAbi"
    $work = Join-Path $BUILD_ROOT "android-$AndroidAbi"
    New-Item -ItemType Directory -Path $prefix, $work -Force | Out-Null

    $ndkBin = Join-Path $NdkDir "toolchains\llvm\prebuilt\windows-x86_64\bin"
    if (-not (Test-Path $ndkBin)) {
        throw "Android NDK LLVM bin directory not found: $ndkBin"
    }

    $mNdk = Convert-ToMsysPath $NdkDir
    $mNdkBin = Convert-ToMsysPath $ndkBin
    $mPrefix = Convert-ToMsysPath $prefix
    $mWork = Convert-ToMsysPath $work
    $mZlib = Convert-ToMsysPath $ZlibArchive
    $mLibevent = Convert-ToMsysPath $LibeventArchive
    $mOpenssl = Convert-ToMsysPath $OpensslArchive
    $mTor = Convert-ToMsysPath $TorArchive
    $mDestSo = Convert-ToMsysPath $destSo

    $cpuCount = [Math]::Max(2, [Environment]::ProcessorCount)
    Write-Host "    [+] Cross-compiling static zlib, OpenSSL, libevent, and Tor $TorVersion for Android $AndroidAbi (NO --enable-gpl)..." -ForegroundColor Cyan

    $sh = @"
set -euo pipefail
export ANDROID_NDK_ROOT="$mNdk"
export ANDROID_NDK_HOME="$mNdk"
export PATH="${mNdkBin}:/usr/bin:`$PATH"
export CC="$mNdkBin/${ClangTriple}21-clang"
export CXX="$mNdkBin/${ClangTriple}21-clang++"
export AR="$mNdkBin/llvm-ar.exe"
export RANLIB="$mNdkBin/llvm-ranlib.exe"
export STRIP="$mNdkBin/llvm-strip.exe"

JOBS=$cpuCount
PREFIX="$mPrefix"
WORK="$mWork"
mkdir -p "`$PREFIX/include" "`$PREFIX/lib" "`$WORK"

# 1. zlib (static, PIC/PIE)
if [ ! -f "`$PREFIX/lib/libz.a" ]; then
  echo "[$AndroidAbi] Building zlib $ZLIB_VERSION..."
  rm -rf "`$WORK/zlib-$ZLIB_VERSION"
  tar -xzf "$mZlib" -C "`$WORK"
  cd "`$WORK/zlib-$ZLIB_VERSION"
  CFLAGS="-fPIC -O2" CHOST="$HostTriple" ./configure --static --prefix="`$PREFIX"
  make -j"`$JOBS" libz.a
  make install
fi

# 2. OpenSSL (static, PIC/PIE)
if [ ! -f "`$PREFIX/lib/libssl.a" ] || [ ! -f "`$PREFIX/lib/libcrypto.a" ]; then
  echo "[$AndroidAbi] Building OpenSSL $OPENSSL_VERSION..."
  rm -rf "`$WORK/openssl-$OPENSSL_VERSION"
  tar -xzf "$mOpenssl" -C "`$WORK"
  cd "`$WORK/openssl-$OPENSSL_VERSION"
  ./Configure "$OpenSslTarget" -D__ANDROID_API__=21 $OpenSslExtraFlags no-shared no-tests no-apps no-docs --prefix="`$PREFIX" --libdir=lib
  make -j"`$JOBS" build_libs
  make install_dev
fi

# 3. libevent (static, PIC/PIE)
if [ ! -f "`$PREFIX/lib/libevent.a" ]; then
  echo "[$AndroidAbi] Building libevent $LIBEVENT_VERSION..."
  rm -rf "`$WORK/libevent-$LIBEVENT_VERSION"
  tar -xzf "$mLibevent" -C "`$WORK"
  cd "`$WORK/libevent-$LIBEVENT_VERSION"
  # MinGW-w64 14+ iphlpapi.h requires _WIN32_WINNT >= 0x0600 for TCP_ESTATS_TYPE
  sed -i 's/#define _WIN32_WINNT 0x0501/#define _WIN32_WINNT 0x0601/' evutil.c
  ./configure \
    --host="$HostTriple" \
    --prefix="`$PREFIX" \
    --disable-shared \
    --enable-static \
    --disable-openssl \
    --disable-samples \
    --disable-libevent-regress \
    --disable-doxygen-doc \
    CFLAGS="-fPIC -O2"
  make -j"`$JOBS"
  make install
fi

# 4. Tor (3-clause BSD, NO --enable-gpl, --disable-module-pow, Android PIE executable named libTor.so)
echo "[$AndroidAbi] Building Tor $TorVersion without --enable-gpl..."
rm -rf "`$WORK/tor-$TorVersion"
tar -xzf "$mTor" -C "`$WORK"
cd "`$WORK/tor-$TorVersion"
./configure \
  --host="$HostTriple" \
  --prefix="`$PREFIX" \
  --enable-static-openssl \
  --with-openssl-dir="`$PREFIX" \
  --enable-static-libevent \
  --with-libevent-dir="`$PREFIX" \
  --enable-static-zlib \
  --with-zlib-dir="`$PREFIX" \
  --disable-module-pow \
  --disable-module-relay \
  --disable-unittests \
  --disable-asciidoc \
  --disable-manpage \
  --disable-html-manual \
  --disable-system-torrc \
  CFLAGS="-fPIE -O2" \
  LDFLAGS="-pie"
make -j"`$JOBS" src/app/tor
"`$STRIP" src/app/tor
cp -f src/app/tor "$mDestSo"
"@

    Invoke-MsysBash -BashExe $BashExe -ScriptText $sh -Msystem "MSYS"
    Assert-NonGplTorBinary -Path $destSo
    Write-Host "    [+] Built Android $AndroidAbi libTor.so ($((Get-Item $destSo).Length) bytes)" -ForegroundColor Green
}

Write-Host "[+] Resolving Tor C source & dependencies for Target=$Target (NO --enable-gpl)..." -ForegroundColor Yellow
$requestedVersion = Resolve-LatestTorSourceVersion
$torSrcInfo = Ensure-TorSourceTarball -Version $requestedVersion
$torVersion = $torSrcInfo.Version
$torArchive = $torSrcInfo.Archive
Write-Host "    [+] Selected Tor source version: $torVersion" -ForegroundColor Green

$zlibArchive = Ensure-Tarball -Urls @(
    "https://zlib.net/zlib-$ZLIB_VERSION.tar.gz",
    "https://github.com/madler/zlib/releases/download/v$ZLIB_VERSION/zlib-$ZLIB_VERSION.tar.gz"
) -DestPath (Join-Path $SRC_DIR "zlib-$ZLIB_VERSION.tar.gz") -ExpectedSha256 $ZLIB_SHA256

$libeventArchive = Ensure-Tarball -Urls @(
    "https://github.com/libevent/libevent/releases/download/release-$LIBEVENT_VERSION/libevent-$LIBEVENT_VERSION.tar.gz"
) -DestPath (Join-Path $SRC_DIR "libevent-$LIBEVENT_VERSION.tar.gz") -ExpectedSha256 $LIBEVENT_SHA256

$opensslArchive = Ensure-Tarball -Urls @(
    "https://github.com/openssl/openssl/releases/download/openssl-$OPENSSL_VERSION/openssl-$OPENSSL_VERSION.tar.gz"
) -DestPath (Join-Path $SRC_DIR "openssl-$OPENSSL_VERSION.tar.gz") -ExpectedSha256 $OPENSSL_SHA256

$bashExe = Resolve-Msys2Bash

if ($Target -eq "windows" -or $Target -eq "all") {
    Build-WindowsTorFromSource `
        -TorArchive $torArchive `
        -TorVersion $torVersion `
        -ZlibArchive $zlibArchive `
        -LibeventArchive $libeventArchive `
        -OpensslArchive $opensslArchive `
        -BashExe $bashExe
}

if ($Target -eq "android" -or $Target -eq "all") {
    $ndkDir = Resolve-AndroidNdkDir
    Write-Host "    [+] Using Android NDK: $ndkDir" -ForegroundColor Green
    Build-AndroidTorFromSource `
        -TorArchive $torArchive `
        -TorVersion $torVersion `
        -ZlibArchive $zlibArchive `
        -LibeventArchive $libeventArchive `
        -OpensslArchive $opensslArchive `
        -BashExe $bashExe `
        -NdkDir $ndkDir `
        -AndroidAbi "arm64-v8a" `
        -HostTriple "aarch64-linux-android" `
        -ClangTriple "aarch64-linux-android" `
        -OpenSslTarget "android-arm64"

    Build-AndroidTorFromSource `
        -TorArchive $torArchive `
        -TorVersion $torVersion `
        -ZlibArchive $zlibArchive `
        -LibeventArchive $libeventArchive `
        -OpensslArchive $opensslArchive `
        -BashExe $bashExe `
        -NdkDir $ndkDir `
        -AndroidAbi "armeabi-v7a" `
        -HostTriple "armv7a-linux-androideabi" `
        -ClangTriple "armv7a-linux-androideabi" `
        -OpenSslTarget "android-arm" `
        -OpenSslExtraFlags "no-asm"
}
