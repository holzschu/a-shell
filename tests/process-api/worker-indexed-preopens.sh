#!/bin/bash
# Replay with a prebuilt macOS WasmKitCommand test Runner that exports no preopen hook.
# Arguments must be absolute. Use macOS 26+ for descriptor-confined path resolution.
set -euo pipefail

if [[ $# != 5 ]]; then
    printf 'Usage: %s WASMKIT_RUNNER IOS_SYSTEM_SOURCE RED_SOURCE GREEN_SOURCE OUTPUT_DIR\n' "$0" >&2
    exit 2
fi
runner=$1 runtime=$2 red=$3 green=$4 out=$5
mkdir "$out"
mkdir -p "$out/include/ios_system" "$out/work/cwd/sub"

# Use the runtime's declarations. UIKit is unused by NativePane.m and unavailable on macOS.
sed '/^#import <UIKit\/UIKit.h>$/d' "$runtime/ios_system/ios_system.h" > "$out/include/ios_system/ios_system.h"
cp "$runtime/ios_spawn.h" "$out/include/ios_system/"
# The Runner supplies the real WasmKit engine and its stream shim. Resolve
# unrelated iOS functions lazily and provide the unused data import.
printf '%s\n' 'int numPythonInterpreters;' > "$out/ios-storage.c"
printf '%s\n' '_ashell_scene_open_indexed_preopen?' > "$out/exports"

guest="$green/tests/process-api/worker-indexed-preopens.wat"
wasm-tools parse "$guest" -o "$out/guest.wasm"
cat > "$out/legacy.wat" <<'WAT'
(module
  (import "wasi_snapshot_preview1" "fd_prestat_get" (func $prestat (param i32 i32) (result i32)))
  (import "wasi_snapshot_preview1" "proc_exit" (func $exit (param i32)))
  (memory (export "memory") 1)
  (func (export "_start")
    (call $exit (call $prestat (i32.const 3) (i32.const 0)))))
WAT
wasm-tools parse "$out/legacy.wat" -o "$out/legacy.wasm"
printf 'inside\n' > "$out/work/cwd/sub/cwd-marker"
printf 'outside\n' > "$out/work/outside"

build_worker() {
    local source=$1 row=$2
    (
        export TMPDIR="$out"
        /usr/bin/time -lp xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror \
            -Wno-nullability-completeness -Wno-unused-parameter -Wno-error=arc-retain-cycles \
            -I "$out/include" -c "$source/ShellWorkers/NativePane.m" -o "$out/$row.o" &&
        /usr/bin/time -lp xcrun --sdk macosx clang -dynamiclib -framework Foundation \
            -Wl,-undefined,dynamic_lookup -Wl,-dead_strip -Wl,-no_fixup_chains \
            "-Wl,-exported_symbols_list,$out/exports" "$out/$row.o" "$out/ios-storage.c" -o "$out/$row.dylib"
    ) > "$out/$row-build.log" 2>&1 || { cat "$out/$row-build.log" >&2; return 1; }
}

run_guest() {
    local row=$1 image=$2 expected=$3 status=0
    local log="$out/$row-$image.log"
    (
        cd "$out/work/cwd"
        /usr/bin/time -lp env DYLD_INSERT_LIBRARIES="$out/$row.dylib" "$runner" "$out/$image.wasm"
    ) > "$log" 2>&1 || status=$?
    printf '%s/%s status=%s\n' "$row" "$image" "$status"
    if [[ $status != "$expected" ]]; then
        cat "$log" >&2
        return 1
    fi
}

build_worker "$red" red
run_guest red guest 81
run_guest red legacy 0
build_worker "$green" green
run_guest green guest 0
run_guest green legacy 0
