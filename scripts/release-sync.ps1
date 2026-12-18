#requires -Version 7.0
<#
.SYNOPSIS
  Mirror the published GitHub Release assets into this workstation's
  artifacts/v<version>/ cache.

.DESCRIPTION
  Started in the background by .githooks/pre-push when a v* tag is pushed (the
  Release may only be published later from the GitHub UI) or run manually.

  It waits for the Release to be published and for all three release assets to
  exist:
    HNReader-Setup-<version>.exe
    HNReader-extension-<version>.zip
    SHA256SUMS
  then downloads them into a temporary directory, verifies both artefacts
  against SHA256SUMS, and moves the verified directory to artifacts/v<version>/.
  Re-running is idempotent: a destination that already verifies is left alone.

  artifacts/ is gitignored; this is a local cache only. GitHub-hosted Actions
  runners cannot write to this machine, hence the local watcher.

.PARAMETER Tag
  Release tag, e.g. v1.3.6.

.PARAMETER Once
  Check/sync once and exit instead of polling (manual backfill / tests).

.PARAMETER PollSeconds
  Poll interval while waiting (default 15).

.PARAMETER MaxWaitSeconds
  Give up after this many seconds in watcher mode (default 86400 = 24h).

.NOTES
  Log: <repo>/.gotmp/release-sync.log
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Tag,
    [switch]$Once,
    [string]$Repo = 'ejacky/hn-reader',
    [int]$PollSeconds = 15,
    [int]$MaxWaitSeconds = 86400
)

$ErrorActionPreference = 'Stop'

if ($Tag -notmatch '^v\d+\.\d+\.\d+$') { throw "tag must look like vX.Y.Z, got '$Tag'" }
$Version = $Tag.Substring(1)
if ($PollSeconds -lt 1) { throw 'PollSeconds must be >= 1' }
if ($MaxWaitSeconds -lt 0) { throw 'MaxWaitSeconds must be >= 0' }

$root = Split-Path -Parent $PSScriptRoot
$logDir = Join-Path $root '.gotmp'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$logFile = Join-Path $logDir 'release-sync.log'
$artifactsDir = Join-Path $root 'artifacts'
$destDir = Join-Path $artifactsDir $Tag

$exeName = "HNReader-Setup-$Version.exe"
$zipName = "HNReader-extension-$Version.zip"
$sumsName = 'SHA256SUMS'
$assetNames = @($exeName, $zipName, $sumsName)

function Write-Log([string]$Message) {
    $line = '[{0}] [release-sync {1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Tag, $Message
    Write-Host $line
    try { Add-Content -LiteralPath $logFile -Value $line -Encoding utf8 } catch { }
}

# One sync per tag at a time. The OS releases the lock when the process exits,
# so a stale lock file is harmless.
function Enter-SyncLock {
    $lockPath = Join-Path $logDir "release-sync-$Tag.lock"
    $deadline = (Get-Date).AddSeconds(5)
    while ($true) {
        try {
            return [System.IO.File]::Open($lockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        } catch [System.IO.IOException] {
            if ((Get-Date) -gt $deadline) { return $null }
            Start-Sleep -Milliseconds 250
        }
    }
}

# Returns $null when the Release and all three assets are ready, else a reason.
function Get-NotReadyReason {
    $raw = & gh release view $Tag --repo $Repo --json isDraft,isPrerelease,assets,publishedAt 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $raw) {
        return "release $Tag is not published yet"
    }
    try { $rel = ($raw -join "`n") | ConvertFrom-Json } catch { return "release JSON could not be parsed" }
    if ($rel.isDraft) { return 'release is still a draft' }
    $missing = @()
    foreach ($name in $assetNames) {
        $asset = @($rel.assets | Where-Object { $_.name -eq $name })
        if ($asset.Count -eq 0) { $missing += $name }
        elseif ([int64]$asset[0].size -le 0) { $missing += "$name (empty)" }
    }
    if ($missing.Count -gt 0) { return "assets not uploaded yet: $($missing -join ', ')" }
    return $null
}

