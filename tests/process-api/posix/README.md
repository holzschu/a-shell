# POSIX compatibility matrix

Use `matrix.sh` to build the fixture or run the same cases against the host libc and the app's public Wasm command. Each run needs a fresh output directory with an existing parent.

## Host control

Run on macOS with Apple Clang and system Bash and Zsh. Use a CI job timeout or a local watchdog such as `gtimeout 60s` around long-running checks.

```sh
sh tests/process-api/posix/matrix.sh host ./posix-host
```

## Full and Mini

Set `COMMANDS` to an absolute path to the committed a-Shell-commands SDK checkout containing `rust-pkg/build-fork.sh`, the shared WASI environment, and the permission shims. Set `ASHELL_SOURCE` to the a-Shell checkout containing the commit named by the SDK's `rust-pkg/process-overlay-version` and `WASI_SDK_PATH` to WASI SDK 34.0. Have Binaryen 133, `wasm-tools`, and the SDK builder's pinned Rust toolchain available. The final indexed link uses the SDK's own build script.

```sh
sh tests/process-api/posix/matrix.sh build ./posix-inputs
```

Place the qualified indexed Bash and Zsh port images in `posix-inputs` as `bash.wasm` and `zsh.wasm`. Record their SHA-256 digests and port revisions beside the generated build manifest. Verify the transferred inputs against those digests and the generated `SHA256SUMS`, which also covers the SDK and overlay commit receipts. Stage this directory in a disposable app's Documents folder with the images executable. Run from that Documents folder with an outer watchdog that preserves partial receipts and can cancel the owned app command. Use the same input bytes on both app variants. Relative inputs and receipt directories are resolved from the starting directory. Each guest case starts from its own working directory. The launcher gets the external input path. The matrix stages `bin/probe.wasm` and `bin/redirects.sh` in each working directory. WasmKit uses their absolute app paths. The WebView uses guest paths under `/bin`.

```sh
dash posix-inputs/matrix.sh guest Full wasmkit posix-inputs posix-full-wasmkit
dash posix-inputs/matrix.sh guest Mini wasmkit posix-inputs posix-mini-wasmkit
```

Run each app with its own variant argument. To measure the WebView engine as well, use `wasm` and fresh receipt directory names. Record app revision, installed bundle identifier, OS/device, engine and worker configuration in the outer run record. The CLI's variant argument labels a receipt. The guest `modes` invocation uses native mask `022` within the private receipt tree and restores the incoming mask afterward. The guest applies `027`, so a requested mode of `0666` must produce `0640`. The prebuilt app, engine and worker composition must be established by the runner.

For the optional external shell pipeline, run the staged script with argument `external` through the selected Bash or Zsh image where real `cat` is available. Require exit 0, stdout equal to `pipe` followed by a newline, and empty stderr. The regular shell rows use builtins for the nested pipeline and compare the files byte for byte from the harness. The separate `native-pipe` row requires a real external `echo`.

### Optional worker capacity check

Run in a disposable Full or Mini scene with no other jobs, a known worker limit of 1 through 10 and a 100-second external timeout. From a fresh directory, create `bin`, copy the executable probe to `bin/probe.wasm` and run `wasmkit ./bin/probe.wasm worker-limit "$(pwd -P)/bin/probe.wasm"`. Each child holds a worker until the parent closes the pipe. Require exit 0, the configured worker count, `recovered=42` and `ok worker-limit`. The extra process must get `EAGAIN`. The separate pane API keeps its `ENOSPC` result.

## Receipts

Each case gets separate `stdout`, `stderr`, and `status` files, plus a working subdirectory for synthetic files. `matrix.tsv` starts with `posix-matrix-v2<TAB>variant<TAB>engine` and appends `case<TAB>pass|fail<TAB>status`. Accept a run only with all 12 distinct expected rows below, empty stderr for every case, and `result` equal to `complete<TAB>12<TAB>0`. Expect status 23 for `runtime-exit` and 0 for each other passing case. The script requires the case-specific stdout marker or the benchmark's numeric receipt before recording a pass. On failure it prints the assertion category and its receipt directory. Missing shell images are failures with status 127. A watchdog kill leaves an incomplete run, even if earlier cases passed. Use fresh directories for retries so existing receipts cannot pass a new invocation.

