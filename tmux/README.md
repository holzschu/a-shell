# tmux for a-Shell and a-Shell mini

The native port keeps tmux 3.8's server, command parser, layouts, renderer and session state. Server and client engines run in isolated shell worker extensions. Pane commands use the nested worker broker and ios_system logical terminals. Resize messages carry logical terminal dimensions, so the bundled client and server use an iOS protocol variant. No kernel PTY or forked child is simulated.

## Build

This change follows the worker pool in a-shell#1089, the Herdr integration in a-shell#1090, and the nested-worker broker. It also requires the ios_system worker execution, targeted interruption, native lifecycle, worker ownership and command-environment snapshot changes, plus Dash socket input and foreground-input ownership support.

Download [tmux 3.8](https://github.com/tmux/tmux/releases/download/3.8/tmux-3.8.tar.gz), [libevent 2.1.13](https://github.com/libevent/libevent/releases/download/release-2.1.13-stable/libevent-2.1.13-stable.tar.gz) and [ncurses 6.6](https://ftp.gnu.org/gnu/ncurses/ncurses-6.6.tar.gz) into `ARCHIVES`; their checksums are listed in `sources.sha256`. Supply the matching ios_system source headers and framework. Build each platform separately:

```sh
bash tmux/build.sh iphoneos "$ARCHIVES" "$OUTPUT/iphoneos" "$IOS_SYSTEM_SOURCE" "$DEVICE_FRAMEWORKS"
bash tmux/build.sh iphonesimulator "$ARCHIVES" "$OUTPUT/iphonesimulator" "$IOS_SYSTEM_SOURCE" "$SIMULATOR_FRAMEWORKS"
```

The recipe verifies source checksums, applies the iOS boundary patch and builds static libevent and the static ncurses terminfo library with the native tmux framework. iOS has no public terminfo API, so the native framework must not link the system `libncurses`; its ncurses symbols are hidden and stripped. It produces `sdk/TmuxNative.framework`, `sdk/TmuxHost.framework` and the separate `sdk/TmuxAcceptance.framework`. Mini CI requires a universal Simulator slice. Build the Intel slice into a separate directory using the same universal Simulator ios_system framework. Merge the two Simulator binaries in each bundle before creating the XCFrameworks:

```sh
bash tmux/build.sh iphonesimulator "$ARCHIVES" "$OUTPUT/iphonesimulator-x86_64" "$IOS_SYSTEM_SOURCE" "$SIMULATOR_FRAMEWORKS" x86_64
mkdir -p "$OUTPUT/universal-simulator" tmux/build
for name in TmuxNative TmuxHost TmuxAcceptance; do
    arm="$OUTPUT/iphonesimulator/sdk/$name.framework"
    intel="$OUTPUT/iphonesimulator-x86_64/sdk/$name.framework"
    universal="$OUTPUT/universal-simulator/$name.framework"
    ditto "$arm" "$universal"
    xcrun lipo -create "$arm/$name" "$intel/$name" -output "$universal/$name"
    xcodebuild -create-xcframework -framework "$OUTPUT/iphoneos/sdk/$name.framework" -framework "$universal" -output "tmux/build/$name.xcframework"
done
```

The host framework carries its compiled terminal description. The default pane terminal is `screen.xterm-256color`, which the bundled Vim recognizes without additional flags. Socket pane output translates bare LF to CRLF before tmux parses it, retaining existing CRLF across read chunks and preserving redirected data.

## Testing Full with rebuilt frameworks

Full and Mini share the same command frameworks. A source change in a dependency does not update the [app build's downloads](../ci/app-build.md). For the Full integration test, put the following nine XCFramework ZIPs in an empty directory and set `INPUTS` to its absolute path.

- Build [ios_system](https://github.com/holzschu/ios_system/pull/237) with `swift run --package-path xcfs build` in its checkout. Copy `.build/ios_system.xcframework.zip`. Use the same headers and framework slices for the tmux build above.
- In [Dash](https://github.com/holzschu/dash_iOS/pull/17), run `PATH="$(brew --prefix ncurses)/bin:$PATH" bash build_dash.sh` with Homebrew ncurses installed. Copy all six `dash*.xcframework.zip` files from `.build/dash-xcframeworks/dist`. With the older Dash frameworks, Python returned 127 in a pane.
- Build [TmuxHost](https://github.com/holzschu/a-shell/pull/1287) as above in a separate checkout. Run `ditto -c -k --norsrc --keepParent tmux/build/TmuxHost.xcframework "$INPUTS/TmuxHost.xcframework.zip"`. The pipeline fix needs both TmuxHost and ios_system.
- For the packaged `nnn` command, include `WasmKitCommand.xcframework.zip` by running the build steps in the [WasmKitCommand workflow](https://github.com/holzschu/WasmKitCommand/pull/15).

Run this from a clean app checkout with `jq` installed. It uses the build driver's checksum cache and a local manifest. The driver requires an HTTPS URL even for a cached ZIP. The `.invalid` URLs make a cache miss fail. Rerun after changing an archive. Omit `--manifest` to return to the repository pins.

```sh
set -eu
cache=.build/app-frameworks/archives
manifest=.build/tmux-inputs.json
mkdir -p "$cache"
cp xcfs/frameworks.json "$manifest"
for name in ios_system dash dashA dashB dashC dashD dashE TmuxHost WasmKitCommand; do
    zip="$INPUTS/$name.xcframework.zip"
    sha=$(swift package compute-checksum "$zip")
    cp -n "$zip" "$cache/$sha.zip" || cmp "$zip" "$cache/$sha.zip"
    jq --arg name "$name" --arg sha "$sha" \
        '.releases[$name] = {sha256: $sha, url: ("https://example.invalid/" + $name + ".xcframework.zip")}' \
        "$manifest" > "$manifest.next"
    mv "$manifest.next" "$manifest"
done
uv run ci/build-app.py build a-Shell simulator --manifest "$manifest"
```

On iOS 26 or later, start `tmux`, open `nvim`, run `:help vim.api`, quit with `:qa` and run `pip --version` in the same pane. The help buffer should open from the bundled runtime and pip should print its version. For a signed Full build, provision `FullShellWorkerA` through `FullShellWorkerJ` with the app's shared group.

## Use and verification

Run `tmux new -s t`. Split with `C-b %` and `C-b "`, detach with `C-b d`, and return with `tmux attach -t t`. The app retains the server independently of each client invocation. Start new servers from an app terminal; a command running inside a worker can attach to an existing server.

`phone-check.sh` invokes the public `tmux` command through ios_system sessions. Both apps embed and register the acceptance command, which checks three panes, exact command/pipeline output, ordinary Vim with arrow keys and indexed colors, resize, detach/reattach, interruption and shutdown. It then repeats file/pipe/substitution/error cases 20 times. The `/dev/fd` glob is a diagnostic and is not an independent OS descriptor count.

```sh
dash /absolute/path/to/phone-check.sh "$HOME/Documents/tmux-qualification-UNIQUE"
```

`socket-check.sh /absolute/unused/long-prefix` checks long sockets, stale-socket restart, command aliases and socket selection. The prefix must exceed 104 bytes and permit worker socket access. The labelled case uses a unique name in the App Group default directory; the unsuffixed cases use an owned `TMUX_TMPDIR`. Neither touches the user's default server. Successful completion removes its test files.

`pane-input-check.sh /absolute/new/directory` types into a pane through `send-keys`: a line read by `head` must be echoed and edited by Backspace, the Left and Right arrows and End, also across multibyte characters, a key that would fill a full line in mid-line must be refused, Up must recall the previous line of the same command and nothing from an earlier one, and Ctrl-C must stop `sleep 30`, both when sent while it runs and when sent right behind its command line. The directory must not exist yet.

`host-pipe-check.sh /absolute/new/directory` runs `python3` from a 40x15 pane with `python3` in `ASHELL_HOST_COMMANDS`. Piped into `less`, the host command must see stdin as a terminal, and `q` must end the pipeline. It needs the matching ios_system, which passes `ASHELL_IOS_STDIN_TTY=1` to the host command. Run it first after the app starts: a later host `python3` in the same app session was seen to report a terminal stdin even without that change. The directory must not exist yet.

`pane-exec-check.sh /absolute/new/directory` needs Dash, ios_system and the app built together, plus installed `yq`, `glow` and `nnn`. Use a new directory under Documents. It checks all three forms of returning home, a missing pipeline reader, both package wrappers, a live directory listing before pressing q, and the same pane worker PID afterwards. Use the default XDG settings. The test starts another server with a custom config path and checks that it stays untouched. Expect `TMUX_PANE_EXEC_PASS`. The two conditional checks report `SKIP` when the parent of Documents is readable or the default config directory already exists. Run in a fresh disposable container for the first-use check and on a device with a Documents-only grant for the home fallback.

Use an owned directory and exclusive access to the worker pool. Bound the invocation externally; a failed assertion can leave its test server alive. Expected markers are `TMUX_ACCEPTANCE_PASS`, `TMUX_PHONE_CHECK_PASS`, `TMUX_PANE_INPUT_PASS` and `HOST_PIPE_PASS`.

## Runtime boundaries

The default Unix socket lives in the app's existing shared App Group. Host and engine workers require real membership; a bookmark granting file access to Documents does not grant Unix socket binding there. Explicit `-S` and `TMUX_TMPDIR` overrides need actual worker bind/connect permission. Long paths are handled by changing directory only for bind/connect and retaining the full path for discovery and cleanup.

With `set -g mouse on`, a one-finger vertical swipe sends wheel input, also when a pane is already in copy mode, so repeated swipes keep scrolling. The swipe uses its starting cell as the wheel target, and tmux's normal wheel bindings determine how far to scroll. To select with a finger, start the drag sideways; tmux then receives a normal mouse drag and selects as usual. A vertical finger drag starting on a pane divider is also wheel input and does not resize the divider. A swipe does not take over a selection that is already active in the terminal. The default `mouse off` leaves scrolling and selection to the terminal or the program in the pane. To check this on the Simulator, print at least two screens of numbered lines in an attached pane. With mouse off, swipe down and confirm that older pane lines do not appear; with mouse on, repeat and confirm that older lines appear in tmux copy mode, then lift the finger, swipe down again and confirm that still older lines appear without a selection. Exit copy mode, set mouse off again, and check that a one-finger swipe does not enter copy mode. With mouse off, a program in the pane can still receive mouse clicks when it requests tracking; a one-finger swipe is not converted to a wheel event.

Each active server, client and pane consumes a worker slot. Other commands share that capacity. App or iOS termination loses sessions. Background jobs (`run-shell`, `if-shell`, `#(...)`), `pipe-pane`, popups, copy piping, daemonization, `-D`, `-CC`, kernel process introspection and arbitrary POSIX process/signals are unsupported. Some report errors; popup and copy-pipe operations can return without starting a job. Pane shells must already be registered in the app; this does not execute downloaded native binaries.

Keep `wasm`, `wasm3` and `wasmkit` in `ASHELL_HOST_COMMANDS` to run modules and their shell wrappers in the app. This also routes small modules to the app. The worker catalogue maps `wasm` to WasmKit, so the host must preserve that interpreter for pane input and output.

With the matching ios_system, a registered native command listed in `ASHELL_WORKER_COMMANDS` runs in a separate worker when Dash launches it in a tmux pane. Host routing takes precedence for commands on both lists. A separate worker consumes another slot and has the same memory limit. If admission fails or the connection is lost, the shell reports the command name and status 125. The connection error alone cannot identify the cause of termination.

Run `pane-loss-check.sh /absolute/new/directory` only in the disposable build from [worker-pool.md](../tests/worker-pool.md) with `worker-pool-crash` registered in the workers. It checks a distinct worker PID, loss of a child, and another command in the original pane. Expect `TMUX_PANE_LOSS_PASS`.

On a device, iOS gives each shell worker extension a memory limit of about 35 MB and kills a worker that goes over it. On an iPhone, `sg run` in a pane hit this limit, and tmux reported `no server running` afterwards. Run programs that need more memory, such as `sg`, in the main window.

The recipe copies the tmux, libevent and ncurses licenses into the native framework and `NCURSES-LICENSE` beside the host framework's compiled terminal description.
