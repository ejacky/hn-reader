#requires -Version 7.0
<#
.SYNOPSIS
  Build the cloud server and deploy staging (h43) from the workstation with a git push.

.DESCRIPTION
  The deployment does NOT go through GitHub Actions. This script:
    1. requires a clean working tree (the deployed binary must correspond to a
       committed source state);
    2. builds server/cmd/hn-reader-cloud for linux/amd64 with
       -tags cloud -trimpath and -X main.buildSuffix=-staging.<sha7>;
    3. wraps the binary in a self-contained "deploy commit" whose tree is the
       current HEAD tree plus deploy-out/hn-reader-cloud and deploy-out/meta;
    4. pushes that commit to the bare repository on h43. The post-receive hook
       (/root/hn-reader-deploy.git/hooks/post-receive, source in
       deploy/git-hook/post-receive) verifies the binary, refreshes the deploy
       files from the same commit and runs deploy.sh (health gate + rollback).
       Hook output is printed by git; a failed deploy makes this script fail.

  Prerequisites: Go toolchain, an SSH alias `h43` that can log in as root, and
  the one-time setup on h43 described in deploy/h43-test/README.md.

.PARAMETER Remote
  Git URL of the bare deployment repository on the server.
#>
[CmdletBinding()]
param(
    [string]$Remote = 'h43:/root/hn-reader-deploy.git'
)

$ErrorActionPreference = 'Stop'

# Git for Windows bundles its own ssh, which may not see the user's `h43` SSH
# alias; the OpenSSH client shipped with Windows does. Git hands the command to
# its own sh, so the path must use forward slashes.
if (-not $env:GIT_SSH_COMMAND) {
    $winSsh = Join-Path $env:SystemRoot 'System32\OpenSSH\ssh.exe'
    if (Test-Path $winSsh) { $env:GIT_SSH_COMMAND = ($winSsh -replace '\\', '/') }
}

$root = (& git rev-parse --show-toplevel).Trim()
if ($LASTEXITCODE -ne 0 -or -not $root) { throw 'not inside a git work tree' }
Set-Location $root

$dirty = & git status --porcelain
if ($LASTEXITCODE -ne 0) { throw 'git status failed' }
if ($dirty) {
    $dirty | ForEach-Object { Write-Host "  $_" }
    throw '工作区不干净：部署必须对应一个已提交的源码状态。先 commit 或 stash。'
}

$commit = (& git rev-parse HEAD).Trim()
if ($LASTEXITCODE -ne 0) { throw 'git rev-parse HEAD failed' }
$sha7 = $commit.Substring(0, 7)
Write-Host "==> source $commit ($sha7)"

$work = Join-Path $root '.gotmp\deploy'
New-Item -ItemType Directory -Force -Path $work | Out-Null
$binary = Join-Path $work "hn-reader-cloud-$sha7"
$metaFile = Join-Path $work "meta-$sha7.txt"
Remove-Item $binary, $metaFile -Force -ErrorAction SilentlyContinue

Write-Host '==> building linux/amd64 cloud binary (go build -tags cloud)'
$saved = @{}
foreach ($k in 'CGO_ENABLED', 'GOOS', 'GOARCH') {
    $saved[$k] = [Environment]::GetEnvironmentVariable($k, 'Process')
}
Push-Location (Join-Path $root 'server')
try {
    $env:CGO_ENABLED = '0'
    $env:GOOS = 'linux'
    $env:GOARCH = 'amd64'
    & go build -tags cloud -trimpath -ldflags "-s -w -X main.buildSuffix=-staging.$sha7" -o $binary ./cmd/hn-reader-cloud
    if ($LASTEXITCODE -ne 0) { throw "go build 失败 (exit $LASTEXITCODE)" }
} finally {
    Pop-Location
    foreach ($k in 'CGO_ENABLED', 'GOOS', 'GOARCH') {
        if ($null -eq $saved[$k]) {
            Remove-Item "Env:$k" -ErrorAction SilentlyContinue
        } else {
            Set-Item "Env:$k" $saved[$k]
        }
    }
}

$size = (Get-Item $binary).Length
$sha256 = (Get-FileHash $binary -Algorithm SHA256).Hash.ToLowerInvariant()
Write-Host ("    {0:N1} MB, sha256 {1}" -f ($size / 1MB), $sha256)

[System.IO.File]::WriteAllText($metaFile, "source_commit=$commit`n", [System.Text.UTF8Encoding]::new($false))

$blob = (& git hash-object -w $binary).Trim()
if ($LASTEXITCODE -ne 0) { throw 'git hash-object failed' }
$metaBlob = (& git hash-object -w $metaFile).Trim()
if ($LASTEXITCODE -ne 0) { throw 'git hash-object failed' }

$indexFile = Join-Path $work "index-$sha7"
Remove-Item $indexFile -Force -ErrorAction SilentlyContinue
$oldIndex = [Environment]::GetEnvironmentVariable('GIT_INDEX_FILE', 'Process')
try {
    $env:GIT_INDEX_FILE = $indexFile
    & git read-tree HEAD
    if ($LASTEXITCODE -ne 0) { throw 'git read-tree failed' }
    & git update-index --add --cacheinfo "100755,$blob,deploy-out/hn-reader-cloud"
    if ($LASTEXITCODE -ne 0) { throw 'git update-index failed' }
    & git update-index --add --cacheinfo "100644,$metaBlob,deploy-out/meta"
    if ($LASTEXITCODE -ne 0) { throw 'git update-index failed' }
    $tree = (& git write-tree).Trim()
    if ($LASTEXITCODE -ne 0) { throw 'git write-tree failed' }
} finally {
    if ($null -eq $oldIndex) { Remove-Item Env:GIT_INDEX_FILE -ErrorAction SilentlyContinue } else { $env:GIT_INDEX_FILE = $oldIndex }
    Remove-Item $indexFile -Force -ErrorAction SilentlyContinue
}

$payload = (& git commit-tree $tree -m "deploy(staging): $sha7").Trim()
if ($LASTEXITCODE -ne 0 -or -not $payload) { throw 'git commit-tree failed (is git user.name / user.email configured?)' }

Write-Host "==> pushing $($payload.Substring(0, 12)) to $Remote (refs/heads/staging)"
& git push --force $Remote "${payload}:refs/heads/staging"
if ($LASTEXITCODE -ne 0) {
    throw "部署失败：git push exit $LASTEXITCODE（原因见上方 [deploy-hook] 输出）"
}
Remove-Item $binary, $metaFile -Force -ErrorAction SilentlyContinue
Write-Host '==> staging deploy succeeded'
