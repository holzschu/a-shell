# Windows host run-task (local + phone) + local `/run` listener

Run the same bootstrap **task names** from a Windows PowerShell terminal:

- **Local** — execute on this PC (host tools + profile/secrets loader)
- **Phone** — reuse G8 [`../windows-relay/Invoke-AShellRelay.ps1`](../windows-relay/Invoke-AShellRelay.ps1) against iPhone a-Shell
- **Local `/run`** — optional HTTP listener mirroring phone relay `POST /run` JSON for `curl` / `Invoke-HostRun.ps1`

This is **not** a port of `ios_system`. Local mode uses Windows tools; Phone mode runs real a-Shell/`ios_system` over the LAN relay.

iPhone bootstrap kit: [`../bootstrap/README.md`](../bootstrap/README.md).  
Remote-only relay docs: [`../windows-relay/README.md`](../windows-relay/README.md).

## Files

| File | Role |
| --- | --- |
| `Invoke-RunTask.ps1` | Task runner; `-Target Local\|Phone` |
| `Start-HostRelay.ps1` | Optional local HTTP `POST /run` listener (loopback + token) |
| `Invoke-HostRun.ps1` | Thin client for the local listener (`curl.exe` or `-UseInvokeWebRequest`) |
| `Install-HostProfile.ps1` | Optional `$PROFILE` hook + `bin/` |
| `host.profile.ps1` | PATH + secrets loader (never prints values) |
| `secrets.env.example` | Placeholder keys only — copy to `secrets.env` |
| `host.relay.json.example` | Documented listener defaults (no real token) |

**Gitignored (do not commit):** `secrets.env`, `.secrets.env`, `host.relay.token`, `*.pem` / `*.pfx` / `*.p12` under this tree.

## Quick start (Local tasks)

```powershell
cd C:\Users\Admin\Desktop\a-shell\scripts\windows-host
.\Invoke-RunTask.ps1 demo
.\Invoke-RunTask.ps1 json-demo
.\Invoke-RunTask.ps1 secrets-smoke
.\Invoke-RunTask.ps1 health
.\Invoke-RunTask.ps1 sh 'echo hello'
```

Optional profile install:

```powershell
.\Install-HostProfile.ps1
# copy secrets.env.example → secrets.env and fill placeholders locally
.\Invoke-RunTask.ps1 secrets-smoke
```

## Local `/run` listener (PR2)

Mirrors a-Shell relay contract:

- `POST /run` with body = UTF-8 command line
- Header `X-Token` required → HTTP **401** `bad token` on mismatch / missing
- Optional `X-Cwd` (absolute, or relative to the listener workspace root)
- Success → HTTP **200** + JSON `{"stdout":"...","stderr":"...","status":0}` (nonzero command status still **200**)
- Body > 1 MiB or output > 8 MiB/stream → **413**; queue full → **503**

**Auth default:** bind `127.0.0.1` + token. LAN is **off** unless you pass `-AllowLan` (and usually `-BindAddress 0.0.0.0`). Anyone with the token can run host commands — trusted networks only, then stop the listener.

```powershell
# Terminal A
cd C:\Users\Admin\Desktop\a-shell\scripts\windows-host
$env:HOST_RELAY_TOKEN = "dev-only-local"   # or let Start-HostRelay mint one
.\Start-HostRelay.ps1                      # http://127.0.0.1:8767/

# Terminal B
$env:HOST_RELAY_TOKEN = "dev-only-local"
.\Invoke-HostRun.ps1 -Command "echo hello"
.\Invoke-HostRun.ps1 -Command "echo hello" -Raw
# or curl.exe (not the PowerShell curl alias):
curl.exe -sS -H "X-Token: $env:HOST_RELAY_TOKEN" --data-binary "echo hello" http://127.0.0.1:8767/run
```

If HttpListener returns access denied, reserve the URL once (elevated PowerShell):

```powershell
netsh http add urlacl url=http://127.0.0.1:8767/ user=$env:USERNAME
```

**LAN opt-in (discouraged default):**

```powershell
.\Start-HostRelay.ps1 -AllowLan -BindAddress 0.0.0.0 -Port 8767
# Documented risk: token = remote code execution on this PC.
```

Port **8767** is the host default so it does not collide with phone a-Shell **8765** / mini **8766**.

## Dual mode (Phone)

Requires a-Shell relay on (G8), cert + token on Windows — same as windows-relay README.

```powershell
$env:RELAY_TOKEN = "<token>"   # do not commit
.\Invoke-RunTask.ps1 -Target Phone -HostAddress 192.168.x.x demo
.\Invoke-RunTask.ps1 -Target Phone -HostAddress 192.168.x.x json-demo
.\Invoke-RunTask.ps1 -Target Phone -HostAddress 192.168.x.x sh 'echo hello'
```

Phone maps tasks to `run-task …` on device. Pass `-CertPath`, `-Port`, `-Token`, `-Cwd`, `-ClientCert`/`-ClientKey` through as needed.

## Task contract

| Task | Local stdout | Notes |
| --- | --- | --- |
| `demo` | `a-Shell windows-host demo OK` | |
| `json-demo` | one `{…}` JSON line | `ok`, `task`, `source=windows-host` |
| `secrets-smoke` | one `{…}` JSON line | **presence only** for known keys — never values |
| `health` | OK/MISS/INFO lines | host tools + profile/secrets files |
| `sh <cmd>` | command stdout | exit code of command (`cmd.exe /c`) |

## Local vs Phone vs local `/run`

| | Local tasks | Phone | Local `/run` |
| --- | --- | --- | --- |
| Runs on | Windows | iPhone a-Shell via relay | Windows |
| Entry | `Invoke-RunTask.ps1` | G8 HTTPS + cert | HTTP loopback listener |
| Contract | bootstrap task names | relay JSON | same relay JSON |
| Needs phone | No | Yes | No |

## Safety

- Example files use **placeholders only**.
- Never commit `secrets.env`, tokens, or `.relay-cert.pem` / client keys.
- Prefer a private GitHub repo later if publishing host tooling with private config becomes painful; public PRs must keep secrets out.
- Local `/run` defaults to **loopback + token**; do not enable `-AllowLan` on untrusted networks.
