#!/bin/sh
# Exercise both pkg commands against a local catalog with no network access.
set -eu
repo=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "${work:?}"' EXIT
export HOME="$work" APPDIR="$work" TMPDIR="$work/tmp"
export PKG_SERVER="file://$work/catalog"
mkdir -p "$APPDIR/bin" "$TMPDIR" "$work/catalog/packages"
for exe in cat chmod curl grep mkdir rm rmdir sh; do
    ln -s "$(command -v "$exe")" "$APPDIR/bin/$exe"
done
{
    filler=0
    while [ "$filler" -lt 80 ]; do
        printf 'filler-%s\n' "$filler"
        filler=$((filler + 1))
    done
    printf '%s\n' sample-extra broken unfetchable '../outside' 'other#debug' sample
} > "$work/catalog/list"
test "$(wc -c < "$work/catalog/list")" -gt 512
printf 'echo installed > "$HOME/installed"\n' > "$work/catalog/packages/sample"
printf 'echo ran > "$HOME/broken-ran"\nexit 7\n' > "$work/catalog/packages/broken"
cp "$work/catalog/packages/broken" "$work/catalog/packages/other"

printf 'echo escaped > "$HOME/escaped-ran"\n' > "$work/catalog/outside"

failures=0
check_pkg() {
    expected=$1
    shift
    status=0
    output=$(sh "$pkg" "$@" 2>&1) || status=$?
    printf '%s: %s exited %s\n' "$app" "$*" "$status"
    if { [ "$expected" = success ] && [ "$status" -ne 0 ]; } ||
       { [ "$expected" = failure ] && [ "$status" -eq 0 ]; }; then
        printf 'Expected %s. Output:\n%s\n' "$expected" "$output" >&2
        failures=1
    fi
}

for app in Resources Resources_mini; do
    pkg=$repo/$app/bin/pkg
    check_pkg failure install
    mv "$work/catalog/list" "$work/catalog/full-list"
    printf 'sample\n' > "$work/catalog/list"
    check_pkg failure install ""
    test ! -f "$HOME/installed"
    mv "$work/catalog/full-list" "$work/catalog/list"

    check_pkg success install sample
    printf '%s\n' "$output" | grep -qx Done
    test "$(cat "$HOME/installed")" = installed
    rm "$HOME/installed"

    check_pkg failure install sam
    check_pkg failure install llvm-22
    check_pkg failure install ../outside
    test ! -e "$HOME/escaped-ran"
    check_pkg failure install "other#debug"
    if [ -e "$HOME/broken-ran" ]; then
        printf '%s: executed a different package for a URL fragment\n' "$app" >&2
        failures=1
        rm "$HOME/broken-ran"
    fi
    check_pkg failure install bro.en
    if [ -e "$HOME/broken-ran" ]; then
        printf '%s: ran an installer selected by a regex\n' "$app" >&2
        failures=1
        rm "$HOME/broken-ran"
    fi
    check_pkg failure update bro
    if printf '%s\n' "$output" | grep -qx Done; then
        echo "Failed installer reported success" >&2
        failures=1
    fi
    test "$(cat "$HOME/broken-ran")" = ran
    rm "$HOME/broken-ran"

    printf 'echo stale > "$HOME/stale-ran"\n' > "$TMPDIR/unfetchable"
    check_pkg failure install unfetchable
    if [ -e "$HOME/stale-ran" ]; then
        printf '%s: executed a stale installer\n' "$app" >&2
        failures=1
        rm "$HOME/stale-ran"
    fi

    check_pkg failure update llvm-22 sample
    test "$(cat "$HOME/installed")" = installed
    rm "$HOME/installed"
done
# curl -f accepts a redirect without a Location header. Exercise the real client.
python3 - "$repo" <<'PY'
import os
import subprocess
import sys
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path


class Catalog(BaseHTTPRequestHandler):
    def do_GET(self):
        status, body = {
            "/list": (200, b"empty\nredirect\nworking\n"),
            "/packages/empty": (302, b""),
            "/packages/redirect": (302, b'touch "$HOME/ran-redirect"\n'),
            "/bad/list": (302, b"working\n"),
            "/bad/packages/working": (200, b'touch "$HOME/ran-redirect"\n'),
            "/packages/working": (200, b"echo installed\n"),
        }.get(self.path, (404, b""))
        self.send_response(status)
        self.end_headers()
        self.wfile.write(body)


with HTTPServer(("127.0.0.1", 0), Catalog) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    env = dict(os.environ, PKG_SERVER=f"http://127.0.0.1:{server.server_port}", NO_PROXY="127.0.0.1", no_proxy="127.0.0.1")
    for app in ("Resources", "Resources_mini"):
        pkg = Path(sys.argv[1]) / app / "bin/pkg"
        for name in ("working", "empty", "redirect"):
            status = subprocess.run(["sh", pkg, "install", name], env=env, timeout=10).returncode
            if (status == 0) != (name == "working") or (Path.home() / "ran-redirect").exists():
                raise SystemExit(f"{app}: unexpected result for {name}: {status}")
        bad_env = dict(env, PKG_SERVER=env["PKG_SERVER"] + "/bad")
        status = subprocess.run(["sh", pkg, "install", "working"], env=bad_env, timeout=10).returncode
        if status == 0 or (Path.home() / "ran-redirect").exists():
            raise SystemExit(f"{app}: used a redirect body as the catalog")
    server.shutdown()
PY
exit "$failures"
