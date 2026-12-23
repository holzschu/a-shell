# Extension worker pool consumer

`worker-pool.m` calls the public C interface in `ShellWorkers/NativePane.h` through `dlsym`. It uses real extensions, XPC, socket streams and Dash.

For a disposable app, compile this source into a dynamic framework named `WorkerPoolChecks.framework` linked with Foundation and ios_system. In the host command catalogue register `worker-pool-check` as `["WorkerPoolChecks.framework/WorkerPoolChecks", "worker_pool_check_main", "", "file"]`. In each worker catalogue register `worker-pool-crash` as `["@rpath/WorkerPoolChecks.framework/WorkerPoolChecks", "worker_pool_crash_main", "", "file"]` and add its executable PATH marker in the worker's `bin` directory. Embed the framework in the host's Frameworks directory and sign it before signing the extensions and app. These registrations belong only to the disposable test build. No production test entry point is needed.

Use the matching ios_system session/stream and Dash terminal changes, then run these commands in the app terminal:

```sh
worker-pool-check
worker-pool-check completion
worker-pool-check identity
worker-pool-check capacity
worker-pool-check limit
worker-pool-check lifecycle
worker-pool-check lifecycle-busy
worker-pool-check lifecycle-close
```

Each command returns zero on success and prints assertions to its output stream. The capacity check asks the host for the effective cap (`ashell_pane_capacity`: the `worker_limit` setting, or the physical core count when unset, at most `ShellWorkerCount` from the host Info.plist), keeps that many commands open, requires distinct real process IDs and independent cwd/environment, rejects one additional request with `ENOSPC`, then sends input after six seconds and checks exact exit statuses and output EOF. It compares directory device/inode pairs because the phone can return `/private/var/...` for a cwd requested through its `/var/...` alias.

Dash fixture spawns pass `_DASH_LOGIN_SHELL=1` through the public environment argument. The published Dash otherwise treats its first invocation as a login shell, even with `-c`, and reads the user's profile; an `alias exit=clear` can turn the fixture's `exit 7` into an unresolved command returning 127. The fixture leaves the user's profile and production shell behavior unchanged. For a regression check, add `alias exit=clear` to the disposable Simulator profile: the original fixture must return 127, while the explicit non-login environment must preserve status 7, exact pending output and EOF.

The completion check leaves output unread until polling reports status 7, checks that a second poll preserves it, then reads the exact pending output and EOF. On failure it prints the first and repeated poll results and statuses, byte count, output match, EOF result, read errno and socket readiness. A skipped repeated poll or read retains its initial sentinel; the diagnostic does not drain output before the status checks.

The identity check supplies stale worker markers and runs real Dash with a nested Dash command. Both shells must see positive worker and root markers through their own environment import, and the nested command must resolve through the host's packaged PATH. It also checks status, pending output and EOF through the public pane API.

The limit check requires the default cap to equal `min(hw.physicalcpu, ShellWorkerCount)`, then sets `worker_limit` to 2, to the bundled count and above it (clamped to the bundled count), repeats the capacity check under each and restores the setting. Build the host with more workers than cores to see the default and the raised cap differ.

The lifecycle checks cancel or close one worker, ask a second worker to terminate itself with `SIGKILL`, verify the surviving worker's input/output/status, and repeat the full capacity check. The busy variants make the first command ignore EOF. iOS denies host-to-extension `kill` with `EPERM`, so process loss is injected by the normal disposable command inside the worker. Run these checks only in a disposable build: they deliberately terminate its worker processes.

Register the same consumer in an unmodified host for the baseline. It must print `worker pool unavailable: FAIL` and return one. A Release build must export the public C functions and callbacks loaded through `dlsym`; a consumer compiled into an executable with hidden symbols does not prove that interface usable by a dynamic command.

The upstream configuration remains ten workers. Historical iOS 27 Simulator tests passed ten-slot capacity and lifecycle checks. A physical run with three provisioned identities qualifies three-worker behavior only; it does not qualify ten-worker device capacity, background lifetime or App Store acceptance.

`pane-descriptors.m` is a standalone consumer of the public native pane API. Compile it together with `ShellWorkers/NativePane.m`, linking Foundation and the matching ios_system framework, for an owned Simulator and run it with `xcrun simctl spawn <UUID> <binary>`. It limits only its disposable process to 64 descriptors, fills the table, and retries separate-stderr/plain-stream spawns with zero through six available descriptors. Every call must return `EMFILE`, leave all outputs empty and preserve the open-descriptor count. It restores the original limit before reporting. The baseline leaks one descriptor with three available slots; the fixed runner passes all seven budgets. Do not run it inside the app process.

