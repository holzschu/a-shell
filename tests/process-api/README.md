# WebView process regression

Build the two plain Preview 1 controls and the process fixture:

```sh
wasm-tools parse tests/process-api/control.wat -o control.wasm
wasm-tools parse tests/process-api/exit-three.wat -o exit-three.wasm
wasm-tools parse tests/process-api/spawn-wait.wat -o spawn-wait.wasm
```

Copy the three modules, `check.sh` and a GNU `env` WASM payload built for `ashell_v1` into a fresh a-Shell Mini `Documents/process-check` directory. Name the GNU payload `gnu-env.wasm`. Use Mini with the isolated shell workers and an `ios_system` build that keeps a worker PID reserved until reap. In the app terminal, enter:

```sh
cd ~/Documents/process-check
dash check.sh
```

The script saves stdout, stderr and exit status for each invocation. The plain WASI controls check stdout first and explicit exit 3 without a diagnostic last. The spawn fixture checks the encoded status of a Dash child that exits 7. GNU `env` must set a variable in another Dash child and return that child's exit 7. Both checks require exactly `process-worker-ok` on stdout and empty stderr. The script writes `0` to `result` only after all checks pass. On a shared Mac, verify that the app's `WasmServerPort` is free before launching it.

To exercise the browser scripts off-device with a simulated host reply, run `node tests/process-api/webview-mailbox.cjs APP_BUNDLE spawn-wait.wasm`. The unpacked app supplies the Wasmer dependencies. This test checks that a late legacy reply cannot complete a process request and that a prompt error wakes the worker with an empty reply. It does not exercise the WebKit delegate or launch a worker.

## Pipe and popen regression

Compile `pipe-spawn.wat` and `pipe-io.wat` with `wasm-tools parse`. The first fixture aliases a pipe writer, redirects a Dash worker's stdout through it, and verifies the byte, EOF and encoded child exit status. The second checks binary I/O and `EPIPE` when the read end is closed. Run `dash pipe-check.sh` in a fresh Mini Documents subdirectory with `control.wasm`, `pipe-spawn.wasm`, `pipe-io.wasm` and `popen.wasm`. The pipe output pointer follows the C ABI: zero is `NULL` and returns `EFAULT`. Closing a child stdio slot without replacing it in the spawn actions returns `ENOTSUP`. If the guest already closed a stdio slot and the actions do not replace it, spawn returns `EBADF`.

