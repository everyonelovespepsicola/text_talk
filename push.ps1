<#
.SYNOPSIS
    Stages/commits local changes, pushes the source branch to GitHub,
    reinitializes/ensures GitHub Pages (Actions workflow mode), triggers a
    fresh Pages build, and verifies the deployed site.
#>
param(
    [string]$Remote = "origin",
    [string]$Branch = "master",
    [string]$CommitMessage = "",
    [switch]$SkipCommit,
    [switch]$ForceDispatch,
    [switch]$NoWait,
    [int]$TimeoutSeconds = 600
)

$ErrorActionPreference = "Stop"

function Invoke-NativeQuiet {
    param(
        [string]$Exe,
        [string[]]$Arguments
    )
    $prev = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $out = & $Exe @Arguments 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    return @{
        ExitCode = $code
        Output   = ($out | Out-String).Trim()
    }
}

function Parse-GitHubRepo {
    param([string]$RemoteUrl)
    if ($RemoteUrl -match 'github\.com[:/]([^/]+)/([^/\r\n]+?)(?:\.git)?$') {
        return @{
            Owner = $Matches[1]
            Repo  = $Matches[2]
        }
    }
    throw "Remote URL '$RemoteUrl' is not a recognized GitHub repository URL."
}

$RepoRoot = $PSScriptRoot
Push-Location $RepoRoot
try {
    Write-Host "==================================================" -ForegroundColor Cyan
    Write-Host "   TEXTTALK E2EE - PUSH SOURCE & REINIT PAGES     " -ForegroundColor Cyan
    Write-Host "==================================================" -ForegroundColor Cyan

    if (-not (Get-Command "git" -ErrorAction SilentlyContinue)) {
        throw "git was not found on PATH."
    }
    if (-not (Get-Command "gh" -ErrorAction SilentlyContinue)) {
        throw "GitHub CLI (gh) was not found on PATH."
    }

    $authCheck = Invoke-NativeQuiet -Exe "gh" -Arguments @("auth", "status")
    if ($authCheck.ExitCode -ne 0) {
        throw "GitHub CLI is not authenticated. Run 'gh auth login' first.`n$($authCheck.Output)"
    }

    $remoteCheck = Invoke-NativeQuiet -Exe "git" -Arguments @("remote", "get-url", $Remote)
    if ($remoteCheck.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($remoteCheck.Output)) {
        throw "Git remote '$Remote' is not configured."
    }
    $remoteUrl = $remoteCheck.Output
    $ghRepo = Parse-GitHubRepo -RemoteUrl $remoteUrl
    $owner = $ghRepo.Owner
    $repo = $ghRepo.Repo
    $fullRepo = "$owner/$repo"
    Write-Host "[+] Target GitHub Repo: $fullRepo ($remoteUrl)" -ForegroundColor Green

    if (-not $SkipCommit) {
        $dirty = (git status --porcelain) | Out-String
        if (-not [string]::IsNullOrWhiteSpace($dirty.Trim())) {
            $msg = if (-not [string]::IsNullOrWhiteSpace($CommitMessage)) {
                $CommitMessage
            } else {
                "chore(sync): push source updates ($(Get-Date -Format 'yyyy-MM-dd HH:mm'))"
            }
            Write-Host "[1/4] Staging and committing local changes..." -ForegroundColor Yellow
            git add -A
            if ($LASTEXITCODE -ne 0) { throw "git add -A failed." }
            git commit -m $msg
            if ($LASTEXITCODE -ne 0) { throw "git commit failed." }
        } else {
            Write-Host "[1/4] Working tree clean; no new commit needed." -ForegroundColor DarkGray
        }
    } else {
        Write-Host "[1/4] Skipping commit step (-SkipCommit)." -ForegroundColor DarkGray
    }

    $headSha = (git rev-parse HEAD).Trim()
    $pushStartedAt = [DateTimeOffset]::UtcNow.AddSeconds(-5)
    Write-Host "[2/4] Pushing branch '$Branch' ($($headSha.Substring(0, 7))) to '$Remote'..." -ForegroundColor Yellow
    git push -u $Remote $Branch
    if ($LASTEXITCODE -ne 0) { throw "git push failed." }

    Write-Host "[3/4] Ensuring GitHub Pages is initialized in workflow mode..." -ForegroundColor Yellow
    $pagesGet = Invoke-NativeQuiet -Exe "gh" -Arguments @("api", "repos/$fullRepo/pages")
    if ($pagesGet.ExitCode -ne 0) {
        Write-Host "    [+] Creating GitHub Pages site (build_type=workflow)..." -ForegroundColor Cyan
        $pagesCreate = Invoke-NativeQuiet -Exe "gh" -Arguments @("api", "--method", "POST", "repos/$fullRepo/pages", "-f", "build_type=workflow")
        if ($pagesCreate.ExitCode -ne 0) {
            throw "Failed to enable GitHub Pages on ${fullRepo}:`n$($pagesCreate.Output)"
        }
    } else {
        $pagesObj = $pagesGet.Output | ConvertFrom-Json
        if ($pagesObj.build_type -ne "workflow") {
            Write-Host "    [+] Switching GitHub Pages build_type from '$($pagesObj.build_type)' to 'workflow'..." -ForegroundColor Cyan
            $pagesUpdate = Invoke-NativeQuiet -Exe "gh" -Arguments @("api", "--method", "PUT", "repos/$fullRepo/pages", "-f", "build_type=workflow")
            if ($pagesUpdate.ExitCode -ne 0) {
                throw "Failed to update GitHub Pages build_type:`n$($pagesUpdate.Output)"
            }
        } else {
            Write-Host "    [+] GitHub Pages already active (build_type=workflow): $($pagesObj.html_url)" -ForegroundColor Green
        }
    }

    Write-Host "[4/4] Resolving/triggering GitHub Pages workflow (pages.yml on $Branch)..." -ForegroundColor Yellow
    $workflowIndexed = $false
    for ($w = 1; $w -le 15; $w++) {
        $wfRes = Invoke-NativeQuiet -Exe "gh" -Arguments @("api", "repos/$fullRepo/actions/workflows/pages.yml")
        if ($wfRes.ExitCode -eq 0) {
            $workflowIndexed = $true
            break
        }
        Start-Sleep -Seconds 3
    }
    if (-not $workflowIndexed) {
        throw "Workflow 'pages.yml' was not indexed on $fullRepo after waiting."
    }

    $targetRun = $null
    if (-not $ForceDispatch) {
        # Check briefly whether git push already queued a push-triggered Pages run for HEAD
        for ($c = 1; $c -le 4; $c++) {
            $existingRes = Invoke-NativeQuiet -Exe "gh" -Arguments @(
                "run", "list",
                "--repo", $fullRepo,
                "--workflow", "pages.yml",
                "--branch", $Branch,
                "--limit", "5",
                "--json", "databaseId,status,conclusion,event,headSha,createdAt,url"
            )
            if ($existingRes.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($existingRes.Output)) {
                $runs = $existingRes.Output | ConvertFrom-Json
                foreach ($r in $runs) {
                    $created = [DateTimeOffset]::Parse($r.createdAt)
                    if ($r.headSha -eq $headSha -and $created -ge $pushStartedAt -and $r.status -ne "completed") {
                        $targetRun = $r
                        break
                    }
                }
                if ($null -ne $targetRun) { break }
            }
            Start-Sleep -Seconds 2
        }
    }

    if ($null -ne $targetRun) {
        Write-Host "    [+] Push already triggered Pages run #$($targetRun.databaseId) ($($targetRun.url))" -ForegroundColor Green
    } else {
        $dispatchStartedAt = [DateTimeOffset]::UtcNow.AddSeconds(-5)
        $dispatch = Invoke-NativeQuiet -Exe "gh" -Arguments @("workflow", "run", "pages.yml", "--repo", $fullRepo, "--ref", $Branch)
        if ($dispatch.ExitCode -ne 0) {
            throw "Failed to trigger pages.yml workflow:`n$($dispatch.Output)"
        }
        Write-Host "    [+] Dispatched pages.yml workflow run; waiting for registration..." -ForegroundColor Cyan
        $waitDeadline = [DateTimeOffset]::UtcNow.AddSeconds(60)
        while ([DateTimeOffset]::UtcNow -lt $waitDeadline) {
            Start-Sleep -Seconds 3
            $runsRes = Invoke-NativeQuiet -Exe "gh" -Arguments @(
                "run", "list",
                "--repo", $fullRepo,
                "--workflow", "pages.yml",
                "--branch", $Branch,
                "--limit", "10",
                "--json", "databaseId,status,conclusion,event,headSha,createdAt,url"
            )
            if ($runsRes.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($runsRes.Output)) {
                $runs = $runsRes.Output | ConvertFrom-Json
                foreach ($r in $runs) {
                    $created = [DateTimeOffset]::Parse($r.createdAt)
                    if ($r.event -eq "workflow_dispatch" -and $r.headSha -eq $headSha -and $created -ge $dispatchStartedAt) {
                        $targetRun = $r
                        break
                    }
                }
                if ($null -ne $targetRun) { break }
            }
        }
    }

    if ($NoWait) {
        Write-Host "[+] Pages deployment triggered (-NoWait). Check progress with: gh run list --repo $fullRepo --workflow pages.yml" -ForegroundColor Green
        exit 0
    }

    $deadline = [DateTimeOffset]::UtcNow.AddSeconds($TimeoutSeconds)

    if ($null -eq $targetRun) {
        throw "Timed out waiting for pages.yml workflow run for $headSha."
    }

    $runId = [string]$targetRun.databaseId
    Write-Host "    [+] Watching workflow run #$runId ($($targetRun.url))..." -ForegroundColor Cyan

    $lastStatus = ""
    while ([DateTimeOffset]::UtcNow -lt $deadline) {
        $viewRes = Invoke-NativeQuiet -Exe "gh" -Arguments @(
            "run", "view", $runId,
            "--repo", $fullRepo,
            "--json", "status,conclusion,url"
        )
        if ($viewRes.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($viewRes.Output)) {
            $info = $viewRes.Output | ConvertFrom-Json
            if ($info.status -ne $lastStatus) {
                Write-Host "    [~] Run #$runId status: $($info.status)" -ForegroundColor DarkCyan
                $lastStatus = $info.status
            }
            if ($info.status -eq "completed") {
                if ($info.conclusion -ne "success") {
                    $failedLog = Invoke-NativeQuiet -Exe "gh" -Arguments @("run", "view", $runId, "--repo", $fullRepo, "--log-failed")
                    throw "GitHub Pages workflow #$runId finished with conclusion='$($info.conclusion)'.`n$($failedLog.Output)"
                }
                Write-Host "    [+] GitHub Pages workflow #$runId succeeded!" -ForegroundColor Green
                break
            }
        }
        Start-Sleep -Seconds 5
    }

    if ($lastStatus -ne "completed") {
        throw "Timed out after ${TimeoutSeconds}s waiting for workflow run #$runId to complete."
    }

    $pagesFinal = Invoke-NativeQuiet -Exe "gh" -Arguments @("api", "repos/$fullRepo/pages")
    if ($pagesFinal.ExitCode -ne 0) {
        throw "Could not query final GitHub Pages info:`n$($pagesFinal.Output)"
    }
    $pagesUrl = ($pagesFinal.Output | ConvertFrom-Json).html_url
    Write-Host "    [+] Verifying live GitHub Pages endpoint: $pagesUrl" -ForegroundColor Cyan

    $httpOk = $false
    $expectedBase = "/$repo/"
    for ($attempt = 1; $attempt -le 6; $attempt++) {
        try {
            $resp = Invoke-WebRequest -Uri $pagesUrl -UseBasicParsing -TimeoutSec 20
            if ($resp.StatusCode -eq 200) {
                $body = if ($resp.Content -is [byte[]]) {
                    [System.Text.Encoding]::UTF8.GetString($resp.Content)
                } else {
                    [string]$resp.Content
                }
                if ($body -match [regex]::Escape("flutter_bootstrap.js") -and $body -match [regex]::Escape($expectedBase)) {
                    $httpOk = $true
                    break
                }
            }
        } catch {
            Start-Sleep -Seconds 5
        }
        Start-Sleep -Seconds 3
    }

    if (-not $httpOk) {
        throw "GitHub Pages URL '$pagesUrl' did not return expected Flutter web content after deployment."
    }

    Write-Host ""
    Write-Host "==================================================" -ForegroundColor Green
    Write-Host "  [+] Source pushed & GitHub Pages live!" -ForegroundColor Green
    Write-Host "      Repo:  https://github.com/$fullRepo" -ForegroundColor Yellow
    Write-Host "      Pages: $pagesUrl" -ForegroundColor Yellow
    Write-Host "==================================================" -ForegroundColor Green
} finally {
    Pop-Location
}