`pane-interrupt.m` is a standalone consumer of public `spawn_ex`, `interrupt` and `poll`. Compile it with `ShellWorkers/NativePane.m`, Foundation and the matching ios_system framework. Supply a commandDictionary.plist, the shell frameworks and all six Dash frameworks (`dash` and `dashA` through `dashE`) beside the executable, with their runtime dependencies resolvable through `@rpath`. ios_system rotates the Dash copies across concurrent sessions; without all six, `cooked-isolation` reports local status 127. Build the six copies from holzschu/dash_iOS qualified commit `1e05c429eb6e824321037a70459e0d5f1785452b`, which restores the interactive input mode after pipeline exceptions (5364c72, b33f92d). The pinned Auxiliary `dash.xcframework` predates that restoration; with it both `pipeline-error` modes return `ENOTSUP` (45). Create `bin/dash`, `bin/sleep` and `bin/pane-raw-reader` PATH markers beside it. Run the executable through an owned Simulator. The default mode starts real interactive Dash, interrupts a direct `sleep 30`, requires status 130, runs the next command and waits for the shell's actual completion with status 0. Run again with argument `raw`: a registered terminal reader switches its real PTY to raw mode, requires interrupt to return `ENOTSUP`, accepts input and completes normally. Run with `raw-socket` to force `ASHELL_IOS_PTY=0`; the reader uses the public interactive-input callbacks and must receive ETX and then x, completing normally. Run with `raw-socket-isolation` to stop the embedding UI's interactive mode while the remote reader remains active; interrupt must still return `ENOTSUP` and preserve both input bytes and normal completion. PTY denial fails the PTY control rather than claiming raw-reader coverage. The modes are bounded by a process alarm. Run `raw-then-cooked` to exit a raw socket reader, then interrupt sleep with status130 and recover the same shell. Run `cooked-isolation` to keep an unrelated local Dash alive during remote interruption: require remote130/next command/exit0 and local0. Run `pipeline-error-cooked` to let a pipeline consumer enter raw mode before a gated builtin producer raises a shell error; the following sleep must interrupt with130 and recover. Run `pipeline-error-delayed` to let a consumer enter interactive mode after the producer errors, then require cooked interruption130 and same-shell recovery. On iOS, Dash currently evaluates `&` inline and waits before the following command, so `background-idle` is a non-discriminating guard. Run `background-idle` to complete `sleep 1 & sleep 3`, require a prompt interrupt to return `ESRCH`, and then check cooked interruption and recovery. The matching runtime must preserve direct-command SIGINT status through its targeted `ios_interruptpid` API; a proxy-only implementation does not qualify this path.

To check Stock activation, use two disposable mini builds on an arm64 simulator running iOS 26 or later. Each needs the matching simulator `ios_system.framework` and OpenSSL framework, the four Stock XCFrameworks with simulator slices, the mini worker extensions, and the registered `WorkerPoolChecks.framework` above. The default SwiftPM runtime cannot qualify this fixture because it lacks `ios_posix_spawn`. The README links the producer recipe; a compatible published runtime and the four packaged frameworks still need to be supplied independently of the test.

Before either mini build, follow the [Herdr build instructions](../Herdr/README.md) to produce the `aarch64-apple-ios-sim` archive. Follow the [SSH server build instructions](../SSHServer/README.md) to build for `iphonesimulator` with the matching simulator frameworks and copy `SSHServer.framework` to `SSHServer/build/sdk/SSHServer.framework`.

From the disposable checkout, set `SIM_RUNTIME_FRAMEWORKS` to the absolute directory containing the matching simulator `ios_system.framework`, `CHECK_FRAMEWORK` to the absolute path of a prepared `WorkerPoolChecks.framework` directory, `DERIVED_DATA` to a fresh output path for each build, and `SIM_UDID` to the destination UUID. Prepare the framework's Info.plist and host registration as described above. Use only the mini scheme, which builds its worker dependencies:

```sh
xcrun --sdk iphonesimulator clang -arch arm64 -mios-simulator-version-min=26.0 \
    -fobjc-arc -dynamiclib tests/worker-pool.m -F "$SIM_RUNTIME_FRAMEWORKS" \
    -framework Foundation -framework ios_system \
    -install_name @rpath/WorkerPoolChecks.framework/WorkerPoolChecks \
    -o "$CHECK_FRAMEWORK/WorkerPoolChecks"
xcodebuild -project a-Shell.xcodeproj -scheme a-Shell-mini -configuration Debug \
    -sdk iphonesimulator -destination "id=$SIM_UDID" -derivedDataPath "$DERIVED_DATA" build
```

