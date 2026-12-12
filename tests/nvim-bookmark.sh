#!/bin/sh
# Open a file in a bookmarked folder (default ~cloud) from ~/Documents with nvim.
# The editor server runs in a shell worker, which must be granted the folder.
# Run in the a-Shell Mini terminal on a device: the Simulator does not enforce
# the app sandbox, so it passes there with or without that grant.
# Usage: sh nvim-bookmark.sh [bookmark-name]
set -eu
name=${1:-cloud}
folder=$(showmarks "$name" | sed -n "s|^~$name: ||p")
[ -d "$folder" ] || { echo "no bookmarked folder ~$name"; exit 2; }
# A folder under HOME is already reachable by the worker, so it proves nothing.
case "$folder/" in "$HOME"/* | /private"$HOME"/*) echo "~$name is inside HOME; bookmark an outside folder"; exit 2;; esac
cd "$HOME/Documents"
fixture="$folder/nvim-bookmark-$$.txt"
out="$HOME/Documents/nvim-bookmark-$$.out"
trap 'rm -f "$fixture" "$out"' EXIT
echo 'bookmark fixture' > "$fixture"
nvim -u NONE -i NONE -c "call writefile([getline(1)], '$out')" -c 'qa!' "$fixture"
if [ "$(cat "$out" 2>/dev/null)" = 'bookmark fixture' ]; then
    echo NVIM_BOOKMARK_PASS
else
    echo NVIM_BOOKMARK_FAIL
    exit 1
fi
