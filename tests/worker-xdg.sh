#!/bin/sh
# Run from a Herdr worker in a disposable a-Shell Mini container.
set -eu
: "${ASHELL_WORKER_PID:?run this probe in a Herdr worker}"

# Measure actual file creation, including on the unmodified worker.
python3 -c '
import importlib, os, sys, tempfile
from pathlib import Path

root = Path.home() / "Documents"
expected = {
    "XDG_CONFIG_HOME": root / ".config",
    "XDG_DATA_HOME": root / ".local/share",
    "XDG_STATE_HOME": root / ".local/state",
    "XDG_CACHE_HOME": root / ".cache",
    "PYTHONPYCACHEPREFIX": root / ".cache/python",
}
passed = True
for key, target in expected.items():
    value = os.environ.get(key)
    if value:
        try:
            os.makedirs(value, exist_ok=True)
            with tempfile.NamedTemporaryFile(dir=value):
                pass
            result = "writable"
        except OSError as error:
            result = f"denied ({error.errno})"
    else:
        result = "unset"
    print(f"{key}: {result}: {value}", flush=True)
    passed &= result == "writable" and value == str(target)

with tempfile.TemporaryDirectory(dir=root) as source:
    (Path(source) / "worker_xdg_module.py").write_text("value = 42\n")
    sys.path.insert(0, source)
    module = importlib.import_module("worker_xdg_module")
    assert module.value == 42
    cached = Path(module.__cached__)
    print(f"Python bytecode: {cached.is_file()}: {cached}", flush=True)
    assert passed, "expected writable worker defaults in Documents"
    assert sys.pycache_prefix == str(expected["PYTHONPYCACHEPREFIX"])
    assert cached.is_relative_to(sys.pycache_prefix) and cached.stat().st_size > 0
'
printf 'WORKER_PYTHON_CACHE_PASS\n'

# lg2 reads its default user configuration from $XDG_CONFIG_HOME/git/config.
mkdir -p "$XDG_CONFIG_HOME/git"
(set -C; printf '[user]\n\tname = Worker XDG Probe\n' > "$XDG_CONFIG_HOME/git/config")
trap 'rm "$XDG_CONFIG_HOME/git/config"' EXIT
mkdir lg2-probe
cd lg2-probe
lg2 init .
lg2 config user.name > name.out
grep -Fx 'Worker XDG Probe' name.out
printf 'WORKER_XDG_PASS\n'
