# Debug shell workers

a-Shell mini runs some commands in ShellWorker extensions (`ShellWorkerA` to `ShellWorkerJ`). By default these are `ssh`, `scp`, `sftp` and `ssh-keygen` on iOS 26 and later; add other commands with `ASHELL_WORKER_COMMANDS`, for example `export ASHELL_WORKER_COMMANDS="dash"` in `.profile`. Inside a worker, `$ASHELL_WORKER_PID` holds the worker's process ID.

## Why a breakpoint does not fire

Each pane gets a new worker process. The host takes the first free identity in bundle order, usually `ShellWorkerA`, and kills the process with SIGKILL when the pane ends. Startup code (`-[PaneService spawn:…]`, `run_pane`, sandbox and directory setup in `Worker.m` and `NativePane.m`) runs right after launch, before the host logs the worker's PID. So:

- Attaching to a worker after its pane has started is too late for startup code. Its breakpoints resolve but never fire. Breakpoints in code that runs later in the same pane still fire, for example a command's `main` called from `ios_system`'s `run_function`.
- A process you attached to is gone after its pane closes. The next pane is a new process, possibly with a different identity.
- File and line breakpoints need debug information that matches the build. A downloaded or CI build records the build machine's source paths; if lldb cannot find your checkout, map it with `settings set target.source-map <build path> <checkout>`, or use symbol breakpoints (`breakpoint set -n run_pane`).

## Attach before the pane starts

Set `ASHELL_WORKER_WAIT_DEBUGGER` in the shell, or in `.profile`, before running the command:

- `export ASHELL_WORKER_WAIT_DEBUGGER=1` holds every new worker.
- `export ASHELL_WORKER_WAIT_DEBUGGER=sh` holds only a worker whose command is `sh`, for example one started from a script running in another worker.

The variable only holds commands that already run in a worker, so add the command to `ASHELL_WORKER_COMMANDS` first (keep the entries already there). A held worker logs, at error level so it is always stored:

```
Shell worker waiting for debugger: identity=AsheKube.app.a-Shell-mini.ShellWorkerB pid=8580 command=sh timeout_s=120
```

It waits inside `-[PaneService spawn:…]` before setting anything up, so breakpoints in the rest of `spawn:`, in `run_pane` and in the command stop; to stop at the first line of `spawn:`, attach by name as described below. The worker continues as soon as a debugger attaches, or after about two minutes without one. Then:

1. Build and run the `a-Shell-mini` scheme from Xcode (signed with a development profile).
2. In that app, set the variables (or keep them in `.profile`), run the command and find the waiting line in Console (search for `waiting for debugger`).
3. In Xcode choose Debug > Attach to Process by PID or Name…, enter the PID and click Attach.
4. Set breakpoints in `ShellWorkers/` sources or in the command's code, then continue.

From the command line on a Simulator, read the PID from the newest line printed by `xcrun simctl spawn booted log show --last 1m --predicate 'eventMessage CONTAINS "waiting for debugger"'` (check its command name; a worker left alone for two minutes has already moved on), then:

```sh
lldb -p PID -o 'breakpoint set -n run_pane' -o 'process continue'
```

Unset the variable when you are done; otherwise each matching worker waits two minutes.

Without the variable, attach by name before the worker launches: set Settings > a-Shell mini > "Shell workers" to 1 so every worker pane uses `ShellWorkerA`, close panes that run in workers, choose Debug > Attach to Process by PID or Name…, enter `ShellWorkerA` and click Attach. Xcode waits for the process to launch. On the command line that is `process attach --name ShellWorkerA --waitfor`, which takes the first process with that name on the Mac, so keep a-Shell running in only one Simulator while you use it.

The host also logs which identity and PID each pane got (`Shell worker process: identity=… real_pid=…`) when the spawn reply arrives; `Shell extension spawn` gives that spawn's result.

## Logs

Workers and the host side of a worker pane log to subsystem `AsheKube.a-Shell`, category `ShellWorkers`. Paths, command names, identities and errors are public, so a device shows them instead of `<private>`. Only the first word of a command is logged, and not at all when it is an environment assignment.

ios_system logs to the same subsystem, category `ios_system`: the app and every worker set it with the Info.plist key `iOS_system_log_subsystem`. Its command lines show only the first word, and only when that word names a command.

Levels:

- Error: directory bookmark, extension launch, pseudo-terminal and spawn broker failures, and a worker waiting for a debugger or giving up. Always stored.
- Info: pane lifecycle (spawn, start, ready, exit, release), each spawn reply with the host's resulting error code, skipped bookmarked folders, an attached debugger, and worker process launch and exit.
- Debug: sandbox, directory and capability details, terminal transport and resize.

Debug messages are captured only while debug logging is enabled, for example while Console or `log stream --level debug` is collecting, so nothing needs to be rebuilt to see them. Info messages stay in memory for a while, so a `log collect` soon after a run usually has them.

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
