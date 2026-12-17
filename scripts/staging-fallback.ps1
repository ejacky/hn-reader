#requires -Version 7.0
<#
.SYNOPSIS
  Local fallback for the staging deployment of a pushed main commit.

.DESCRIPTION
  Started in the background by .githooks/pre-push after `git push origin main`
  (or run manually). It watches the GitHub Actions "Deploy staging (h43)"
  workflow run for the pushed commit:

    - run succeeds            -> nothing to do (the runner deployed staging);
    - run fails / is cancelled / does not finish in time
                              -> deploy the same commit from this workstation:
                                 build the linux/amd64 cloud binary in a
                                 temporary git worktree of that commit, scp the
                                 binary and deploy files to h43 (the local ->
                                 h43 link is fast; the GitHub runner -> h43
                                 upload is capped at 5 minutes), then run
                                 /root/hn-reader-test/deploy.sh --sha --sha256
                                 on h43 (docker build, health gate, rollback).

  Nothing is installed on h43 by this script; it only uses the existing
  `h43` SSH alias and the files already under /root/hn-reader-test.

.PARAMETER Commit
  Full 40-character sha of the main commit that was pushed.

.PARAMETER ForceLocal
  Skip the GitHub Actions watch and deploy locally right away.

.NOTES
  Log file: <repo>/.gotmp/staging-fallback.log
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Commit,
    [switch]$ForceLocal,
    [string]$Repo = 'ejacky/hn-reader',
    [string]$RemoteHost = 'h43',
    [int]$WaitForRunSeconds = 240,
    [int]$MaxWatchSeconds = 900
)

$ErrorActionPreference = 'Stop'

# When this script is started from the git pre-push hook (Git for Windows sh),
# `scp` on PATH can be Git's MSYS build, which fails silently in a detached
# process. Pin the OpenSSH client shipped with Windows instead.
$winOpenSsh = Join-Path $env:SystemRoot 'System32\OpenSSH'
$ScpExe = if (Test-Path (Join-Path $winOpenSsh 'scp.exe')) { Join-Path $winOpenSsh 'scp.exe' } else { 'scp' }
$SshExe = if (Test-Path (Join-Path $winOpenSsh 'ssh.exe')) { Join-Path $winOpenSsh 'ssh.exe' } else { 'ssh' }

$root = (& git rev-parse --show-toplevel).Trim()
if ($LASTEXITCODE -ne 0 -or -not $root) { throw 'not inside a git work tree' }
$logDir = Join-Path $root '.gotmp'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$logFile = Join-Path $logDir 'staging-fallback.log'

function Write-Log([string]$Message) {
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    Add-Content -Path $logFile -Value $line -Encoding utf8
}