## Capability matrix

"Supported" below means the named boundary passed the macOS host control. "Partial" identifies narrower semantics or evidence on the pinned guest stack. "Missing" identifies capabilities or instrumentation absent from this harness or from the pinned guest interface, as specified. Full and Mini runtime verdicts require per-variant receipts.

| Case | Capability | macOS control | Guest at the pinned overlay |
| --- | --- | --- | --- |
| `runtime-exit` | Exact marker and deliberate exit 23 through the selected launch command | Supported | Partial. Qualifies status transport for this indexed probe. |
| `native-pipe` | `posix_spawnp` of native `echo`, adddup2/addclose, exact pipe bytes and EOF, exit 0 | Supported | Partial. Native command lookup and streaming exercised when run in app. |
| `spawn-path` | Absolute Wasm image and PATH image, exact argv including an empty argument, explicit env with empty and embedded-equals values, inherited cwd, exit 37, and successful masked PATH search after an empty directory | Supported | Partial. Both paths are compiled into the guest check. |
| `fork-exec` | Fork, failed exec, successful exec with child cwd and env, same PID reaped once, exact pipe bytes and EOF | Supported | Partial. Needs indexed continuation and image replacement on the app worker. |
| `errors` | Missing image and command, including an empty PATH directory with SETSIGMASK, bad FD, missing file, invalid executable format, no child left to reap, and successful recovery | Supported | Partial. Requires ENOENT for missing images and ENOEXEC for an invalid executable, then ECHILD and a successful launch. macOS rejects the same file bytes as an invalid native executable. |
| `descriptors` | FDs 3–9, parent traversal with FD 4 replaced, `openat`, shared offset, child inheritance and CLOEXEC | Supported | Partial. Checks spawn inheritance. The separate fork/exec case covers inherited stdout. |
| `modes` | `umask` inheritance and isolation, file creation and ownership, real/effective UID/GID, chmod/fchmod and stat/lstat/fstat/fstatat | Supported | Partial. Uses SDK chmod/fchmod shims. Owner changes and account lookup are outside these checks. |
| `signal` | Ignored and default SIGTERM read back with `sigaction` after attribute-free spawn, inherited and explicitly replaced signal masks, ready child, WNOHANG, kill(0), SIGTERM after SETSIGDEF, signaled wait status and EOF | Supported | Partial. This checks disposition inheritance and one child termination path. Broader signal/stop/continue behavior needs its dedicated tests. |
| `bench-spawn` | 100 sequential launch/exit/reap cycles, monotonic timing and one FD reuse check | Supported | Partial. No guest or worker RSS in the receipt. |
| `bench-fork` | Same payload, count, parent allocation and checks using fork plus exec | Supported | Partial. No guest or worker RSS in the receipt. |
| `bash` | Real Bash, FD 3–9 redirection and `cd ..`, both stream orders and nested pipelines | Supported | Partial. Requires the indexed Bash port image. |
| `zsh` | Same command fixture through Zsh | Supported | Partial. Requires the indexed Zsh port image. |
| — | `posix_spawn_file_actions_addopen` and chdir file actions | Outside host suite | Missing from the pinned overlay header. The suite checks inherited cwd and existing FD redirection. |
| — | Child peak RSS on iOS, per-launch FD inventory, and spawn snapshot-copy counters | Host RSS only | Missing instrumentation. Timing and final FD reuse cover only their stated observations. |

The two benchmark processes each touch 8 MiB of parent memory before starting the timer. Both launch the same image with the same arguments and environment and require 100 exit-42 children reaped exactly once each. The timer includes launching and waiting. macOS reports separate `getrusage` high-water marks for the probe and its children in bytes. Use repeated pairs with fresh receipts when comparing times. For iOS RSS and copy evidence, the runner needs to observe the app and each ExtensionKit worker before and during both cases, with admission/copy counters or a trace correlated with worker PIDs. A guest reports `peak_rss=unavailable`. Elapsed time and a successful FD allocation cannot establish peak memory, absence of copying, or absence of all leaks.

