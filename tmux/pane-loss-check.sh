#!/bin/dash
# Only for the disposable worker-pool-check build described in tests/worker-pool.md.
set -eu
root=${1:?expected a new absolute directory}
case "$root" in *"'"*|*'
'*) exit 64 ;; /*) ;; *) exit 64 ;; esac
mkdir "$root"
cd "$root"
label="pane-loss-$$-${root##*/}"
pane() { tmux -L "$label" "$@"; }
pane new-session -d -s check -x 80 -y 24 -c "$root"
trap 'pane kill-server || :' EXIT
sleep 2
# The pane expands its own PID.
# shellcheck disable=SC2016
pane send-keys -t check 'echo "$ASHELL_WORKER_PID" > before; export ASHELL_WORKER_COMMANDS="env worker-pool-crash"; env | grep ^ASHELL_WORKER_PID= > child-env; echo ready > child-ready' Enter
i=0
until test -s child-ready; do
    i=$((i + 1))
    test "$i" -le 100 || { pane capture-pane -p; exit 1; }
    sleep 0.1
done
parent=$(cat before)
child=$(sed -n 's/^ASHELL_WORKER_PID=//p' child-env)
test "$parent" -gt 0
test "$child" -gt 0
test "$child" != "$parent"
pane send-keys -t check 'worker-pool-crash; echo $? > status' Enter
i=0
until test -s status; do
    i=$((i + 1))
    test "$i" -le 100 || exit 1
    sleep 0.1
done
pane capture-pane -p > screen
grep -q 'worker-pool-crash: worker connection failed' screen
test "$(cat status)" = 125
# The pane expands its own PID.
# shellcheck disable=SC2016
pane send-keys -t check 'echo "$ASHELL_WORKER_PID" > after' Enter
i=0
until grep -qx '[0-9][0-9]*' after 2>/dev/null; do
    i=$((i + 1))
    test "$i" -le 100 || { pane capture-pane -p; exit 1; }
    sleep 0.1
done
test "$(cat after)" = "$parent"
echo TMUX_PANE_LOSS_PASS
