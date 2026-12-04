<#
.SYNOPSIS
  Install or refresh the Windows host profile fragment for a-Shell parity scripts.

.DESCRIPTION
  Ensures scripts/windows-host/bin exists, copies secrets.env.example if no
  secrets.env is present (placeholders only — fill locally, never commit),
  and optionally appends a one-line dot-source of host.profile.ps1 to the
  current user's PowerShell profile.

.PARAMETER SkipProfileDotSource
  Do not modify $PROFILE; only prepare bin + secrets example.

.EXAMPLE
  .\Install-HostProfile.ps1
#>
[CmdletBinding()]
param(
    [switch]$SkipProfileDotSource
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$root = $PSScriptRoot
$bin = Join-Path $root "bin"
New-Item -ItemType Directory -Force -Path $bin | Out-Null

$example = Join-Path $root "secrets.env.example"
$secrets = Join-Path $root "secrets.env"
if ((Test-Path -LiteralPath $example) -and -not (Test-Path -LiteralPath $secrets)) {
    Write-Host "No secrets.env yet. Copy secrets.env.example → secrets.env and fill placeholders locally (gitignored)."
}

$hostProfile = Join-Path $root "host.profile.ps1"
if (-not (Test-Path -LiteralPath $hostProfile)) {
    throw "Missing host.profile.ps1 at $hostProfile"
}

if (-not $SkipProfileDotSource) {
    $profilePath = $PROFILE.CurrentUserCurrentHost
    $profileDir = Split-Path -Parent $profilePath
    if ($profileDir -and -not (Test-Path -LiteralPath $profileDir)) {
        New-Item -ItemType Directory -Force -Path $profileDir | Out-Null
    }
    if (-not (Test-Path -LiteralPath $profilePath)) {
        New-Item -ItemType File -Force -Path $profilePath | Out-Null
    }
    $marker = "# ASHELL_WINDOWS_HOST_PROFILE"
    $dot = ". `"$hostProfile`""
    $existing = Get-Content -LiteralPath $profilePath -Raw -ErrorAction SilentlyContinue
    if (-not $existing) { $existing = "" }
    if ($existing -notmatch [regex]::Escape($marker)) {
        Add-Content -LiteralPath $profilePath -Value "`r`n$marker`r`n$dot`r`n"
        Write-Host "Appended host.profile.ps1 to $profilePath"
    } else {
        Write-Host "Profile already references windows-host ($profilePath)"
    }
}

Write-Host "Host root: $root"
Write-Host "Dot-source now: . `"$hostProfile`""
Write-Host "Then: .\Invoke-RunTask.ps1 json-demo"
