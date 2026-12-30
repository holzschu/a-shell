#!/bin/sh
# A busy package must remain listed so removal can be retried.
set -eu
repo=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "${work:?}"' EXIT
export HOME="$work" APPDIR="$work" PATH="$work/bin:/usr/bin:/bin"
mkdir -p "$HOME/Documents/.pkg" "$APPDIR/bin"
for exe in sh rm ls; do ln -s "$(command -v "$exe")" "$APPDIR/bin/$exe"; done
printf '#!/bin/sh\nexit 0\n' > "$APPDIR/bin/mandocdb"
chmod +x "$APPDIR/bin/mandocdb"
for app in Resources Resources_mini; do
    pkg=$repo/$app/bin/pkg
    receipt=$HOME/Documents/.pkg/llvm-22
    printf "test ! -d \"%s/locked\"\n" "$HOME" > "$receipt"
    mkdir "$HOME/locked"
    if sh "$pkg" remove llvm-22; then exit 1; fi
    sh "$pkg" list | grep -Fx llvm-22
    rmdir "$HOME/locked"
    sh "$pkg" remove llvm-22
    test ! -f "$receipt"
    printf "exit 0\n" > "$receipt"
    if sh "$pkg" remove missing llvm-22; then exit 1; fi
    test ! -f "$receipt"
done