For a smaller check of the native XPC selector and call sites, use the same SDK and runtime headers without building or running an app:

```sh
xcrun --sdk iphonesimulator clang -arch arm64 -mios-simulator-version-min=26.0 \
    -fobjc-arc -fsyntax-only -F "$SIM_RUNTIME_FRAMEWORKS" \
    ShellWorkers/RemotePane.m ShellWorkers/Worker.m tests/worker-pool.m
```

The syntax check does not link the host or exercise XPC. The `activation-wiring` mode of `tests/ssh-stock-registration.sh` is a static source check only; it does not validate when the host sets the opt-in flag.

In the legacy fixture, omit `sshStockCommands.plist` from the host bundle only; keep the overlay in the workers so an erroneous activation can still select it. Run `worker-pool-check ssh-legacy` and require a legacy OpenSSH version with exit zero. Restore the host overlay for the second build, verify successful host activation, and run `worker-pool-check ssh-stock`; require OpenSSH 10.6 with exit zero. Both checks send `ASHELL_WORKER_COMMANDS=ssh` in the spawn environment. That route must not opt the worker into Stock on its own.

`worker-pool-check loss` starts the disposable crash command and requires `-EPIPE` with no fabricated command status. Explicit cancellation remains distinct from unexpected XPC loss.

`worker-pool-check host` starts a real extension command, which calls `ashell_worker_host_spawn_ex` to run the payload back in the app process. Register `worker-pool-nested-host` and `worker-pool-host-payload` with entries `worker_pool_nested_host_main` and `worker_pool_host_payload_main` in the disposable catalogues. It checks the original app PID, absence of worker identity markers, plain streams, separate stderr, status, resource usage and `EBUSY` for a second host pane. The command admission policy and high-memory workload qualification belong to the caller.

`worker-pool-check nested` exercises the public `spawn_ex` contract through two real extension processes. Register `worker-pool-nested` and `worker-pool-payload` in the disposable worker catalogues with entries `worker_pool_nested_main` and `worker_pool_payload_main` from the same checks framework and corresponding PATH markers. The outer command calls the host API; its worker calls `ashell_worker_spawn_ex` over the broker. The caller supplies HOME with a trailing `/.` to exercise bookmark path normalization. The payload checks a distinct process, non-terminal output, HOME naming the same directory by device/inode, and a writable TMPDIR matching its own Foundation temporary directory. Literal HOME spelling can differ on the phone (`/var` versus `/private/var`); it must still name the same directory. The outer worker reports root identity and HOME context if its preconditions fail. Both levels drain stdout and stderr independently, require exact bytes, exit status 7, descriptor close-on-exec and a final resource-usage snapshot. The baseline without the extended API must fail. No Herdr engine or terminal UI is involved.

The host cancellation consumer `tests/host-cancellation.m`, linked with `HostPane.m` and the matching runtime, calls `ios_interruptpid` on the worker proxy while the host rejects cancellation and writes 2 MiB. Pass the executable stub directory and an optional mode. Default or `after-spawn` runs a raw payload and requires command7/host7 after draining2MiB. `before-spawn` gates broker return before publication and requires7/7; this is a non-discriminating publication smoke check, not proof of the prior overwrite. `cooked` runs a command that never reads stdin, requires130/130 and then another host job7/7. `startup` interrupts after SPAWN_ENTERED while a registered wrapper gates real Dash dispatch; require130/130 and next-host7/7. Every interrupt call must preserve the caller session; the adapter performs no session restore. The `sequential-startup` mode interrupts cooked job A, makes 128 virtual-PID allocations, starts an unrelated command, and interrupts job B before real Dash dispatch. Both jobs must return130/130; B must initially reject interruption and the foreign command must finish0. This is a non-discriminating smoke check: it passes before per-job PID storage and does not force PID reuse.

`channel-close.c` is a host-side libssh client for the public SSH endpoint. Build with `cc tests/channel-close.c $(pkg-config --cflags --libs libssh) -o channel-close` and run `./channel-close HOST PORT USER THROWAWAY_IDENTITY KNOWN_HOSTS`. It requires strict enrolled host-key authentication and remote exit status 7, leaves the server's CLOSE unacknowledged for one second, sends more than 50 unrelated packets, then acknowledges CLOSE. The connection must survive until acknowledgement. The old event-count loop disconnects after 50 packets; the monotonic deadline preserves the connection. Run only against an owned disposable server and key.
