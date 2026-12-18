// make the "require" function available to all
Tarp.require({expose: true});
// Have a global variable:
if (typeof window !== 'undefined') {
	window.global = window;
}
// and Buffer and process variables
var Buffer = require('buffer').Buffer;
var process = require('process');
// (we don't use "require" anymore, but JavaScript files calling JSC might need it)
// This file handles communication between the system and
// the WebWorker in charge of executing WebAssembly.
// Everything related to WebAssembly is in wasm_worker_wasm.js
const sab = new SharedArrayBuffer(8196);
const sharedArray = new Int32Array(sab)
const wasmWorker = new Worker("wasm_worker_wasm.js");
var inputString = ''; // stores keyboard input
var commandIsRunning = false;

function wakeUpWorker(chunkSize) {
	let resultStorage = -1;
	let resultNotify = -1;
	let tries = 0;
	resultStorage = Atomics.store(sharedArray, 0, chunkSize + 1);
	resultNotify = Atomics.notify(sharedArray, 0);

	while ((resultStorage !=  chunkSize +1) && (resultNotify != 0) && (tries < 10)) {
		resultStorage = Atomics.store(sharedArray, 0, chunkSize + 1);
		resultNotify = Atomics.notify(sharedArray, 0);
		tries += 1;
	}
}

function executeWebAssembly(bufferString, args, cwd, tty, env) {
	inputString = '';
	commandIsRunning = true;
	// create a webWorker to run webAssembly code:
	wasmWorker.postMessage([bufferString, args, cwd, tty, env, sab]);
	let result = "";
	let keyboardBytes = new Uint8Array(0);
	
	// Dealing with communications with the system:
	wasmWorker.onmessage =(e) => {
		// system calls go through the "prompt()" command
		// Easiest way to make it synchronous
		if (e.data[0] == "processPrompt") {
			// Process replies are bounded and use a separate mailbox from legacy I/O.
			const buffer = e.data[2];
			const status = new Int32Array(buffer, 0, 1);
			const bytes = new Uint8Array(buffer, 4);
			let length = 0;
			try {
				const reply = new TextEncoder().encode(prompt(e.data[1]) ?? "");
				if (reply.length <= bytes.length) {
					bytes.set(reply);
					length = reply.length;
				}
			} catch {
				// An empty reply is decoded as EIO by the worker.
			} finally {
				Atomics.store(status, 0, length + 1);
				Atomics.notify(status, 0);
			}
		} else if (e.data[0] == "prompt") {
			sharedArray[0] = 0;
			Atomics.store(sharedArray, 0, 0);
			result = prompt(e.data[1]);
			// Sending the data to the worker by slices of 2047 bytes:
			// (need to keep one for length of each chunk)
			// The CPU side has already truncated data at ^D.
			let chunkSize = result.length;
			if (chunkSize > 8192) chunkSize = 8192;
			let chunk = result.substring(0, chunkSize);
			for (var i = 0, j = 1; i < chunkSize; i+=4, j++) {
				sharedArray[j] = chunk.charCodeAt(i) 
					| (chunk.charCodeAt(i+1) << 8)
					| (chunk.charCodeAt(i+2) << 16)
				    | (chunk.charCodeAt(i+3) << 24);
			}
			result = result.substring(chunkSize);
			wakeUpWorker(chunkSize);
		} else if (e.data[0] == "keyboard") { // keyboard input
			if (inputString.length) {
				const next = new TextEncoder().encode(inputString);
				const pending = new Uint8Array(keyboardBytes.length + next.length);
				pending.set(keyboardBytes);
				pending.set(next, keyboardBytes.length);
				keyboardBytes = pending;
				inputString = '';
			}
			const reply = e.data[2];
			const limit = Math.min(Number(e.data[1]), keyboardBytes.length, reply.length - 1);
			let chunkSize = 0;
			while (chunkSize < limit) {
				const byte = keyboardBytes[chunkSize++];
				reply[chunkSize] = byte;
				if (byte === 10 || byte === 4) break;
			}
			// Preserve an unread byte of a UTF-8 character or a later line/VEOF.
			keyboardBytes = keyboardBytes.subarray(chunkSize);
			Atomics.store(reply, 0, chunkSize + 1);
			Atomics.notify(reply, 0);
		} else if (e.data[0] == "sendNextChunk") {
			sharedArray[0] = 0;
			Atomics.store(sharedArray, 0, 0);
			let chunkSize = result.length;
			if (chunkSize > 8192) chunkSize = 8192;
			let chunk = result.substring(0, chunkSize);
			for (var i = 0, j=1; i < chunkSize; i+=4, j++) {
				sharedArray[j] = chunk.charCodeAt(i) 
					| (chunk.charCodeAt(i+1) << 8)
					| (chunk.charCodeAt(i+2) << 16)
				    | (chunk.charCodeAt(i+3) << 24);
			}
			result = result.substring(chunkSize);
			wakeUpWorker(chunkSize);
		} else if (e.data[0] == "commandTerminated") {
			// We need the "command is finished" signal to be in sync with the printing, 
			// so it uses the same signal transmission system:
			commandIsRunning = false;
			prompt("libc\ncommandTerminated\n" + e.data[1] + "\n" + e.data[2]);
		}
	}
}