function Invoke-LocalFallback {
    $sha7 = $Commit.Substring(0, 7)
    $work = Join-Path $logDir 'deploy-fallback'
    $tree = Join-Path $work "src-$sha7"
    New-Item -ItemType Directory -Force -Path $work | Out-Null

    # A detached worktree gives us the exact pushed commit regardless of what
    # the user's working tree is doing right now.
    if (Test-Path $tree) {
        & git -C $root worktree remove --force $tree 2>$null | Out-Null
        if (Test-Path $tree) { Remove-Item $tree -Recurse -Force -ErrorAction SilentlyContinue }
    }
    & git -C $root worktree prune 2>$null | Out-Null
    & git -C $root worktree add --detach $tree $Commit | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "git worktree add failed for $Commit" }

    try {
        $binary = Join-Path $work "hn-reader-cloud-$sha7"
        Remove-Item $binary -Force -ErrorAction SilentlyContinue
        $fullCommit = (& git -C $tree rev-parse HEAD).Trim()
        $tagsAt = @(& git -C $tree tag --points-at HEAD)
        $exactTag = $tagsAt | Where-Object { $_ -match '^v\d+\.\d+\.\d+$' } | Select-Object -First 1
        if ($exactTag) {
            $buildVersion = $exactTag.Substring(1)
        } else {
            $baseTag = (& git -C $tree describe --tags --abbrev=0 --match 'v[0-9]*' HEAD 2>$null | Select-Object -First 1)
            if ($baseTag) { $buildVersion = $baseTag.Trim().Substring(1) + "-dev.$sha7" } else { $buildVersion = "dev.$sha7" }
        }
        Write-Log "local fallback: building $sha7 from $Commit (version $buildVersion)"
        $saved = @{}
        foreach ($k in 'CGO_ENABLED', 'GOOS', 'GOARCH') { $saved[$k] = [Environment]::GetEnvironmentVariable($k, 'Process') }
        Push-Location (Join-Path $tree 'server')
        try {
            $env:CGO_ENABLED = '0'
            $env:GOOS = 'linux'
            $env:GOARCH = 'amd64'
            & go build -tags cloud -trimpath -ldflags "-s -w -X main.version=$buildVersion -X main.Commit=$fullCommit" -o $binary ./cmd/hn-reader-cloud
            if ($LASTEXITCODE -ne 0) { throw "go build failed (exit $LASTEXITCODE)" }
        } finally {
            Pop-Location
            foreach ($k in 'CGO_ENABLED', 'GOOS', 'GOARCH') {
                if ($null -eq $saved[$k]) { Remove-Item "Env:$k" -ErrorAction SilentlyContinue } else { Set-Item "Env:$k" $saved[$k] }
            }
        }
        $size = (Get-Item $binary).Length
        $sha256 = (Get-FileHash $binary -Algorithm SHA256).Hash.ToLowerInvariant()
        Write-Log ("local fallback: built {0:N1} MB, sha256 {1}" -f ($size / 1MB), $sha256)

        & $ScpExe $binary "${RemoteHost}:/root/hn-reader-test/hn-reader-cloud.new"
        if ($LASTEXITCODE -ne 0) { throw "scp of the binary failed (exit $LASTEXITCODE)" }
        foreach ($f in 'deploy.sh', 'docker-compose.yml', 'Caddyfile.site') {
            & $ScpExe (Join-Path $tree "deploy/h43-test/$f") "${RemoteHost}:/root/hn-reader-test/$f"
            if ($LASTEXITCODE -ne 0) { throw "scp of $f failed (exit $LASTEXITCODE)" }
        }
        & $ScpExe (Join-Path $tree 'deploy/h43/Dockerfile') "${RemoteHost}:/root/hn-reader-test/Dockerfile"
        if ($LASTEXITCODE -ne 0) { throw "scp of Dockerfile failed (exit $LASTEXITCODE)" }
        Write-Log 'local fallback: uploaded binary and deploy files with scp'

        & $SshExe $RemoteHost "chmod +x /root/hn-reader-test/deploy.sh && cd /root/hn-reader-test && ./deploy.sh --sha $sha7 --sha256 $sha256"
        if ($LASTEXITCODE -ne 0) { throw "deploy.sh on $RemoteHost failed (exit $LASTEXITCODE)" }
        Write-Log "local fallback: staging deployed from workstation for $sha7"
    } finally {
        & git -C $root worktree remove --force $tree 2>$null | Out-Null
        if (Test-Path $tree) { Remove-Item $tree -Recurse -Force -ErrorAction SilentlyContinue }
        Remove-Item (Join-Path $work "hn-reader-cloud-$sha7") -Force -ErrorAction SilentlyContinue
    }
}

if (-not $ForceLocal) {
    Write-Log "watching deploy-staging workflow for $Commit"
    $run = $null
    $runDeadline = (Get-Date).AddSeconds($WaitForRunSeconds)
    while (-not $run) {
        $json = & gh run list --repo $Repo --workflow deploy-staging.yml --limit 20 --json databaseId,headSha,status,conclusion,createdAt
        if ($LASTEXITCODE -eq 0 -and $json) {
            $runs = $json | ConvertFrom-Json
            $run = @($runs | Where-Object { $_.headSha -eq $Commit }) | Select-Object -First 1
        }
        if ($run) { break }
        if ((Get-Date) -gt $runDeadline) { break }
        Start-Sleep -Seconds 10
    }

    if (-not $run) {
        Write-Log "no deploy-staging run appeared within $WaitForRunSeconds s; falling back to local scp deploy"
    } else {
        Write-Log ("found run {0} status={1} conclusion={2}" -f $run.databaseId, $run.status, $run.conclusion)
        $watchDeadline = (Get-Date).AddSeconds($MaxWatchSeconds)
        $state = $null
        while ($true) {
            $state = (& gh run view $run.databaseId --repo $Repo --json status,conclusion) | ConvertFrom-Json
            if ($state.status -eq 'completed') { break }
            if ((Get-Date) -gt $watchDeadline) {
                Write-Log ("run {0} still {1} after {2} s; cancelling it and falling back to local scp deploy" -f $run.databaseId, $state.status, $MaxWatchSeconds)
                & gh run cancel $run.databaseId --repo $Repo | Out-Null
                break
            }
            Start-Sleep -Seconds 15
        }
        $final = (& gh run view $run.databaseId --repo $Repo --json status,conclusion) | ConvertFrom-Json
        Write-Log ("run {0} finished status={1} conclusion={2}" -f $run.databaseId, $final.status, $final.conclusion)
        if ($final.conclusion -eq 'success') {
            Write-Log 'GitHub Actions deployed staging; local fallback not needed'
            exit 0
        }
        Write-Log 'GitHub Actions deploy did not succeed; falling back to local scp deploy'
    }
}

try {
    Invoke-LocalFallback
    exit 0
} catch {
    Write-Log "local fallback FAILED: $($_.Exception.Message)"
    exit 1
}
