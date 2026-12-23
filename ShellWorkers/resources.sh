#!/bin/bash
# Reuse the host catalogue; workers locate shared libraries through their rpaths.
set -euo pipefail
source_dictionary="$SRCROOT/${ASHELL_WORKER_COMMAND_CATALOG:-Resources_mini/commandDictionary.plist}"
resources="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH"
mkdir -p "$resources/bin" "$DERIVED_FILE_DIR"
# ExtensionFoundation requires a literal StaticString for its host binding.
/usr/bin/sed "s|@ASHELL_WORKER_HOST_IDENTIFIER@|$ASHELL_WORKER_HOST_IDENTIFIER|g" "$SRCROOT/ShellWorkers/Worker.swift" >"$DERIVED_FILE_DIR/Worker.swift"
/usr/bin/sed -E 's|<string>([^<]*\.framework/[^<]*)</string>|<string>@rpath/\1</string>|' "$source_dictionary" >"$resources/commandDictionary.plist"
# ios_system dispatches .wasm to wasm. Workers have no WebView, so use their WasmKit command.
/usr/bin/plutil -insert wasm -xml "$(/usr/bin/plutil -extract wasmkit xml1 -o - "$resources/commandDictionary.plist")" "$resources/commandDictionary.plist"
# Dash discovers a command through PATH before asking ios_system to dispatch it.
/usr/bin/sed -n 's|.*<key>\([^<]*\)</key>.*|\1|p' "$resources/commandDictionary.plist" | while IFS= read -r command; do
	touch "$resources/bin/$command"
	chmod 755 "$resources/bin/$command"
done
# Expose the containing app's wasm3 payloads to guest PATH lookup.
for image in "${source_dictionary%/*}"/bin/*.wasm3; do
	[[ -f "$image" ]] || continue
	command=${image##*/}
	touch "$resources/bin/${command%.wasm3}"
	chmod 755 "$resources/bin/${command%.wasm3}"
done
