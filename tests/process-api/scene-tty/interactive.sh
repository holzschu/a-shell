# Source from an interactive Bash or Zsh running in a-Shell.
check_native_terminal() {
    local listing
    [[ -t 0 && -t 1 && -t 2 ]] || { echo "expected an interactive terminal" >&2; return 1; }
    echo "The first directory name should have color."
    CLICOLOR=1 "$APPDIR/bin/ls" -d . || return 1
    listing=$(CLICOLOR=1 "$APPDIR/bin/ls" -d .) || return 1
    [[ $listing == . ]] || { echo "unexpected redirected listing" >&2; return 1; }
    tree --version || return 1
    echo "Expect a pager. Press q to return to the same shell."
    less "${1:?pass the path to a long text file}"
}
check_native_terminal "$@"
