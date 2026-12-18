#requires -Version 7.0
<#
.SYNOPSIS
  Local fallback for the staging deployment of a pushed main/tag commit.

.DESCRIPTION
  Started in the background by .githooks/pre-push after `git push origin main`
  or a `v*` tag push (or run manually). It watches the GitHub Actions
  "Deploy staging (h43)" workflow run for the pushed commit and ref:

    - run succeeds            -> nothing to do (the runner deployed staging);
    - run fails / is cancelled / does not finish in time
                              -> deploy the same commit from this workstation:
                                 build the linux/amd64 cloud binary in a
                                 temporary git worktree of that commit, scp the
                                 binary and deploy files into a unique incoming
                                 dir on h43, run deploy.sh there (that script
                                 takes the host flock, checks idempotency/stale
                                 generation, builds, gates on /health, rolls
                                 back). Nothing is installed on h43.

  Safety rules implemented here:
    * the workflow run must match commit + event=push + headBranch == RefName;
    * after cancelling a run, wait until it is completed (else abort: never
      deploy while the cancelled run may still be finishing);
    * before falling back, wait until no other deploy-staging run is
      queued/in_progress (the workflow concurrency group is global);
    * a per-repo local file lock serializes local fallback builds; contention
      waits (bounded), it never silently drops a commit;
    * the authoritative serialization/idempotency is on h43 (flock in
      deploy.sh), so Actions, local fallback, other clones and manual runs all
      share the same lock.

.PARAMETER Commit
  Full 40-character sha of the pushed commit.

.PARAMETER RefName
  `main` for branch pushes or the tag name (e.g. v1.3.5) for tag pushes.
  Empty keeps the legacy match-any-ref behaviour for manual runs.

.PARAMETER RefKind
  `main` or `tag`; decides idempotency/staleness rules in deploy.sh.

.PARAMETER ForceLocal
  Skip the GitHub Actions watch and deploy locally right away (still takes the
  local lock and the host lock; passes --force to deploy.sh so an operator can
  redeploy/rollback the same generation).

.NOTES
  Log file: <repo>/.gotmp/staging-fallback.log
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Commit,
    [switch]$ForceLocal,
    [string]$RefName = '',
    [ValidateSet('main', 'tag')][string]$RefKind = 'main',
    [string]$Repo = 'ejacky/hn-reader',
    [string]$RemoteHost = 'h43',
    [int]$WaitForRunSeconds = 240,
    [int]$MaxWatchSeconds = 900,
    [int]$DrainWaitSeconds = 600
)

$ErrorActionPreference = 'Stop'

# When this script is started from the git pre-push hook (Git for Windows sh),
# `scp`/`ssh` on PATH can be Git's MSYS build, which fails in a detached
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

# Expected /health version of this commit: exact tag X.Y.Z when a vX.Y.Z tag
# points at it, else <last tag>+<sha7> (or 0.0.0+<sha7>). Same rule as the
# workflow build step.
function Get-ExpectedVersion([string]$sha7) {
    $tagsAt = @(& git -C $root tag --points-at $Commit)
    $exactTag = $tagsAt | Where-Object { $_ -match '^v\d+\.\d+\.\d+$' } | Select-Object -First 1
    if ($exactTag) { return $exactTag.Substring(1) }
    $baseTag = (& git -C $root describe --tags --abbrev=0 --match 'v[0-9]*' $Commit 2>$null | Select-Object -First 1)
    if ($baseTag) { return $baseTag.Trim().Substring(1) + "+$sha7" }
    return "0.0.0+$sha7"
}

$sha7 = $Commit.Substring(0, 7)
$buildVersion = Get-ExpectedVersion $sha7
$generation = (& git -C $root rev-list --count $Commit).Trim()

