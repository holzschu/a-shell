#!/bin/sh
# Run in the a-Shell terminal on a file in iCloud Drive that this device has
# not downloaded yet: create it on another device, wait until it is listed here,
# and check that `ls -lO FILE` shows "dataless". Reading it downloads it, so use
# a fresh file for each run. `nvim` runs its editor server in a shell worker,
# which reads the file and writes FILE.result next to it.
set -eu
file=${1:?usage: worker-cloud-download.sh FILE}
case $(ls -lO "$file") in
  *dataless*) ;;
  *) printf '%s is already downloaded; use a fresh file\n' "$file" >&2; exit 2 ;;
esac
rm -f "$file.result"
nvim -u NONE -i NONE -n -c 'lua
local size = vim.fn.getfsize(vim.fn.argv(0))
local bytes = vim.fn.line2byte(vim.fn.line("$") + 1) - 1 - (vim.bo.eol and 0 or 1)
local pass = vim.env.ASHELL_WORKER_PID and size > 0 and bytes == size
local f = assert(io.open(vim.fn.argv(0) .. ".result", "w"))
f:write(("worker=%s size=%d buffer=%d %s\n"):format(vim.env.ASHELL_WORKER_PID, size, bytes, pass and "PASS" or "FAIL"))
f:close()' -c 'qall!' -- "$file"
result=$(cat "$file.result")
rm -f "$file.result"
printf '%s\n' "$result"
case $result in
  *' PASS') printf 'WORKER_CLOUD_DOWNLOAD_PASS\n' ;;
  *) exit 1 ;;
esac
