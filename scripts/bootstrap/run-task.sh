#!/bin/sh
# Phase 4 — Shortcut-friendly task runner with a clean stdout contract.
# Usage (Shortcuts Execute Command, Keep Open off / silent):
#   run-task demo
#   run-task json-demo
#   run-task secrets-smoke
#   run-task health
#   run-task wasm-list
#   run-task sh 'echo hello'
# Optional: end with x-callback into another Shortcut when RUN_CALLBACK=1
#   RUN_CALLBACK=1 CALLBACK_SHORTCUT=NotifyDone run-task demo

set -u

task=${1:-demo}
if [ "$#" -gt 0 ]; then
  shift
fi

emit_json() {
  # Prefer python for JSON; fall back to hand-built string
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$@" <<'PY'
import json, sys
print(json.dumps(json.loads(sys.argv[1]), ensure_ascii=False))
PY
    return
  fi
  printf '%s\n' "$1"
}

case "$task" in
  demo)
    printf '%s\n' "a-Shell bootstrap demo OK"
    ;;
  json-demo|echo-json)
    # Capture stdout only; discard stderr; emit the last line that starts with '{'
    out=""
    if [ -x "$HOME/bin/echo-json-demo.py" ] || [ -f "$HOME/bin/echo-json-demo.py" ]; then
      out=$(python3 "$HOME/bin/echo-json-demo.py" "$@" 2>/dev/null) || out=""
    else
      out=$(emit_json '{"ok":true,"task":"json-demo","source":"run-task"}' 2>/dev/null) || out=""
    fi
    line=$(printf '%s\n' "$out" | grep '^{' | tail -n 1)
    if [ -n "$line" ]; then
      printf '%s\n' "$line"
    else
      printf '%s\n' '{"ok":false,"error":"no json line from echo-json-demo"}'
      exit 1
    fi
    ;;
  secrets-smoke)
    # Presence-only JSON for known secret keys; never print values.
    out=""
    if [ -x "$HOME/bin/secrets-smoke.py" ] || [ -f "$HOME/bin/secrets-smoke.py" ]; then
      out=$(python3 "$HOME/bin/secrets-smoke.py" "$@" 2>/dev/null) || out=""
    else
      out=$(emit_json '{"ok":false,"error":"secrets-smoke.py missing; run setup.sh"}' 2>/dev/null) || out=""
    fi
    line=$(printf '%s\n' "$out" | grep '^{' | tail -n 1)
    if [ -n "$line" ]; then
      printf '%s\n' "$line"
    else
      printf '%s\n' '{"ok":false,"error":"no json line from secrets-smoke"}'
      exit 1
    fi
    ;;
  health)
    if command -v healthcheck >/dev/null 2>&1; then
      healthcheck
    elif [ -f "$HOME/bin/healthcheck.sh" ]; then
      sh "$HOME/bin/healthcheck.sh"
    else
      printf '%s\n' '{"ok":false,"error":"healthcheck missing; run setup.sh"}'
      exit 1
    fi
    ;;
  wasm-list)
    if command -v install-wasm >/dev/null 2>&1; then
      install-wasm list
    elif [ -f "$HOME/bin/install-wasm.sh" ]; then
      sh "$HOME/bin/install-wasm.sh" list
    elif [ -f "$HOME/bin/install-wasm" ]; then
      sh "$HOME/bin/install-wasm" list
    else
      printf '%s\n' '{"ok":false,"error":"install-wasm missing; run setup.sh"}'
      exit 1
    fi
    ;;
  sh|shell)
    # run-task sh 'python3 -c "print(1)"'
    cmd=$*
    if [ -z "$cmd" ]; then
      printf '%s\n' '{"ok":false,"error":"empty command"}'
      exit 2
    fi
    sh -c "$cmd"
    ;;
  clipboard)
    # Large / binary-ish text → pbcopy; Shortcuts can also Put File to workspace
    text=${1:-}
    if [ -z "$text" ]; then
      text=$(cat)
    fi
    if command -v pbcopy >/dev/null 2>&1; then
      printf '%s' "$text" | pbcopy
      printf '%s\n' '{"ok":true,"via":"pbcopy"}'
    else
      printf '%s\n' '{"ok":false,"error":"pbcopy missing"}'
      exit 1
    fi
    ;;
  *)
    printf '%s\n' "unknown task: $task" >&2
    printf '%s\n' "usage: run-task demo|json-demo|secrets-smoke|health|wasm-list|clipboard|sh <cmd>" >&2
    exit 2
    ;;
esac

# Optional reverse callback into Shortcuts
if [ "${RUN_CALLBACK:-0}" = 1 ] && [ -n "${CALLBACK_SHORTCUT:-}" ]; then
  # Keep input minimal; Shortcuts can continue the flow.
  name=$(printf '%s' "$CALLBACK_SHORTCUT" | sed 's/ /%20/g')
  if command -v open >/dev/null 2>&1; then
    open "shortcuts://x-callback-url/run-shortcut?name=${name}" >/dev/null 2>&1 || true
  elif command -v openurl >/dev/null 2>&1; then
    openurl "shortcuts://x-callback-url/run-shortcut?name=${name}" >/dev/null 2>&1 || true
  fi
fi
