#!/bin/sh
# Run in a-Shell with the path to a fork-enabled Bash or Zsh module.
# A final exec stays in the app. A command followed by another runs in a Worker.
set -eu
shell=${1:?pass the path to bash.wasm or zsh.wasm}
# Dash adds one argument. Exercise the last valid slot on the spawn wire.
long_help='pkg help'
i=0
while [ "$i" -lt 253 ]; do
    long_help="$long_help x"
    i=$((i + 1))
done
for command in 'cowsay Hello' 'tree.wasm3 --version' 'file.wasm3 --version' 'tree --version' 'pkg help' "$long_help"; do
    case "$command" in
        pkg*) expected="Usage: pkg" ;;
        cowsay*) expected=Hello ;;
        tree*) expected=tree ;;
        file*) expected=file ;;
    esac
    direct=$(wasmkit "$shell" -c "exec $command")
    child=$(wasmkit "$shell" -c "$command; exit \$?")
    for output in "$direct" "$child"; do
        case "$output" in
            *"$expected"*) ;;
            *) echo "Missing output for $command" >&2; exit 1 ;;
        esac
    done
    echo "PASS $command"
done
