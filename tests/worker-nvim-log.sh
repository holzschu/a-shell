#!/bin/sh
# Run in a tmux pane of a-Shell Mini after `nvim --headless +quit` in the main
# terminal: that run exports Neovim's default log path under Library into the
# app's environment, and new panes inherit it.
set -eu
: "${ASHELL_WORKER_PID:?run this probe in a tmux pane}"
printf 'inherited=%s\n' "${NVIM_LOG_FILE:-unset}"
nvim --headless -u NONE -i NONE -c 'lua
local wanted, actual = vim.env.__NVIM_LOG_FILE_WANT, vim.env.NVIM_LOG_FILE
io.stdout:write(("wanted=%s actual=%s\n"):format(wanted, actual))
local ok = not wanted and actual == vim.env.XDG_STATE_HOME .. "/nvim/nvim.log" and vim.uv.fs_stat(actual)
vim.cmd(ok and "qall!" or "cquit")'
printf 'WORKER_NVIM_LOG_PASS\n'
