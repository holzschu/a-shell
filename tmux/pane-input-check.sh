#!/bin/dash
# Line input and Ctrl-C in a tmux pane, typed through tmux like keystrokes.
# A command that reads stdin without being interactive must see its typed
# line echoed, with Backspace, the Left and Right arrows and End applied before
# Return sends it, also across multibyte characters and on a full line, and
# Up must recall an earlier line of the same command; Ctrl-C must stop the
# foreground command, also when typed right behind the command line.
set -u
test "$#" -eq 1 || exit 64
directory=$1
case "$directory" in /*) ;; *) exit 64 ;; esac
# Markers from an earlier run would satisfy the waits below.
test ! -e "$directory" || exit 64
mkdir -p "$directory" || exit 1
label="pane-input-${directory##*/}-$$"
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
pane new-session -d -s input -x 80 -y 24 || exit 1
sleep 2
pane send-keys -t input "head -n 1 > '$directory/line'; echo done > '$directory/line-done'" Enter
sleep 1
pane send-keys -t input 'abX' BSpace 'c' Enter
wait_for "$directory/line-done" 50 || fail 'line reader did not finish'
pane capture-pane -p -t input > "$directory/echo-capture"
grep -qx 'abc' "$directory/echo-capture" || fail 'typed line was not echoed'
grep -qx abc "$directory/line" || fail 'Backspace did not edit the line'
pane send-keys -t input "head -n 1 > '$directory/arrows'; echo done > '$directory/arrows-done'" Enter
sleep 1
pane send-keys -t input 'ac' Left 'b' Right 'd' Enter
wait_for "$directory/arrows-done" 50 || fail 'arrow line reader did not finish'
pane capture-pane -p -t input > "$directory/arrows-capture"
grep -qx abcd "$directory/arrows-capture" || fail 'arrow-edited line was not redrawn'
grep -qx abcd "$directory/arrows" || fail 'Left and Right did not move the cursor'
pane send-keys -t input "head -n 2 > '$directory/history'; echo done > '$directory/history-done'" Enter
sleep 1
pane send-keys -t input 'first' Enter Up Enter
wait_for "$directory/history-done" 50 || fail 'history line reader did not finish'
test "$(cat "$directory/history")" = "$(printf 'first\nfirst')" || fail 'Up did not recall the previous line'
# History belongs to one command: the next reader starts without it.
pane send-keys -t input "head -n 1 > '$directory/fresh'; echo done > '$directory/fresh-done'" Enter
sleep 1
pane send-keys -t input Up Enter
wait_for "$directory/fresh-done" 50 || fail 'fresh line reader did not finish'
test "$(wc -c < "$directory/fresh")" -eq 1 || fail 'Up recalled a line of an earlier command'
pane send-keys -t input "head -n 1 > '$directory/wide'; echo done > '$directory/wide-done'" Enter
sleep 1
pane send-keys -t input 'aéc' Left Left BSpace End 'd' Enter
wait_for "$directory/wide-done" 50 || fail 'multibyte line reader did not finish'
grep -qx 'écd' "$directory/wide" || fail 'Left and Backspace did not edit a multibyte line'
# A full line is not split in mid-line: the key that would fill it is refused.
pane send-keys -t input "head -n 1 > '$directory/full'; echo done > '$directory/full-done'" Enter
sleep 1
pane send-keys -t input -l "$(printf '%4093s' '' | tr ' ' x)"
pane send-keys -t input Left 'bc' Enter
wait_for "$directory/full-done" 50 || fail 'full line reader did not finish'
test "$(cat "$directory/full")" = "$(printf '%4092s' '' | tr ' ' x)bx" || fail 'a full line was split in mid-line'
pane send-keys -t input 'sleep 30' Enter
sleep 1
pane send-keys -t input C-c
pane send-keys -t input "echo after > '$directory/interrupt'" Enter
wait_for "$directory/interrupt" 10 || fail 'Ctrl-C did not stop the foreground command within 1 s'
pane capture-pane -p -t input > "$directory/interrupt-capture"
pane send-keys -t input "PS1='ready> '" Enter
sleep 1
# This Ctrl-C reaches the pane before the command has started.
pane send-keys -t input 'sleep 30' Enter C-c
sleep 2
pane capture-pane -p -t input > "$directory/typeahead-capture"
# Only prompts may follow ^C: the echoed command line also starts with one.
grep . "$directory/typeahead-capture" | tail -n 1 | grep -qxE '(ready> ?)+' ||
    fail 'Ctrl-C typed ahead did not stop the foreground command'
pane kill-server
test "$failed" -eq 0 || exit 1
echo TMUX_PANE_INPUT_PASS
