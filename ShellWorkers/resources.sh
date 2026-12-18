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
# Full workers forward these registered images to the host compiler.
if [[ "$source_dictionary" == "$SRCROOT/Resources/commandDictionary.plist" ]]; then
	for command in cc clang; do
		/usr/bin/plutil -replace "$command" -json "[\"MAIN\",\"ashell_worker_$command\",\"\",\"file\"]" \
			"$resources/commandDictionary.plist"
	done
	# Libtool runs these in the recipe directory. Both use Full's bundled archiver.
	for command in ar ranlib; do
		entry=$(/usr/bin/plutil -extract "$command" xml1 -o - "$SRCROOT/Resources/llvmDictionary.plist" |
			/usr/bin/sed -E 's|<string>([^<]*\.framework/[^<]*)</string>|<string>@rpath/\1</string>|')
		/usr/bin/plutil -insert "$command" -xml "$entry" "$resources/commandDictionary.plist"
	done
fi
# Dash discovers a command through PATH before asking ios_system to dispatch it.
/usr/bin/sed -n 's|.*<key>\([^<]*\)</key>.*|\1|p' "$resources/commandDictionary.plist" | while IFS= read -r command; do
	touch "$resources/bin/$command"
	chmod 755 "$resources/bin/$command"
done