To build `popen.wasm`, use WASI SDK 34 and the [a-Shell process overlay at `fe39003b`](https://github.com/demrom/a-shell/tree/fe39003b48c2b9deac0048326d0be76a4e957c03/wasm-process). The overlay is not part of this change. Set `OVERLAY` to that checkout's `wasm-process` directory:

```sh
"$WASI_SDK_PATH/bin/clang" -O2 -std=c17 -Wall -Wextra -Werror \
    -I "$OVERLAY/include" tests/process-api/popen.c "$OVERLAY/process.c" -o popen.wasm
```

The shell script verifies the direct ABI and overlay paths separately. To check the descriptor and spawn action requests with simulated WebKit replies, run `node tests/process-api/webview-mailbox.cjs --pipe APP_BUNDLE pipe-spawn.wasm`, replacing `APP_BUNDLE` with the path to a Mini app bundle.

## Tracked worker admission

On a disposable booted arm64 iOS Simulator, run the broker fixture against one built PID-safe `ios_system.framework`. The headers directory must contain `ios_spawn.h` and `ios_system/ios_system.h`. The product directory contains the Simulator framework. Pass an unmodified immediate-spawn checkout as `BASE` and this checkout as `CANDIDATE`.

```sh
bash tests/process-api/check-broker-simulator.sh "$SIMULATOR_UUID" "$IOS_SYSTEM_HEADERS" \
    "$IOS_SYSTEM_PRODUCT_DIR" "$BASE" "$CANDIDATE" "$RECEIPTS"
```

The fixture drives the broker and worker over real Foundation XPC, using the real pane runner and duplicate output streams. It substitutes worker allocation, retirement, observer callbacks, and worker termination in fault rows. Both revisions must run the legacy command. The baseline lacks tracked admission; the candidate must admit a request once, retain the real completion after a dropped final reply, and refuse invalid descriptors or a mismatched peer. `tracked-signal` checks that the broker rejects a prepared or foreign lease and accepts SIGTERM and signal 0 on a committed lease. `death-unobserved-status` requires a SIGKILL fallback after confirmed death without a kernel status. `death-after-signal` requires a pending wait after transport loss, then a SIGTERM fallback after confirmed death. `observed-death-after-signal` requires a supplied raw SIGKILL to take precedence over the acknowledged SIGTERM. `death-pending-signal` holds the worker's reply and checks that a status-less wait stays pending without blocking. `death-lost-signal-reply` drops that reply by invalidating the worker connection; without a received acknowledgment, the fallback is SIGKILL. A signal-0 probe returns `EPIPE` after transport loss or observation expiry. After a terminal status, a second reap returns `ECHILD`. An observation deadline without confirmed death remains a transport error and never supplies a wait status. This fixture does not start a bundled worker extension or exercise kernel exit observation.

For the worker endpoint regression, pass the composed prerequisite checkout as `BASE`, the worker endpoint checkout as `CANDIDATE`, and append `--worker-endpoints`. A second XPC connection must not copy the terminal descriptors or request a pause, even with the correct request ID. The owning connection can copy the descriptors only before commit. A non-terminal pane must report `ENOTTY` instead of succeeding without descriptors. A prepared worker and a committed native command must refuse a pause. To exercise a real indexed guest, pass `--indexed-pause BASE_FRAMEWORK CANDIDATE_FRAMEWORK IMAGE CHECKPOINT`. The candidate app must be used on both sides. The fixture holds guest entry until the owning XPC connection requests STOP, then waits for a real WASI checkpoint before checking that no output is readable. CONT must allow the guest to write its byte and report its original exit status. The wrapper without hooks exits 83; the candidate prints `process-indexed-guest-pause-ok`. This mode does not exercise Dash or the broker wait-event API.

For broker job events, pass `--indexed-broker-jobs COMMAND_FRAMEWORK IMAGE CHECKPOINT` with the same checkpoint-enabled framework on both sides. The baseline exits 82 on broker STOP. The candidate must distinguish a STOP request from a parked guest, reject waits on nonchildren, allow nonconsuming reads, and deliver STOP and CONT once each. The resumed guest must still write its byte and exit 110. Use `--indexed-broker-resume COMMAND_FRAMEWORK IMAGE CHECKPOINT` to compare against a broker that supports STOP but reports stale STOP after CONT. It tests a peeked but unconsumed stop and a stop never observed by the broker. Neither mode exercises shell signal translation or WebView panels.

For logical root terminal registration, pass `--logical-root`. The original pane lacks the worker terminal callback and exits 80. The candidate parks the root before dispatch, reads attributes on its input, mutates them, observes the change on its output, and rejects both an unrelated pipe and a known pane descriptor sent over a different connection. Legacy nonterminal spawn and group control must still pass. This mode does not use an installed extension or test keyboard line editing.

Pass `--pane-hup-mask` to check inherited SIGHUP through the prepared worker pane API. The fixture starts a real native command from a thread with SIGHUP blocked. The baseline command exits 84; the logical-terminal candidate exits 0 and a redirected candidate still exits 84. This mode checks the command mask, not delivery on pane close.

Pass `--pane-hangup` to check SIGHUP delivery when a logical terminal root is closed. The fixture command's SIGHUP handler only sets a flag. On close the command is blocked reading its terminal, so it sees the hangup only if SIGHUP reaches its own thread and the read returns `EINTR`; it then spends 50 ms on cleanup before it reports. Cancelling the root, and separately releasing it, must let that cleanup finish before the call returns; the baseline exits 87. Releasing a root whose command already exited must not send SIGHUP. The fixture also checks that the worker refuses SIGHUP for a redirected pane with `ENOTTY` and for a foreign connection with `ESRCH`, and accepts it from the owning connection. ExtensionKit termination is substituted because the worker shares the fixture process, so this mode does not observe the default action, the early return when the worker exits, or forced termination of a command that ignores SIGHUP.
Pass `--command-terminal` to check the native command terminal callback over real Foundation XPC. The baseline exits 84. With redirected stdin, terminal operations use an authenticated live stdout or stderr stream; with neither output attached they return `-ENOTTY`. The fixture checks that a live terminal stdin alone is refused, that unregistered output pipes are refused by the broker, that `EFAULT` and `EINVAL` from the terminal operation are returned, and that attribute changes reach the terminal. It also checks that a byte pending on redirected stdin is still readable after every operation, `EPIPE` after the reader closes, and denial on a foreign connection. This does not test the WasmKit or WebView consumer.

Pass `--command-eof` to check a command's foreground input on a live broker pane. The fixture waits for the command to acquire its relay lease before sending Ctrl-D. The first read must report EOF, the command must still be waiting for a second read, and the next byte sent through the same pane must arrive unmodified. The legacy pipe baseline exits 113. The opt-in socket lease exits 0 through `ashell_command_terminal_read` on a duplicate of the leased socket. The hook must decline a separate socket and leave its queued byte untouched. This is a native broker fixture, not a WASI engine or installed app test. `--command-wasm-eof FRAMEWORK GUEST` runs `command-terminal-eof.c` compiled as a WASI guest with the supplied WasmKitCommand framework. The candidate invokes the worker's WasmKit entry after Ctrl-D has already reached the legacy pipe. This still uses the broker fixture rather than an installed application. `--command-line-eof` sends `x\n\004` and requires the line read to leave VEOF queued (the earlier socket reader exits 120). `--command-after-eof` sends `\004x\r` before promotion and requires the next read to return `x\n` (the earlier promotion exits 121).

For the installed Scene, compile `foreground-eof.c` with a WASI SDK (`clang -O2 foreground-eof.c -o scene.wasm`). Launch and focus an idle terminal in a signed Simulator Mini, then run `bash tests/process-api/foreground-eof.sh SIMULATOR BUNDLE ENGINE scene.wasm MODE RECEIPTS`. Run `empty` and `pending` for `wasmkit` and `wasm`: the script types the engine directly and verifies that the guest waits for a new byte after Ctrl-D. Each run records binary/guest hashes and the files written by the guest.

Compile `webview-keyboard-eof.c` with the WASI SDK, then run `node tests/process-api/webview-mailbox.cjs --keyboard-eof Resources_mini GUEST_WASM`. The actual page and worker scripts run a WASI guest through the keyboard mailbox: an empty Ctrl-D ends one read, bytes already queued after it remain available, and a Ctrl-D after pending input returns those bytes before the next read. Byte-sized reads also cover a UTF-8 character split across two buffers, and an exact-fit UTF-8 character followed by Ctrl-D. Use `Resources` to check the full app's matching WASI bundle. This probe does not run the Swift Scene or WKWebView.

Compile `webview-keyboard-idle.c` with the WASI SDK and run `node tests/process-api/webview-keyboard-idle.cjs Resources_mini GUEST_WASM`. Run with `Resources` for the Full bundle. The host gives the guest a native read error, lets two native prompts time out, then delivers their late replies while the guest waits for input. The guest checks the read error and a timed poll, then must receive a key and exit 0. The test runs the page and worker scripts in Node with simulated WebKit prompts.

For the logical group regression, pass the tracked admission checkout as `BASE`, the group broker as `CANDIDATE`, and append `--groups`. Both revisions must still pass tracked admission. The candidate must reject an unrelated terminal identity and an unformed group, select the newly formed child group, return that group inside the running worker, and reject the group after reaping its last member. No real terminal driver behavior or guest ABI wiring is tested by this mode.

## Native exec from a scene command

Unpack the Perl and XS packages from [a-Shell-commands#108](https://github.com/holzschu/a-Shell-commands/pull/108) together in a fresh directory in Documents. Copy `perl-native-exec.sh` there and run `dash perl-native-exec.sh "$PWD/results"` from that directory in Full or Mini. Use a fresh output directory for each run. The two example scripts exercise XS across fork and a child replacing itself with native echo. The parent also checks the PID and exit status after a child runs native grep for a match, no match and a missing file (0, 1 and 2). The remaining probes run without fork. They check literal arguments, a nonzero exit from grep and refusal of a path outside the packaged command directory.

## Scene terminal and inherited streams

Run `bash tests/process-api/scene-tty/check.sh` on macOS to check stream identity, modes, redirection and claim lifetime. On Full and Mini, start Bash and Zsh without `-i` and run `source scene-tty/interactive.sh README.md` from this test directory in each shell with `CLICOLOR_FORCE` unset. Check the first listing for color, the second for plain text and the pager for a working quit key. The script also checks that the packaged tree command resolves without the wasm3 suffix.

## Native exec in an indexed child

Build the guest with the process overlay from a-Shell-commands. Set `WASI_SDK_PATH` as described in its fork profile instructions. Use the Simulator builds of ios_system, WasmKitCommand and shell.framework.

```sh
bash "$COMMANDS/rust-pkg/build-fork.sh" "$GUEST_WASM" tests/process-api/native-exec.c
bash tests/process-api/check-broker-simulator.sh "$SIMULATOR_UUID" "$IOS_SYSTEM_HEADERS" \
    "$IOS_SYSTEM_PRODUCT_DIR" "$BASE" "$CANDIDATE" "$RECEIPTS" \
    --native-exec "$COMMAND_FRAMEWORK" "$GUEST_WASM" "$SHELL_FRAMEWORK"
```

The direct case uses a separate host executable so it can export the app's native exec entry point without shadowing the worker's. The guest checks that an unbundled path fails, then runs the bundled echo command with an empty argument and literal shell characters.

Run the same guest with `appdir` to check `posix_spawn` and `execv` of `$APPDIR/bin/ls`. Expect two lines containing `.` and exit 0. With `wasm3`, the guest uses `execvp` to launch the bundled `tree.wasm3` by basename and passes `--version`. Expect the tree version and exit 0.

The process group case starts the Wasm command through `ios_execv_async`, as the app does. Bash calls `getpgrp()` during startup. The guest checks its initial group and session, forks, then checks the parent PID, group and session from the child. The parent collects its status through `waitpid`.

The pipe case reads the child output through EOF before calling `waitpid`. A retained writer makes this case time out. The interpreter forks through the broker. The child calls `execvp("echo", args)` and the parent waits for that child. The base reports a missing image. The candidate must return zero and write an empty argument followed by the literal text `two words; $HOME` to an inherited pipe. The fixture uses Foundation XPC and loads the worker in the same Simulator process as the host.

## Opt-in indexed Dash worker

The indexed broker accepts an `ASA1` continuation only if the embedded WasmKitCommand framework provides all three AOT entries: `ashell_wasm_aot_prepare_indexed_fork`, `ashell_wasm_aot_release_indexed_fork`, and `wasm_aot_with_indexed_process_grant`. The adapter validates the held image and the full continuation before worker commit. Without the adapter, the worker rejects `ASA1` without attempting interpreter restore. The command catalogue is unchanged. Non-`ASA1` checkpoints still use WasmKit. Indexed panes regenerate `PWD` and `ROWS` from the child pane rather than adding duplicate entries from its parent's environment.

`check-broker-simulator.sh ... --aot-host COMMAND_FRAMEWORK` exercises a host command through the real `ios_system` entry. The AOT parent opens no root preopen and sends the exact checkpoint and descriptors to the existing tracked worker. The fixture verifies the child's one-byte output and exit status 37, empty stderr, and success of the parent shell. The worker dylib is local to this Simulator process so it cannot accidentally satisfy the host's global sender lookup. Only ExtensionKit allocation and retirement are substituted; this row does not measure device lifecycle.

`--indexed-pid` checks that the sender obtains the reserved PID before committing. The fixture substitutes a failed reply to the former post-commit PID query; the child must still produce its pipe byte and be reaped exactly once.

`--aot-host-null` uses the opt-in Dash image and a WasmKitCommand framework with the fixed-device runtime companion. Pass the host sender without the null-device callback as the base. The foreground invocation starts an asynchronous Dash child, reads its output, and reaps status 37 with empty stderr. `--aot-indexed` also checks that the broker denies an unleased caller, rejects extra open flags, and grants only plain read, write, or read-write access to `/dev/null` through the existing worker lease. No path comes from the guest on this broker request.

In a disposable test app with `wasm-aot` enabled, run `dash aot-dash-fork.sh` in a fresh Documents subdirectory. Require exit 0, a positive child ID with status 37, pipe output `P`, and a separate admission receipt from a fresh ExtensionKit worker. The script alone cannot distinguish a real worker from a host fixture that returns a synthetic child ID.

## Direct indexed Wasm spawn

Build the fixture with `wasm-tools parse tests/process-api/indexed-spawn.wat -o indexed-spawn.wasm`. Run `check-broker-simulator.sh ... --indexed-spawn COMMAND_FRAMEWORK indexed-spawn.wasm` with the same spawn-capable WasmKitCommand framework on both rows. The candidate must launch the unlinked held image without a checkpoint, preserve literal arguments, read from the exact cwd descriptor, and write through slot 60 while stdout is absent. The fixture checks fork refusal for missing and truncated continuations, release of a parked spawn, worker reuse, one successful reap, and pipe EOF.

## Native stock spawn

Run `check-broker-simulator.sh ... --host-compiler` to exercise the Full compiler broker over Foundation XPC. The baseline predates the compiler selector. The candidate runs a registered fixture in place of Clang twice and checks literal arguments, the spawn profile, the held working directory, separate streams, exit status 23 and restoration of the caller's directory. It rejects a different command and a HOME override. Use `tests/full-make-compiler.sh` in Full to test actual compiler jobs.

Run `check-broker-simulator.sh ... --native-stock TEXT_FRAMEWORK` with the arm64 Simulator slice of the packaged text framework and an ios_system build exporting registered-worker exec. The fixture calls the stock C ABI to start the real `cat` with pipe stdin and a literal filename relative to the held directory. It repeats the pipe and filename check through the registered `sh -c` command. Another registered command checks argv[0], environment, a 103 by 41 terminal, redirected stderr, and a nonzero raw wait status. The fixture also checks missing and unbundled names, a misdirected stream, signal 0, EOF before reap, and release.

## Logical file creation mask

Run `check-broker-simulator.sh ... --umask` with the same ios_system runtime on both rows. The fixture checks the default and invalid requests over XPC, changes the parent's mask after preparing a child, and observes the inherited mask and isolated changes through the worker's process-control entry. Creating a Darwin file while the logical mask is `0777` must produce the same mode as before the logical change. The `--native-stock` mode also checks the scene entry and verifies that a child retains its mask through staged native exec.

## Ordered spawn open actions

Build `spawn-addopen.c` with the SDK's `spawn` profile and run it through `wasmkit` from a fresh writable directory. Use a runtime that supports the `ASHELL_PROCESS_OPEN` action in both spawn imports. The module spawns itself by pathname, so give the `.wasm` file its execute bit and pass the relative path explicitly. Run the following in a Dash script with `spawn-addopen.wasm` and no other fixture files in the current directory.

```sh
chmod +x spawn-addopen.wasm
printf 'parent stdin\n' > stdin
wasmkit ./spawn-addopen.wasm < stdin
```

Expect status 0 and `spawn-addopen-ok`. The child receives EOF on fd 0, writes through fd 13, observes fd 12 and the inherited close-on-exec fd 14 closed, reads the cwd marker, and exits 23. The parent still has its original fd 12, fd 14 and stdin. The probe checks the created bytes and mode, a failed open with an untouched PID, an absolute symlink refused by the directory grant, and `spawnp` preserving the first open failure without replaying an exclusive creation. The next registered `/bin/sh` appends to the output and exits 0. Compile the same source with native `cc` and run it in a separate fresh directory with the same stdin for a libc reference; the capability and PATH-replay assertions run in WASI.

In a separate fresh writable directory run `wasmkit ./spawn-addopen.wasm --stock-errors`. Expect status 0 and `spawn-stock-errors-ok`. The probe checks that a non-executable PATH candidate for registered `sh` does not hide a missing redirect, and that an unknown command returns ENOENT for a PATH miss or EACCES when its PATH candidate lacks execute bits. With two copies of `$APPDIR/bin` in PATH, the first redirect creates `stock-created-once` and the second fails with ENOENT. A retry would return EEXIST. Each failure leaves the PID untouched. With SIGTERM blocked by the guest and no Wasm shell installed, spawning the native `/bin/sh` returns ENOTSUP before creating the redirected output.

For a real consumer, use the unmodified Samurai 1.3 source and the pinned `ports/full-source/samurai-job` fixture from a-Shell-commands. Run `ASHELL_POSIX_PROFILE=spawn make CC=clang samu` and use the exact resulting bytes as `samu.wasm`. The job invoked by `wasmkit "$samu" -C samurai-job -j1 < parent-stdin` must observe EOF, copy `input.txt` byte for byte and report `child stderr`. The `fails` target reports child status 23 and returns 1. A subsequent default-target invocation must return 0.
