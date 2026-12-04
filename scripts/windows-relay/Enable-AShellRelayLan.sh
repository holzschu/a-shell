#!/bin/sh
# Run inside a-Shell on the iPhone/iPad to prepare LAN relay for a Windows client.
# Usage:
#   sh Enable-AShellRelayLan.sh
#   sh Enable-AShellRelayLan.sh --mutual-tls   # keep mutualTLS true (default in a-Shell)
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
      echo "Edits Documents/.relay.json (tries \$HOME/.relay.json then \$HOME/Documents/.relay.json;"
      echo "\$HOME is often already Documents — avoid ~/Documents/... without checking pwd/ls)."
      echo "Sets bind=0.0.0.0, then prints next steps. Does not start the listener; run: relay on"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

# Ensure config + token exist.
relay status >/dev/null

python3 - "$MUTUAL_TLS" "$PORT" <<'PY'
import json, pathlib, sys

mutual = sys.argv[1].lower() == "true"
port_arg = sys.argv[2]

# a-Shell remaps HOME to Documents; also try Documents explicitly.
candidates = [
    pathlib.Path.home() / ".relay.json",
    pathlib.Path.home() / "Documents" / ".relay.json",
]
path = next((p for p in candidates if p.exists()), candidates[0])
if not path.exists():
    raise SystemExit(f"missing {path}; run: relay status")

data = json.loads(path.read_text(encoding="utf-8"))
for key in ("enabled", "bind", "port", "mutualTLS", "token"):
    if key not in data:
        raise SystemExit(f"invalid {path}: missing field {key}")

data["bind"] = "0.0.0.0"
data["mutualTLS"] = mutual
if port_arg:
    data["port"] = int(port_arg)

path.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
print(f"updated {path}")
print(f"  bind={data['bind']}")
print(f"  port={data['port']}")
print(f"  mutualTLS={data['mutualTLS']}")
print(f"  enabled={data['enabled']} (unchanged; use 'relay on' to start)")
PY

echo
echo "Next on this device:"
echo "  1) relay on"
echo "  2) relay status    # note Wi-Fi IP and certificate path"
echo "  3) relay tokens    # if mutualTLS is true"
echo "  4) Keep a-Shell in the foreground while using the Windows client"
echo
echo "Copy to Windows (trusted channel / USB File Sharing):"
echo "  .relay-cert.pem"
if [ "$MUTUAL_TLS" = true ]; then
  echo
  echo "mutualTLS is ON: also enroll .relay-client-ca.der before 'relay on',"
  echo "and use client.pem / client.key with Invoke-AShellRelay.ps1."
fi
