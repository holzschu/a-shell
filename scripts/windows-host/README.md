# Windows host run-task (local + phone)

Run the same bootstrap **task names** from a Windows PowerShell terminal:

- **Local** — execute on this PC (host tools + profile/secrets loader)
- **Phone** — reuse G8 [`../windows-relay/Invoke-AShellRelay.ps1`](../windows-relay/Invoke-AShellRelay.ps1) against iPhone a-Shell

This is **not** a port of `ios_system`. Local mode uses Windows tools; Phone mode runs real a-Shell/`ios_system` over the LAN relay.

iPhone bootstrap kit: [`../bootstrap/README.md`](../bootstrap/README.md).  
Remote-only relay docs: [`../windows-relay/README.md`](../windows-relay/README.md).

## Files

| File | Role |
| --- | --- |
| `Invoke-RunTask.ps1` | Task runner; `-Target Local\|Phone` |
| `Install-HostProfile.ps1` | Optional `$PROFILE` hook + `bin/` |
| `host.profile.ps1` | PATH + secrets loader (never prints values) |
| `secrets.env.example` | Placeholder keys only — copy to `secrets.env` |

**Gitignored (do not commit):** `secrets.env`, `.secrets.env`, relay PEMs / client keys under this tree.

## Quick start (Local)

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

## Local vs Phone

| | Local | Phone |
| --- | --- | --- |
| Runs on | Windows | iPhone a-Shell via relay |
| Binaries | Host PATH | ios_system / a-Shell |
| Secrets | `secrets.env` / env | device `.secrets.env` |
| Needs phone | No | Yes (foreground + `relay on`) |

## Safety

- Example files use **placeholders only**.
- Never commit `secrets.env`, tokens, or `.relay-cert.pem` / client keys.
- Prefer a private GitHub repo later if publishing host tooling with private config becomes painful; public PRs must keep secrets out.
- Local HTTP `/run` listener is **out of scope** here (later PR; loopback + token).