# Bounded wait for the per-repo local fallback lock. OS releases the lock when
# this process dies; an empty leftover lock file is harmless (the lock is the
# open FileShare.None handle, not the file's existence).
function Enter-LocalLock([int]$TimeoutSeconds = 900) {
    $lockPath = Join-Path $logDir 'staging-fallback.lock'
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ($true) {
        try {
            return [System.IO.File]::Open($lockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        } catch [System.IO.IOException] {
            if ((Get-Date) -gt $deadline) { throw "local fallback lock $lockPath is still held after $TimeoutSeconds s" }
            Start-Sleep -Seconds 2
        }
    }
}

function Invoke-LocalFallback {
    $work = Join-Path $logDir 'deploy-fallback'
    $tree = Join-Path $work "src-$sha7"
    New-Item -ItemType Directory -Force -Path $work | Out-Null
    $remoteIncoming = "/root/hn-reader-test/.incoming/local-$(Get-Date -Format yyyyMMdd-HHmmss)-$PID"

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
        Write-Log "local fallback: building $sha7 from $Commit (version $buildVersion)"
        $saved = @{}
        foreach ($k in 'CGO_ENABLED', 'GOOS', 'GOARCH') { $saved[$k] = [Environment]::GetEnvironmentVariable($k, 'Process') }
        Push-Location (Join-Path $tree 'server')
        try {
            $env:CGO_ENABLED = '0'
            $env:GOOS = 'linux'
            $env:GOARCH = 'amd64'
            & go build -tags cloud -trimpath -ldflags "-s -w -X main.version=$buildVersion -X main.Commit=$Commit" -o $binary ./cmd/hn-reader-cloud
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

        # Upload everything into a unique incoming dir; deploy.sh installs from it
        # under the host lock. Never write the old fixed hn-reader-cloud.new path.
        & $SshExe $RemoteHost "mkdir -p '$remoteIncoming'"
        if ($LASTEXITCODE -ne 0) { throw "ssh mkdir $remoteIncoming failed (exit $LASTEXITCODE)" }
        & $ScpExe $binary "${RemoteHost}:$remoteIncoming/hn-reader-cloud"
        if ($LASTEXITCODE -ne 0) { throw "scp of the binary failed (exit $LASTEXITCODE)" }
        foreach ($f in 'deploy.sh', 'docker-compose.yml', 'Caddyfile.site') {
            & $ScpExe (Join-Path $tree "deploy/h43-test/$f") "${RemoteHost}:$remoteIncoming/$f"
            if ($LASTEXITCODE -ne 0) { throw "scp of $f failed (exit $LASTEXITCODE)" }
        }
        & $ScpExe (Join-Path $tree 'deploy/h43/Dockerfile') "${RemoteHost}:$remoteIncoming/Dockerfile"
        if ($LASTEXITCODE -ne 0) { throw "scp of Dockerfile failed (exit $LASTEXITCODE)" }
        Write-Log "local fallback: uploaded binary and deploy files to $remoteIncoming"

        $forceArg = if ($ForceLocal) { ' --force' } else { '' }
        $remoteCmd = "cd /root/hn-reader-test && bash '$remoteIncoming/deploy.sh' --incoming-dir '$remoteIncoming' --sha '$sha7' --sha256 '$sha256' --version '$buildVersion' --ref-kind '$RefKind' --generation '$generation'$forceArg"
        & $SshExe $RemoteHost $remoteCmd
        if ($LASTEXITCODE -ne 0) { throw "deploy.sh on $RemoteHost failed (exit $LASTEXITCODE); incoming kept at $remoteIncoming" }
        & $SshExe $RemoteHost "rm -rf '$remoteIncoming'" 2>$null | Out-Null
        Write-Log "local fallback: staging deploy finished for $sha7 ($buildVersion)"
    } finally {
        & git -C $root worktree remove --force $tree 2>$null | Out-Null
        if (Test-Path $tree) { Remove-Item $tree -Recurse -Force -ErrorAction SilentlyContinue }
        Remove-Item (Join-Path $work "hn-reader-cloud-$sha7") -Force -ErrorAction SilentlyContinue
    }
}

$exitCode = 0
try {
    if (-not $ForceLocal) {
        Write-Log "watching deploy-staging workflow for $Commit (ref='$RefName' kind=$RefKind)"
        $run = $null
        $runDeadline = (Get-Date).AddSeconds($WaitForRunSeconds)
        while (-not $run) {
            $json = & gh run list --repo $Repo --commit $Commit --workflow deploy-staging.yml --limit 50 --json databaseId,headSha,status,conclusion,createdAt,event,headBranch
            if ($LASTEXITCODE -eq 0 -and $json) {
                $runs = $json | ConvertFrom-Json
                $run = @($runs | Where-Object {
                    $_.headSha -eq $Commit -and $_.event -eq 'push' -and ($RefName -eq '' -or $_.headBranch -eq $RefName)
                }) | Sort-Object createdAt -Descending | Select-Object -First 1
            }
            if ($run) { break }
            if ((Get-Date) -gt $runDeadline) { break }
            Start-Sleep -Seconds 10
        }

        if (-not $run) {
            Write-Log "no deploy-staging run appeared within $WaitForRunSeconds s; falling back to local scp deploy"
        } else {
            Write-Log ("found run {0} event={1} headBranch={2} status={3} conclusion={4}" -f $run.databaseId, $run.event, $run.headBranch, $run.status, $run.conclusion)
            $watchDeadline = (Get-Date).AddSeconds($MaxWatchSeconds)
            $cancelledByUs = $false
            while ($true) {
                $state = (& gh run view $run.databaseId --repo $Repo --json status,conclusion) | ConvertFrom-Json
                if ($state.status -eq 'completed') { break }
                if ((Get-Date) -gt $watchDeadline) {
                    Write-Log ("run {0} still {1} after {2} s; cancelling it before local fallback" -f $run.databaseId, $state.status, $MaxWatchSeconds)
                    & gh run cancel $run.databaseId --repo $Repo | Out-Null
                    $cancelledByUs = $true
                    break
                }
                Start-Sleep -Seconds 15
            }
            if ($cancelledByUs) {
                $cancelDeadline = (Get-Date).AddSeconds(60)
                while ($true) {
                    $state = (& gh run view $run.databaseId --repo $Repo --json status,conclusion) | ConvertFrom-Json
                    if ($state.status -eq 'completed') { break }
                    if ((Get-Date) -gt $cancelDeadline) {
                        Write-Log "run $($run.databaseId) did not reach completed 60 s after cancel - NOT deploying locally"
                        exit 1
                    }
                    Start-Sleep -Seconds 2
                }
            }
            $final = (& gh run view $run.databaseId --repo $Repo --json status,conclusion) | ConvertFrom-Json
            Write-Log ("run {0} finished status={1} conclusion={2}" -f $run.databaseId, $final.status, $final.conclusion)
            if ($final.conclusion -eq 'success') {
                Write-Log 'GitHub Actions deployed staging; local fallback not needed'
                exit 0
            }
            # Never race another run in the same (global) concurrency group.
            Write-Log 'waiting for any other deploy-staging run to finish before local fallback'
            $drainDeadline = (Get-Date).AddSeconds($DrainWaitSeconds)
            while ($true) {
                $activeJson = & gh run list --repo $Repo --workflow deploy-staging.yml --limit 50 --json databaseId,status
                $active = $null
                if ($LASTEXITCODE -eq 0 -and $activeJson) {
                    $active = @($activeJson | ConvertFrom-Json | Where-Object { $_.status -ne 'completed' })
                }
                if ($null -ne $active -and $active.Count -eq 0) { break }
                if ((Get-Date) -gt $drainDeadline) {
                    Write-Log "other deploy-staging runs are still active after $DrainWaitSeconds s - NOT deploying locally"
                    exit 1
                }
                if ($null -eq $active) { Write-Log 'could not list deploy-staging runs; retrying' }
                Start-Sleep -Seconds 10
            }
            Write-Log 'GitHub Actions deploy did not succeed; falling back to local scp deploy'
        }
    }

    $localLock = $null
    try {
        $localLock = Enter-LocalLock
        Invoke-LocalFallback
    } finally {
        if ($localLock) { $localLock.Dispose() }
    }
} catch {
    Write-Log "local fallback FAILED: $($_.Exception.Message)"
    $exitCode = 1
}
exit $exitCode
