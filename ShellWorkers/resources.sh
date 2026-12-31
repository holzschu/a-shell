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
# The extension forwards an open file to its owning terminal for Quick Look.
touch "$resources/bin/view"
chmod 755 "$resources/bin/view"
# Xcode sets SDKROOT to the app SDK. Build the catalog reader for the Mac.
reader="$DERIVED_FILE_DIR/script-catalog"
sdk=$(xcrun --sdk macosx --show-sdk-path)
xcrun --sdk macosx clang -isysroot "$sdk" -target "$(uname -m)-apple-macos11.2" -fobjc-arc \
    -framework Foundation "$SRCROOT/ShellWorkers/ScriptCatalog.m" -o "$reader"
"$reader" "$source_dictionary" "$resources/bin"
for image in "${source_dictionary%/*}"/bin/*; do
    [[ -f "$image" && -s "$image" && ! -L "$image" ]] || continue
    command=${image##*/}
    case $command in
        *.wasm3) name=${command%.wasm3} ;;
        *.*) continue ;;
        *) name=$command ;;
    esac
    [[ $(od -An -N8 -tx1 "$image" | tr -d '[:space:]') == 0061736d01000000 ]] || continue
    # A .wasm3 placeholder would be opened as an empty module by ios_system.
    touch "$resources/bin/$name"
    chmod 755 "$resources/bin/$name"
done
