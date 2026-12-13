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
