#!/bin/sh
# Run in a-Shell Mini with control, pipe-spawn, pipe-io and popen modules.
set -eu

run() {
    name=$1
    status=0
    wasm "$PWD/$name.wasm" > "$name.out" 2> "$name.err" || status=$?
    printf '%s\n' "$status" > "$name.status"
    test "$status" -eq 0
    test ! -s "$name.err"
}

trap 'status=$?; printf "%s\n" "$status" > result.tmp; mv result.tmp result' 0
run control
printf 'process-control-ok\n' > control.expected
diff control.expected control.out
run pipe-spawn
test ! -s pipe-spawn.out
run pipe-io
test ! -s pipe-io.out
run popen
printf 'process-popen-ok\n' > popen.expected
diff popen.expected popen.out
