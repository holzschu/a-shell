#!/bin/sh
# Run inside a-Shell on the iPhone/iPad to prepare LAN relay for a Windows client.
#
# IMPORTANT: `relay` is an a-Shell *builtin*. It is NOT available inside `sh`
# (you will see `relay: not found`). This script only writes Documents/.relay.json.
# After it finishes, type `relay on` / `relay status` on the interactive prompt.
#
# Usage (from Documents):
#   sh Enable-AShellRelayLan.sh
#   sh Enable-AShellRelayLan.sh --mutual-tls   # keep mutualTLS true
#   sh Enable-AShellRelayLan.sh --port 8766    # a-Shell mini / noPython default

set -eu

MUTUAL_TLS=false
PORT=""

while [ $# -gt 0 ]; do
  case "$1" in
    --mutual-tls) MUTUAL_TLS=true; shift ;;
    --token-only|--lan-easy) MUTUAL_TLS=false; shift ;;
    --port)
      PORT="${2:-}"
      if [ -z "$PORT" ]; then
        echo "Enable-AShellRelayLan.sh: --port needs a value" >&2
        exit 2
      fi
      shift 2
      ;;
    -h|--help)
      echo "Usage: sh Enable-AShellRelayLan.sh [--mutual-tls] [--port N]"
      echo
      echo "Writes Documents/.relay.json only (bind=0.0.0.0, mutualTLS=false by default)."
      echo "Does NOT call the relay builtin — that fails under sh (relay: not found)."
      echo "After this script: type interactively:  relay on   then   relay status"
      echo
      echo "Prefer cwd = Documents and a relative .relay.json path."
      echo "\$HOME is often already Documents — avoid ~/Documents/... without pwd/ls."
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

# Never invoke `relay` here — it is a shell builtin, invisible to this sh process.
python3 - "$MUTUAL_TLS" "$PORT" <<'PY'
import json, pathlib, secrets, sys

mutual = sys.argv[1].lower() == "true"
port_arg = sys.argv[2]
default_port = int(port_arg) if port_arg else 8765

cwd = pathlib.Path.cwd()
home = pathlib.Path.home()

# Prefer Documents root. Some sessions map $HOME → Documents; others → Application/<UUID>.
# Always prefer a relative .relay.json when cwd already is Documents (or holds this script).
candidates = []
if (cwd / "Enable-AShellRelayLan.sh").exists() or cwd.name.lower() == "documents":
    candidates.append(cwd / ".relay.json")
candidates.extend(
    [
        cwd / ".relay.json",
        home / ".relay.json",
        home / "Documents" / ".relay.json",
    ]
)
# De-dupe while preserving order
seen = set()
ordered = []
for p in candidates:
    key = str(p.resolve()) if p.parent.exists() else str(p)
    if key in seen:
        continue
    seen.add(key)
    ordered.append(p)

existing = next((p for p in ordered if p.exists()), None)
path = existing if existing is not None else ordered[0]

if path.exists():
    data = json.loads(path.read_text(encoding="utf-8"))
else:
    data = {
        "enabled": False,
        "bind": "0.0.0.0",
        "port": default_port,
        "mutualTLS": False,
        "token": secrets.token_urlsafe(24),
    }

data["bind"] = "0.0.0.0"
data["mutualTLS"] = mutual
if port_arg:
    data["port"] = int(port_arg)
elif "port" not in data:
    data["port"] = default_port
if "enabled" not in data:
    data["enabled"] = False
if "token" not in data or not data["token"]:
    data["token"] = secrets.token_urlsafe(24)

path.parent.mkdir(parents=True, exist_ok=True)
path.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")

print(f"wrote {path}")
print(f"  bind={data['bind']}")
print(f"  port={data['port']}")
print(f"  mutualTLS={data['mutualTLS']}")
print(f"  enabled={data.get('enabled')} (unchanged by this script)")
print()
print("NOTE: `relay` is an a-Shell builtin — do NOT run it via sh.")
print("Next steps (type on the interactive a-Shell prompt, not inside sh):")
print("  1) relay on")
print("  2) relay status    # note Wi-Fi IP + token; confirm bind=0.0.0.0")
print("  3) Keep a-Shell in the foreground while Windows connects")
print()
print("Copy cert to Windows (Files hides dotfiles — rename first if needed):")
print("  cp .relay-cert.pem enable/relay-cert.pem   # then Share / USB")
print("  On Windows save as C:\\ashell-relay\\.relay-cert.pem")
if mutual:
    print()
    print("mutualTLS is ON: enroll .relay-client-ca.der before 'relay on',")
    print("and use client.pem / client.key with Invoke-AShellRelay.ps1.")
else:
    print()
    print("Token tip: OCR/fonts confuse 0 and O — copy via python3 repr from relay status.")
PY
