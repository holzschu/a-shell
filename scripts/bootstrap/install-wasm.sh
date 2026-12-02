#!/bin/sh
# Install / list / remove WASI .wasm binaries into ~/bin (on PATH via .profile).
# Usage:
#   install-wasm list
#   install-wasm install ./tool.wasm [name]
#   install-wasm remove tool.wasm
#
# a-Shell runs ~/bin/*.wasm via its WASI host when the basename is invoked.

set -u

BIN_DIR="${HOME}/bin"
case "${HOME:-}" in
  */Documents) : ;;
  *)
    if [ -d "${HOME}/Documents/bin" ]; then
      BIN_DIR="${HOME}/Documents/bin"
    fi
    ;;
esac

mkdir -p "$BIN_DIR" 2>/dev/null || true

cmd=${1:-list}
if [ "$#" -gt 0 ]; then
  shift
fi

normalize_name() {
  name=$1
  case "$name" in
    *.wasm) printf '%s\n' "$name" ;;
    *) printf '%s.wasm\n' "$name" ;;
  esac
}

case "$cmd" in
  list|ls)
    found=0
    for f in "$BIN_DIR"/*.wasm; do
      [ -e "$f" ] || continue
      found=1
      printf '%s\n' "$f"
    done
    if [ "$found" -eq 0 ]; then
      printf '%s\n' "(no .wasm binaries in $BIN_DIR)" >&2
    fi
    ;;
  install|add)
    src=${1:-}
    if [ -z "$src" ] || [ ! -f "$src" ]; then
      printf '%s\n' "usage: install-wasm install <file.wasm> [name]" >&2
      exit 2
    fi
    if [ -n "${2:-}" ]; then
      dest_name=$(normalize_name "$2")
    else
      dest_name=$(normalize_name "$(basename "$src")")
    fi
    dest="$BIN_DIR/$dest_name"
    cp "$src" "$dest" || {
      printf '%s\n' "ERROR: copy failed" >&2
      exit 1
    }
    chmod +x "$dest" 2>/dev/null || true
    printf '%s\n' "installed $dest"
    printf '%s\n' "invoke as: ${dest_name%.wasm}   (a-Shell WASI host)"
    ;;
  remove|rm|uninstall)
    name=${1:-}
    if [ -z "$name" ]; then
      printf '%s\n' "usage: install-wasm remove <name.wasm>" >&2
      exit 2
    fi
    dest_name=$(normalize_name "$name")
    dest="$BIN_DIR/$dest_name"
    if [ ! -e "$dest" ]; then
      printf '%s\n' "not found: $dest" >&2
      exit 1
    fi
    rm -f "$dest"
    printf '%s\n' "removed $dest"
    ;;
  -h|--help|help)
    printf '%s\n' "usage: install-wasm list|install <file.wasm> [name]|remove <name>"
    ;;
  *)
    printf '%s\n' "unknown command: $cmd" >&2
    printf '%s\n' "usage: install-wasm list|install <file.wasm> [name]|remove <name>" >&2
    exit 2
    ;;
esac
