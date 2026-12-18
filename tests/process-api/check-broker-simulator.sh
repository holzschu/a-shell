#!/bin/bash
# Compare two source directories with the same real ios_system Simulator runtime.
set -euo pipefail
if [[ $# != 6 && ( $# != 7 || ( ${7-} != --host-compiler && ${7-} != --groups && ${7-} != --umask && ${7-} != --worker-endpoints && ${7-} != --logical-root && ${7-} != --command-terminal && ${7-} != --command-eof && ${7-} != --command-line-eof && ${7-} != --command-after-eof && ${7-} != --pane-hup-mask && ${7-} != --pane-hangup ) ) &&
      ( $# != 8 || ( ${7-} != --aot-host && ${7-} != --aot-host-null && ${7-} != --native-stock ) ) &&
      ( $# != 9 || ( ${7-} != --command-tty && ${7-} != --command-wasm-eof && ${7-} != --indexed-spawn && ${7-} != --spawn-setup && ${7-} != --directed-signals ) ) &&
      ( $# != 10 || ( ${7-} != --native-exec && ${7-} != --indexed && ${7-} != --indexed-sender && ${7-} != --indexed-receipt-poll && ${7-} != --indexed-pid && ${7-} != --aot-indexed && ${7-} != --aot-pause && ${7-} != --indexed-broker-tstp && ${7-} != --indexed-broker-jobs && ${7-} != --indexed-broker-resume ) ) &&
      ( $# != 11 || ${7-} != --indexed-pause ) ]]; then
    printf 'Usage: %s SIMULATOR_UUID IOS_SYSTEM_HEADERS PRODUCT_DIR RED_SOURCE GREEN_SOURCE RECEIPT_DIR [--umask | --native-exec COMMAND_FRAMEWORK GUEST_WASM SHELL_FRAMEWORK | MODE [FRAMEWORK [FRAMEWORK] IMAGE CHECKPOINT]]\n' "$0" >&2
    exit 2
fi
sim=$1 headers=$2 product=$3 red=$4 green=$5 receipts=$6 mode_arg=${7-}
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
    # In the app, the child looks up this entry in its own extension process.
    # Here the host executable would shadow the worker dylib during child exec.
    if [[ $mode_arg == --native-exec ]]; then
        set -- "$@" -Wl,-unexported_symbol,_ashell_worker_stage_native_exec
    fi
    env -i HOME="$HOME" PATH=/usr/bin:/bin:/usr/sbin:/sbin TMPDIR=/private/tmp xcrun --sdk iphonesimulator clang "${flags[@]}" -Wl,-install_name,@rpath/libPreparedWorker.dylib -Wl,-undefined,dynamic_lookup -dynamiclib -I "$source/ShellWorkers" "$source/ShellWorkers/Worker.m" "$source/ShellWorkers/NativePane.m" -o "$out/Frameworks/libPreparedWorker.dylib"
    local host=(xcrun --sdk iphonesimulator clang "${flags[@]}" -Wl,-export_dynamic -Wl,-rpath,@executable_path/Frameworks -I "$green/ShellWorkers" "$fixture" "$source/ShellWorkers/HostPane.m" "$source/ShellWorkers/RemotePane.m")
    env -i HOME="$HOME" PATH=/usr/bin:/bin:/usr/sbin:/sbin TMPDIR=/private/tmp "${host[@]}" "$@" -o "$out/check"
    if [[ $mode_arg == --native-exec && $out == */green ]]; then
        # The scene must export its own exec entry point, as the real app does.
        env -i HOME="$HOME" PATH=/usr/bin:/bin:/usr/sbin:/sbin TMPDIR=/private/tmp "${host[@]}" -o "$out/scene"
    fi
    plutil -create xml1 "$out/commandDictionary.plist"
    plutil -insert broker-admission-fixture -json '["MAIN","broker_admission_fixture","","no"]' "$out/commandDictionary.plist"
    if [[ $mode_arg == --aot-host || $mode_arg == --aot-host-null ]]; then
        plutil -insert wasm-aot -json '["WasmKitCommand.framework/WasmKitCommand","ashell_wasm_aot","wasmkit","","file"]' "$out/commandDictionary.plist"
    fi
    cmp "$product/ios_system.framework/ios_system" "$out/Frameworks/ios_system.framework/ios_system"
}
run_row() {
    local row=$1 mode=$2 expected=$3 line=$4 status=0 home
    shift 4
    home=$(mktemp -d "$row/home.XXXXXXXX")
    mkdir "$home/Documents"
    if [[ $mode == command-tty ]]; then
        cp "$command_tty_guest" "$home/Documents/tty-redirection.wasm"
    elif [[ $mode == command-wasm-eof ]]; then
        cp "$command_eof_guest" "$home/Documents/command-terminal-eof.wasm"
    fi
    if [[ $mode == null-device && -n ${NULL_GUEST:-} ]]; then
        cp "$NULL_GUEST" "$home/Documents/null-guest.wasm"
    fi
    if [[ $mode == native-stock || $mode == native-stock-sh || $mode == scene-umask ]]; then
        printf F > "$home/Documents/two words; \$HOME"
    elif [[ $mode == indexed-scene-groups || $mode == scene-direct ]]; then
        cp "$indexed_image" "$home/Documents/image.wasm"
    elif [[ $mode == indexed-native-exec || $mode == indexed-native-pipe || $mode == indexed-pipe-eof ]]; then
        cp "$indexed_image" "$home/image.wasm"
    elif [[ $mode == indexed-spawn || $mode == spawn-setup || $mode == directed-signals ]]; then
        cp "$indexed_image" "$home/image.wasm"
        mkdir "$home/grant-cwd"
        printf C > "$home/grant-cwd/cwd-marker"
        printf bad > "$home/bad.asw"
    elif [[ $mode == indexed-* || $mode == aot-indexed-* ]]; then
        cp "$indexed_image" "$home/image.wasm"
        cp "$indexed_checkpoint" "$home/valid.asw"
        if [[ $mode == aot-indexed-bad-digest ]]; then
            # ASA1 envelope (16 bytes), then ASFK magic and version (4 bytes each).
            # The image SHA-256 is the next field in ForkStoreSnapshot.encode().
            local digest_offset=$((16 + 4 + 4)) digest_byte
            digest_byte=$(od -An -tu1 -j "$digest_offset" -N 1 "$home/valid.asw")
            printf '%b' "\\0$(printf '%03o' "$((digest_byte ^ 1))")" |
                dd of="$home/valid.asw" bs=1 seek="$digest_offset" conv=notrunc 2>/dev/null
            ! cmp -s "$indexed_checkpoint" "$home/valid.asw" || return 1
        fi
    fi
    local executable=check
    if [[ $mode == scene-direct ]]; then executable=scene; fi
    xcrun simctl spawn "$sim" "$row/$executable" "$home" "$@" > "$row/$mode.log" 2>&1 || status=$?
    printf '%s\n' "$status" > "$row/$mode.status"
    printf '%s/%s=%s\n' "${row##*/}" "$mode" "$status"
    local oracle="$row/$mode.log"
    if [[ $mode == aot-host* && $expected != 0 ]]; then oracle="$home/Documents/host-aot.stderr"; fi
    if [[ "$status" != "$expected" ]] || ! grep -Fx "$line" "$oracle"; then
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
if [[ ${7-} == --host-compiler ]]; then
    for row in red green; do
        plutil -insert cc -json '["MAIN","compiler_fixture","","file"]' "$proof/$row/commandDictionary.plist"
    done
    run_row "$proof/red" host-compiler 87 'host compiler broker unavailable' host-compiler
    run_row "$proof/green" host-compiler 0 process-host-compiler-ok host-compiler
    exit 0
fi
if [[ ${7-} == --native-stock ]]; then
    for row in red green; do
        ditto "$8" "$proof/$row/Frameworks/text.framework"
        mkdir "$proof/$row/bin"
        touch "$proof/$row/bin/cat" "$proof/$row/bin/sh" "$proof/$row/bin/broker-admission-fixture"
        chmod 755 "$proof/$row/bin/cat" "$proof/$row/bin/sh" "$proof/$row/bin/broker-admission-fixture"
        plutil -insert cat -json '["text.framework/text","cat_main","benstuv","file"]' "$proof/$row/commandDictionary.plist"
        plutil -insert sh -json '["SELF","sh_main","c:h:","file"]' "$proof/$row/commandDictionary.plist"
        run_row "$proof/$row" tracked 0 process-broker-admission-ok
    done
    run_row "$proof/red" native-stock 87 'native stock sender unavailable' native-stock
    run_row "$proof/green" native-stock 0 process-native-stock-ok native-stock
    run_row "$proof/green" native-stock-sh 0 process-native-stock-sh-ok native-stock-sh
    run_row "$proof/green" native-stock-renamed-cwd 0 process-native-stock-renamed-cwd-ok native-stock-renamed-cwd
    run_row "$proof/green" scene-umask 0 process-scene-umask-ok scene-umask
    exit 0
fi
if [[ ${7-} == --indexed-spawn || ${7-} == --spawn-setup || ${7-} == --directed-signals ]]; then
    indexed_image=$9
    for row in red green; do
        ditto "$8" "$proof/$row/Frameworks/WasmKitCommand.framework"
        run_row "$proof/$row" tracked 0 process-broker-admission-ok
    done
    if [[ ${7-} == --directed-signals ]]; then
        run_row "$proof/red" directed-signals 88 'directed signal poll unavailable: -22' directed-signals
        run_row "$proof/green" directed-signals 0 process-directed-signals-ok directed-signals
        grep -Fx process-directed-signals-pre-subscription-enotsup "$proof/green/directed-signals.log"
        run_row "$proof/green" tracked-signal 0 process-broker-tracked-signal-ok tracked-signal
        exit 0
    fi
    if [[ ${7-} == --spawn-setup ]]; then
        run_row "$proof/red" spawn-setup 87 'spawn setup sender unavailable' spawn-setup
        run_row "$proof/green" spawn-setup 0 process-indexed-spawn-setup-ok spawn-setup
        exit 0
    fi
    run_row "$proof/red" indexed-spawn 87 'indexed spawn sender unavailable' indexed-spawn
    run_row "$proof/green" indexed-spawn 0 process-indexed-spawn-ok indexed-spawn
    exit 0
fi
if [[ ${7-} == --pane-hangup ]]; then
    run_row "$proof/red" pane-hangup 87 'pane cancel did not hang up the logical terminal' pane-hangup
    run_row "$proof/green" pane-hangup 0 process-pane-close-hangup-ok pane-hangup
    run_row "$proof/green" pane-hup-mask 0 'logical pane command can receive SIGHUP' pane-hup-mask
    run_row "$proof/green" logical-root-terminal 0 process-worker-logical-root-terminal-ok logical-root-terminal
    exit 0
fi
if [[ ${7-} == --pane-hup-mask ]]; then
    run_row "$proof/red" pane-hup-mask 84 'native command inherited blocked SIGHUP' pane-hup-mask
    run_row "$proof/green" pane-hup-mask 0 'logical pane command can receive SIGHUP' pane-hup-mask
    run_row "$proof/green" redirected-hup-mask 84 'native command inherited blocked SIGHUP' redirected-hup-mask
    exit 0
fi
if [[ ${7-} == --command-wasm-eof ]]; then
    command_eof_guest=$9
    for row in red green; do
        ditto "$8" "$proof/$row/Frameworks/WasmKitCommand.framework"
    done
    run_row "$proof/red" command-wasm-eof 113 'Ctrl-D also ended the next foreground read' command-wasm-eof
    run_row "$proof/green" command-wasm-eof 0 process-worker-command-eof-ok command-wasm-eof
    exit 0
fi
if [[ ${7-} == --command-line-eof ]]; then
    run_row "$proof/red" command-line-eof 120 'VEOF did not remain queued after the complete line' command-line-eof
    run_row "$proof/green" command-line-eof 0 process-worker-command-eof-ok command-line-eof
    exit 0
fi
if [[ ${7-} == --command-after-eof ]]; then
    run_row "$proof/red" command-after-eof 121 'Enter after VEOF was not delivered as a complete line' command-after-eof
    run_row "$proof/green" command-after-eof 0 process-worker-command-eof-ok command-after-eof
    exit 0
fi
if [[ ${7-} == --command-eof ]]; then
    run_row "$proof/red" command-eof 113 'Ctrl-D also ended the next foreground read' command-eof
    run_row "$proof/green" command-eof 0 process-worker-command-eof-ok command-eof
    exit 0
fi
if [[ ${7-} == --command-terminal ]]; then
    run_row "$proof/red" command-terminal 84 'worker has no command terminal attachment callback' command-terminal
    run_row "$proof/green" command-terminal 0 process-worker-command-terminal-ok command-terminal
    run_row "$proof/green" logical-root-terminal 0 process-worker-logical-root-terminal-ok logical-root-terminal
    exit 0
fi
if [[ ${7-} == --indexed-broker-tstp ]]; then
    indexed_image=$9 indexed_checkpoint=${10}
    for row in red green; do
        ditto "$8" "$proof/$row/Frameworks/WasmKitCommand.framework"
    done
    run_row "$proof/red" indexed-broker-tstp 78 'broker does not route cooperative TSTP' indexed-broker-tstp
    run_row "$proof/green" indexed-broker-tstp 0 process-indexed-broker-job-events-ok indexed-broker-tstp
    run_row "$proof/green" indexed-broker-jobs 0 process-indexed-broker-job-events-ok indexed-broker-jobs
    exit 0
fi
if [[ ${7-} == --aot-pause ]]; then
    indexed_image=$9 indexed_checkpoint=${10}
    for row in red green; do
        ditto "$8" "$proof/$row/Frameworks/WasmKitCommand.framework"
    done
    run_row "$proof/red" aot-indexed-pause-denied 79 'checkpoint-free AOT accepted cooperative STOP' aot-indexed-pause-denied
    run_row "$proof/green" aot-indexed-pause-denied 0 process-aot-cooperative-stop-refused-ok aot-indexed-pause-denied
    run_row "$proof/green" aot-indexed-commit 0 process-aot-indexed-commit-ok aot-indexed-commit
    exit 0
fi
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
if [[ ${7-} == --native-exec ]]; then
    indexed_image=$9
    for row in red green; do
        ditto "$8" "$proof/$row/Frameworks/WasmKitCommand.framework"
        ditto "${10}" "$proof/$row/Frameworks/shell.framework"
        mkdir "$proof/$row/bin"
        touch "$proof/$row/bin/echo"
        chmod 755 "$proof/$row/bin/echo"
        plutil -insert echo -json '["@rpath/shell.framework/shell","echo_main","n","no"]' "$proof/$row/commandDictionary.plist"
    done
    plutil -insert wasmkit -json '["@rpath/WasmKitCommand.framework/WasmKitCommand","wasmkit","","file"]' "$proof/green/commandDictionary.plist"
    run_row "$proof/red" indexed-native-exec 24 'guest status=144' indexed-native-exec
    run_row "$proof/green" indexed-native-exec 0 'indexed native fork/exec/wait: PASS' indexed-native-exec
    run_row "$proof/green" scene-direct 0 ' two words; $HOME' scene-direct
    run_row "$proof/green" indexed-scene-groups 0 'scene process group: PASS' indexed-scene-groups
    run_row "$proof/green" indexed-pipe-eof 0 'indexed pipe EOF: PASS' indexed-pipe-eof
    run_row "$proof/green" indexed-native-pipe 0 'indexed native fork/exec/wait: PASS' indexed-native-pipe
    run_row "$proof/green" tracked 0 process-broker-admission-ok
    exit 0
fi
if [[ ${7-} == --aot-host || ${7-} == --aot-host-null ]]; then
    ditto "$8" "$proof/red/Frameworks/WasmKitCommand.framework"
    ditto "$8" "$proof/green/Frameworks/WasmKitCommand.framework"
    if [[ ${7-} == --aot-host-null ]]; then
        run_row "$proof/red" aot-host-null 2 'wasm-aot: 0: cannot open /dev/null: No such file' aot-host-null
        run_row "$proof/green" aot-host-null 0 process-host-aot-fork-ok aot-host-null
    else
        run_row "$proof/red" aot-host 2 'wasm-aot: 1: Cannot fork' aot-host
        run_row "$proof/green" aot-host 0 process-host-aot-fork-ok aot-host
    fi
    run_row "$proof/green" tracked 0 process-broker-admission-ok
    exit 0
fi
if [[ ${7-} == --indexed || ${7-} == --indexed-sender || ${7-} == --indexed-receipt-poll || ${7-} == --indexed-pid || ${7-} == --aot-indexed ]]; then
    indexed_image=$9 indexed_checkpoint=${10}
    if [[ ${7-} == --aot-indexed ]]; then
        run_row "$proof/green" aot-indexed-unavailable 0 process-aot-indexed-refused-ok aot-indexed-unavailable
    fi
    for row in red green; do
        ditto "$8" "$proof/$row/Frameworks/WasmKitCommand.framework"
    done
    run_row "$proof/red" tracked 0 process-broker-admission-ok
    if [[ ${7-} == --aot-indexed ]]; then
        run_row "$proof/red" aot-indexed-base 0 process-aot-indexed-refused-ok aot-indexed-refused
        run_row "$proof/red" null-device 86 'lease null-device broker unavailable' null-device
        run_row "$proof/green" null-device 0 process-broker-null-device-ok null-device
        run_row "$proof/green" tracked 0 process-broker-admission-ok
        run_row "$proof/green" aot-indexed-commit 0 process-aot-indexed-commit-ok aot-indexed-commit
        run_row "$proof/green" aot-indexed-release 0 process-aot-indexed-release-ok aot-indexed-release
        run_row "$proof/green" aot-indexed-bad-digest 0 process-aot-indexed-refused-ok aot-indexed-refused
        exit 0
    fi
    if [[ ${7-} == --indexed-receipt-poll ]]; then
        run_row "$proof/red" indexed-receipt-poll 109 'indexed worker receipt poll unavailable' indexed-receipt-poll
        run_row "$proof/green" indexed-receipt-poll 0 process-indexed-receipt-poll-ok indexed-receipt-poll
        exit 0
    fi
    if [[ ${7-} == --indexed-pid ]]; then
        run_row "$proof/red" indexed-sender 91 'committed fork failed on PID reply' indexed-sender-pid
        run_row "$proof/green" indexed-sender 0 process-indexed-sender-ok indexed-sender-pid
        run_row "$proof/green" indexed-commit 0 process-indexed-commit-ok indexed-commit
        run_row "$proof/green" indexed-release 0 process-indexed-release-ok indexed-release
        exit 0
    fi
    if [[ ${7-} == --indexed-sender ]]; then
        run_row "$proof/red" indexed-sender 87 'indexed worker sender unavailable' indexed-sender
        run_row "$proof/green" tracked 0 process-broker-admission-ok
        run_row "$proof/green" indexed-sender 0 process-indexed-sender-ok indexed-sender
        exit 0
    fi
    run_row "$proof/red" indexed-commit 87 'indexed worker admission unavailable' indexed-commit
    run_row "$proof/green" tracked 0 process-broker-admission-ok
    run_row "$proof/green" indexed-commit 0 process-indexed-commit-ok indexed-commit
    run_row "$proof/green" indexed-release 0 process-indexed-release-ok indexed-release
    exit 0
fi
if [[ ${7-} == --umask ]]; then
    run_row "$proof/red" tracked 0 process-broker-admission-ok
    run_row "$proof/red" umask 87 'logical umask unavailable' umask
    run_row "$proof/green" umask 0 process-broker-umask-ok umask
    run_row "$proof/green" tracked 0 process-broker-admission-ok
    exit 0
fi
if [[ ${7-} == --command-tty ]]; then
    command_tty_guest=$9
    ditto "$8" "$proof/red/Frameworks/WasmKitCommand.framework"
    ditto "$8" "$proof/green/Frameworks/WasmKitCommand.framework"
    run_row "$proof/red" command-tty 1 'command tty guest exit 1: redirect /dev/tty: No such device or address' command-tty
    run_row "$proof/green" command-tty 0 process-worker-command-tty-ok command-tty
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
run_row "$proof/green" death-reset-completion 0 process-broker-executor-death-ok death-reset-completion
