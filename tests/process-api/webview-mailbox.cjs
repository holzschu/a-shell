// Exercise the real page and WASI worker scripts with a delayed WebKit reply.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const { createRequire } = require('node:module');
const path = require('node:path');
const vm = require('node:vm');

const args = process.argv.slice(2);
const pipe = args[0] === '--pipe';
if (pipe) args.shift();
const [resources, fixture, source = path.resolve(__dirname, '../..'), expectedStatus = '0', ...envArgs] = args;
assert.ok(resources && fixture, 'Usage: node webview-mailbox.cjs [--pipe] APP_BUNDLE GUEST_WASM [SCRIPTS_DIR [EXIT_STATUS [NAME=value COMMAND ARG...]]]');
assert.ok(envArgs.length === 0 || (envArgs.length >= 2 && /^[^=]+=/.test(envArgs[0])));
const bundleRequire = createRequire(path.resolve(resources, 'wasm_worker_wasm.js'));
const executeScript = (context, name) => vm.runInContext(fs.readFileSync(path.join(source, name), 'utf8'), context);

let worker;
let terminal;
let promptFailed = false;
const calls = [];
const page = vm.createContext({
    Tarp: { require() {} },
    require: bundleRequire,
    TextEncoder,
    Worker: class {
        constructor() { worker = this; }
        postMessage(args) { this.args = args; }
    },
    prompt(message) {
        if (message.startsWith('libc\ncommandTerminated\n')) {
            const [, , status, ...diagnostic] = message.split('\n');
            terminal = { status: Number(status), diagnostic: diagnostic.join('\n') };
            return '';
        }
        const prefix = 'ashell-process\n';
        assert.ok(message.startsWith(prefix), message);
        if (promptFailed) throw new Error('WebKit prompt unavailable');
        const request = JSON.parse(message.slice(prefix.length));
        calls.push(request);
        if (pipe) {
            switch (request.op) {
            case 'pipe': return '0 31 32';
            case 'dup': return calls.filter(call => call.op === 'dup').length === 1 ? '0 33' : '0 34';
            case 'close': return request.fd === 33 ? '-29 0' : '0 0';
            case 'read': return calls.filter(call => call.op === 'read').length === 1 ? '0 1 eA==' : '0 0';
            }
        }
        return request.op === 'spawn' ? '0 23' : '23 1792';
    },
});
executeScript(page, 'wasm_withWorker.js');
page.executeWebAssembly(fs.readFileSync(fixture).toString('base64'), ['probe', ...envArgs], '/tmp', 0, { PATH: '/bin' });

const guest = vm.createContext({
    WebAssembly,
    TextDecoder,
    TextEncoder,
    btoa,
    importScripts() {},
    Tarp: { require() {} },
    require: bundleRequire,
    self: {},
    postMessage(data) {
        worker.onmessage({ data });
        if (data[1]?.startsWith?.('ashell-process\n')) {
            // Model a late WebKit completion writing to the legacy response slot.
            const legacy = worker.args[5];
            const bytes = new TextEncoder().encode('late');
            new Uint8Array(legacy, 4, bytes.length).set(bytes);
            Atomics.store(new Int32Array(legacy), 0, bytes.length + 1);
        }
    },
});
executeScript(guest, 'wasm_worker_wasm.js');
guest.onmessage({ data: worker.args });

assert.deepEqual(terminal, { status: Number(expectedStatus), diagnostic: '' }, 'guest result after a late legacy reply');
if (pipe) {
    assert.deepEqual(calls.map(request => request.op), ['pipe', 'dup', 'dup', 'close', 'close', 'spawn', 'close', 'read', 'read', 'close', 'wait']);
    assert.deepEqual(calls.slice(1, 5).map(request => request.fd), [32, 32, 33, 32]);
    assert.deepEqual(calls[5].streams, [0, 34, 2]);
    assert.equal(calls[6].fd, 34);
    for (const request of calls.slice(7, 10)) assert.equal(request.fd, 31);
} else {
    assert.deepEqual(calls.map(request => request.op), ['spawn', 'wait']);
}
assert.equal(calls.at(-1).child, 23);
if (envArgs.length) {
    assert.equal(calls[0].path, envArgs[1]);
    assert.deepEqual(calls[0].argv, envArgs.slice(1));
    assert.deepEqual(calls[0].env.sort(), ['PATH=/bin', envArgs[0]].sort());
    assert.equal(calls[0].searchPath, true);
}
promptFailed = true;
const failedReply = new SharedArrayBuffer(256);
worker.onmessage({ data: ['processPrompt', 'ashell-process\n{}', failedReply] });
assert.equal(Atomics.load(new Int32Array(failedReply), 0), 1, 'failed prompt completes the mailbox with an empty reply');
console.log('process replies stay separate from legacy I/O and complete after a prompt error');
