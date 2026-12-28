#!/bin/sh
# Run in a-Shell with the path to a fork-enabled Bash or Zsh module.
# A final exec stays in the app. A command followed by another runs in a Worker.
set -eu
shell=${1:?pass the path to bash.wasm or zsh.wasm}
for command in 'cowsay Hello' 'tree.wasm3 --version' 'file.wasm3 --version' 'tree --version' 'pkg help'; do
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
