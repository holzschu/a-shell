#!/bin/bash
# Build the standalone host API regression against an existing Simulator runtime.
set -euo pipefail
if [[ $# != 3 || $3 != /* ]]; then
    printf 'Usage: %s SIMULATOR_UUID IOS_SYSTEM_FRAMEWORK ABSOLUTE_SCRATCH_DIR\n' "$0" >&2
    exit 2
fi
sim=$1 framework=$2 scratch=$3
source=$(cd -- "$(dirname -- "$0")/../.." && pwd)
mkdir -p "$scratch"
proof=$(mktemp -d "$scratch/host-compiler.XXXXXXXX")
trap 'printf "Receipts: %s\n" "$proof"' EXIT
mkdir "$proof/Frameworks" "$proof/fixture home"
ditto "$framework" "$proof/Frameworks/ios_system.framework"
xcrun --sdk iphonesimulator clang -target arm64-apple-ios15.0-simulator -fobjc-arc \
    -Wall -Wextra -Werror -Wno-unused-parameter -Wno-nullability-completeness \
    -Wno-error=arc-retain-cycles -F "$proof/Frameworks" -framework ios_system -framework Foundation \
    -I "$source/ShellWorkers" -Wl,-export_dynamic -Wl,-rpath,@executable_path/Frameworks \
    "$source/tests/process-api/host-compiler.m" "$source/ShellWorkers/HostPane.m" -o "$proof/check"
plutil -create xml1 "$proof/commandDictionary.plist"
for command in clang cc other; do
    plutil -insert "$command" -json '["MAIN","host_compiler_fixture","","file"]' "$proof/commandDictionary.plist"
done
xcrun simctl spawn "$sim" "$proof/check" "$proof/fixture home" 2>&1 | tee "$proof/run.log"
grep -Fxq process-host-compiler-ok "$proof/run.log"
