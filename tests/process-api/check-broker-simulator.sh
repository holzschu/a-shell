#!/bin/bash
# Compare two source directories with the same real ios_system Simulator runtime.
set -euo pipefail
if [[ $# != 6 && ( $# != 7 || ( ${7-} != --groups && ${7-} != --worker-endpoints && ${7-} != --logical-root ) ) && ( $# != 10 || ( ${7-} != --indexed && ${7-} != --indexed-broker-jobs && ${7-} != --indexed-broker-resume ) ) && ( $# != 11 || ${7-} != --indexed-pause ) ]]; then
    printf 'Usage: %s SIMULATOR_UUID IOS_SYSTEM_HEADERS PRODUCT_DIR RED_SOURCE GREEN_SOURCE RECEIPT_DIR [--groups | --worker-endpoints | --logical-root | --indexed COMMAND_FRAMEWORK IMAGE CHECKPOINT | --indexed-broker-resume COMMAND_FRAMEWORK IMAGE CHECKPOINT | --indexed-broker-jobs COMMAND_FRAMEWORK IMAGE CHECKPOINT | --indexed-pause RED_FRAMEWORK GREEN_FRAMEWORK IMAGE CHECKPOINT]\n' "$0" >&2
    exit 2
fi
sim=$1 headers=$2 product=$3 red=$4 green=$5 receipts=$6
mkdir -p "$receipts"
proof=$(mktemp -d "$receipts/replay.XXXXXXXX")
trap 'printf "Receipts: %s\n" "$proof"' EXIT
fixture="$green/tests/process-api/broker-admission.m"
build_row() {
    local source=$1 out=$2
    shift 2
    mkdir -p "$out/Frameworks"
    ditto "$product/ios_system.framework" "$out/Frameworks/ios_system.framework"
    local flags=(-target arm64-apple-ios15.0-simulator -fobjc-arc -Wall -Wextra -Werror -Wno-nullability-completeness -Wno-unused-parameter -Wno-error=arc-retain-cycles -I "$headers" -I "$headers/ios_system" -F "$out/Frameworks" -framework ios_system -framework Foundation -framework UIKit)
    env -i HOME="$HOME" PATH=/usr/bin:/bin:/usr/sbin:/sbin TMPDIR=/private/tmp xcrun --sdk iphonesimulator clang "${flags[@]}" -Wl,-install_name,@rpath/libPreparedWorker.dylib -Wl,-undefined,dynamic_lookup -dynamiclib -I "$source/ShellWorkers" "$source/ShellWorkers/Worker.m" "$source/ShellWorkers/NativePane.m" -o "$out/Frameworks/libPreparedWorker.dylib"
    env -i HOME="$HOME" PATH=/usr/bin:/bin:/usr/sbin:/sbin TMPDIR=/private/tmp xcrun --sdk iphonesimulator clang "${flags[@]}" -Wl,-export_dynamic -Wl,-rpath,@executable_path/Frameworks "$@" -I "$green/ShellWorkers" "$fixture" "$source/ShellWorkers/HostPane.m" "$source/ShellWorkers/RemotePane.m" "$out/Frameworks/libPreparedWorker.dylib" -o "$out/check"
    plutil -create xml1 "$out/commandDictionary.plist"
    plutil -insert broker-admission-fixture -json '["MAIN","broker_admission_fixture","","no"]' "$out/commandDictionary.plist"
    cmp "$product/ios_system.framework/ios_system" "$out/Frameworks/ios_system.framework/ios_system"
}
run_row() {
    local row=$1 mode=$2 expected=$3 line=$4 status=0 home
    shift 4
    home=$(mktemp -d "$row/home.XXXXXXXX")
    mkdir "$home/Documents"
    if [[ $mode == indexed-* ]]; then
        cp "$indexed_image" "$home/image.wasm"
        cp "$indexed_checkpoint" "$home/valid.asw"
    fi
    xcrun simctl spawn "$sim" "$row/check" "$home" "$@" > "$row/$mode.log" 2>&1 || status=$?
    printf '%s\n' "$status" > "$row/$mode.status"
    printf '%s/%s=%s\n' "${row##*/}" "$mode" "$status"
    if [[ "$status" != "$expected" ]] || ! grep -Fx "$line" "$row/$mode.log"; then
        tail -30 "$row/$mode.log"
        return 1
    fi
}
red_flags=()
if [[ $# == 6 ]]; then red_flags=(-DASHELL_LEGACY_OBSERVER); fi
build_row "$red" "$proof/red" ${red_flags[@]+"${red_flags[@]}"} > "$proof/red-build.log" 2>&1
build_row "$green" "$proof/green" > "$proof/green-build.log" 2>&1
printf '%s\n' "$sim" > "$proof/simulator-uuid"
shasum -a 256 "$product/ios_system.framework/ios_system" > "$proof/runtime.sha256"
if [[ ${7-} == --indexed-pause ]]; then
    indexed_image=${10} indexed_checkpoint=${11}
    ditto "$8" "$proof/red/Frameworks/WasmKitCommand.framework"
    ditto "$9" "$proof/green/Frameworks/WasmKitCommand.framework"
    run_row "$proof/red" indexed-pause 83 'indexed guest did not reach a WASI checkpoint' indexed-pause
    run_row "$proof/green" indexed-pause 0 process-indexed-guest-pause-ok indexed-pause
    exit 0
fi
if [[ ${7-} == --indexed-broker-resume ]]; then
    indexed_image=$9 indexed_checkpoint=${10}
    for row in red green; do
        ditto "$8" "$proof/$row/Frameworks/WasmKitCommand.framework"
    done
    for mode in indexed-broker-peek indexed-broker-unobserved; do
        run_row "$proof/red" "$mode" 81 'broker reported stale STOP after CONT' "$mode"
    done
    for mode in indexed-broker-jobs indexed-broker-peek indexed-broker-unobserved; do
        run_row "$proof/green" "$mode" 0 process-indexed-broker-job-events-ok "$mode"
    done
    run_row "$proof/green" indexed-pause 0 process-indexed-guest-pause-ok indexed-pause
    run_row "$proof/green" indexed-commit 0 process-indexed-commit-ok indexed-commit
    run_row "$proof/green" tracked-signal 0 process-broker-tracked-signal-ok tracked-signal
    exit 0
fi
if [[ ${7-} == --indexed-broker-jobs ]]; then
    indexed_image=$9 indexed_checkpoint=${10}
    for row in red green; do
        ditto "$8" "$proof/$row/Frameworks/WasmKitCommand.framework"
    done
    run_row "$proof/red" indexed-broker-jobs 82 'broker does not route cooperative STOP' indexed-broker-jobs
    run_row "$proof/green" indexed-broker-jobs 0 process-indexed-broker-job-events-ok indexed-broker-jobs
    run_row "$proof/green" indexed-pause 0 process-indexed-guest-pause-ok indexed-pause
    run_row "$proof/green" indexed-commit 0 process-indexed-commit-ok indexed-commit
    run_row "$proof/green" tracked-signal 0 process-broker-tracked-signal-ok tracked-signal
    exit 0
fi
if [[ ${7-} == --indexed ]]; then
    indexed_image=$9 indexed_checkpoint=${10}
    for row in red green; do
        ditto "$8" "$proof/$row/Frameworks/WasmKitCommand.framework"
    done
    run_row "$proof/red" tracked 0 process-broker-admission-ok
    run_row "$proof/red" indexed-commit 87 'indexed worker admission unavailable' indexed-commit
    run_row "$proof/green" tracked 0 process-broker-admission-ok
    run_row "$proof/green" indexed-commit 0 process-indexed-commit-ok indexed-commit
    run_row "$proof/green" indexed-release 0 process-indexed-release-ok indexed-release
    exit 0
fi
if [[ ${7-} == --logical-root ]]; then
    run_row "$proof/red" logical-root-terminal 80 'worker has no authenticated logical terminal callback' logical-root-terminal
    run_row "$proof/green" logical-root-terminal 0 process-worker-logical-root-terminal-ok logical-root-terminal
    run_row "$proof/green" legacy 0 process-broker-legacy-ok legacy
    run_row "$proof/green" groups 0 process-broker-foreground-ok groups
    exit 0
fi
if [[ ${7-} == --worker-endpoints ]]; then
    run_row "$proof/red" worker-endpoints 85 'worker terminal and pause endpoints unavailable' worker-endpoints
    run_row "$proof/green" worker-endpoints 0 process-worker-endpoint-scope-ok worker-endpoints
    run_row "$proof/green" worker-endpoints-no-tty 0 process-worker-notty-ok worker-endpoints-no-tty
    exit 0
fi
if [[ ${7-} == --groups ]]; then
    run_row "$proof/red" tracked 0 process-broker-admission-ok
    run_row "$proof/red" groups 89 'logical foreground group broker unavailable' groups
    run_row "$proof/green" tracked 0 process-broker-admission-ok
    run_row "$proof/green" groups 0 process-broker-foreground-ok groups
    exit 0
fi
run_row "$proof/red" legacy 0 process-broker-legacy-ok legacy
run_row "$proof/red" tracked 88 'tracked worker admission unavailable'
run_row "$proof/green" legacy 0 process-broker-legacy-ok legacy
run_row "$proof/green" tracked 0 process-broker-admission-ok
run_row "$proof/green" drop-worker-reply 0 process-broker-final-hop-status-ok drop-worker-reply
run_row "$proof/green" drop-before-claim 0 process-broker-preclaim-release-ok drop-before-claim
run_row "$proof/green" drop-after-claim 0 process-broker-claim-without-start-ok drop-after-claim
run_row "$proof/green" invalid-completion 0 process-broker-preclaim-release-ok invalid-completion
run_row "$proof/green" wrong-peer-pid 0 process-broker-peer-refusal-ok wrong-peer-pid
run_row "$proof/green" executor-death 0 process-broker-executor-death-ok executor-death
run_row "$proof/green" death-late-status 0 process-broker-late-status-ok death-late-status
run_row "$proof/green" death-unobserved-status 0 process-broker-executor-death-ok death-unobserved-status
run_row "$proof/green" tracked-signal 0 process-broker-tracked-signal-ok tracked-signal
run_row "$proof/green" death-after-signal 0 process-broker-executor-death-ok death-after-signal
run_row "$proof/green" observed-death-after-signal 0 process-broker-executor-death-ok observed-death-after-signal
run_row "$proof/green" death-pending-signal 0 process-broker-executor-death-ok death-pending-signal
run_row "$proof/green" death-lost-signal-reply 0 process-broker-executor-death-ok death-lost-signal-reply
run_row "$proof/green" death-probe-transport 0 process-broker-executor-death-ok death-probe-transport
