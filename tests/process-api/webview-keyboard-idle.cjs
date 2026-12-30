// Run a WASI guest while two native prompt replies arrive after their deadlines.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const { createRequire } = require('node:module');
const path = require('node:path');
const vm = require('node:vm');
const { Worker, isMainThread, parentPort, workerData } = require('node:worker_threads');

const workerWoke = 0;
const secondPromptStarted = 1;
const workerContinued = 2;

function loadScript(context, source, name) {
    vm.runInContext(fs.readFileSync(path.join(source, name), 'utf8'), context, { filename: name });
}

if (!isMainThread) {
    const { resources, source, gate } = workerData;
    let firstKeyboard = false;
    let keyboardRequested = false;
    const atomics = Object.create(Atomics);
    atomics.wait = (array, index, value, timeout) => {
        if (!firstKeyboard) return Atomics.wait(array, index, value, timeout);
        firstKeyboard = false;
        const result = Atomics.wait(array, index, value, timeout);
        // Pause the woken thread until the page enters its second native prompt.
        Atomics.store(gate, workerWoke, 1);
        Atomics.notify(gate, workerWoke);
        assert.notEqual(Atomics.wait(gate, secondPromptStarted, 0, 3000), 'timed-out');
        return result;
    };
    const guest = vm.createContext({
        Atomics: atomics, WebAssembly, TextDecoder, TextEncoder, atob, btoa,
        importScripts() {}, Tarp: { require() {} },
        require: createRequire(path.join(resources, 'wasm_worker_wasm.js')),
        self: {},
        postMessage(data) {
            if (!keyboardRequested && data[0] === 'keyboard') {
                firstKeyboard = data.length === 2;
                keyboardRequested = true;
            }
            if (Atomics.load(gate, secondPromptStarted)) {
                Atomics.store(gate, workerContinued, 1);
                Atomics.notify(gate, workerContinued);
            }
            parentPort.postMessage(data);
        },
    });
    loadScript(guest, source, 'wasm_worker_wasm.js');
    globalThis.prompt = guest.prompt;
    globalThis.interactiveKeyboardInput = guest.interactiveKeyboardInput;
    parentPort.once('message', data => guest.onmessage({ data }));
} else {
    const [bundle, fixture, scripts = path.resolve(__dirname, '../..')] = process.argv.slice(2);
    assert.ok(bundle && fixture, 'Usage: node webview-keyboard-idle.cjs RESOURCES GUEST_WASM [SCRIPTS_DIR]');
    const resources = path.resolve(bundle);
    const source = path.resolve(scripts);
    const gate = new Int32Array(new SharedArrayBuffer(12));
    let bridge;
    let reads = 0;
    const replies = [];
    const timeout = setTimeout(() => {
        assert.fail('WASI guest did not finish');
    }, 5000);
    const page = vm.createContext({
        TextEncoder, Tarp: { require() {} },
        require: createRequire(path.join(resources, 'wasm_withWorker.js')),
        Worker: class {
            constructor() { bridge = this; }
            postMessage(data) { worker.postMessage(data); }
        },
        prompt(message) {
            if (message.startsWith('libc\ncommandTerminated\n')) {
                clearTimeout(timeout);
                const [, , status, diagnostic] = message.split('\n');
                assert.deepEqual({ status, diagnostic }, { status: '0', diagnostic: '' });
                console.log('process-webview-keyboard-idle-ok');
                return '';
            }
            const [, operation, fd, byte] = message.split('\n');
            if (operation === 'open') return '9';
            if (operation === 'fstat') {
                assert.equal(fd, '9');
                return 'stat(st_mode:33188)';
            }
            if (operation === 'read') {
                assert.equal(fd, '9');
                return '-5';
            }
            if (operation === 'close') {
                assert.equal(fd, '9');
                return '0';
            }
            assert.equal(operation, 'write');
            assert.equal(fd, '1');
            if (byte === '97') return '1';
            if (byte === '98') {
                Atomics.store(gate, secondPromptStarted, 1);
                Atomics.notify(gate, secondPromptStarted);
                if (Atomics.load(gate, workerWoke)) {
                    assert.notEqual(Atomics.wait(gate, workerContinued, 0, 3000), 'timed-out');
                }
                return '';
            }
            assert.fail(`unexpected output byte ${byte}`);
        },
    });
    const worker = new Worker(__filename, { workerData: { resources, source, gate } });
    worker.on('message', data => {
        const deliver = data => bridge.onmessage({ data });
        if (reads === 0 && data[0] === 'prompt' && data[1].startsWith('libc\nwrite\n')) {
            replies.push(data);
        } else if (data[0] === 'keyboard') {
            if (++reads === 1) {
                assert.equal(replies.length, 2, 'both native prompts timed out before the read');
                deliver(replies[0]);
                // Only the shared-buffer protocol can wake on the first late prompt.
                if (data.length === 2) {
                    assert.notEqual(Atomics.wait(gate, workerWoke, 0, 3000), 'timed-out',
                        'the first late reply did not wake the keyboard reader');
                }
                deliver(replies[1]);
            } else {
                assert.ok(reads <= 5, 'terminal read did not finish');
                page.inputString += 'k';
            }
            deliver(data);
        } else {
            deliver(data);
        }
    });
    loadScript(page, source, 'wasm_withWorker.js');
    page.executeWebAssembly(fs.readFileSync(fixture).toString('base64'), ['probe'], '/tmp', 1, {});
}
