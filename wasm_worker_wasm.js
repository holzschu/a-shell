// Load the "require" function:
importScripts("require.js");
// make the "require" function available to all
Tarp.require({expose: true});
// Have a global variable:
var global = self;
var sharedArray;
const decoder = new TextDecoder();
// and a Buffer variable
var Buffer = require('buffer').Buffer;
var process = require('process');

// Functions to deal with WebAssembly:
// These should load a wasm program: http://andrewsweeney.net/post/llvm-to-wasm/
/* Array of bytes to base64 string decoding */
// Modules for @wasmer:
const { WASI, WASIExitError } = require('@wasmer/wasi/lib');
const { WASI_FILETYPE_SOCKET_STREAM, WASI_RIGHT_FD_READ, WASI_RIGHT_FD_WRITE } = require('@wasmer/wasi/lib/constants');
const browserBindings = require('@wasmer/wasi/lib/bindings/browser').default;
const WasmFs = require('@wasmer/wasmfs').WasmFs;
// Experiment: don't call lowerI64Imports, see if that works.
// const lowerI64Imports = require("@wasmer/wasm-transformer").lowerI64Imports

function b64ToUint6 (nChr) {

	return nChr > 64 && nChr < 91 ?
		nChr - 65
		: nChr > 96 && nChr < 123 ?
		nChr - 71
		: nChr > 47 && nChr < 58 ?
		nChr + 4
		: nChr === 43 ?
		62
		: nChr === 47 ?
		63
		:
		0;

}

function base64DecToArr (sBase64, nBlockSize) {
	var
	sB64Enc = sBase64.replace(/[^A-Za-z0-9\+\/]/g, ""), nInLen = sB64Enc.length,
		nOutLen = nBlockSize ? Math.ceil((nInLen * 3 + 1 >>> 2) / nBlockSize) * nBlockSize : nInLen * 3 + 1 >>> 2, aBytes = new Uint8Array(nOutLen);

	for (var nMod3, nMod4, nUint24 = 0, nOutIdx = 0, nInIdx = 0; nInIdx < nInLen; nInIdx++) {
		nMod4 = nInIdx & 3;
		nUint24 |= b64ToUint6(sB64Enc.charCodeAt(nInIdx)) << 18 - 6 * nMod4;
		if (nMod4 === 3 || nInLen - nInIdx === 1) {
			for (nMod3 = 0; nMod3 < 3 && nOutIdx < nOutLen; nMod3++, nOutIdx++) {
				aBytes[nOutIdx] = nUint24 >>> (16 >>> nMod3 & 24) & 255;
			}
			nUint24 = 0;
		}
	}
	return aBytes;
}

function bytesToBase64(bytes) {
  const binString = Array.from(bytes, (byte) =>
    String.fromCodePoint(byte),
  ).join("");
  return btoa(binString);
}


function interactiveKeyboardInput(inputLength) {
	// Send a request to the outside:
	Atomics.store(sharedArray, 0, 0);
	sharedArray[0] = 0;
	postMessage(["keyboard", inputLength]);
	// Freeze ourselves until the response is ready:
	Atomics.wait(sharedArray, 0, 0);
	result = '';
	// Decode the response (by slices of 2047 bytes):
	let length = sharedArray[0] - 1;
	while (length >= 0) {
		let bytes = new Int8Array(length);
		for (let i = 0; i < length; i++) {
			result += String.fromCharCode(sharedArray[i+1]);
		}
		if (length == 2047) {
			// wait for the next chunk:
			// Need to tell it to send the next chunk!
			Atomics.store(sharedArray, 0, 0);
			sharedArray[0] = 0;
			postMessage(["sendNextChunk"]);
			Atomics.wait(sharedArray, 0, 0, 10000);
			length = sharedArray[0] - 1;
		} else {
			break;
		}
	}
	// Need to base64-encode in case there are emojis or other utf-8 characters:
	return bytesToBase64(new TextEncoder().encode(result));
}

function prompt(string) {
	// Send a request to the outside:
	sharedArray[0] = 0;
	Atomics.store(sharedArray, 0, 0);
	postMessage(["prompt", string]);
	// Freeze ourselves until the response is ready:
	Atomics.wait(sharedArray, 0, 0, 500);
	result = '';
	// Decode the response (by slices of 8192 bytes):
	let length = sharedArray[0] - 1;
	while (length >= 0) {
		let bytes = new Int8Array(length);
		for (let i = 0, j=1; i < length; i+=4, j++) {
			bytes[i  ] = sharedArray[j] & 0xFF;
			bytes[i+1] = (sharedArray[j] >>  8) & 0xFF;
			bytes[i+2] = (sharedArray[j] >> 16) & 0xFF;
			bytes[i+3] = (sharedArray[j] >> 24) & 0xFF;
		}
		result += decoder.decode(bytes);
		if (length == 8192) {
			// wait for the next chunk:
			// Need to tell it to send the next chunk!
			sharedArray[0] = 0;
			Atomics.store(sharedArray, 0, 0);
			postMessage(["sendNextChunk"]);
			let reason = Atomics.wait(sharedArray, 0, 0, 10000);
			length = sharedArray[0] - 1;
		} else {
			break;
		}
	}
	return result;
}

