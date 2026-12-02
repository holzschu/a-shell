<#
.SYNOPSIS
  Create a client CA and client certificate for a-Shell relay mutual TLS on Windows.

.DESCRIPTION
  Requires OpenSSL 3+ on PATH. Writes files into the output directory, including
  .relay-client-ca.der which must be copied into a-Shell Documents before
  'relay on' with mutualTLS true.

.PARAMETER OutputDir
  Directory for generated certs. Default: current directory.
#>
[CmdletBinding()]
param(
    [string]$OutputDir = "."
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$openssl = Get-Command openssl -ErrorAction SilentlyContinue
if (-not $openssl) {
    throw "openssl not found on PATH. Install OpenSSL 3+ (e.g. winget install ShiningLight.OpenSSL) and reopen the terminal."
}

New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null
Push-Location $OutputDir
try {
    $env:umask = $null
    & openssl req -x509 -newkey rsa:2048 -nodes `
        -keyout client-ca.key -out client-ca.pem -days 365 `
        -subj "/CN=relay client CA" `
        -addext "basicConstraints=critical,CA:TRUE" `
        -addext "keyUsage=critical,keyCertSign,cRLSign"
    if ($LASTEXITCODE -ne 0) { throw "openssl failed creating client CA" }

    & openssl req -newkey rsa:2048 -nodes `
        -keyout client.key -out client.csr `
        -subj "/CN=relay Windows client"
    if ($LASTEXITCODE -ne 0) { throw "openssl failed creating client CSR" }

    @"
basicConstraints=critical,CA:FALSE
extendedKeyUsage=clientAuth
keyUsage=critical,digitalSignature
"@ | Set-Content -NoNewline -Encoding ascii client.ext

    & openssl x509 -req -in client.csr -CA client-ca.pem -CAkey client-ca.key `
        -CAcreateserial -out client.pem -days 365 -extfile client.ext
    if ($LASTEXITCODE -ne 0) { throw "openssl failed signing client cert" }

    & openssl x509 -in client-ca.pem -outform DER -out .relay-client-ca.der
    if ($LASTEXITCODE -ne 0) { throw "openssl failed writing .relay-client-ca.der" }

    Write-Host "Created in $(Get-Location):"
    Write-Host "  .relay-client-ca.der  -> copy to a-Shell Documents, then set mutualTLS true and run relay on"
    Write-Host "  client.pem / client.key -> keep on Windows; pass to Invoke-AShellRelay.ps1"
    Write-Host "  client-ca.key / client-ca.pem -> keep private on Windows; do not put on the phone"
}
finally {
    Pop-Location
}
