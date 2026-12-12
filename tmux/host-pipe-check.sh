#!/bin/dash
# Commands in ASHELL_HOST_COMMANDS run in the app while their pane waits.
# When only their output is redirected, stdin must stay the terminal: with a
# non-terminal stdin, "wasmkit glow.wasm file.md | less -r" did not return
# after q. The isatty line holds that; the q step only checks the pipeline ends.
set -u
test "$#" -eq 1 || exit 64
directory=$1
case "$directory" in /*) ;; *) exit 64 ;; esac
# The path goes into a single-quoted command line in the pane.
case "$directory" in *"'"*) exit 64 ;; esac
# Markers from an earlier run would satisfy the waits below.
test ! -e "$directory" || exit 64
mkdir -p "$directory" || exit 1
label="host-pipe-${directory##*/}-$$"
pane() { tmux -L "$label" "$@"; }
# Wait up to $2 tenths of a second for file $1 to be nonempty.
wait_for() {
    i=0
    while ! test -s "$1"; do
        i=$((i + 1))
        test "$i" -le "$2" || return 1
        sleep 0.1
    done
}
failed=0
fail() { echo "FAIL $1"; failed=1; }
pane new-session -d -s host -x 40 -y 15 || exit 1
sleep 2
# Run it first after the app starts, with a single host python3: a later host
# python3 in the same app session was seen to report a terminal stdin even
# without the fix.
pane send-keys -t host "export ASHELL_HOST_COMMANDS=python3" Enter
sleep 1
# The reported case: piped into less, the host command must still have the terminal as stdin.
pane send-keys -t host "clear; python3 -c 'import sys; print(\"stdin terminal:\", sys.stdin.isatty())' | less; echo done > '$directory/pager-done'" Enter
sleep 5
pane capture-pane -p -t host > "$directory/pager-capture"
grep -qx 'stdin terminal: True' "$directory/pager-capture" || fail "host command piped into less saw: $(grep 'stdin terminal' "$directory/pager-capture")"
pane send-keys -t host q
wait_for "$directory/pager-done" 100 || fail 'q did not end the host command piped into less'
pane kill-server
test "$failed" -eq 0 || exit 1
echo HOST_PIPE_PASS
