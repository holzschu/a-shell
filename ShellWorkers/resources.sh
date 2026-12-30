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
# The extension forwards an open file to its owning terminal for Quick Look.
touch "$resources/bin/view"
chmod 755 "$resources/bin/view"
# The dispatcher requires a newline within the first 1024 bytes.
LC_ALL=C
# Advertise the scripts the native dispatcher can run from the signed app.
for image in "${source_dictionary%/*}"/{bin,Library/bin}/*; do
    [[ -f "$image" && -s "$image" && ! -L "$image" ]] || continue
    command=${image##*/}
    case $command in
        *.wasm3) name=${command%.wasm3} ;;
        *.*) continue ;;
        *) name=$command ;;
    esac
    case $(od -An -N8 -tx1 "$image" | tr -d '[:space:]') in
        0061736d01000000) [[ $image != */Library/bin/* ]] || continue ;;
        2321*)
            [[ $name == "$command" ]] || continue
            IFS= read -r -n 1024 line < "$image" || continue
            [[ ${#line} -lt 1024 ]] || continue
            # Bash can silently drop NUL bytes. Compare with the raw line including its newline.
            [[ $(head -c 1024 "$image" | head -n 1 | wc -c) -eq $(("${#line}" + 1)) ]] || continue
            case $line in
                '#!/bin/sh'|'#! /bin/sh') ;;
                '#! lua'|'#!/usr/bin/env lua') [[ -f "$resources/bin/lua" ]] || continue ;;
                '#!./perl'|'#!perl'|'#!/usr/local/bin/perl'|'#!/usr/bin/perl'|'#!/usr/bin/env perl'|\
                '#!perl -w'|'#!/usr/bin/perl -w'|'#!/usr/bin/env perl -w') [[ -f "$resources/bin/perl" ]] || continue ;;
                '#!python'|'#!python3'|'#!/usr/bin/env python'|'#!/usr/bin/env python3'|'#!/usr/bin/python -O'|\
                '#!/usr/bin/python3'|'#!/usr/local/bin/python3'|'#!/Library/bin/python3'|'#!/Library/bin/python3.13') ;;
                '#!/'*/Library/bin/python3.13|'#!/'*/Library/bin/python3) [[ $line != *[![:graph:]]* ]] || continue ;;
                *) continue ;;
            esac ;;
        *) continue ;;
    esac
    # A .wasm3 placeholder would be opened as an empty module by ios_system.
    touch "$resources/bin/$name"
    chmod 755 "$resources/bin/$name"
done
