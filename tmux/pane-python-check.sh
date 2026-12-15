#!/bin/dash
# Run in a fresh test installation with the bundled Python launchers.
set -eu
root=${1:?expected a fresh absolute directory in Documents}
case "$root" in /*) ;; *) exit 64 ;; esac
mkdir "$root"
cd "$root"
mkdir -p "$HOME/Library/bin"
name=ashell-pane-python-$$
launcher="$HOME/Library/bin/$name"
other="$launcher-disabled"
collision="$HOME/Library/bin/uname"
set -C
printf '%s\n' '#!/usr/bin/env python3.13' 'import os, sys' 'assert sys.argv[1:] == ["two words"]' 'print(os.getenv("ASHELL_WORKER_PID", "host"), sys.argv[1])' > "$launcher"
printf '%s\n' '#!/usr/bin/env python3.13' > "$other"
printf '%s\n' '#!/usr/bin/env python3.13' > "$collision"
set +C
label="py-launcher-$$"
pane() { tmux -L "$label" "$@"; }
trap 'pane kill-server || :; rm -f "$launcher" "$other" "$collision"' EXIT
chmod 600 "$other"
chmod 700 "$launcher" "$collision"
pane new-session -d -s check -x 90 -y 24 -c "$root"
sleep 2
# The pane expands its own process ID and exit codes.
# shellcheck disable=SC2016
pane send-keys -t check 'echo "$ASHELL_WORKER_PID" > before; echo "$ASHELL_HOST_COMMANDS" > routes; pip --version > pip.out 2> pip.err; echo $? > pip.rc; ipython --version > ipython.out 2> ipython.err; echo $? > ipython.rc' Enter
i=0
until test -s ipython.rc; do
    i=$((i + 1))
    test "$i" -le 45 || { pane capture-pane -pt check; exit 1; }
    sleep 1
done
pane send-keys -t check "$name 'two words' > launcher.out 2> launcher.err; echo \$? > launcher.rc; echo \"\$ASHELL_WORKER_PID\" > after" Enter
i=0
until test -s after; do
    i=$((i + 1))
    test "$i" -le 30 || { pane capture-pane -pt check; exit 1; }
    sleep 1
done
grep -qx "[1-9][0-9]*" before
test "$(cat before)" = "$(cat after)"
case " $(cat routes) " in *" $name-disabled "*|*" uname "*) exit 1 ;; esac
grep -qx 0 pip.rc
grep -qx 0 ipython.rc
grep -qx 0 launcher.rc
grep -q '^pip ' pip.out
grep -q '^[0-9]' ipython.out
grep -qx 'host two words' launcher.out
echo TMUX_PYTHON_PASS
