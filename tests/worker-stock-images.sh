#!/bin/bash
# Exercise the same resource build phase as an app extension.
set -euo pipefail
export SRCROOT=$(cd "$(dirname "$0")/.." && pwd)
export TARGET_BUILD_DIR=$(mktemp -d)
export DERIVED_FILE_DIR="$TARGET_BUILD_DIR/derived"
export ASHELL_WORKER_HOST_IDENTIFIER=org.example.worker
for flavor in Resources Resources_mini; do
    export ASHELL_WORKER_COMMAND_CATALOG="$flavor/commandDictionary.plist"
    export UNLOCALIZED_RESOURCES_FOLDER_PATH="$flavor"
    bash "$SRCROOT/ShellWorkers/resources.sh"
    bin="$TARGET_BUILD_DIR/$flavor/bin"
    for command in cowsay tree file view pkg ssh-copy-id; do
        test -f "$bin/$command" && test -x "$bin/$command" && test ! -s "$bin/$command" || {
            echo "Missing or invalid $flavor worker placeholder: $command" >&2
            exit 1
        }
    done
    if [[ $flavor == Resources_mini ]]; then
        for command in pip ipython; do
            test -x "$bin/$command" && test ! -s "$bin/$command" || {
                echo "Missing Python launcher: $command" >&2
                exit 1
            }
        done
        test -x "$bin/python3-config"
        test ! -e "$bin/json_pp"
    else
        test -x "$bin/json_pp"
        test ! -s "$bin/json_pp"
        test -x "$bin/updmap-sys"
    fi
    test -x "$bin/jsi"
    test ! -s "$bin/jsi"
    test ! -e "$bin/tree.wasm3"
    test ! -e "$bin/file.wasm3"
done

# Check both search directories with the execute bits stripped.
fixture="$TARGET_BUILD_DIR/fixture"
mkdir -p "$fixture/bin" "$fixture/Library/bin"
cp "$SRCROOT/Resources/commandDictionary.plist" "$fixture/"
printf '%s\n' '#!/usr/bin/env perl' > "$fixture/Library/bin/tool"
printf '%s\n' '#!/usr/bin/env python3' > "$fixture/bin/entry"
printf '%s\n' '#!/usr/bin/env python3 -I' > "$fixture/bin/options"
printf '%s\n' '#!./perl' > "$fixture/bin/relative-perl"
printf '%s\n' '#!perl -w' > "$fixture/bin/short-perl"
printf '%s\n' '#!/usr/bin/perl -w' > "$fixture/bin/warnings"
printf '%s\n' '#!/usr/bin/env perl -w' > "$fixture/bin/env-warnings"
printf '%s\n' '#!python3' > "$fixture/Library/bin/short-python"
printf '%s\n' '#!/usr/bin/python -O' > "$fixture/Library/bin/optimized"
printf '%s\n' '#!/private/var/containers/Bundle/Application/OLD/a-Shell-mini.app/Library/bin/python3' > "$fixture/Library/bin/stale"
printf '%s\n' '#!/Library/bin/python3' > "$fixture/Library/bin/root-python"
printf '%s\n' '#!/Library/bin/python3.13' > "$fixture/Library/bin/root-python-versioned"
printf '%s\n' '#!/usr/bin/env unknown' > "$fixture/bin/unknown"
printf '%s\n' '#!/usr/bin/perl -e' > "$fixture/bin/unsafe"
printf '%s\n' '#!/usr/bin/env unknown /Library/bin/python3' > "$fixture/bin/env-argument"
printf '%s\n' '#!/bin/sh -c /Library/bin/python3' > "$fixture/bin/sh-argument"
printf '#!/old\302\240path/Library/bin/python3\n' > "$fixture/bin/nbsp-path"
printf '#!/old\303\251/Library/bin/python3.13\n' > "$fixture/bin/non-ascii"
printf '#!/old\000path/Library/bin/python3\n' > "$fixture/bin/nul-path"
printf '#!py\000thon\n' > "$fixture/bin/nul-short"
printf '%s\n' '#!/usr/bin/env awk' > "$fixture/bin/awk-runner"
suffix=/Library/bin/python3
printf '#!/%0*d%s\n' "$((1023 - 3 - ${#suffix}))" 0 "$suffix" > "$fixture/bin/long-valid"
printf '#!/%0*d%s -I\n' "$((1024 - 3 - ${#suffix}))" 0 "$suffix" > "$fixture/bin/truncated"
printf '%s\n' 'data' > "$fixture/Library/bin/data"
ln -s tool "$fixture/Library/bin/linked-script"
chmod 644 "$fixture/Library/bin/"* "$fixture/bin/"*
mkdir -p "$TARGET_BUILD_DIR/ShellWorkers"
cp "$SRCROOT/ShellWorkers/"{Worker.swift,ScriptCatalog.m,ScriptInterpreter.h} "$TARGET_BUILD_DIR/ShellWorkers/"
build_phase="$SRCROOT/ShellWorkers/resources.sh"
export SRCROOT="$TARGET_BUILD_DIR"
export ASHELL_WORKER_COMMAND_CATALOG=fixture/commandDictionary.plist
export UNLOCALIZED_RESOURCES_FOLDER_PATH=worker
bash "$build_phase"
bin="$TARGET_BUILD_DIR/worker/bin"
for command in awk-runner tool entry relative-perl short-perl warnings env-warnings short-python optimized stale long-valid \
    root-python root-python-versioned; do
    test -x "$bin/$command" && test ! -s "$bin/$command" || {
        echo "Missing script placeholder: $command" >&2
        exit 1
    }
done
test ! -e "$bin/nbsp-path"
test ! -e "$bin/non-ascii"
test ! -e "$bin/nul-path"
test ! -e "$bin/nul-short"
test ! -e "$bin/truncated"
test ! -e "$bin/unknown"
test ! -e "$bin/unsafe"
test ! -e "$bin/env-argument"
test ! -e "$bin/sh-argument"
test ! -e "$bin/options"
test ! -e "$bin/data"
test ! -e "$bin/linked-script"
