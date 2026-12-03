#!/bin/sh
# Run from a fresh a-Shell Mini Documents subdirectory with the four modules.
set -eu

run() {
    label=$1
    module=$2
    shift 2
    status=0
    wasm "$PWD/$module.wasm" "$@" > "$label.out" 2> "$label.err" || status=$?
    printf '%s\n' "$status" > "$label.status"
}

passed() {
    grep -qx "$2" "$1.status" && diff "$3" "$1.out" && [ ! -s "$1.err" ]
}

trap 'status=$?; printf "%s\n" "$status" > result.tmp; mv result.tmp result' 0
printf 'process-control-ok\n' > expected-control
printf 'process-worker-ok\n' > expected-worker
run wasm-control control
passed wasm-control 0 expected-control
run wasm-spawn spawn-wait
passed wasm-spawn 0 expected-worker
# Expand PROCESS_PROBE in the child, not the test harness.
# shellcheck disable=SC2016
run wasm-gnu-env gnu-env PROCESS_PROBE=present dash -c \
    'test "$PROCESS_PROBE" = present || exit 99; echo process-worker-ok; exit 7'
passed wasm-gnu-env 7 expected-worker
# Run this last: upstream reloads the interpreter after a WASI exit diagnostic.
run wasm-exit exit-three
[ ! -s wasm-exit.out ]
[ ! -s wasm-exit.err ]
grep -qx 3 wasm-exit.status
