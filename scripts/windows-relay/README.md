# Windows → a-Shell relay

Run a-Shell commands from a Windows PC over the local network using the built-in HTTPS relay.

**Requirements**

- iPhone/iPad with [a-Shell](https://apps.apple.com/app/a-shell/id1473805438) or a-Shell mini (iOS 15+)
- Windows 10/11 with `curl.exe`
- Same trusted Wi‑Fi LAN
- a-Shell kept in the **foreground** while the relay is used (iOS may suspend background apps)

This is **not** an interactive SSH session. Each call posts one command line and returns JSON (`stdout`, `stderr`, `status`).

For **local Windows** task names (`demo` / `json-demo` / …), dual `-Target Local|Phone`, or a **loopback** `POST /run` listener (`Start-HostRelay.ps1`), see [`../windows-host/README.md`](../windows-host/README.md).

## Paths on device (`$HOME` / tilde)

On a-Shell, `$HOME` is often **already Documents**; some sessions use `$HOME` = `Application/<UUID>/` instead. Relay files (`.relay.json`, `.relay-cert.pem`) live at the **Documents root**.

- Before `~/…`, run `pwd` / `ls` to confirm.
- Do **not** use `~/Documents/…` when `$HOME` is already Documents (that becomes `Documents/Documents/…`).
- Run the enable script from Documents so it can write a relative `.relay.json`.
- Writing `~/.relay.json` when `$HOME` is outside Documents → `PermissionError`. Prefer `cd` into Documents, then relative paths.

## Quick start (Vietnamese)

1. Cài **a-Shell** từ App Store trên iPhone; mở app.
2. Chép `Enable-AShellRelayLan.sh` vào Documents của a-Shell (USB File Sharing / Apple Devices), rồi trong a-Shell (cwd = Documents):
   ```sh
   pwd
   ls Enable-AShellRelayLan.sh
   sh Enable-AShellRelayLan.sh
   # `relay` là builtin — gõ TRỰC TIẾP trên prompt (không qua sh):
   relay on
   relay status
   ```
3. Ghi lại **IP Wi‑Fi** và copy cert về Windows (`C:\ashell-relay\.relay-cert.pem`).
   - Files app **ẩn** file bắt đầu bằng `.` → `cp .relay-cert.pem enable/relay-cert.pem` rồi Share; trên Windows đổi lại tên `.relay-cert.pem`.
4. Lấy token từ `relay status` (khi `mutualTLS` = false). Font/OCR dễ nhầm `0` ↔ `O` — dùng `python3` `repr(...)` nếu mơ hồ.
5. Trên Windows (PowerShell), **cùng Wi‑Fi**:
   ```powershell
   cd C:\ashell-relay
   Test-NetConnection <PHONE_IP> -Port 8765   # TcpTestSucceeded phải True
   $env:RELAY_TOKEN = "dán-token"
   Write-Host $env:RELAY_TOKEN                 # kiểm tra trước khi Invoke
   .\Invoke-AShellRelay.ps1 -HostAddress 192.168.x.x -Command "echo hello"
   ```
   Tham số đúng là **`-HostAddress`**, không phải `-HostIp`.
6. Xong việc trên iPhone: `relay off`.

## 1. Install a-Shell on the phone

1. App Store → **a-Shell** (full, port **8765**) or **a-Shell mini** (port **8766**).
2. Open the app once so Documents is available for File Sharing.

## 2. Enable LAN relay on the phone

Copy `Enable-AShellRelayLan.sh` into a-Shell Documents, `cd` there if needed, then:

```sh
pwd
ls Enable-AShellRelayLan.sh .relay.json .relay-cert.pem 2>/dev/null
sh Enable-AShellRelayLan.sh          # writes Documents/.relay.json only
# or, for mini:
# sh Enable-AShellRelayLan.sh --port 8766
relay on                             # interactive prompt — NOT inside sh
relay status
```

`Enable-AShellRelayLan.sh` **only writes** Documents `.relay.json` (`bind=0.0.0.0`, default `mutualTLS=false`). It does **not** call `relay` — that builtin is invisible under `sh` (`relay: not found`). You must type `relay on` / `relay status` yourself on the interactive prompt.

Manual edit alternative (from Documents):

```json
{
  "enabled": false,
  "bind": "0.0.0.0",
  "port": 8765,
  "mutualTLS": false,
  "token": "<keep or let relay status mint one>"
}
```

See `relay.json.example`. `mutualTLS: true` without a client CA → missing `.relay-client-ca.der`.

## 3. Copy files to Windows

From a-Shell Documents to e.g. `C:\ashell-relay\`:

| File | Required |
| --- | --- |
| `.relay-cert.pem` | Yes (default path the script expects) |
| Token from `relay status` | Yes (env `RELAY_TOKEN`) |
| `Invoke-AShellRelay.ps1` | Yes (this folder) |

Use USB + Apple Devices / iTunes **File Sharing** → a-Shell, or rename for Files/Drive Share (`cp .relay-cert.pem enable/relay-cert.pem`) then restore the leading-dot name on Windows. Pasting PEM via PowerShell `Set-Content` also works. Do not copy `.relay-identity.p12` unless you know why you need it.

Telegram / other bot tokens are **not** `RELAY_TOKEN`. Do not use `$env:` syntax inside a-Shell.

## 4. Run commands from Windows

```powershell
cd C:\ashell-relay
Test-NetConnection 192.168.1.20 -Port 8765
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

Success looks like: `{"stdout":"hello\n","stderr":"","status":0}` (acceptance often uses `-Command 'pwd'` → `~/Documents`).

## 5. Optional mutual TLS

```powershell
.\New-AShellRelayClientCerts.ps1 -OutputDir C:\ashell-relay
```

1. Copy `.relay-client-ca.der` into a-Shell Documents.
2. Set `"mutualTLS": true` in `.relay.json` (or re-run `sh Enable-AShellRelayLan.sh --mutual-tls`).
3. `relay on` (interactive)
4. Call the client with certs:

```powershell
.\Invoke-AShellRelay.ps1 -HostAddress 192.168.1.20 -Command "pwd" `
  -ClientCert .\client.pem -ClientKey .\client.key
```

## Pitfalls (from device acceptance)

| Symptom | Fix |
| --- | --- |
| `relay: not found` under `sh Enable-…` | `relay` is a **builtin** (`type relay` → `relay is relay`). Script only writes `.relay.json`; type `relay on` / `relay status` on the interactive prompt. |
| `PermissionError` writing `~/.relay.json` | `$HOME` may be outside Documents. `cd` into Documents; write relative `.relay.json`. |
| Windows param error / wrong host | Use **`-HostAddress`**, not `-HostIp`. |
| Cert missing in Files / Drive | Dotfiles are hidden — `cp .relay-cert.pem enable/relay-cert.pem`, Share, rename back on Windows. |
| HTTP 401 / `bad token` | `0` vs `O` OCR mix-up. Copy token with `python3` `repr(...)` from `relay status`; `Write-Host $env:RELAY_TOKEN` before Invoke. |
| curl exit 7 / 28 | Same LAN; `Test-NetConnection IP -Port 8765` → `TcpTestSucceeded: True`; a-Shell foreground + `relay on`; re-check IP with `ifconfig`. |

## Limits and safety

- Keep a-Shell open; relay does not grant background execution.
- Commands are non-interactive (`stdin` is `/dev/null`).
- Compound commands: `sh -c 'echo a && echo b'`.
- Output over 8 MiB per stream → HTTP 413.
- Anyone on the LAN with the token can run commands when `mutualTLS` is false — use only on trusted networks, then `relay off`.

## Checklist

1. [ ] a-Shell installed and opened on iPhone  
2. [ ] `Enable-AShellRelayLan.sh` wrote Documents/.relay.json; interactive `relay on`  
3. [ ] `.relay-cert.pem` + token on Windows; `Test-NetConnection` OK  
4. [ ] `Invoke-AShellRelay.ps1 -HostAddress … -Command "echo hello"` returns `hello`  
5. [ ] `relay off` when finished  
