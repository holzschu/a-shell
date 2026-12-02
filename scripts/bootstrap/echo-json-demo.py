#!/usr/bin/env python3
"""Phase 4 demo: print a single clean JSON object on stdout for Shortcuts."""

from __future__ import annotations

import json
import os
import sys
import warnings
from datetime import datetime, timezone

# Keep stdout free of platform / warning noise for Shortcuts capture.
warnings.filterwarnings("ignore")
os.environ.setdefault("PYTHONWARNINGS", "ignore")


def main() -> int:
    payload = {
        "ok": True,
        "task": "echo-json-demo",
        "ts": datetime.now(timezone.utc).isoformat(),
        "python": sys.version.split()[0],
        "home": os.environ.get("HOME"),
        "argv": sys.argv[1:],
    }
    # Exactly one JSON line on stdout; nothing else.
    sys.stdout.write(json.dumps(payload, ensure_ascii=False) + "\n")
    sys.stdout.flush()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
