#!/bin/bash
# Test the real command-environment initializer in a booted Simulator process.
set -euo pipefail
sim=${1:?booted Simulator UDID required}
frameworks=${2:?directory containing the Simulator ios_system.framework required}
out=${3:?new receipt directory required}
repo=$(cd "${0%/*}/.." && pwd -P)
mkdir "$out"
out=$(cd "$out" && pwd -P)
mkdir "$out/Frameworks"
ditto "$frameworks/ios_system.framework" "$out/Frameworks/ios_system.framework"
sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
xcrun --sdk iphonesimulator swiftc -swift-version 5 -target "$(uname -m)-apple-ios18.0-simulator" \
    -sdk "$sdk" -F "$out/Frameworks" -framework ios_system \
    -Xlinker -rpath -Xlinker @executable_path/Frameworks \
    "$repo/Util/CommandEnvironment.swift" "$repo/tests/command-environment.swift" -o "$out/probe"
result=0
for mode in missing granted; do
    rc=0
    xcrun simctl spawn "$sim" "$out/probe" "$mode" "$out" > "$out/$mode.log" 2>&1 || rc=$?
    printf '%s\n' "$rc" | tee "$out/$mode.status"
    if [[ $rc != 0 ]] || ! grep -Fx "command-environment-$mode-ok" "$out/$mode.log"; then result=1; fi
done
exit "$result"
