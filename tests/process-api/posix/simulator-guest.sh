#!/bin/sh
# Run from the fresh Simulator app startup profile.
set -eu
unset CDPATH
cd "${1:?fixture directory required}"
root=$(pwd -P)
mkdir receipts
export PKG_SERVER="file://$root/catalog/"
pkg install posix-fds > receipts/pkg.stdout 2> receipts/pkg.stderr
pkg list > receipts/packages
cd "$HOME/Documents"

run_probe() {
    label=$1
    shift
    status=0
    wasmkit "$HOME/Documents/bin/posix-fds.wasm" "$label" "$@" \
        > "$root/receipts/$label.stdout" 2> "$root/receipts/$label.stderr" || status=$?
    printf '%s\n' "$status" > "$root/receipts/$label.status"
}

run_probe runtime-exit
mkdir "$root/launch"
cd "$root/launch"
run_probe absolute-home "$root/receipts/absolute-dir"
run_probe fd-launches "$HOME/Documents/bin/posix-fds.wasm"
printf 'complete\n' > "$root/receipts/result.tmp"
mv "$root/receipts/result.tmp" "$root/receipts/result"
