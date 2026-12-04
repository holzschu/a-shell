<#
.SYNOPSIS
  Local HTTP listener mirroring a-Shell relay POST /run for Windows host execution.

.DESCRIPTION
  Listens for POST /run with X-Token (required) and optional X-Cwd.
  Body is a UTF-8 command line. Successful runs return HTTP 200 + JSON
  {stdout,stderr,status} (nonzero command status still 200), matching
  phone Relay.swift / tests/relay.sh.

  Default bind is loopback 127.0.0.1 over HTTP. LAN bind is off by default
  and requires -AllowLan (anyone with the token can run host commands).
  This is not a port of ios_system; commands run via cmd.exe /c.

.PARAMETER Port
  Listen port (default 8767 — avoids colliding with phone 8765/8766).

.PARAMETER BindAddress
  IP to bind. Default 127.0.0.1. With -AllowLan you may use 0.0.0.0.

.PARAMETER AllowLan
  Explicit opt-in to bind beyond loopback. Off by default.

.PARAMETER Token
  Required X-Token value. Falls back to $env:HOST_RELAY_TOKEN, then
  $env:RELAY_TOKEN. If still empty, a disposable token is generated and
  printed once (never written to disk unless -PersistTokenFile).

.PARAMETER PersistTokenFile
  Optional path to write the token for local reuse (gitignored pattern).
  Prefer env vars; do not commit this file.

.PARAMETER MaxQueue
  Max concurrent /run jobs (default 8; excess → HTTP 503).

.PARAMETER WorkspaceRoot
  Base for relative X-Cwd (default: this script directory).

.EXAMPLE
  .\Start-HostRelay.ps1
  # another terminal:
  .\Invoke-HostRun.ps1 -Command "echo hello"

.EXAMPLE
  $env:HOST_RELAY_TOKEN = "dev-only"
  .\Start-HostRelay.ps1 -Port 8767
#>
[CmdletBinding()]
param(
    [ValidateRange(1, 65535)]
    [int]$Port = 8767,

    [string]$BindAddress = "127.0.0.1",

    [switch]$AllowLan,

    [string]$Token = "",

    [string]$PersistTokenFile = "",

    [ValidateRange(1, 32)]
    [int]$MaxQueue = 8,

    [string]$WorkspaceRoot = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($WorkspaceRoot)) {
    if (-not [string]::IsNullOrWhiteSpace($PSScriptRoot)) {
        $WorkspaceRoot = $PSScriptRoot
    } elseif ($MyInvocation.MyCommand.Path) {
        $WorkspaceRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
    } else {
        $WorkspaceRoot = (Get-Location).Path
    }
}

$script:OutputLimitBytes = 8 * 1024 * 1024
$script:BodyLimitBytes = 1 * 1024 * 1024
$script:HeaderLimitBytes = 16 * 1024
$script:OutputLimitMessage = "relay: command output exceeded 8 MiB; redirect output to a file.`n"
$script:Active = 0
$script:ActiveLock = New-Object object
$script:StopRequested = $false

function Test-IsLoopbackAddress {
    param([string]$Address)
    if ([string]::IsNullOrWhiteSpace($Address)) { return $false }
    $a = $Address.Trim().ToLowerInvariant()
    return ($a -eq "127.0.0.1" -or $a -eq "::1" -or $a -eq "localhost")
}

function Get-OrCreateToken {
    if (-not [string]::IsNullOrWhiteSpace($Token)) { return $Token.Trim() }
    if (-not [string]::IsNullOrWhiteSpace($env:HOST_RELAY_TOKEN)) { return $env:HOST_RELAY_TOKEN.Trim() }
    if (-not [string]::IsNullOrWhiteSpace($env:RELAY_TOKEN)) { return $env:RELAY_TOKEN.Trim() }

    $bytes = New-Object byte[] 24
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $rng.GetBytes($bytes)
    } finally {
        $rng.Dispose()
    }
    return ([Convert]::ToBase64String($bytes) -replace '[+/=]', 'x')
}

