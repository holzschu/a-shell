<#
.SYNOPSIS
  Run a command on an iPhone/iPad through a-Shell's HTTPS relay from Windows.

.DESCRIPTION
  Posts a single command line to https://relay.local:<port>/run using curl.exe.
  Requires a-Shell running in the foreground with relay enabled and bound for LAN.

.PARAMETER Command
  Command line to execute in a-Shell (non-interactive).

.PARAMETER HostAddress
  IPv4/IPv6 address of the iPhone on the LAN.

.PARAMETER Port
  Relay port. Default 8765 (full a-Shell). Use 8766 for a-Shell mini / noPython.

.PARAMETER CertPath
  Path to .relay-cert.pem copied from a-Shell Documents.

.PARAMETER Token
  Relay token (X-Token). Falls back to $env:RELAY_TOKEN.

.PARAMETER Cwd
  Optional working directory (X-Cwd). Relative paths are under Documents.

.PARAMETER ClientCert
  Optional client certificate PEM when mutualTLS is enabled.

.PARAMETER ClientKey
  Optional client private key PEM when mutualTLS is enabled.

.PARAMETER Raw
  Print the raw JSON response instead of formatting stdout/stderr/status.

.EXAMPLE
  .\Invoke-AShellRelay.ps1 -HostAddress 192.168.1.20 -Command "echo hello"

.EXAMPLE
  $env:RELAY_TOKEN = "..."
  .\Invoke-AShellRelay.ps1 -HostAddress 192.168.1.20 -Port 8766 -Command "pwd" -CertPath .\.relay-cert.pem
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$Command,

    [Parameter(Mandatory = $true)]
    [string]$HostAddress,

    [ValidateRange(1, 65535)]
    [int]$Port = 8765,

    [string]$CertPath = ".\.relay-cert.pem",

    [string]$Token = $env:RELAY_TOKEN,

    [string]$Cwd,

    [string]$ClientCert,

    [string]$ClientKey,

    [switch]$Raw
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Resolve-CurlExe {
    $cmd = Get-Command curl.exe -ErrorAction SilentlyContinue
    if (-not $cmd) {
        throw "curl.exe not found. Install curl or use Windows 10/11 where curl.exe is built in. Do not use the PowerShell curl alias."
    }
    return $cmd.Source
}

if ([string]::IsNullOrWhiteSpace($Token)) {
    throw "Token missing. Pass -Token or set environment variable RELAY_TOKEN (from 'relay tokens' / 'relay status' on the phone)."
}

if (-not (Test-Path -LiteralPath $CertPath)) {
    throw "Certificate not found: $CertPath. Copy .relay-cert.pem from a-Shell Documents via Apple Devices / iTunes File Sharing."
}

$curl = Resolve-CurlExe
$resolve = "relay.local:${Port}:${HostAddress}"
$url = "https://relay.local:${Port}/run"

$args = @(
    "--cacert", $CertPath,
    "--resolve", $resolve,
    "-H", "X-Token: $Token",
    "--data-binary", $Command,
    "--silent",
    "--show-error",
    "--fail-with-body",
    $url
)

if ($Cwd) {
    $args = @("-H", "X-Cwd: $Cwd") + $args
}

if ($ClientCert -or $ClientKey) {
    if (-not $ClientCert -or -not $ClientKey) {
        throw "When using mutual TLS, pass both -ClientCert and -ClientKey."
    }
    if (-not (Test-Path -LiteralPath $ClientCert)) { throw "Client cert not found: $ClientCert" }
    if (-not (Test-Path -LiteralPath $ClientKey)) { throw "Client key not found: $ClientKey" }
    $args = @("--cert", $ClientCert, "--key", $ClientKey) + $args
}

Write-Verbose ("Running: {0} {1}" -f $curl, ($args -join " "))

$stdout = & $curl @args
$exit = $LASTEXITCODE
if ($exit -ne 0) {
    if ($stdout) { Write-Error $stdout }
    throw "curl.exe failed with exit code $exit (check Wi-Fi, PHONE_IP, port, token, and that a-Shell is open with relay on)."
}

if ($Raw) {
    $stdout
    return
}

try {
    $json = $stdout | ConvertFrom-Json
} catch {
    Write-Output $stdout
    throw "Response was not JSON. Raw body printed above."
}

if ($null -ne $json.stdout -and $json.stdout.Length -gt 0) {
    Write-Output $json.stdout.TrimEnd("`r", "`n")
}
if ($null -ne $json.stderr -and $json.stderr.Length -gt 0) {
    [Console]::Error.WriteLine($json.stderr.TrimEnd("`r", "`n"))
}

$status = 0
if ($null -ne $json.status) { $status = [int]$json.status }
if ($status -ne 0) {
    exit $status
}
