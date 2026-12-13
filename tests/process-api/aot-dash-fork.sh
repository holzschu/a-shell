#!/bin/sh
# Run from an empty app Documents subdirectory with embedded wasm-aot enabled.
set -eu
# Expand the script variables inside Dash, not in the caller.
# shellcheck disable=SC2016
wasm-aot -c '
    (exit 37) &
    child=$!
    case $child in ""|0|*[!0-9]*) exit 1 ;; esac
    wait "$child"
    status=$?
    [ "$status" = 37 ] || exit 2
    printf "dash-pid=%s status=%s\n" "$child" "$status"
    { printf "P\n"; exit 3; } | {
        IFS= read -r witness && [ "$witness" = P ] || exit 4
        printf "dash-inherited-pipe=%s\n" "$witness"
    }
' > dash-fork.out 2> dash-fork.err
[ ! -s dash-fork.err ]
grep -E '^dash-pid=[1-9][0-9]* status=37$' dash-fork.out
grep -Fx 'dash-inherited-pipe=P' dash-fork.out