# Verifies exe/zip against SHA256SUMS in $dir; throws on any missing file or
# checksum mismatch.
function Assert-ReleaseFiles([string]$dir) {
    foreach ($name in $assetNames) {
        $p = Join-Path $dir $name
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { throw "missing $name in $dir" }
        if ((Get-Item -LiteralPath $p).Length -le 0) { throw "empty $name in $dir" }
    }
    $sumsPath = Join-Path $dir $sumsName
    $expected = @{}
    foreach ($line in Get-Content -LiteralPath $sumsPath) {
        if ($line -match '^\s*([0-9a-fA-F]{64})\s+\*?(.+?)\s*$') {
            $expected[$Matches[2].Trim()] = $Matches[1].ToLowerInvariant()
        }
    }
    foreach ($name in @($exeName, $zipName)) {
        if (-not $expected.ContainsKey($name)) { throw "SHA256SUMS has no entry for $name" }
        $actual = (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $dir $name)).Hash.ToLowerInvariant()
        if ($actual -ne $expected[$name]) {
            throw "sha256 mismatch for ${name}: got $actual, expected $($expected[$name])"
        }
    }
}

function Test-DirSynced([string]$dir) {
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { return $false }
    try { Assert-ReleaseFiles $dir; return $true } catch { return $false }
}

$lock = $null
try {
    $lock = Enter-SyncLock
    if (-not $lock) {
        Write-Log 'another release-sync for this tag is already running; skipping'
        exit 0
    }

    # Already synced and valid: nothing to do (also works in -Once mode).
    if (Test-DirSynced $destDir) {
        Write-Log "already synced and verified: artifacts/$Tag"
        exit 0
    }

    $deadline = (Get-Date).AddSeconds($MaxWaitSeconds)
    $nextWaitLog = Get-Date
    $attempt = 0
    while ($true) {
        $reason = $null
        try {
            $reason = Get-NotReadyReason
            if (-not $reason) {
                $attempt++
                $tmp = Join-Path $logDir "release-sync-download-$Tag-$PID"
                if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force }
                New-Item -ItemType Directory -Force -Path $tmp | Out-Null
                try {
                    $patArgs = @()
                    foreach ($name in $assetNames) { $patArgs += @('--pattern', $name) }
                    Write-Log "downloading $Tag assets (attempt $attempt) into $tmp"
                    $null = & gh release download $Tag --repo $Repo --dir $tmp --clobber @patArgs 2>&1
                    if ($LASTEXITCODE -ne 0) { throw "gh release download failed (exit $LASTEXITCODE)" }
                    Assert-ReleaseFiles $tmp
                    New-Item -ItemType Directory -Force -Path $artifactsDir | Out-Null
                    if (Test-Path -LiteralPath $destDir) { Remove-Item -LiteralPath $destDir -Recurse -Force }
                    Move-Item -LiteralPath $tmp -Destination $destDir
                    $exeHash = (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $destDir $exeName)).Hash.ToLowerInvariant()
                    $zipHash = (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $destDir $zipName)).Hash.ToLowerInvariant()
                    Write-Log "synced artifacts/$Tag ($exeName sha256 $exeHash; $zipName sha256 $zipHash)"
                    exit 0
                } catch {
                    $reason = "attempt $attempt failed: $($_.Exception.Message)"
                    Write-Log $reason
                }
            }
        } catch {
            $reason = "check failed: $($_.Exception.Message)"
        }

        if ($Once) {
            Write-Log "not synced: $reason"
            exit 1
        }
        if ((Get-Date) -ge $deadline) {
            Write-Log "gave up after $MaxWaitSeconds s: $reason"
            exit 1
        }
        if ((Get-Date) -ge $nextWaitLog) {
            Write-Log "waiting for ${Tag}: $reason"
            $nextWaitLog = (Get-Date).AddMinutes(5)
        }
        Start-Sleep -Seconds $PollSeconds
    }
} catch {
    Write-Log "FAILED: $($_.Exception.Message)"
    exit 1
} finally {
    if ($lock) { $lock.Dispose() }
}
