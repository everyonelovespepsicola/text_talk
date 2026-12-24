<#
.SYNOPSIS
    Fetches & stages only the minimal Tor daemon binaries (tor.exe / libTor.so)
    from Tor Project mirrors with Winget + Chocolatey manifest failover links.
    All downloaded archives and staged binaries live in gitignored paths.
#>
param(
    [ValidateSet("all", "windows", "android")]
    [string]$Target = "all",
    [switch]$ForceDownload
)

$ErrorActionPreference = "Stop"

$FLUTTER_DIR = $PSScriptRoot
$REPO_ROOT = Split-Path -Parent $FLUTTER_DIR
$CACHE_DIR = Join-Path $REPO_ROOT ".tor-cache"
$STAGED_WIN_DIR = Join-Path $CACHE_DIR "staged\windows"
$JNILIBS_DIR = Join-Path $FLUTTER_DIR "android\app\src\main\jniLibs"
$PINNED_VERSION = "16.0.4"

New-Item -ItemType Directory -Path $CACHE_DIR, $STAGED_WIN_DIR -Force | Out-Null

function Resolve-LatestTorBundleVersion {
    try {
        $page = Invoke-WebRequest -Uri "https://www.torproject.org/download/tor/" -UseBasicParsing -TimeoutSec 12
        foreach ($link in $page.Links) {
            if ($link.href -match "torbrowser/(\d+\.\d+(?:\.\d+)?)/tor-expert-bundle-") {
                return $Matches[1]
            }
        }
    } catch {}

    # Backup 1: Winget TorProject.TorBrowser manifest tracks the exact release directory version
    try {
        if (Get-Command "winget" -ErrorAction SilentlyContinue) {
            $wingetOut = (& winget show TorProject.TorBrowser --accept-source-agreements 2>$null) -join "`n"
            if ($wingetOut -match "(?m)^Version:\s*(\d+\.\d+(?:\.\d+)?)") {
                return $Matches[1]
            }
        }
    } catch {}

    return $PINNED_VERSION
}

function Get-ChocolateyTorWindowsFallback {
    try {
        $feedUrl = "https://community.chocolatey.org/api/v2/Packages()?`$filter=Id%20eq%20'tor'%20and%20IsLatestVersion"
        $res = Invoke-WebRequest -Uri $feedUrl -UseBasicParsing -TimeoutSec 12
        [xml]$xml = $res.Content
        $entry = $xml.feed.entry | Select-Object -First 1
        if ($null -ne $entry) {
            $cacheStr = [string]$entry.properties.DownloadCache
            foreach ($item in ($cacheStr -split '\|')) {
                $parts = $item -split '\^'
                if ($parts.Length -ge 3 -and $parts[0] -match "windows-x86_64" -and $parts[0] -match "torbrowser/(\d+\.\d+(?:\.\d+)?)/") {
                    return @{
                        Url     = $parts[0]
                        Version = $Matches[1]
                        Sha512  = $parts[2]
                    }
                }
            }
        }
    } catch {}
    return $null
}