## Reused tests and CI

- [libc-test spawn.c](https://github.com/kraj/libc-test/blob/master/src/functional/spawn.c) is MIT-licensed. `native-pipe` adapts its stock echo and file-action test and adds byte, EOF and wait-status checks. The accompanying MIT notice applies to this adaptation.
- [Open POSIX Test Suite](https://github.com/linux-test-project/ltp/blob/master/testcases/open_posix_testsuite/COPYING) mixes GPLv2+ and BSD-2-Clause source. File-by-file licensing and kernel-process assumptions make a whole-suite import unsuitable for this worker-focused check.
- [WASI testsuite](https://github.com/WebAssembly/wasi-testsuite) is Apache-2.0. The WASI interfaces are useful as engine controls. The app-specific public libc and shell behaviors here require a-Shell process imports and worker admission.
- [GNU coreutils](https://github.com/coreutils/coreutils/blob/master/COPYING) is GPLv3+. Its suite assumes a GNU utility installation and supporting tools. The focused shell rows use the app's own commands and carry no GNU suite files.

The [POSIX host workflow](../../../.github/workflows/posix-host.yml) runs the host command on macOS for every pull request, fails on a regression, and uploads receipts even on failure. The host job exercises native macOS libc and shell binaries. For the app row, `wasmkit` dispatches through WasmKitCommand in both variants. `wasm` dispatches to the scene's WebView and is unavailable inside an extension. The indexed probe requires the process imports and worker composition of the app being tested. The `runtime-exit` case detects a runtime that prints the probe's marker but drops its nonzero exit status. The App build workflow runs the smaller smoke test below on both Simulator products. The complete guest matrix still runs separately. Physical iPhone measurements additionally need an authorized signed device lane and worker metrics.

## Pull request Simulator smoke

The App build workflow reuses its signed arm64 Full and Mini Simulator archives from the same workflow run. The smoke job uses the macOS 26 arm64 runner, Xcode 26.6, the latest installed iOS runtime and the iPhone 17 Simulator device type. It consumes the apps' bundled Dash, `pkg`, curl and WasmKitCommand. Simulator creation, execution and cleanup all use `simctl`.

The job compiles one Preview 1 package with WASI SDK 34.0 and `rust-pkg/build-fork.sh --spawn` from `holzschu/a-Shell-commands@b681907a72121a10ed265a5e9d187cc6f5c5e052`, using the process overlay at `holzschu/a-shell@0ce9e2441a4182a4ca50c1348188521efc088c14`. This profile builds with the SDK's Clang and requires neither Binaryen nor Rust. The job serves the same local `file:` catalog to stock `pkg` in both apps. The workflow pins the compiler archive digest and records the catalog, installer, Wasm payload and each installed payload hash.

The test writes `dash posix-smoke/run.sh posix-smoke` to a new `Documents/.profile` in each disposable Simulator. It refuses to overwrite an existing profile. Launching the app this way avoids URL confirmation dialogs. The app installs `posix-fds` through `pkg` and runs it through `wasmkit`. The host checks the installed executable and package receipt, exact output, empty stderr, deliberate exit 23 and successful exit 0. It accepts a run only after the guest publishes its final receipt. Missing output or status fails the test. If the 90-second wait for the final receipt expires, the script copies any partial guest receipts before deleting the Simulator. A forced job cancellation can interrupt cleanup. To retry, use a fresh receipt directory. Reverting the integration commit removes both CI additions and the fixture.

The absolute path case starts outside the receipt directory. The host checks that an absolute `mkdir` created a directory under the receipts and a relative `mkdir` created one in the launch directory.

The FD case compares the set of parent descriptors 0 through 255 with `fcntl(F_GETFD)` before and after 12 sequential `posix_spawn` launches. Each child writes through a redirected pipe and exits 42. The parent requires the exact bytes, EOF, successful reap and no remaining child. The macOS control runs this case with native libc alongside the existing 12-row matrix. The Simulator smoke exercises the process broker and runtime embedded in the installed app products. The FD snapshot covers the visible parent table in that range. Host-wide descriptor counts, physical iPhone behavior, indexed fork/exec and the full guest matrix require separate evidence.
