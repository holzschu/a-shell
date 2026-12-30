#!/bin/bash
set -eu
here=$(cd "$(dirname "$0")" && pwd)
workers="$here/../../../ShellWorkers"
out=$(mktemp -d)
trap 'rm -f "$out/check"; rmdir "$out"' EXIT
xcrun clang -Wall -Wextra -Werror -I"$here" -I"$workers" "$here/check.c" "$workers/SceneCommandInput.m" -o "$out/check"
"$out/check"