// ashell_v1 process imports use the Preview 1 errno numbering.
function processImports(wasi, memory, env) {
	const errno = { tooBig: 1, badFD: 8, fault: 21, encoding: 25, invalid: 28, io: 29, tooManyFDs: 33, notSupported: 58, notTTY: 59 };
	const ioLimit = 4096;
	const standardStreams = new Map([0, 1, 2].map(fd => [wasi.FD_MAP.get(fd), fd]));
	const utf8 = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true });
	const encoder = new TextEncoder();
	const maxRequestBytes = 256 * 1024;
	const maxVector = 4096;
	const response = new SharedArrayBuffer(8196);
	const responseLength = new Int32Array(response, 0, 1);

	function request(message) {
		const json = JSON.stringify(message);
		if (json.length > maxRequestBytes || encoder.encode(json).length > maxRequestBytes) return [-errno.tooBig, 0];
		// A late legacy I/O reply must not release a pending process request.
		Atomics.store(responseLength, 0, 0);
		postMessage(['processPrompt', 'ashell-process\n' + json, response]);
		Atomics.wait(responseLength, 0, 0);
		const length = Atomics.load(responseLength, 0) - 1;
		// TextDecoder does not accept shared-buffer views in every browser.
		const reply = decoder.decode(new Uint8Array(response, 4, length).slice());
		const fields = /^(-?\d+) (\d+)(?: ([A-Za-z0-9+/=]+))?$/.exec(reply);
		return fields ? [Number(fields[1]), Number(fields[2]), fields[3]] : [-errno.io, 0];
	}

	function decode(view, pointer, length) {
		pointer >>>= 0;
		length >>>= 0;
		if (pointer + length > view.byteLength) throw -errno.fault;
		if (length > maxRequestBytes) throw -errno.tooBig;
		let string;
		try {
			string = utf8.decode(new Uint8Array(view.buffer, pointer, length));
		} catch (_) {
			throw -errno.encoding;
		}
		if (string.includes('\0')) throw -errno.invalid;
		return string;
	}

	function vector(view, pointer, count) {
		pointer >>>= 0;
		count >>>= 0;
		if (count > maxVector) throw -errno.tooBig;
		if (pointer + count * 8 > view.byteLength) throw -errno.fault;
		const strings = [];
		let bytes = 0;
		for (let i = 0; i < count; i++, pointer += 8) {
			const length = view.getUint32(pointer + 4, true);
			bytes += length;
			if (bytes > maxRequestBytes) throw -errno.tooBig;
			strings.push(decode(view, view.getUint32(pointer, true), length));
		}
		return strings;
	}

	function viewAt(output, length = 4) {
		const buffer = memory()?.buffer;
		if (!buffer || (output >>> 0) + length > buffer.byteLength) throw -errno.fault;
		return new DataView(buffer);
	}

	function nextFD(excluding) {
		for (let fd = 0; fd <= 0x7fffffff; fd++) {
			if (fd !== excluding && !wasi.FD_MAP.has(fd)) return fd;
		}
		throw -errno.tooManyFDs;
	}

	function childStreams(view, actions, count) {
		count >>>= 0;
		actions >>>= 0;
		if (count > maxVector) throw -errno.tooBig;
		if (actions + count * 12 > view.byteLength) throw -errno.fault;
		const fds = new Map(wasi.FD_MAP);
		for (let i = 0; i < count; i++, actions += 12) {
			const op = view.getInt32(actions, true);
			const source = view.getInt32(actions + 4, true);
			const target = view.getInt32(actions + 8, true);
			if (!fds.has(source)) throw -errno.badFD;
			if (op === 1) {
				if (target < 0 || target > 2) throw -errno.notSupported;
				fds.set(target, fds.get(source));
			} else if (op === 2) {
				fds.delete(source);
			} else {
				throw -errno.invalid;
			}
		}
		return [0, 1, 2].map(fd => {
			const entry = fds.get(fd);
			if (!entry) throw wasi.FD_MAP.has(fd) ? -errno.notSupported : -errno.badFD;
			const handle = entry.pipeHandle ?? standardStreams.get(entry);
			if (handle === undefined) throw -errno.notSupported;
			return handle;
		});
	}

	const originalClose = wasi.wasiImport.fd_close;
	wasi.wasiImport.fd_close = fd => {
		const entry = wasi.FD_MAP.get(fd >>> 0);
		if (entry?.pipeHandle === undefined) return originalClose(fd);
		const [status] = request({ op: 'close', fd: entry.pipeHandle });
		// The host consumes the handle even if close reports an error.
		wasi.FD_MAP.delete(fd >>> 0);
		return -status;
	};

	for (const [name, write] of [['fd_read', false], ['fd_write', true]]) {
		const original = wasi.wasiImport[name];
		wasi.wasiImport[name] = (fd, iovs, count, transferred) => {
			const entry = wasi.FD_MAP.get(fd >>> 0);
			if (entry?.pipeHandle === undefined) return original(fd, iovs, count, transferred);
			const right = write ? WASI_RIGHT_FD_WRITE : WASI_RIGHT_FD_READ;
			if ((entry.rights.base & right) !== right) return errno.badFD;
			try {
				const view = viewAt(transferred);
				iovs >>>= 0;
				count >>>= 0;
				if (iovs + count * 8 > view.byteLength) return errno.fault;
				for (let i = 0; i < count; i++) {
					const slot = iovs + i * 8;
					if (view.getUint32(slot, true) + view.getUint32(slot + 4, true) > view.byteLength) return errno.fault;
				}
				for (let i = 0; i < count; i++) {
					const slot = iovs + i * 8;
					const length = Math.min(view.getUint32(slot + 4, true), ioLimit);
					if (length === 0) continue;
					const buffer = new Uint8Array(view.buffer, view.getUint32(slot, true), length);
					const [status, moved, data] = request(write
						? { op: 'write', fd: entry.pipeHandle, data: bytesToBase64(buffer) }
						: { op: 'read', fd: entry.pipeHandle, length });
					if (status !== 0) return -status;
					if (moved > length) return errno.io;
					if (!write && moved !== 0) {
						const bytes = base64DecToArr(data ?? '');
						if (bytes.length !== moved) return errno.io;
						buffer.set(bytes);
					}
					view.setUint32(transferred >>> 0, moved, true);
					return 0;
				}
				view.setUint32(transferred >>> 0, 0, true);
				return 0;
			} catch (_) {
				return errno.fault;
			}
		};
	}

	return {
		process_spawn(path, pathLength, argv, argc, envp, envc, actions, actionCount, flags, child) {
			try {
				if (flags & ~3 || argc === 0 || ((flags & 2) && envc !== 0)) return -errno.invalid;
				const view = viewAt(child);
				const [result, pid] = request({
					op: 'spawn',
					path: decode(view, path, pathLength),
					argv: vector(view, argv, argc),
					env: flags & 2 ? Object.entries(env).map(([name, value]) => name + '=' + value)
					              : vector(view, envp, envc),
					searchPath: Boolean(flags & 1),
					streams: childStreams(view, actions, actionCount),
				});
				if (result === 0) view.setInt32(child >>> 0, pid, true);
				return result;
			} catch (error) {
				return Number.isInteger(error) ? error : -errno.io;
			}
		},
		process_tty(operation, fd, value, pointer) {
			if (operation < 0 || operation > 3) return -errno.invalid;
			const entry = wasi.FD_MAP.get(fd >>> 0);
			if (!entry) return -errno.badFD;
			const handle = entry.pipeHandle ?? standardStreams.get(entry);
			if (handle === undefined) return -errno.notTTY;
			try {
				let bytes, data;
				if (operation < 2) {
					if (!pointer) return -errno.fault;
					const view = viewAt(pointer, 44);
					bytes = new Uint8Array(view.buffer, pointer >>> 0, 44);
					if (operation === 1) data = btoa(String.fromCharCode(...bytes));
				}
				const [status, result, encoded] = request({ op: 'tty', fd: handle, operation, value, data });
				if (status !== 0) return status;
				if (operation === 0) {
					const output = atob(encoded);
					if (output.length !== bytes.length) return -errno.io;
					for (let i = 0; i < bytes.length; i++) bytes[i] = output.charCodeAt(i);
				}
				return result;
			} catch (error) {
				return Number.isInteger(error) ? error : -errno.io;
			}
		},
		process_pipe(pair) {
			try {
				// This out-pointer is supplied by libc, where zero is NULL.
				if (!pair) return -errno.fault;
				const view = viewAt(pair, 8);
				const reader = nextFD();
				const writer = nextFD(reader);
				const [status, readHandle, encodedWrite] = request({ op: 'pipe' });
				if (status !== 0) return status;
				const writeHandle = Number(encodedWrite);
				const valid = handle => Number.isInteger(handle) && handle >= 3 && handle <= 0x7fffffff;
				if (!valid(readHandle) || !valid(writeHandle) || readHandle === writeHandle) {
					for (const fd of new Set([readHandle, writeHandle].filter(valid))) request({ op: 'close', fd });
					return -errno.io;
				}
				for (const [fd, pipeHandle, base] of [[reader, readHandle, WASI_RIGHT_FD_READ], [writer, writeHandle, WASI_RIGHT_FD_WRITE]]) {
					wasi.FD_MAP.set(fd, { pipeHandle, real: -1, filetype: WASI_FILETYPE_SOCKET_STREAM, rights: { base, inheriting: 0n } });
				}
				view.setInt32(pair >>> 0, reader, true);
				view.setInt32((pair >>> 0) + 4, writer, true);
				return 0;
			} catch (error) {
				return Number.isInteger(error) ? error : -errno.io;
			}
		},
		process_dup2(source, target) {
			const entry = wasi.FD_MAP.get(source);
			if (source < 0 || target < 0 || !entry) return -errno.badFD;
			if (source === target) return 0;
			const existing = wasi.FD_MAP.get(target);
			if (entry.pipeHandle === undefined || (existing && existing.pipeHandle === undefined)) return -errno.notSupported;
			const [status, pipeHandle] = request({ op: 'dup', fd: entry.pipeHandle });
			if (status !== 0) return status;
			if (pipeHandle < 3 || pipeHandle > 0x7fffffff) return -errno.io;
			// dup2 ignores close errors on the target, which has been consumed.
			if (existing) wasi.wasiImport.fd_close(target);
			wasi.FD_MAP.set(target, { ...entry, pipeHandle, rights: { ...entry.rights } });
			return 0;
		},
		process_wait(child, flags, status) {
			try {
				if (flags & ~1) return -errno.invalid;
				const view = viewAt(status);
				// Do not block the UI actor while the worker is running.
				for (;;) {
					const [result, encoded] = request({ op: 'wait', child });
					if (result > 0) view.setInt32(status >>> 0, encoded, true);
					if (result !== 0 || flags & 1) return result;
					Atomics.wait(sharedArray, 0, Atomics.load(sharedArray, 0), 20);
				}
			} catch (error) {
				return Number.isInteger(error) ? error : -errno.io;
			}
		},
	};
}