function Verify-TorBundleSha256 {
    param(
        [string]$ArchivePath,
        [string]$Version
    )
    $fileName = Split-Path -Leaf $ArchivePath
    $shaUrls = @(
        "https://dist.torproject.org/torbrowser/$Version/sha256sums-signed-build.txt",
        "https://archive.torproject.org/tor-package-archive/torbrowser/$Version/sha256sums-signed-build.txt",
        "https://dist.torproject.org/torbrowser/$Version/sha256sums-unsigned-build.txt",
        "https://archive.torproject.org/tor-package-archive/torbrowser/$Version/sha256sums-unsigned-build.txt"
    )
    foreach ($sumUrl in $shaUrls) {
        try {
            $content = (Invoke-WebRequest -Uri $sumUrl -UseBasicParsing -TimeoutSec 10).Content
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
    return $false
}

function Download-CandidateWithVerify {
    param(
        [hashtable[]]$Candidates
    )
    foreach ($cand in $Candidates) {
        $url = [string]$cand.Url
        $ver = [string]$cand.Version
        $sha512 = [string]$cand.Sha512
        $leaf = [System.IO.Path]::GetFileName(([uri]$url).AbsolutePath)
        $destArchive = Join-Path $CACHE_DIR $leaf

        if ((Test-Path $destArchive) -and (-not $ForceDownload)) {
            return @{ Archive = $destArchive; Version = $ver }
        }

        try {
            Write-Host "    [+] Downloading $url" -ForegroundColor Cyan
            $tmpFile = "$destArchive.part"
            if (Test-Path $tmpFile) { Remove-Item $tmpFile -Force }
            Invoke-WebRequest -Uri $url -OutFile $tmpFile -UseBasicParsing -TimeoutSec 60

            if (-not [string]::IsNullOrEmpty($sha512)) {
                $actual512 = (Get-FileHash -Path $tmpFile -Algorithm SHA512).Hash.ToLowerInvariant()
                if ($actual512 -ne $sha512.ToLowerInvariant()) {
                    throw "SHA-512 mismatch from mirror $url"
                }
                Write-Host "    [+] SHA-512 verified for $leaf" -ForegroundColor Green
            }

            Move-Item -Path $tmpFile -Destination $destArchive -Force
            Verify-TorBundleSha256 -ArchivePath $destArchive -Version $ver | Out-Null
            return @{ Archive = $destArchive; Version = $ver }
        } catch {
            Write-Host "    [!] Mirror failed ($url): $($_.Exception.Message)" -ForegroundColor Yellow
            if (Test-Path "$destArchive.part") { Remove-Item "$destArchive.part" -Force -ErrorAction SilentlyContinue }
        }
    }
    throw "All Tor download mirrors failed."
}

function Stage-WindowsTor {
    param([string]$Version)
    $stagedExe = Join-Path $STAGED_WIN_DIR "tor.exe"
    if ((Test-Path $stagedExe) -and (-not $ForceDownload)) {
        Write-Host "    [+] Using cached Windows tor.exe: $stagedExe" -ForegroundColor Green
        return
    }

    $fileName = "tor-expert-bundle-windows-x86_64-$Version.tar.gz"
    $candidates = @(
        @{ Url = "https://dist.torproject.org/torbrowser/$Version/$fileName"; Version = $Version; Sha512 = "" },
        @{ Url = "https://archive.torproject.org/tor-package-archive/torbrowser/$Version/$fileName"; Version = $Version; Sha512 = "" }
    )
    if ($Version -ne $PINNED_VERSION) {
        $pinFile = "tor-expert-bundle-windows-x86_64-$PINNED_VERSION.tar.gz"
        $candidates += @{ Url = "https://dist.torproject.org/torbrowser/$PINNED_VERSION/$pinFile"; Version = $PINNED_VERSION; Sha512 = "" }
        $candidates += @{ Url = "https://archive.torproject.org/tor-package-archive/torbrowser/$PINNED_VERSION/$pinFile"; Version = $PINNED_VERSION; Sha512 = "" }
    }

    $choco = Get-ChocolateyTorWindowsFallback
    if ($null -ne $choco) {
        $candidates += @{ Url = $choco.Url; Version = $choco.Version; Sha512 = $choco.Sha512 }
    }

    $res = Download-CandidateWithVerify -Candidates $candidates
    $archive = $res.Archive

    $unpackDir = Join-Path $CACHE_DIR "unpack_win"
    if (Test-Path $unpackDir) { Remove-Item $unpackDir -Recurse -Force }
    New-Item -ItemType Directory -Path $unpackDir -Force | Out-Null
    & tar -xzf $archive -C $unpackDir "tor/tor.exe"
    $extracted = Join-Path $unpackDir "tor\tor.exe"
    if (-not (Test-Path $extracted)) { throw "Failed to extract tor/tor.exe from $archive" }
    Copy-Item -Path $extracted -Destination $stagedExe -Force
    Remove-Item $unpackDir -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host "    [+] Staged Windows tor.exe ($((Get-Item $stagedExe).Length) bytes)" -ForegroundColor Green
}

function Stage-AndroidTor {
    param(
        [string]$Version,
        [string]$TorArch,
        [string]$AndroidAbi
    )
    $abiDir = Join-Path $JNILIBS_DIR $AndroidAbi
    New-Item -ItemType Directory -Path $abiDir -Force | Out-Null
    $destSo = Join-Path $abiDir "libTor.so"
    if ((Test-Path $destSo) -and (-not $ForceDownload)) {
        Write-Host "    [+] Using cached Android $AndroidAbi libTor.so" -ForegroundColor Green
        return
    }

    $fileName = "tor-expert-bundle-android-$TorArch-$Version.tar.gz"
    $candidates = @(
        @{ Url = "https://dist.torproject.org/torbrowser/$Version/$fileName"; Version = $Version; Sha512 = "" },
        @{ Url = "https://archive.torproject.org/tor-package-archive/torbrowser/$Version/$fileName"; Version = $Version; Sha512 = "" }
    )
    if ($Version -ne $PINNED_VERSION) {
        $pinFile = "tor-expert-bundle-android-$TorArch-$PINNED_VERSION.tar.gz"
        $candidates += @{ Url = "https://dist.torproject.org/torbrowser/$PINNED_VERSION/$pinFile"; Version = $PINNED_VERSION; Sha512 = "" }
        $candidates += @{ Url = "https://archive.torproject.org/tor-package-archive/torbrowser/$PINNED_VERSION/$pinFile"; Version = $PINNED_VERSION; Sha512 = "" }
    }

    $res = Download-CandidateWithVerify -Candidates $candidates
    $archive = $res.Archive

    $unpackDir = Join-Path $CACHE_DIR "unpack_$AndroidAbi"
    if (Test-Path $unpackDir) { Remove-Item $unpackDir -Recurse -Force }
    New-Item -ItemType Directory -Path $unpackDir -Force | Out-Null
    & tar -xzf $archive -C $unpackDir "tor/libTor.so"
    $extracted = Join-Path $unpackDir "tor\libTor.so"
    if (-not (Test-Path $extracted)) { throw "Failed to extract tor/libTor.so from $archive" }
    Copy-Item -Path $extracted -Destination $destSo -Force
    Remove-Item $unpackDir -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host "    [+] Staged Android $AndroidAbi libTor.so ($((Get-Item $destSo).Length) bytes)" -ForegroundColor Green
}

Write-Host "[+] Resolving Tor binaries for Target=$Target..." -ForegroundColor Yellow
$version = Resolve-LatestTorBundleVersion
Write-Host "    [+] Selected Tor Expert Bundle version: $version" -ForegroundColor Green

if ($Target -eq "windows" -or $Target -eq "all") {
    Stage-WindowsTor -Version $version
}
if ($Target -eq "android" -or $Target -eq "all") {
    Stage-AndroidTor -Version $version -TorArch "aarch64" -AndroidAbi "arm64-v8a"
    Stage-AndroidTor -Version $version -TorArch "armv7" -AndroidAbi "armeabi-v7a"
}
