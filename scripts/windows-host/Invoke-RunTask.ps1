<#
.SYNOPSIS
  Windows host run-task (bootstrap parity) with dual -Target Local|Phone.

.DESCRIPTION
  Local: run demo/json-demo/secrets-smoke/health/sh on this Windows machine.
  Phone: map the same task names to a-Shell via scripts/windows-relay/Invoke-AShellRelay.ps1.

  JSON tasks emit one stdout line starting with '{' (stderr discarded for
  json-demo / secrets-smoke), matching scripts/bootstrap/run-task.sh.

.PARAMETER Task
  Task name: demo | json-demo | secrets-smoke | health | sh

.PARAMETER Target
  Local (default) or Phone (G8 relay).

.PARAMETER Command
  Extra args for task sh (Local) or optional override command for Phone.

.PARAMETER HostAddress
  Required for -Target Phone (iPhone LAN IP).

.PARAMETER Port
  Relay port (default 8765).

.PARAMETER CertPath
  Path to .relay-cert.pem for Phone target.

.PARAMETER Token
  Relay token; falls back to $env:RELAY_TOKEN.

.PARAMETER Cwd
  Optional X-Cwd for Phone target.

.PARAMETER ClientCert
  Optional mTLS client cert PEM.

.PARAMETER ClientKey
  Optional mTLS client key PEM.

.PARAMETER Raw
  For Phone: pass -Raw through to Invoke-AShellRelay.

.PARAMETER SkipProfile
  Do not auto-load host.profile.ps1 before Local tasks.

.EXAMPLE
  .\Invoke-RunTask.ps1 json-demo

.EXAMPLE
  .\Invoke-RunTask.ps1 sh 'echo hello'

.EXAMPLE
  .\Invoke-RunTask.ps1 -Target Phone -HostAddress 192.168.1.20 demo
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet("demo", "json-demo", "echo-json", "secrets-smoke", "health", "sh", "shell")]
    [string]$Task = "demo",

    [Parameter(Position = 1, ValueFromRemainingArguments = $true)]
    [string[]]$Command = @(),

    [ValidateSet("Local", "Phone")]
    [string]$Target = "Local",

    [string]$HostAddress,

    [ValidateRange(1, 65535)]
    [int]$Port = 8765,

    [string]$CertPath = "",

    [string]$Token = $env:RELAY_TOKEN,

    [string]$Cwd,

    [string]$ClientCert,

    [string]$ClientKey,

    [switch]$Raw,

    [switch]$SkipProfile
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$root = $PSScriptRoot
$relayInvoke = Join-Path (Split-Path $root -Parent) "windows-relay\Invoke-AShellRelay.ps1"

function Import-HostProfileIfNeeded {
    if ($SkipProfile) { return }
    $profilePs1 = Join-Path $root "host.profile.ps1"
    if (Test-Path -LiteralPath $profilePs1) {
        . $profilePs1
    }
}

function Get-CommandText {
    if ($null -eq $Command -or $Command.Count -eq 0) {
        return ""
    }
    return ($Command -join " ").Trim()
}

function Invoke-PhoneRelay {
    param([Parameter(Mandatory = $true)][string]$RelayCommand)

    if (-not (Test-Path -LiteralPath $relayInvoke)) {
        throw "Invoke-AShellRelay.ps1 not found at $relayInvoke"
    }
    if ([string]::IsNullOrWhiteSpace($HostAddress)) {
        throw "Phone target requires -HostAddress (iPhone LAN IP)."
    }
    if ([string]::IsNullOrWhiteSpace($CertPath)) {
        $CertPath = Join-Path (Split-Path $relayInvoke -Parent) ".relay-cert.pem"
        if (-not (Test-Path -LiteralPath $CertPath)) {
            $CertPath = ".\.relay-cert.pem"
        }
    }

    $splat = @{
        Command     = $RelayCommand
        HostAddress = $HostAddress
        Port        = $Port
        CertPath    = $CertPath
        Token       = $Token
    }
    if ($Cwd) { $splat.Cwd = $Cwd }
    if ($ClientCert) { $splat.ClientCert = $ClientCert }
    if ($ClientKey) { $splat.ClientKey = $ClientKey }
    if ($Raw) { $splat.Raw = $true }

    & $relayInvoke @splat
    exit $LASTEXITCODE
}

function Get-PhoneTaskCommand {
    param([string]$Name, [string]$Extra)

    switch ($Name) {
        "demo" { return "run-task demo" }
        "json-demo" { return "run-task json-demo" }
        "echo-json" { return "run-task json-demo" }
        "secrets-smoke" { return "run-task secrets-smoke" }
        "health" { return "run-task health" }
        { $_ -in @("sh", "shell") } {
            if ([string]::IsNullOrWhiteSpace($Extra)) {
                throw "Phone sh requires a command, e.g. -Target Phone … sh 'echo hello'"
            }
            # Prefer bootstrap run-task when present; fall back to sh -c.
            $escaped = $Extra -replace "'", "'\''"
            return "run-task sh '$escaped'"
        }
        default { throw "Unknown task for Phone: $Name" }
    }
}

