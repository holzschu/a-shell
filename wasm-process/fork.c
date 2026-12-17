#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif
#ifndef _WASI_EMULATED_GETPID
#define _WASI_EMULATED_GETPID 1
#endif

#include <ashell/process.h>
#include <errno.h>
#include <unistd.h>

#include "process-signals.h"

static int fork_child;

static pid_t process_control(int operation, pid_t target, int value) {
    int32_t result = ashell_process_control(operation, target, value);
    if (result >= 0) return result;
    errno = -result;
    return -1;
}

pid_t getpid(void) { return process_control(ASHELL_PROCESS_GETPID, 0, 0); }
pid_t getppid(void) { return process_control(ASHELL_PROCESS_GETPPID, 0, 0); }
pid_t getpgid(pid_t pid) { return process_control(ASHELL_PROCESS_GETPGID, pid, 0); }
pid_t getpgrp(void) { return getpgid(0); }
int setpgid(pid_t pid, pid_t group) { return process_control(ASHELL_PROCESS_SETPGID, pid, group); }
pid_t getsid(pid_t pid) { return process_control(ASHELL_PROCESS_GETSID, pid, 0); }
pid_t setsid(void) { return process_control(ASHELL_PROCESS_SETSID, 0, 0); }

// WasmKit can copy an exported memory but does not expose host-side growth
// for a non-shared instance. Run this before copying the child's snapshot.
__attribute__((export_name("ashell_fork_grow")))
uint32_t ashell_fork_grow(uint32_t pages) {
    return (uint32_t)__builtin_wasm_memory_grow(0, pages);
}

uint32_t ashell_fork_exec_flags(void) {
    return fork_child ? ASHELL_SPAWN_FORK_EXEC : 0;
}

pid_t fork(void) {
    // Binaryen Asyncify stores its cursor and limit ahead of the saved frames.
    static _Alignas(16) unsigned char capture[64 * 1024 + 8];
    int32_t result = ashell_process_fork(capture, (uint32_t)sizeof(capture));
    if (result < 0) {
        errno = -result;
        return -1;
    }
    if (result == 0) fork_child = 1;
    else if (ashell_signal_watch_fork) ashell_signal_watch_fork();
    return result;
}

pid_t vfork(void) {
    return fork(); // Same restricted pre-exec contract; never shares the C stack.
}
