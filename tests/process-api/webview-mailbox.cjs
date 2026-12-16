// Exercise the real page and WASI worker scripts with a delayed WebKit reply.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const { createRequire } = require('node:module');
const path = require('node:path');
const vm = require('node:vm');

const args = process.argv.slice(2);
const pipe = args[0] === '--pipe';
const tty = args[0] === '--tty' || args[0] === '--tty-redirect' ? args[0] : null;
const keyboardEOF = args[0] === '--keyboard-eof';
if (pipe || tty || keyboardEOF) args.shift();
const [resources, fixture, source = path.resolve(__dirname, '../..'), expectedStatus = '0', ...envArgs] = args;
assert.ok(resources && fixture, 'Usage: node webview-mailbox.cjs [--pipe|--tty|--tty-redirect|--keyboard-eof] APP_BUNDLE GUEST_WASM [SCRIPTS_DIR [EXIT_STATUS [NAME=value COMMAND ARG...]]]');
assert.ok(envArgs.length === 0 || (!tty && envArgs.length >= 2 && /^[^=]+=/.test(envArgs[0])));
const bundleRequire = createRequire(path.resolve(resources, 'wasm_worker_wasm.js'));
const executeScript = (context, name) => vm.runInContext(fs.readFileSync(path.join(source, name), 'utf8'), context);

let worker;
let terminal;
let promptFailed = false;
let keyboardReads = 0;
const calls = [];
const output = [];
const originalAttributes = Buffer.alloc(44);
originalAttributes.writeUInt32LE(0x108, 12); // ICANON | ECHO
originalAttributes[16] = 4; // VEOF
let attributes = originalAttributes;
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
        if (tty && message.startsWith('libc\nwrite\n')) {
            const [, , fd, bytes, length] = message.split('\n');
            assert.equal(fd, '1');
            output.push(...bytes.split(',').map(Number));
            return length;
        }
        const prefix = 'ashell-process\n';
        assert.ok(message.startsWith(prefix), message);
        if (promptFailed) throw new Error('WebKit prompt unavailable');
        const request = JSON.parse(message.slice(prefix.length));
        calls.push(request);
        if (tty) {
            assert.equal(request.op, 'tty');
            assert.ok(request.fd === 0 || request.fd === 1);
            if (tty === '--tty-redirect') return '-59 0';
            switch (request.operation) {
            case 0: return `0 0 ${attributes.toString('base64')}`;
            case 1: {
                const updates = calls.filter(call => call.operation === 1).length;
                assert.equal(request.value, [1, 2, 0][updates - 1]);
                const updated = Buffer.from(request.data, 'base64');
                assert.equal(updated.length, 44);
                assert.equal(updated[16], 4);
                assert.equal(updated.readUInt32LE(12), attributes.readUInt32LE(12) ^ (updates < 3 ? 8 : 0));
                attributes = updated;
                return '0 0';
            }
            case 2: return '0 128';
            case 3: return request.value === 128 ? '0 0' : '-63 0';
            default: assert.fail(`Unexpected terminal operation ${request.operation}`);
            }
        }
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
const guestArgs = tty === '--tty-redirect' ? ['probe', '-'] : ['probe', ...envArgs];
page.executeWebAssembly(fs.readFileSync(fixture).toString('base64'), guestArgs, '/tmp', keyboardEOF ? 1 : 0, { PATH: '/bin' });

const guest = vm.createContext({
    WebAssembly,
    TextDecoder,
    TextEncoder,
    atob,
    btoa,
    importScripts() {},
    Tarp: { require() {} },
    require: bundleRequire,
    self: {},
    postMessage(data) {
        if (keyboardEOF && data[0] === 'keyboard') {
            switch (++keyboardReads) {
            case 1: page.inputString += '\x04B\n'; break;
            case 3: page.inputString += 'A\x04C\n'; break;
            case 5: page.inputString += 'x\n\x04'; break;
            case 7: page.inputString += 'y\n'; break;
            case 8: page.inputString += '\x04'; break;
            case 9: page.inputString += 'é\x04'; break;
            case 11: page.inputString += 'é\n'; break;
            default: assert.ok(keyboardReads <= 12, 'terminal read did not finish');
            }
        }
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
// Wasmer's CommonJS module lives outside the worker VM under Node.
if (tty) globalThis.prompt = guest.prompt;
if (keyboardEOF) globalThis.interactiveKeyboardInput = guest.interactiveKeyboardInput;
try {
    guest.onmessage({ data: worker.args });
} finally {
    if (tty) delete globalThis.prompt;
    if (keyboardEOF) delete globalThis.interactiveKeyboardInput;
}

assert.deepEqual(terminal, { status: Number(expectedStatus), diagnostic: '' }, 'guest result after a late legacy reply');
if (keyboardEOF) {
    assert.equal(keyboardReads, 12, 'one keyboard request per read when input is queued');
    assert.equal(page.inputString, '', 'all input bytes were delivered');
    console.log('process-webview-keyboard-eof-ok');
    process.exit(0);
}
if (tty) {
    assert.deepEqual(calls.map(request => request.operation), tty === '--tty-redirect' ? [0, 2] : [2, 2, 3, 3, 2, 0, 1, 0, 1, 1]);
    assert.deepEqual(attributes, originalAttributes);
    assert.equal(Buffer.from(output).toString(), tty === '--tty-redirect' ? 'process-tty-redirect-ok\n' : 'process-tty-ok\n');
} else if (pipe) {
    assert.deepEqual(calls.map(request => request.op), ['pipe', 'dup', 'dup', 'close', 'close', 'spawn', 'close', 'read', 'read', 'close', 'wait']);
    assert.deepEqual(calls.slice(1, 5).map(request => request.fd), [32, 32, 33, 32]);
    assert.deepEqual(calls[5].streams, [0, 34, 2]);
    assert.equal(calls[6].fd, 34);
    for (const request of calls.slice(7, 10)) assert.equal(request.fd, 31);
} else {
    assert.deepEqual(calls.map(request => request.op), ['spawn', 'wait']);
}
if (!tty) assert.equal(calls.at(-1).child, 23);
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
