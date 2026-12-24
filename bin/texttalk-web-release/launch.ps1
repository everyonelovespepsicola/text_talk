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
