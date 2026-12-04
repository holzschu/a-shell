#!/usr/bin/env python3
"""Phase 7 demo: report whether known secret keys are set — never print values."""

from __future__ import annotations

import json
import os
import sys
import warnings

# Keep stdout free of platform / warning noise for Shortcuts capture.
warnings.filterwarnings("ignore")
os.environ.setdefault("PYTHONWARNINGS", "ignore")

# Keys mirrored from .secrets.env.example — presence only, never values.
KNOWN_KEYS = (
    "TELEGRAM_TOKEN",
    "OPENAI_API_KEY",
    "GITHUB_TOKEN",
    "RELAY_TOKEN",
)


def _present(name: str) -> bool:
    val = os.environ.get(name)
    return bool(val) and bool(str(val).strip())


def main() -> int:
    keys = {name: _present(name) for name in KNOWN_KEYS}
    payload = {
        "ok": True,
        "task": "secrets-smoke",
        "keys": keys,
        "any_present": any(keys.values()),
        "secrets_file_hint": "~/.secrets.env (loaded by .profile; never commit)",
    }
    # Exactly one JSON line on stdout; nothing else — no secret values.
    sys.stdout.write(json.dumps(payload, ensure_ascii=False) + "\n")
    sys.stdout.flush()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
