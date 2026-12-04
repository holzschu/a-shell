<#
.SYNOPSIS
  Thin client for the local windows-host POST /run listener.

.DESCRIPTION
  Posts a command line to http://127.0.0.1:<port>/run with X-Token and
  optional X-Cwd, matching a-Shell relay JSON {stdout,stderr,status}.
  Uses curl.exe by default (same spirit as Invoke-AShellRelay.ps1).
  Pass -UseInvokeWebRequest if curl.exe is unavailable.

.PARAMETER Command
  Command line to execute on the host via the local listener.

.PARAMETER HostAddress
  Listener address (default 127.0.0.1).

.PARAMETER Port
  Listener port (default 8767).

.PARAMETER Token
  X-Token; falls back to $env:HOST_RELAY_TOKEN then $env:RELAY_TOKEN.

.PARAMETER Cwd
  Optional X-Cwd (absolute, or relative to the listener WorkspaceRoot).

.PARAMETER Raw
  Print raw JSON instead of formatting stdout/stderr/status.

.PARAMETER UseInvokeWebRequest
  Use Invoke-WebRequest instead of curl.exe.

.EXAMPLE
  $env:HOST_RELAY_TOKEN = "..."
  .\Invoke-HostRun.ps1 -Command "echo hello"

.EXAMPLE
  .\Invoke-HostRun.ps1 -Command "echo hello" -Raw
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$Command,

    [string]$HostAddress = "127.0.0.1",

    [ValidateRange(1, 65535)]
    [int]$Port = 8767,

    [string]$Token = "",

    [string]$Cwd,

    [switch]$Raw,

    [switch]$UseInvokeWebRequest
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($Token)) {
    if (-not [string]::IsNullOrWhiteSpace($env:HOST_RELAY_TOKEN)) {
        $Token = $env:HOST_RELAY_TOKEN
    } elseif (-not [string]::IsNullOrWhiteSpace($env:RELAY_TOKEN)) {
        $Token = $env:RELAY_TOKEN
    }
}
if ([string]::IsNullOrWhiteSpace($Token)) {
    throw "Token missing. Pass -Token or set HOST_RELAY_TOKEN / RELAY_TOKEN (printed by Start-HostRelay.ps1)."
}

$url = "http://{0}:{1}/run" -f $HostAddress, $Port

function Show-RelayResult {
    param([string]$Body)
    if ($Raw) {
        Write-Output $Body
        return
    }
    try {
        $json = $Body | ConvertFrom-Json
    } catch {
        Write-Output $Body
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
}

if (-not $UseInvokeWebRequest) {
    $curlCmd = Get-Command curl.exe -ErrorAction SilentlyContinue
    if (-not $curlCmd) {
        Write-Warning "curl.exe not found; falling back to Invoke-WebRequest."
        $UseInvokeWebRequest = $true
    }
}

if ($UseInvokeWebRequest) {
    $headers = @{ "X-Token" = $Token }
    if ($Cwd) { $headers["X-Cwd"] = $Cwd }
    try {
        $resp = Invoke-WebRequest -Uri $url -Method POST -Headers $headers -Body $Command -ContentType "text/plain; charset=utf-8" -UseBasicParsing
    } catch {
        $ex = $_.Exception
        if ($ex.Response) {
            $code = [int]$ex.Response.StatusCode
            $reader = New-Object System.IO.StreamReader($ex.Response.GetResponseStream())
            $errBody = $reader.ReadToEnd()
            $reader.Close()
            Write-Error ("HTTP {0}: {1}" -f $code, $errBody.Trim())
        }
        throw
    }
    Show-RelayResult -Body $resp.Content
    return
}

$curl = (Get-Command curl.exe).Source
$args = @(
    "-sS",
    "-X", "POST",
    "-H", "X-Token: $Token",
    "--data-binary", $Command,
    "--fail-with-body",
    $url
)
if ($Cwd) {
    $args = @("-H", "X-Cwd: $Cwd") + $args
}

Write-Verbose ("Running: {0} {1}" -f $curl, ($args -join " "))
$stdout = & $curl @args
$exit = $LASTEXITCODE
if ($exit -ne 0) {
    if ($stdout) { Write-Error $stdout }
    throw "curl.exe failed with exit code $exit (is Start-HostRelay.ps1 listening on ${url}?)."
}
Show-RelayResult -Body $stdout
