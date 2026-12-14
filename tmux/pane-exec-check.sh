#!/bin/dash
# Run in a-Shell with nnn, yq and glow installed. Use a fresh directory in Documents.
set -eu
root=${1:?expected a fresh absolute directory}
case "$root" in *"'"*|*'
'*) exit 64 ;; /*) ;; *) exit 64 ;; esac
mkdir "$root"
cd "$root"
printf 'value: 42\n' > pane-visible.yaml
printf 'marker\n' > live-entry.txt
printf '# pane-visible\n' > sample.md
label="pane-exec-$$-${root##*/}"
pane() { tmux -L "$label" "$@"; }
wait_for() {
    i=0
    until test -s "$1"; do
        i=$((i + 1))
        if test "$i" -gt 150; then
            echo "Timeout waiting for $1" >&2
            pane capture-pane -p
            exit 1
        fi
        sleep 0.1
    done
}
fresh=yes
if test -e "$HOME/Documents/.config"; then fresh=no; fi
pane new-session -d -s check -x 80 -y 24 -c "$root"
trap 'pane kill-server || :' EXIT
sleep 2
# A device can grant Documents without granting its parent. Keep HOME
# unchanged for installed scripts that resolve modules under HOME/Documents.
pane send-keys -t check 'echo "$ASHELL_WORKER_PID" > before; start=$PWD; expected=$HOME; if test -r "$HOME"; then echo SKIP > documents-only; else expected=$HOME/Documents; echo PASS > documents-only; fi; test -r "$PWD" && test -r "$HOME/Documents" && cd && test . -ef "$expected" && cd "$start" && cd ~ && test . -ef "$expected" && cd "$start" && cd "$HOME" && test . -ef "$expected" && cd "$start" && echo ok > home-ok' Enter
wait_for home-ok
echo "Documents-only home fallback: $(cat documents-only)"
# The packaged nnn opens XDG_CONFIG_HOME before creating its own files.
pane send-keys -t check 'test "$XDG_CONFIG_HOME" = "$HOME/Documents/.config" && test -d "$XDG_CONFIG_HOME"; echo $? > config-status' Enter
wait_for config-status
test "$(cat config-status)" = 0
if test "$fresh" = yes; then
    echo "First-use config directory: PASS"
else
    echo "First-use config directory: SKIP (already present)"
fi
pane send-keys -t check 'ls | absent-consumer-1280; echo $? > missing' Enter
wait_for missing
test "$(cat missing)" = 127
pane send-keys -t check "yq '.value' pane-visible.yaml > value && glow sample.md > rendered && echo ok > wrappers-ok" Enter
wait_for wrappers-ok
grep -qx 42 value
grep -q pane-visible rendered
pane send-keys -t check 'clear; nnn; echo $? > nnn-exit' Enter
i=0
until pane capture-pane -p -t check > screen && grep -q live-entry.txt screen; do
    i=$((i + 1))
    test ! -e nnn-exit && test "$i" -le 30 || { pane capture-pane -p -t check; exit 1; }
    sleep 0.5
done
test ! -e nnn-exit
pane send-keys -t check q
wait_for nnn-exit
test "$(cat nnn-exit)" = 0
# The pane expands its own PID.
# shellcheck disable=SC2016
pane send-keys -t check 'echo "$ASHELL_WORKER_PID" > after' Enter
wait_for after
test "$(cat before)" -gt 0
test "$(cat before)" = "$(cat after)"
pane kill-server
label="override-$$-${root##*/}"
export XDG_CONFIG_HOME="$root/override-dir"
test ! -e "$XDG_CONFIG_HOME"
pane new-session -d -s check -x 80 -y 24 -c "$root"
sleep 2
pane send-keys -t check 'test "$XDG_CONFIG_HOME" = "$PWD/override-dir" && test ! -e "$XDG_CONFIG_HOME"; echo $? > override-status' Enter
wait_for override-status
test "$(cat override-status)" = 0
test ! -e "$XDG_CONFIG_HOME"
echo TMUX_PANE_EXEC_PASS
