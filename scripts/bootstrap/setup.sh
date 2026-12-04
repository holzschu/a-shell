#!/bin/sh
# a-Shell bootstrap — Phases 2–3 (+ helpers for 1/4/5)
# Run inside full a-Shell (not mini), with network access:
#   sh setup.sh
#   SETUP_OPTIONAL=1 sh setup.sh
#   SETUP_SKIP_PACKAGES=1 sh setup.sh
#   SETUP_FORCE=1 sh setup.sh
#   curl -fsSL <raw-url>/scripts/bootstrap/setup.sh | sh
#
# References:
#   https://github.com/holzschu/a-shell
#   https://github.com/holzschu/a-Shell-commands
#   https://github.com/holzschu/ios_system
#
# Note: set -u only (not -e). Device ash probes and optional installs must not abort the run.

set -u

BOOTSTRAP_VERSION=1.2.3
DOCS="${HOME:-$HOME}"
# a-Shell remaps HOME → Documents; also accept explicit Documents.
case "$DOCS" in
  */Documents) : ;;
  *)
    if [ -d "$DOCS/Documents" ]; then DOCS="$DOCS/Documents"; fi
    ;;
esac

BIN_DIR="$DOCS/bin"
PROFILE="$DOCS/.profile"
SECRETS="$DOCS/.secrets.env"
PKG_MARK="$DOCS/.pkg"
BOOTSTRAP_DIR="$DOCS/.ashell-bootstrap"
# ash-safe SCRIPT_DIR (avoid dirname -- which some ash builds lack)
SCRIPT_DIR=$(CDPATH= cd -- "${0%/*}" 2>/dev/null && pwd) || SCRIPT_DIR=""
case "$0" in
  */*) : ;;
  *) SCRIPT_DIR=$(pwd) ;;
esac

log() { printf '%s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

need_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    die "missing command: $1 (install full a-Shell from the App Store, not mini)"
  fi
}

detect_root() {
  # Prefer sibling files when setup.sh is already on device next to packages.conf
  if [ -n "$SCRIPT_DIR" ] && [ -f "$SCRIPT_DIR/packages.conf" ]; then
    printf '%s\n' "$SCRIPT_DIR"
    return
  fi
  if [ -f "./packages.conf" ]; then
    printf '%s\n' "."
    return
  fi
  # Fresh install via curl | sh — materialize templates from embedded heredocs only
  printf '%s\n' ""
}

install_dirs() {
  mkdir -p "$BIN_DIR" "$BOOTSTRAP_DIR" "$DOCS/workspace" "$DOCS/Themes" 2>/dev/null || true
  # Shortcuts default directory (~shortcuts / $SHORTCUTS)
  mkdir -p "$DOCS/shortcuts" 2>/dev/null || true
  log "dirs: bin= $BIN_DIR"
  log "dirs: workspace= $DOCS/workspace (use pickFolder → iCloud/On My iPhone/a-Shell-Workspace and bookmark it)"
}

# Replace existing ASHELL_BOOTSTRAP block when SETUP_FORCE=1; otherwise skip if present.
write_profile() {
  if [ -f "$PROFILE" ] && grep -q 'ASHELL_BOOTSTRAP' "$PROFILE" 2>/dev/null; then
    if [ "${SETUP_FORCE:-0}" != 1 ]; then
      log ".profile already bootstrapped (set SETUP_FORCE=1 to replace block)"
      return
    fi
    log "SETUP_FORCE=1: replacing ASHELL_BOOTSTRAP block in $PROFILE"
    tmp="$PROFILE.setup.$$"
    # Drop previous bootstrap block (begin…end inclusive)
    awk '
      /ASHELL_BOOTSTRAP begin/ {skip=1; next}
      /ASHELL_BOOTSTRAP end/ {skip=0; next}
      !skip {print}
    ' "$PROFILE" > "$tmp" 2>/dev/null || cp "$PROFILE" "$tmp"
    mv "$tmp" "$PROFILE"
  else
    log "writing bootstrap block to $PROFILE"
    touch "$PROFILE" 2>/dev/null || : > "$PROFILE"
  fi

  cat >> "$PROFILE" <<'EOF'

# --- ASHELL_BOOTSTRAP begin ---
# Loaded automatically when a-Shell opens a window / starts a session.
export PATH="$HOME/bin:$PATH"
export EDITOR="${EDITOR:-vim}"
export PYTHONUTF8=1
# Optional secrets (API tokens). Create from .secrets.env.example — never commit real values.
if [ -f "$HOME/.secrets.env" ]; then
  # shellcheck disable=SC1090
  . "$HOME/.secrets.env"
fi
# Prefer bookmarked workspace when present (after: pickFolder → bookmark workspace)
# showmarks lines look like: ~workspace: /path
if command -v showmarks >/dev/null 2>&1; then
  if showmarks 2>/dev/null | grep -q '~workspace:'; then
    # jump is interactive-safe; ignore failure in non-interactive Shortcut runs
    jump workspace >/dev/null 2>&1 || true
  fi
fi
# --- ASHELL_BOOTSTRAP end ---
EOF
}

write_secrets_example() {
  example="$DOCS/.secrets.env.example"
  if [ -f "$example" ] && [ "${SETUP_FORCE:-0}" != 1 ]; then
    return
  fi
  cat > "$example" <<'EOF'
# Copy to ~/.secrets.env and fill in values. Loaded by .profile.
# Never commit ~/.secrets.env or paste tokens into Shortcuts.
# export TELEGRAM_TOKEN="..."
# export OPENAI_API_KEY="..."
# export GITHUB_TOKEN="..."
# export RELAY_TOKEN="..."
EOF
  log "wrote $example"
}

install_helper_scripts() {
  root=$(detect_root)
  for name in healthcheck.sh run-task.sh echo-json-demo.py secrets-smoke.py install-wasm.sh; do
    src=""
    if [ -n "$root" ] && [ -f "$root/$name" ]; then
      src="$root/$name"
    elif [ -n "$root" ] && [ -f "$root/bin/$name" ]; then
      src="$root/bin/$name"
    fi
    if [ -n "$src" ]; then
      cp "$src" "$BIN_DIR/$name"
      chmod +x "$BIN_DIR/$name" 2>/dev/null || true
      # Convenience names without .sh for PATH commands
      case "$name" in
        healthcheck.sh) cp "$BIN_DIR/$name" "$BIN_DIR/healthcheck"; chmod +x "$BIN_DIR/healthcheck" 2>/dev/null || true ;;
        run-task.sh) cp "$BIN_DIR/$name" "$BIN_DIR/run-task"; chmod +x "$BIN_DIR/run-task" 2>/dev/null || true ;;
        install-wasm.sh) cp "$BIN_DIR/$name" "$BIN_DIR/install-wasm"; chmod +x "$BIN_DIR/install-wasm" 2>/dev/null || true ;;
        echo-json-demo.py|secrets-smoke.py)
          chmod +x "$BIN_DIR/$name" 2>/dev/null || true
          ;;
      esac
      log "installed helper: $BIN_DIR/$name"
    fi
  done

  # Always ensure minimal healthcheck exists even under curl|sh without siblings
  if [ ! -f "$BIN_DIR/healthcheck" ]; then
    cat > "$BIN_DIR/healthcheck" <<'EOF'
#!/bin/sh
set -u
fail=0
check() {
  if command -v "$1" >/dev/null 2>&1; then echo "OK  $1"; else echo "MISS $1"; fail=1; fi
}
echo "a-Shell healthcheck"
check python3
if command -v pip >/dev/null 2>&1 || python3 -m pip --version >/dev/null 2>&1; then echo "OK  pip"; else echo "MISS pip"; fail=1; fi
check pkg
check curl
command -v clang >/dev/null 2>&1 && echo "OK  clang" || echo "MISS clang"
command -v yq >/dev/null 2>&1 && echo "OK  yq" || true
command -v ffmpeg >/dev/null 2>&1 && echo "OK  ffmpeg" || true
if [ -d "$HOME/bin" ]; then echo "OK  ~/bin"; else echo "MISS ~/bin"; fail=1; fi
if [ -f "$HOME/.profile" ]; then echo "OK  ~/.profile"; else echo "MISS ~/.profile"; fi
if command -v showmarks >/dev/null 2>&1; then
  echo "--- bookmarks ---"
  showmarks 2>/dev/null || true
else
  echo "MISS showmarks"
  fail=1
fi
echo "--- write test ---"
tmp="$HOME/tmp/healthcheck.$$"
mkdir -p "$HOME/tmp"
if echo ok > "$tmp"; then rm -f "$tmp"; echo "OK  write ~/tmp"; else echo "MISS write"; fail=1; fi
echo "--- network ---"
if curl -fsS -o /dev/null https://example.com 2>/dev/null; then echo "OK  network"; else echo "MISS network"; fail=1; fi
exit "$fail"
EOF
    chmod +x "$BIN_DIR/healthcheck" 2>/dev/null || true
  fi

  # Minimal install-wasm if source tree not present
  if [ ! -f "$BIN_DIR/install-wasm" ] && [ ! -f "$BIN_DIR/install-wasm.sh" ]; then
    cat > "$BIN_DIR/install-wasm" <<'EOF'
#!/bin/sh
set -u
BIN="${HOME}/bin"
mkdir -p "$BIN"
cmd=${1:-list}
case "$cmd" in
  list) ls -1 "$BIN"/*.wasm 2>/dev/null || true ;;
  install)
    src=${2:-}
    [ -n "$src" ] && [ -f "$src" ] || { echo "usage: install-wasm install <file.wasm> [name]"; exit 2; }
    name=${3:-$(basename "$src")}
    case "$name" in *.wasm) ;; *) name="${name}.wasm" ;; esac
    cp "$src" "$BIN/$name" && chmod +x "$BIN/$name" && echo "installed $BIN/$name"
    ;;
  remove)
    name=${2:-}
    [ -n "$name" ] || { echo "usage: install-wasm remove <name.wasm>"; exit 2; }
    case "$name" in *.wasm) ;; *) name="${name}.wasm" ;; esac
    rm -f "$BIN/$name" && echo "removed $BIN/$name"
    ;;
  *) echo "usage: install-wasm list|install|remove"; exit 2 ;;
esac
EOF
    chmod +x "$BIN_DIR/install-wasm" 2>/dev/null || true
    log "installed minimal helper: $BIN_DIR/install-wasm"
  fi
}

load_packages_conf() {
  root=$(detect_root)
  if [ -n "$root" ] && [ -f "$root/packages.conf" ]; then
    # shellcheck disable=SC1090
    . "$root/packages.conf"
  else
    # Embedded defaults if conf not beside setup.sh
    PKG_PACKAGES="yq json2csv base64 xz zip sqlite3 git rg shellcheck pandoc coreutils"
    PKG_OPTIONAL="llvm-22"
    PIP_PACKAGES="requests httpx pyyaml python-dateutil yt-dlp"
  fi
}

pkg_already_installed() {
  name=$1
  # a-Shell records installed packages under ~/.pkg (often ~/.pkg/<name> or a list file)
  if [ -d "$PKG_MARK" ]; then
    if [ -e "$PKG_MARK/$name" ] || [ -e "$PKG_MARK/${name}.pkg" ]; then
      return 0
    fi
  fi
  if [ -f "$PKG_MARK" ] && grep -qx "$name" "$PKG_MARK" 2>/dev/null; then
    return 0
  fi
  # Fallback: command already on PATH with same name
  if command -v "$name" >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

pkg_available() {
  name=$1
  # Prefer live list from upstream (same host pkg uses); fall back to pkg search.
  list_url="${PKG_SERVER:-https://raw.githubusercontent.com/holzschu/a-Shell-commands/master/}list"
  if curl -fsS --max-time 30 "$list_url" 2>/dev/null | grep -E "^${name}$" >/dev/null 2>&1; then
    return 0
  fi
  pkg search "$name" 2>/dev/null | grep -E "^${name}$" >/dev/null 2>&1
}

install_pkg_list() {
  list=$1
  label=$2
  log "=== pkg ($label) ==="
  # shellcheck disable=SC2086
  for raw in $list; do
    case "$raw" in
      \#*|'') continue ;;
    esac
    name=$raw
    if pkg_already_installed "$name"; then
      log "pkg skip (already present): $name"
      continue
    fi
    if pkg_available "$name"; then
      log "pkg install $name"
      pkg install "$name" || warn "pkg install failed: $name"
    else
      warn "pkg not in server list (skipped): $name"
    fi
  done
}

install_pip_list() {
  log "=== pip ==="
  need_cmd python3
  if ! command -v pip >/dev/null 2>&1 && ! python3 -m pip --version >/dev/null 2>&1; then
    die "pip not available"
  fi
  # shellcheck disable=SC2086
  for raw in $PIP_PACKAGES; do
    case "$raw" in
      \#*|'') continue ;;
    esac
    log "pip install $raw"
    python3 -m pip install -U "$raw" || warn "pip install failed (often needs pure Python): $raw"
  done
}

chmod_bin() {
  log "=== chmod ~/bin ==="
  if [ -d "$BIN_DIR" ]; then
    # Prefer a portable for-loop (find -exec is flaky / missing flags on some ash builds)
    for f in "$BIN_DIR"/*; do
      [ -e "$f" ] || continue
      case "$f" in
        *.json|*.md|*.txt|*.example) continue ;;
      esac
      chmod +x "$f" 2>/dev/null || true
    done
  fi
}

# Confirm PATH helpers landed; warn (do not abort) if a name is missing.
verify_helpers() {
  log "=== verify helpers in $BIN_DIR ==="
  missing=0
  for name in healthcheck healthcheck.sh run-task run-task.sh install-wasm; do
    if [ -f "$BIN_DIR/$name" ]; then
      log "OK  $BIN_DIR/$name"
    else
      warn "missing helper: $BIN_DIR/$name"
      missing=1
    fi
  done
  for name in echo-json-demo.py secrets-smoke.py; do
    if [ -f "$BIN_DIR/$name" ]; then
      log "OK  $BIN_DIR/$name"
    else
      warn "missing helper: $BIN_DIR/$name (copy full bootstrap kit, not setup.sh alone)"
      missing=1
    fi
  done
  if [ "$missing" -eq 0 ]; then
    log "helpers: all expected files present"
  fi
}

phase1_hints() {
  cat <<EOF

=== Phase 1 (manual on iPhone — cannot fully automate) ===
1) App Store: install full "a-Shell" (not a-Shell mini).
2) In a-Shell run:  pickFolder
   → choose On My iPhone/iCloud Drive → folder a-Shell-Workspace
   → then:  bookmark   and optionally:  renamemark <id> workspace
3) iOS Settings → a-Shell → allow Local Network if using relay/API on LAN.
4) Open Shortcuts → add action "Execute Command" (a-Shell) and confirm it appears.
5) Windows Relay (Giai đoạn 8) is a separate workstream — see scripts/windows-relay/README.md
   (not required to close Tier A / phases 6–7).

EOF
}

main() {
  log "a-Shell bootstrap v$BOOTSTRAP_VERSION"
  need_cmd pkg
  need_cmd python3
  need_cmd curl

  # Rough full-vs-mini hint
  if command -v clang >/dev/null 2>&1; then
    log "detected clang → looks like full a-Shell"
  else
    warn "clang not found — you may be on a-Shell mini; Phase 2 C/TeX features will be incomplete"
  fi

  install_dirs
  load_packages_conf
  write_profile
  write_secrets_example
  install_helper_scripts

  if [ "${SETUP_SKIP_PACKAGES:-0}" = 1 ]; then
    log "SETUP_SKIP_PACKAGES=1 — skipping pkg/pip installs"
  else
    install_pkg_list "$PKG_PACKAGES" "default"
    if [ "${SETUP_OPTIONAL:-0}" = 1 ]; then
      install_pkg_list "$PKG_OPTIONAL" "optional"
    fi
    install_pip_list
  fi

  chmod_bin
  verify_helpers
  phase1_hints

  log "=== next ==="
  log "Helpers installed under: $BIN_DIR"
  log "Concrete one-liner (use this — do not assume \$HOME/bin):  $BIN_DIR/healthcheck"
  # Some a-Shell sessions leave $HOME at Application/<UUID>, while setup writes Documents/bin.
  if [ "${HOME:-}/bin" != "$BIN_DIR" ]; then
    warn "\$HOME/bin (${HOME:-}/bin) != install dir ($BIN_DIR)"
    warn "ls ~/bin may fail; prefer:  $BIN_DIR/healthcheck"
  fi
  log "1) Prefer absolute path above, OR:  export PATH=\"$BIN_DIR:\$PATH\"  then:  healthcheck"
  log "   From bootstrap dir (prompt [bootstrap]$):  sh ./healthcheck.sh  |  sh ../bin/healthcheck"
  log "   Do NOT run Documents/bin/... from inside bootstrap — that resolves to bootstrap/Documents/bin."
  log "   Documents/bin/... is only valid after:  cd \"\$HOME\"  (when \$HOME is Documents)."
  log "   If healthcheck INFO missing ASHELL_BOOTSTRAP / install-wasm:  SETUP_FORCE=1 sh ./setup.sh  then re-check."
  log "   If  . ~/.profile  fails with '.: command not found', skip it — use absolute path / export PATH / new window."
  log "2) Complete pickFolder / bookmark workspace (Phase 1)"
  log "3) Shortcuts: Execute Command → e.g.  run-task demo"
  log "4) WASM helpers: install-wasm list | install-wasm install ./tool.wasm"
  printf '%s\n' "$BOOTSTRAP_VERSION" > "$BOOTSTRAP_DIR/version"
  log "done."
}

main "$@"
