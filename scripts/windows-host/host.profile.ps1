# Host profile fragment for Windows PowerShell (parity with scripts/bootstrap/templates/profile).
# Dot-source from a session or via Install-HostProfile.ps1.
# Never print secret values.

$ErrorActionPreference = "Stop"

$script:WindowsHostRoot = $PSScriptRoot
$hostBin = Join-Path $script:WindowsHostRoot "bin"
if (Test-Path -LiteralPath $hostBin) {
    $env:Path = "$hostBin;$env:Path"
}

if (-not $env:EDITOR) {
    $env:EDITOR = "notepad"
}
$env:PYTHONUTF8 = "1"

function Import-HostSecretsFile {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )
    if (-not (Test-Path -LiteralPath $Path)) {
        return
    }
    Get-Content -LiteralPath $Path -ErrorAction Stop | ForEach-Object {
        $line = $_.Trim()
        if (-not $line -or $line.StartsWith("#")) {
            return
        }
        if ($line -match '^(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$') {
            $name = $Matches[1]
            $value = $Matches[2]
            if (
                ($value.StartsWith('"') -and $value.EndsWith('"')) -or
                ($value.StartsWith("'") -and $value.EndsWith("'"))
            ) {
                $value = $value.Substring(1, $value.Length - 2)
            }
            Set-Item -Path "Env:$name" -Value $value
        }
    }
}

$secretCandidates = @(
    (Join-Path $script:WindowsHostRoot "secrets.env"),
    (Join-Path $script:WindowsHostRoot ".secrets.env"),
    (Join-Path $HOME ".secrets.env")
)
foreach ($candidate in $secretCandidates) {
    if (Test-Path -LiteralPath $candidate) {
        Import-HostSecretsFile -Path $candidate
        break
    }
}