function Test-TokenMatch {
    param(
        [string]$Expected,
        [string]$Provided
    )
    if ($null -eq $Expected) { $Expected = "" }
    if ($null -eq $Provided) { $Provided = "" }
    $eb = [System.Text.Encoding]::UTF8.GetBytes($Expected)
    $pb = [System.Text.Encoding]::UTF8.GetBytes($Provided)
    $len = [Math]::Max($eb.Length, $pb.Length)
    $diff = $eb.Length -bxor $pb.Length
    for ($i = 0; $i -lt $len; $i++) {
        $a = if ($i -lt $eb.Length) { $eb[$i] } else { 0 }
        $b = if ($i -lt $pb.Length) { $pb[$i] } else { 0 }
        $diff = $diff -bor ($a -bxor $b)
    }
    return $diff -eq 0
}

function Resolve-CwdPath {
    param([string]$CwdHeader)
    if ([string]::IsNullOrWhiteSpace($CwdHeader)) {
        return $WorkspaceRoot
    }
    $decoded = [Uri]::UnescapeDataString($CwdHeader.Trim())
    if ($decoded.IndexOf([char]0) -ge 0) {
        throw "invalid X-Cwd"
    }
    if ([System.IO.Path]::IsPathRooted($decoded)) {
        $full = [System.IO.Path]::GetFullPath($decoded)
    } else {
        $full = [System.IO.Path]::GetFullPath((Join-Path $WorkspaceRoot $decoded))
    }
    if (-not (Test-Path -LiteralPath $full -PathType Container)) {
        throw "X-Cwd is not a directory"
    }
    return $full
}

function Read-FileUtf8Limited {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][long]$LimitBytes
    )
    if (-not (Test-Path -LiteralPath $Path)) {
        return @{ Exceeded = $false; Text = "" }
    }
    $info = Get-Item -LiteralPath $Path
    if ($info.Length -gt $LimitBytes) {
        return @{ Exceeded = $true; Text = "" }
    }
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    if ($bytes.LongLength -gt $LimitBytes) {
        return @{ Exceeded = $true; Text = "" }
    }
    $text = [System.Text.Encoding]::UTF8.GetString($bytes)
    $text = $text -replace "`r`n", "`n" -replace "`r", "`n"
    return @{ Exceeded = $false; Text = $text }
}

