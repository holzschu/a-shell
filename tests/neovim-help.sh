#!/bin/bash
# Exercise the packaged help runtime with Neovim 0.12.6 on the host.
set -eu
runtime=${1:?expected the packaged nvim directory}
VIMRUNTIME="$runtime" nvim --headless -i NONE --clean -n \
    -c 'help options' -c 'let first = bufnr()' \
    -c 'help api' -c 'call assert_equal(0, bufloaded(first))' \
    -c 'pop' -c 'call assert_equal("options.txt", expand("%:t"))' \
    -c 'enew' -c 'call assert_equal("", &l:bufhidden)' \
    -c 'if len(v:errors) | echo join(v:errors) | cquit | endif' -c 'qa!'
