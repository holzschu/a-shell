# Debug shell workers

a-Shell mini runs some commands in ShellWorker extensions (`ShellWorkerA` to `ShellWorkerJ`). By default these are `ssh`, `scp`, `sftp` and `ssh-keygen` on iOS 26 and later; add other commands with `ASHELL_WORKER_COMMANDS`, for example `export ASHELL_WORKER_COMMANDS="dash"` in `.profile`. Inside a worker, `$ASHELL_WORKER_PID` holds the worker's process ID.

## Why a breakpoint does not fire

Each pane gets a new worker process. The host takes the first free identity in bundle order, usually `ShellWorkerA`, and kills the process with SIGKILL when the pane ends. Startup code (`-[PaneService spawn:…]`, `run_pane`, sandbox and directory setup in `Worker.m` and `NativePane.m`) runs within half a second of launch. So:

- Attaching to a worker that is already running is too late for startup code. Its breakpoints resolve but never fire. Breakpoints in code that runs later in the same pane still fire, for example a command's `main` called from `ios_system`'s `run_function`.
- A process you attached to is gone after its pane closes. The next pane is a new process, possibly with a different identity.
- File and line breakpoints need debug information built on this Mac. A downloaded or CI build points to the build machine's paths; use symbol breakpoints there (`breakpoint set -n run_pane`).

## Attach before the worker starts

1. Build and run the `a-Shell-mini` scheme from Xcode (Debug, signed with a development profile).
2. In Settings > a-Shell mini, set "Shell workers" to 1 so every worker pane uses `ShellWorkerA`. Close panes that run in workers.
3. In Xcode choose Debug > Attach to Process by PID or Name…, enter `ShellWorkerA` and click Attach. Xcode waits for the process to launch.
4. Set breakpoints in `ShellWorkers/` sources or in the command's code.
5. Run a worker command in a-Shell mini. Xcode attaches as the process launches, and the breakpoints fire once the worker's code is loaded.

The same from the command line on a Simulator:

```sh
lldb -o 'process attach --name ShellWorkerA --waitfor' \
     -o 'breakpoint set -n run_pane' \
     -o 'process continue'
```

`--waitfor` takes the first process with that name on the Mac, so keep a-Shell running in only one Simulator while you use it.

The host logs which identity and PID each pane got (`Shell worker process: identity=… real_pid=…`), so you can also attach by PID while a pane is still open to break in code that has not run yet.

## Logs

Workers and the host side of a worker pane log to subsystem `AsheKube.a-Shell`, category `ShellWorkers`. Paths, command names, identities and errors are public, so a device shows them instead of `<private>`. Only the first word of a command is logged, and not at all when it is an environment assignment.

Levels:

- Error: spawn, bookmark and extension launch failures. Always stored.
- Info: pane lifecycle (spawn, start, ready, exit, release) and worker process launch and exit.
- Debug: sandbox, directory and capability details, terminal transport and resize.

Info and debug messages are shown only while someone asks for them, so nothing needs to be rebuilt to turn them on.

In Console.app, select the device or Simulator, choose Action > Include Info Messages and Include Debug Messages, click Start, and search for `subsystem:AsheKube.a-Shell category:ShellWorkers`. Add `process:ShellWorkerA` to see one worker.

From the command line:

```sh
# Simulator
xcrun simctl spawn booted log stream --level debug \
  --predicate 'subsystem == "AsheKube.a-Shell" AND category == "ShellWorkers"'
xcrun simctl spawn booted log show --last 10m --debug --info \
  --predicate 'subsystem == "AsheKube.a-Shell"'

# Connected device, needs root
sudo log collect --device-udid UDID --last 10m --output workers.logarchive
log show workers.logarchive --debug --info --predicate 'subsystem == "AsheKube.a-Shell"'
```

Other output from a command (its stdout and stderr) goes to the pane, not to the log.

## Crash reports

A crashed worker leaves a report named after its identity, for example `ShellWorkerA-2026-12-06-210512.ips`.

- Simulator: `~/Library/Logs/DiagnosticReports/` on the Mac.
- Device: Settings > Privacy & Security > Analytics & Improvements > Analytics Data, or Xcode's Devices and Simulators window (View Device Logs). From the command line:

```sh
xcrun devicectl device info files --device UDID --domain-type systemCrashLogs
xcrun devicectl device copy from --device UDID --domain-type systemCrashLogs \
  --source ShellWorkerA-2026-12-06-210512.ips --destination .
```

A worker the host kills at pane end gets SIGKILL and leaves no crash report.