// bufferString: program in base64 format
// args: arguments (argv[argc])
// stdinBuffer: standard input
// cwd: current working directory
function executeWebAssemblyWorker(bufferString, args, cwd, tty, env) {
	// Input: base64 encoded binary wasm file
	if (typeof window !== 'undefined') {
		if (!('WebAssembly' in window)) {
			window.webkit.messageHandlers.aShell.postMessage('WebAssembly not supported');
			return;
		}
	}
	var arrayBuffer = base64DecToArr(bufferString); 
	// Experiment: don't call lowerI64Imports, see if that works.
	const loweredWasmBytes = arrayBuffer; // lowerI64Imports(arrayBuffer);
	var errorMessage = '';
	var errorCode = 0; 
	// TODO: link with other libraries/frameworks? impossible, I guess.
	try {
		const wasmFs = new WasmFs(); // local file system. Used less often.
		let wasi = new WASI({
			preopens: {'.': cwd, '/': '/'},
			args: args,
			env: env,
			bindings: {
				...browserBindings,
				fs: wasmFs.fs,
			}
		})
		wasi.args = args
		if (tty != 1) {
			wasi.bindings.isTTY = (fd) => false;
		}
		const module = new WebAssembly.Module(loweredWasmBytes);
		let instance;
		instance = new WebAssembly.Instance(module, {
			...wasi.getImports(module),
			ashell_v1: processImports(wasi, () => instance?.exports.memory, env),
		});
		wasi.start(instance);
	}
	catch (error) {
		// WASI returns an error even in some cases where things went well. 
		// We find the type of the error, and return the appropriate error message
		// This line must be commented on release (it breaks tlmgr):
		// console.log("Wasm error: " + error.message + " Error code: " + error.code);
		if (error instanceof WASIExitError) {
			// The browser binding implements ordinary proc_exit by throwing.
			errorCode = error.code;
		} else if (error.code === undefined) {
			errorCode = 1; 
			errorMessage = 'wasm: ' + error;
		} else if (error.code != null) { 
			// Numerical error code. Send the return code back to Swift.
			errorCode = error.code;
			if (errorCode > 0) 
				errorMessage = error.message;
		} else {
			errorCode = 1; 
		}
	}
	postMessage(["commandTerminated", errorCode, errorMessage]);
}

onmessage = (e) => {
	if (typeof sharedArray === 'undefined') {
		sharedArray = new Int32Array(e.data[5]);
	}
	executeWebAssemblyWorker(e.data[0], e.data[1], e.data[2], e.data[3], e.data[4]);
}
