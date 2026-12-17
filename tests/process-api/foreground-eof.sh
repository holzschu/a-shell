#!/bin/bash
# Run against a signed Simulator Mini with an idle, focused terminal.
set -euo pipefail
if [[ $# != 6 ]]; then
    printf 'usage: bash %s SIMULATOR BUNDLE wasm|wasmkit GUEST_WASM empty|pending RECEIPTS\n' "$0" >&2
    exit 2
fi
sim=$1 bundle=$2 engine=$3 image=$4 mode=$5 receipts=$6
case $engine in wasmkit|wasm) ;; *) exit 2 ;; esac
case $mode in empty|pending) ;; *) exit 2 ;; esac
app=$(xcrun simctl get_app_container "$sim" "$bundle" app)
data=$(xcrun simctl get_app_container "$sim" "$bundle" data)
codesign --verify --strict --deep "$app"
mkdir "$receipts"
sandbox=$(mktemp -d "$data/Documents/foreground-eof.XXXXXXXX")
archive() {
    local status=$?
    cp -R "$sandbox" "$receipts/sandbox"
    exit "$status"
}
trap archive EXIT
cp "$image" "$sandbox/scene.wasm"
shasum -a 256 "$app/a-Shell-mini" "$app/Frameworks/WasmKitCommand.framework/WasmKitCommand" "$image" > "$receipts/sha256.txt"
wait_file() {
    # shellcheck disable=SC2016
    gtimeout 20 bash -c 'until [ -s "$1" ]; do sleep .1; done' _ "$sandbox/$1"
}
send_line() { axe type "$1" --layout us --udid "$sim"; axe key 40 --udid "$sim"; }
send_line "cd ~/Documents/${sandbox##*/}"
# The Scene must return to its prompt before the next input can be a command.
sleep 2
case $mode in
    empty) send_line "$engine ./scene.wasm" ;;
    pending) send_line "$engine ./scene.wasm pending" ;;
esac
wait_file ready
grep -qx 1 "$sandbox/ready"
if [[ $mode == pending ]]; then axe type A --layout us --udid "$sim"; fi
axe key-combo --modifiers 224 --key 7 --udid "$sim"
wait_file first
if [[ $mode == pending ]]; then grep -qx A "$sandbox/first"; else grep -qx 0 "$sandbox/first"; fi
sleep .4
test ! -e "$sandbox/second"
send_line R
wait_file second
grep -qx R "$sandbox/second"
printf 'PASS %s foreground EOF via %s\n' "$mode" "$engine"