function Invoke-LocalTask {
    param([string]$Name)

    Import-HostProfileIfNeeded
    $extra = Get-CommandText
    # Exit code via script scope — do not `return` codes through the pipeline
    # (that would capture Write-Output and hide task stdout).
    $script:TaskExitCode = 0

    switch ($Name) {
        "demo" {
            Write-Output "a-Shell windows-host demo OK"
        }
        { $_ -in @("json-demo", "echo-json") } {
            $payload = [ordered]@{
                ok     = $true
                task   = "json-demo"
                source = "windows-host"
                ts     = (Get-Date).ToUniversalTime().ToString("o")
                ps     = $PSVersionTable.PSVersion.ToString()
                home   = $HOME
            }
            if ($extra) {
                $payload["argv"] = @($Command)
            }
            Write-Output ($payload | ConvertTo-Json -Compress -Depth 8)
        }
        "secrets-smoke" {
            $known = @(
                "TELEGRAM_TOKEN",
                "OPENAI_API_KEY",
                "GITHUB_TOKEN",
                "RELAY_TOKEN"
            )
            $keyMap = [ordered]@{}
            foreach ($k in $known) {
                $val = [Environment]::GetEnvironmentVariable($k)
                $keyMap[$k] = -not [string]::IsNullOrWhiteSpace($val)
            }
            $any = @($keyMap.Values | Where-Object { $_ }).Count -gt 0
            $payload = [ordered]@{
                ok                = $true
                task              = "secrets-smoke"
                keys              = $keyMap
                any_present       = $any
                secrets_file_hint = "scripts/windows-host/secrets.env (gitignored; never commit values)"
            }
            Write-Output ($payload | ConvertTo-Json -Compress -Depth 8)
        }
        "health" {
            Write-Output "=== windows-host healthcheck ==="
            Write-Output ("HOME={0}" -f $HOME)
            Write-Output ("ROOT={0}" -f $root)
            $healthFail = 0

            if (Get-Command powershell.exe -ErrorAction SilentlyContinue) {
                Write-Output "OK   powershell"
            } else {
                Write-Output "MISS powershell"
                $healthFail = 1
            }
            if (Get-Command curl.exe -ErrorAction SilentlyContinue) {
                Write-Output "OK   curl.exe"
            } else {
                Write-Output "MISS curl.exe"
                $healthFail = 1
            }
            if (Get-Command git.exe -ErrorAction SilentlyContinue) {
                Write-Output "OK   git"
            } else {
                Write-Output "INFO git not on PATH"
            }
            if ((Get-Command python.exe -ErrorAction SilentlyContinue) -or (Get-Command python3.exe -ErrorAction SilentlyContinue)) {
                Write-Output "OK   python"
            } else {
                Write-Output "INFO python not on PATH (optional for Local json helpers)"
            }
            $profilePs1 = Join-Path $root "host.profile.ps1"
            if (Test-Path -LiteralPath $profilePs1) {
                Write-Output "OK   host.profile.ps1"
            } else {
                Write-Output "MISS host.profile.ps1"
                $healthFail = 1
            }
            $example = Join-Path $root "secrets.env.example"
            if (Test-Path -LiteralPath $example) {
                Write-Output "OK   secrets.env.example"
            } else {
                Write-Output "INFO secrets.env.example missing"
            }
            $secrets = Join-Path $root "secrets.env"
            if (Test-Path -LiteralPath $secrets) {
                Write-Output "OK   secrets.env present"
            } else {
                Write-Output "INFO secrets.env not created yet (optional)"
            }
            $relay = Join-Path (Split-Path $root -Parent) "windows-relay\Invoke-AShellRelay.ps1"
            if (Test-Path -LiteralPath $relay) {
                Write-Output "OK   windows-relay Invoke-AShellRelay.ps1"
            } else {
                Write-Output "INFO windows-relay missing (Phone target)"
            }

            if ($healthFail -eq 0) {
                Write-Output "READY windows-host"
            } else {
                Write-Output "NOT READY windows-host"
                $script:TaskExitCode = 1
            }
        }
        { $_ -in @("sh", "shell") } {
            if ([string]::IsNullOrWhiteSpace($extra)) {
                Write-Output (@{ ok = $false; error = "empty command" } | ConvertTo-Json -Compress)
                $script:TaskExitCode = 2
                return
            }
            # Run via cmd.exe /c for a simple sh-like string.
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = "cmd.exe"
            $psi.Arguments = "/c $extra"
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $p = [System.Diagnostics.Process]::Start($psi)
            $out = $p.StandardOutput.ReadToEnd()
            $err = $p.StandardError.ReadToEnd()
            $p.WaitForExit()
            if ($out) { Write-Output ($out.TrimEnd("`r", "`n")) }
            if ($err) { [Console]::Error.WriteLine($err.TrimEnd("`r", "`n")) }
            $script:TaskExitCode = $p.ExitCode
        }
        default {
            Write-Error "unknown task: $Name"
            $script:TaskExitCode = 2
        }
    }
}

if ($Task -eq "echo-json") { $Task = "json-demo" }
if ($Task -eq "shell") { $Task = "sh" }

if ($Target -eq "Phone") {
    $phoneCmd = Get-PhoneTaskCommand -Name $Task -Extra (Get-CommandText)
    Invoke-PhoneRelay -RelayCommand $phoneCmd
}

$script:TaskExitCode = 0
Invoke-LocalTask -Name $Task
exit $script:TaskExitCode
