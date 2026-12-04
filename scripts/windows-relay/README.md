# Windows → a-Shell relay

Run a-Shell commands from a Windows PC over the local network using the built-in HTTPS relay.

**Requirements**

- iPhone/iPad with [a-Shell](https://apps.apple.com/app/a-shell/id1473805438) or a-Shell mini (iOS 15+)
- Windows 10/11 with `curl.exe`
- Same trusted Wi‑Fi LAN
- a-Shell kept in the **foreground** while the relay is used (iOS may suspend background apps)

This is **not** an interactive SSH session. Each call posts one command line and returns JSON (`stdout`, `stderr`, `status`).

## Paths on device (`$HOME` / tilde)

On a-Shell, `$HOME` is often **already Documents**; some sessions use `$HOME` = `Application/<UUID>/` instead. Relay files (`.relay.json`, `.relay-cert.pem`) live at the **Documents root**.

- Before `~/…`, run `pwd` / `ls` to confirm.
- Do **not** use `~/Documents/…` when `$HOME` is already Documents (that becomes `Documents/Documents/…`).
- Run the enable script from Documents (or pass a path you verified with `ls`).

## Quick start (Vietnamese)

1. Cài **a-Shell** từ App Store trên iPhone; mở app.
2. Chép `Enable-AShellRelayLan.sh` vào Documents của a-Shell (USB File Sharing / Apple Devices), rồi trong a-Shell (cwd = Documents):
   ```sh
   pwd
   ls Enable-AShellRelayLan.sh
   sh Enable-AShellRelayLan.sh
   relay on
   relay status
   ```
3. Ghi lại **IP Wi‑Fi** và copy `.relay-cert.pem` về Windows (`C:\ashell-relay\`).
4. Lấy token (`relay tokens` hoặc dòng `token:` trong `relay status` khi `mutualTLS` = false).
5. Trên Windows (PowerShell):
   ```powershell
   cd C:\ashell-relay
   $env:RELAY_TOKEN = "dán-token"
   .\Invoke-AShellRelay.ps1 -HostAddress 192.168.x.x -Command "echo hello"
   ```
6. Xong việc trên iPhone: `relay off`.

## 1. Install a-Shell on the phone

1. App Store → **a-Shell** (full, port **8765**) or **a-Shell mini** (port **8766**).
2. Open the app once so Documents is available for File Sharing.

## 2. Enable LAN relay on the phone

Copy `Enable-AShellRelayLan.sh` into a-Shell Documents, `cd` there if needed, then:

```sh
pwd
ls Enable-AShellRelayLan.sh .relay.json .relay-cert.pem 2>/dev/null
sh Enable-AShellRelayLan.sh          # bind 0.0.0.0, mutualTLS false (easiest on Windows)
# or, for mini:
# sh Enable-AShellRelayLan.sh --port 8766
relay on
relay status
```

`Enable-AShellRelayLan.sh` only edits `.relay.json` under Documents (it tries `$HOME/.relay.json` then `$HOME/Documents/.relay.json`). You must run `relay on` yourself.

Manual edit alternative: start with `relay status`, then set in `.relay.json`:

```json
{
  "enabled": false,
  "bind": "0.0.0.0",
  "port": 8765,
  "mutualTLS": false,
  "token": "<keep the generated token>"
}
```

See `relay.json.example`.

## 3. Copy files to Windows

From a-Shell Documents to e.g. `C:\ashell-relay\`:

| File | Required |
| --- | --- |
| `.relay-cert.pem` | Yes |
| Token from `relay tokens` / `relay status` | Yes (env `RELAY_TOKEN`) |
| `Invoke-AShellRelay.ps1` | Yes (this folder) |

Use USB + Apple Devices / iTunes **File Sharing** → a-Shell. Do not copy `.relay-identity.p12` unless you know why you need it.

## 4. Run commands from Windows

```powershell
cd C:\ashell-relay
$env:RELAY_TOKEN = "<token>"
.\Invoke-AShellRelay.ps1 -HostAddress 192.168.1.20 -Command "echo hello"
.\Invoke-AShellRelay.ps1 -HostAddress 192.168.1.20 -Command "pwd"
.\Invoke-AShellRelay.ps1 -HostAddress 192.168.1.20 -Command "python3 -c ""print(2+2)"""
.\Invoke-AShellRelay.ps1 -HostAddress 192.168.1.20 -Port 8766 -Command "ls -la"   # mini
.\Invoke-AShellRelay.ps1 -HostAddress 192.168.1.20 -Command "ls" -Cwd bin -Raw
```

Equivalent raw `curl.exe` (do not use the PowerShell `curl` alias):

```powershell
curl.exe --cacert .relay-cert.pem --resolve "relay.local:8765:192.168.1.20" `
  -H "X-Token: $env:RELAY_TOKEN" --data-binary "echo hello" `
  https://relay.local:8765/run
```

Success looks like: `{"stdout":"hello\n","stderr":"","status":0}`.

## 5. Optional mutual TLS

```powershell
.\New-AShellRelayClientCerts.ps1 -OutputDir C:\ashell-relay
```

1. Copy `.relay-client-ca.der` into a-Shell Documents.
2. Set `"mutualTLS": true` in `.relay.json` (or re-run `sh Enable-AShellRelayLan.sh --mutual-tls`).
3. `relay on`
4. Call the client with certs:

```powershell
.\Invoke-AShellRelay.ps1 -HostAddress 192.168.1.20 -Command "pwd" `
  -ClientCert .\client.pem -ClientKey .\client.key
```

## Limits and safety

- Keep a-Shell open; relay does not grant background execution.
- Commands are non-interactive (`stdin` is `/dev/null`).
- Compound commands: `sh -c 'echo a && echo b'`.
- Output over 8 MiB per stream → HTTP 413.
- Anyone on the LAN with the token can run commands when `mutualTLS` is false — use only on trusted networks, then `relay off`.

## Checklist

1. [ ] a-Shell installed and opened on iPhone  
2. [ ] `Enable-AShellRelayLan.sh` run; `relay on`  
3. [ ] `.relay-cert.pem` + token on Windows  
4. [ ] `Invoke-AShellRelay.ps1 -Command "echo hello"` returns `hello`  
5. [ ] `relay off` when finished  
