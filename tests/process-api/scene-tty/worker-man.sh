# Source from Bash or Zsh running under wasmkit on an iPhone.
check_worker_man() {
    echo 'Expect LS(1) twice. Press q in each pager.'
    man ls || return 1
    TMPDIR="$PWD" man ls || return 1
    echo 'PASS returned from both manual pages'
}
check_worker_man
