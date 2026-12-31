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
set -- 'cowsay Hello' 'tree.wasm3 --version' 'file.wasm3 --version' 'tree --version' 'pkg help' "$long_help"
set -- "$@" 'pip list' 'ipython --version' '"$APPDIR/Library/bin/pip" --version'
if [ -f "$APPDIR/bin/json_pp" ]; then
    set -- "$@" 'json_pp -V'
fi
for command do
    case "$command" in
        pkg*) expected="Usage: pkg" ;;
        cowsay*) expected=Hello ;;
        tree*) expected=tree ;;
        file*) expected=file ;;
        'pip list') expected=Package ;;
        *pip*) expected='pip ' ;;
        ipython*|json_pp*) expected='[0-9]*.[0-9]*' ;;
    esac
    direct=$(wasmkit "$shell" -c "exec $command")
    child=$(wasmkit "$shell" -c "$command; exit \$?")
    for output in "$direct" "$child"; do
        case "$output" in
            *$expected*) ;;
            *) echo "Missing output for $command" >&2; exit 1 ;;
        esac
    done
    echo "PASS $command"
done

# Explicitly launch the same shell on a second script with a literal argument.
case $shell in
    /*) ;;
    *) shell=$PWD/$shell ;;
esac
outer=$(mktemp "$HOME/Documents/.outer.XXXXXX")
inner=$(mktemp "$HOME/Documents/.inner.XXXXXX")
trap 'rm -f "$outer" "$inner"' EXIT
printf '%s\n' 'exec "$@"' > "$outer"
printf '%s\n' 'printf "inner:<%s>\n" "$1"' > "$inner"
test "$(wasmkit "$shell" "$outer" "$shell" "$inner" 'two words')" = 'inner:<two words>'

# Use a stale app path like a pip entry point after an iOS update.
mkdir -p "$HOME/Library/bin"
installed=$(mktemp "$HOME/Library/bin/ashell-test.XXXXXX")
trap 'rm -f "$installed" "$outer" "$inner"' EXIT
printf '%s\n' '#!/private/var/containers/Bundle/Application/OLD/App.app/Library/bin/python3' \
    'import sys' 'print("installed:<%s>, count=%d" % (sys.argv[1], len(sys.argv)-1))' > "$installed"
chmod 755 "$installed"
for command in 'exec "$1" "two words" ""' '"$1" "two words" ""; exit $?'; do
    test "$(wasmkit "$shell" -c "$command" sh "$installed")" = 'installed:<two words>, count=2'
done
chmod 644 "$installed"
for command in 'exec "$1" "two words" ""' '"$1" "two words" ""; exit $?'; do
    status=0
    wasmkit "$shell" -c "$command" sh "$installed" || status=$?
    test "$status" = 126 || { echo "Expected permission failure (126), got $status" >&2; exit 1; }
done
