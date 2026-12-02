#!/bin/bash
# Run in the focused terminal of a booted, signed Simulator Mini.
set -euo pipefail
if [[ $# != 5 ]]; then
    printf 'usage: bash %s SIMULATOR BUNDLE wasm|wasmkit ZSH.wasm RECEIPTS\n' "$0" >&2
    exit 2
fi
sim=$1 bundle=$2 engine=$3 image=$4 receipts=$5
case $engine in wasmkit|wasm) ;; *) exit 2 ;; esac
here=$(cd -- "${0%/*}" && pwd)
app=$(xcrun simctl get_app_container "$sim" "$bundle" app)
data=$(xcrun simctl get_app_container "$sim" "$bundle" data)
codesign --verify --strict --deep "$app"
trial=foreground-eof-$engine-$$
sandbox=$data/Documents/$trial
mkdir "$receipts" "$sandbox"
archive() { rc=$?; cp "$sandbox"/* "$receipts/"; exit "$rc"; }
trap archive EXIT
cp "$here/foreground-eof.guest" "$sandbox/eof.guest"
cp "$image" "$sandbox/zsh.wasm"
# shellcheck disable=SC2016
printf '%s\n' 'cd "${0%/*}" || exit 125' \
    "$engine ./zsh.wasm -f -i -m eof.guest > shell.out 2> shell.err" \
    'printf "%s\n" "$?" > shell.status' > "$sandbox/run.sh"
wait_file() {
    # shellcheck disable=SC2016
    gtimeout 12 bash -c 'until [ -s "$1" ]; do sleep .05; done' _ "$sandbox/$1"
}
send_line() { axe type "$1" --layout us --udid "$sim"; axe key 40 --udid "$sim"; }
send_line "dash ~/Documents/$trial/run.sh"
wait_file ready || { printf 'Foreground reader never started\n' >&2; exit 125; }
axe key-combo --modifiers 224 --key 7 --udid "$sim"
wait_file resumed || { printf 'Ctrl-D did not finish the foreground read\n' >&2; exit 1; }
grep -qx 1 "$sandbox/first.status" || { printf 'Foreground read did not see EOF\n' >&2; exit 1; }
if [[ ! -e $sandbox/second.status ]]; then send_line after-eof; fi
wait_file shell.status || { printf 'Shell did not finish after typing again\n' >&2; exit 1; }
if grep -qx 1 "$sandbox/second.status"; then
    printf 'Ctrl-D also ended the next shell read\n' >&2
    exit 1
fi
grep -qx 0 "$sandbox/second.status"
grep -qx after-eof "$sandbox/second.out"
grep -qx 0 "$sandbox/shell.status"
printf 'PASS one-shot Ctrl-D via %s\n' "$engine"
