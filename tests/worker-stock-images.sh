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
    test ! -e "$bin/jsi"
    test ! -e "$bin/tree.wasm3"
    test ! -e "$bin/file.wasm3"
done