function Invoke-HostCommand {
    param(
        [Parameter(Mandatory = $true)][string]$CommandLine,
        [Parameter(Mandatory = $true)][string]$WorkingDirectory
    )

    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("host-relay-" + [guid]::NewGuid().ToString("n"))
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    $outFile = Join-Path $tmp "stdout.txt"
    $errFile = Join-Path $tmp "stderr.txt"

    try {
        # Use ProcessStartInfo (not Start-Process ArgumentList): the latter
        # re-quotes and makes `echo hello` emit a trailing space on Windows.
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = "cmd.exe"
        $psi.Arguments = "/c $CommandLine"
        $psi.WorkingDirectory = $WorkingDirectory
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true

        $p = New-Object System.Diagnostics.Process
        $p.StartInfo = $psi
        [void]$p.Start()

        $outWrite = [System.IO.File]::Create($outFile)
        $errWrite = [System.IO.File]::Create($errFile)
        try {
            $outCopy = $p.StandardOutput.BaseStream.CopyToAsync($outWrite)
            $errCopy = $p.StandardError.BaseStream.CopyToAsync($errWrite)
            $p.WaitForExit()
            $outCopy.Wait()
            $errCopy.Wait()
        } finally {
            $outWrite.Dispose()
            $errWrite.Dispose()
        }

        # Soft size check after capture (kill-path for live overflow is best-effort).
        $out = Read-FileUtf8Limited -Path $outFile -LimitBytes $script:OutputLimitBytes
        $err = Read-FileUtf8Limited -Path $errFile -LimitBytes $script:OutputLimitBytes
        if ($out.Exceeded -or $err.Exceeded) {
            return @{
                Exceeded = $true
                Stdout   = ""
                Stderr   = ""
                Status   = [int]$p.ExitCode
            }
        }
        return @{
            Exceeded = $false
            Stdout   = [string]$out.Text
            Stderr   = [string]$err.Text
            Status   = [int]$p.ExitCode
        }
    } finally {
        try { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    }
}

function Send-PlainResponse {
    param(
        [Parameter(Mandatory = $true)][System.Net.HttpListenerResponse]$Response,
        [Parameter(Mandatory = $true)][int]$StatusCode,
        [Parameter(Mandatory = $true)][string]$Text
    )
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
    $Response.StatusCode = $StatusCode
    $Response.ContentType = "text/plain; charset=utf-8"
    $Response.ContentLength64 = $bytes.LongLength
    $Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $Response.OutputStream.Close()
}

function Send-JsonResult {
    param(
        [Parameter(Mandatory = $true)][System.Net.HttpListenerResponse]$Response,
        [Parameter(Mandatory = $true)]$Result
    )
    $payload = [ordered]@{
        stdout = [string]$Result.Stdout
        stderr = [string]$Result.Stderr
        status = [int]$Result.Status
    }
    $json = ($payload | ConvertTo-Json -Compress -Depth 5)
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $Response.StatusCode = 200
    $Response.ContentType = "application/json"
    $Response.ContentLength64 = $bytes.LongLength
    $Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $Response.OutputStream.Close()
}

function Get-PendingCount {
    [System.Threading.Monitor]::Enter($script:ActiveLock)
    try {
        return [int]$script:Active
    } finally {
        [System.Threading.Monitor]::Exit($script:ActiveLock)
    }
}

# --- validate bind / LAN policy ---
if (-not $AllowLan) {
    if (-not (Test-IsLoopbackAddress $BindAddress)) {
        throw "Default auth model is loopback-only. Pass -AllowLan to bind '$BindAddress' (anyone with the token can run host commands). Prefer 127.0.0.1."
    }
} else {
    if (Test-IsLoopbackAddress $BindAddress) {
        Write-Warning "-AllowLan set but BindAddress is still loopback ($BindAddress). Use -BindAddress 0.0.0.0 for LAN."
    } else {
        Write-Warning "LAN bind enabled ($BindAddress). Token holders on the network can execute commands on this Windows host. Use only on trusted networks; stop the listener when done."
    }
}

$script:AuthToken = Get-OrCreateToken
if ($PersistTokenFile) {
    $dir = Split-Path -Parent $PersistTokenFile
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    Set-Content -LiteralPath $PersistTokenFile -Value $script:AuthToken -Encoding ASCII -NoNewline
    Write-Host "Token written to $PersistTokenFile (gitignored — do not commit)."
}

if (-not (Test-Path -LiteralPath $WorkspaceRoot -PathType Container)) {
    throw "WorkspaceRoot is not a directory: $WorkspaceRoot"
}

$prefix = "http://{0}:{1}/" -f $BindAddress, $Port
$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add($prefix)

try {
    $listener.Start()
} catch {
    Write-Error @"
Failed to start HttpListener on $prefix
$($_.Exception.Message)

If access is denied, reserve the URL (once, elevated PowerShell):
  netsh http add urlacl url=$prefix user=$env:USERNAME

Then re-run .\Start-HostRelay.ps1
"@
    exit 1
}

Write-Host "windows-host relay listening on $prefix"
Write-Host "Auth: X-Token required; bind=$BindAddress; AllowLan=$([bool]$AllowLan)"
Write-Host "POST /run  body=command line  optional X-Cwd  → JSON {stdout,stderr,status}"
Write-Host "Token (also HOST_RELAY_TOKEN / RELAY_TOKEN): $script:AuthToken"
Write-Host "Stop with Ctrl+C"

$env:HOST_RELAY_TOKEN = $script:AuthToken

try {
    while ($listener.IsListening -and -not $script:StopRequested) {
        $context = $null
        try {
            $async = $listener.BeginGetContext($null, $null)
            while (-not $async.AsyncWaitHandle.WaitOne(500)) {
                if ($script:StopRequested) { break }
            }
            if ($script:StopRequested) { break }
            $context = $listener.EndGetContext($async)
        } catch {
            if ($script:StopRequested -or -not $listener.IsListening) { break }
            Write-Verbose $_
            continue
        }

        $req = $context.Request
        $res = $context.Response
        $responded = $false

        try {
            $headerBytes = 0
            foreach ($key in $req.Headers.AllKeys) {
                if ($null -eq $key) { continue }
                $headerBytes += [System.Text.Encoding]::UTF8.GetByteCount($key)
                $headerBytes += [System.Text.Encoding]::UTF8.GetByteCount([string]$req.Headers[$key])
            }
            if ($headerBytes -gt $script:HeaderLimitBytes) {
                Send-PlainResponse -Response $res -StatusCode 431 -Text "headers too large`n"
                $responded = $true
                continue
            }

            $provided = $req.Headers["X-Token"]
            if (-not (Test-TokenMatch -Expected $script:AuthToken -Provided $provided)) {
                Send-PlainResponse -Response $res -StatusCode 401 -Text "bad token`n"
                $responded = $true
                continue
            }

            $path = $req.Url.AbsolutePath
            if ($req.HttpMethod -ne "POST" -or $path -ne "/run") {
                Send-PlainResponse -Response $res -StatusCode 404 -Text "use POST /run`n"
                $responded = $true
                continue
            }

            if ($req.ContentLength64 -gt $script:BodyLimitBytes) {
                Send-PlainResponse -Response $res -StatusCode 413 -Text "request too large`n"
                $responded = $true
                continue
            }

            $bodyStream = New-Object System.IO.MemoryStream
            try {
                $buf = New-Object byte[] 8192
                $total = 0
                $tooLarge = $false
                while (($n = $req.InputStream.Read($buf, 0, $buf.Length)) -gt 0) {
                    $total += $n
                    if ($total -gt $script:BodyLimitBytes) {
                        $tooLarge = $true
                        break
                    }
                    $bodyStream.Write($buf, 0, $n)
                }
                if ($tooLarge) {
                    Send-PlainResponse -Response $res -StatusCode 413 -Text "request too large`n"
                    $responded = $true
                    continue
                }
                $bodyBytes = $bodyStream.ToArray()
            } finally {
                $bodyStream.Dispose()
            }

            try {
                $command = [System.Text.Encoding]::UTF8.GetString($bodyBytes)
            } catch {
                Send-PlainResponse -Response $res -StatusCode 400 -Text "UTF-8 command expected`n"
                $responded = $true
                continue
            }
            if ($command.IndexOf([char]0) -ge 0) {
                Send-PlainResponse -Response $res -StatusCode 400 -Text "UTF-8 command expected`n"
                $responded = $true
                continue
            }

            try {
                $cwd = Resolve-CwdPath -CwdHeader $req.Headers["X-Cwd"]
            } catch {
                $msg = $_.Exception.Message
                if ($msg -match "invalid X-Cwd") {
                    Send-PlainResponse -Response $res -StatusCode 400 -Text "invalid X-Cwd`n"
                } else {
                    Send-PlainResponse -Response $res -StatusCode 400 -Text "X-Cwd is not a directory`n"
                }
                $responded = $true
                continue
            }

            if ((Get-PendingCount) -ge $MaxQueue) {
                Send-PlainResponse -Response $res -StatusCode 503 -Text "command queue full`n"
                $responded = $true
                continue
            }

            [System.Threading.Monitor]::Enter($script:ActiveLock)
            try { $script:Active++ } finally { [System.Threading.Monitor]::Exit($script:ActiveLock) }

            try {
                $result = Invoke-HostCommand -CommandLine $command -WorkingDirectory $cwd
                if ($result.Exceeded) {
                    Send-PlainResponse -Response $res -StatusCode 413 -Text $script:OutputLimitMessage
                } else {
                    Send-JsonResult -Response $res -Result $result
                }
                $responded = $true
            } finally {
                [System.Threading.Monitor]::Enter($script:ActiveLock)
                try { $script:Active-- } finally { [System.Threading.Monitor]::Exit($script:ActiveLock) }
            }
        } catch {
            if (-not $responded) {
                try {
                    Send-PlainResponse -Response $res -StatusCode 500 -Text "server error`n"
                } catch { }
            }
        } finally {
            try { $res.Close() } catch { }
        }
    }
} finally {
    try { $listener.Stop() } catch { }
    try { $listener.Close() } catch { }
    Write-Host "windows-host relay stopped"
}
