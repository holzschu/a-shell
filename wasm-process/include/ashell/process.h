#ifndef ASHELL_PROCESS_H
#define ASHELL_PROCESS_H

#include <ashell/tty.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#if defined(__wasm32__)
#define ASHELL_PROCESS_IMPORT(name) \
    __attribute__((import_module("ashell_v1"), import_name(name)))
#else
#define ASHELL_PROCESS_IMPORT(name)
#endif

enum {
    ASHELL_SPAWN_SEARCH_PATH = 1,
    ASHELL_SPAWN_INHERIT_ENV = 2,
    ASHELL_SPAWN_FORK_EXEC = 4,
    ASHELL_WAIT_NOHANG = 1,
    ASHELL_WAIT_PEEK = 2,
    ASHELL_WAIT_STOPPED = 4,
    ASHELL_WAIT_CONTINUED = 8,
    ASHELL_PROCESS_MAX_VECTOR = 4096,
    ASHELL_PROCESS_SPAWN_ACTION_ERRNO_BASE = 0x10000,
};

typedef struct {
    uint32_t offset;
    uint32_t length;
} ashell_process_slice;

typedef struct {
    int32_t op;
    int32_t source;
    int32_t target;
} ashell_process_action;

// Payload referenced by the source word of an OPEN action. The path is a
// UTF-8 byte slice. Flags use wasm32-wasip1 fcntl.h values, not host flags.
typedef struct {
    ashell_process_slice path;
    uint32_t flags;
    uint32_t mode;
} ashell_process_open_action;

// Set this bit in either spawn import's action_count to opt into tagged errno.
#define ASHELL_PROCESS_SPAWN_TAG_ERRORS UINT32_C(0x80000000)

enum {
    ASHELL_PROCESS_DUP2 = 1,
    ASHELL_PROCESS_CLOSE = 2,
    // Optional trailer to process_spawn_at: group mode and pgid, then
    // effective guest signal mask and ignored dispositions (low/high words).
    ASHELL_PROCESS_SPAWN_GROUP = 3,
    ASHELL_PROCESS_SPAWN_MASK = 4,
    ASHELL_PROCESS_SPAWN_IGNORE = 5,
    // source = guest address of an ashell_process_open_action; target = fd.
    ASHELL_PROCESS_OPEN = 6,
};

/* Strings are UTF-8 byte slices, not C strings. A request never borrows guest
 * memory after returning. Failures are negative Preview 1 errno values.
 * Output pointers must be writable wasm32 addresses, not NULL C pointers.
 * The registered-command broker selects the command from path. Nonempty
 * actions require FD-capable hosts. The exact broker inherits the retained
 * guest cwd. When opted in, plain ENOENT means the command was absent. An
 * ENOENT after the registration check returns
 * -(ASHELL_PROCESS_SPAWN_ACTION_ERRNO_BASE + ENOENT). Legacy hosts may
 * impose additional argument and cwd restrictions.
 * Unreaped children are cancelled
 * and reaped by the host when their guest invocation ends. WebView keyboard
 * input is delivered to the guest and is not forwarded to a child tty. */
ASHELL_PROCESS_IMPORT("process_spawn")
int32_t ashell_process_spawn(
    const char *path, uint32_t path_length,
    const ashell_process_slice *argv, uint32_t argc,
    const ashell_process_slice *env, uint32_t envc,
    const ashell_process_action *actions, uint32_t action_count,
    uint32_t flags, int32_t *child);

/* Start a WASI image opened relative to a directory capability. The broker
 * adopts the live table after ordered file actions and CLOEXEC filtering.
 * The action vector allows up to 4096 file actions plus the optional three
 * trailing group, mask, and ignore records. After image lookup,
 * opted-in failures return
 * -(ASHELL_PROCESS_SPAWN_ACTION_ERRNO_BASE + errno). A PATH search or shell
 * fallback must stop on a tagged failure. Requests without the opt-in bit
 * receive plain errno values. */
ASHELL_PROCESS_IMPORT("process_spawn_at")
int32_t ashell_process_spawn_at(
    uint32_t directory, const char *path, uint32_t path_length,
    const ashell_process_slice *argv, uint32_t argc,
    const ashell_process_slice *env, uint32_t envc,
    const ashell_process_action *actions, uint32_t action_count, int32_t *child);

/* Return the reaped child, or 0 with NOHANG if it is still running.
 * On a positive return, status contains the POSIX wait status. Alternatively,
 * PEEK is a non-consuming readiness check: it returns a waitable child or 0
 * while running, never accesses status and cannot combine with NOHANG. */
ASHELL_PROCESS_IMPORT("process_wait")
int32_t ashell_process_wait(int32_t child, uint32_t flags, int32_t *status);

/* Signal numbers use the wasm32 wasi-libc namespace. Only positive, owned
 * unreaped PIDs are addressable. Signal 0 probes membership; HUP, INT, QUIT,
 * KILL and TERM request broker cancellation, not delivery to a guest handler. */
ASHELL_PROCESS_IMPORT("process_kill")
int32_t ashell_process_kill(int32_t child, int32_t signal);

enum {
    ASHELL_PROCESS_GETPID, ASHELL_PROCESS_GETPPID, ASHELL_PROCESS_GETPGID,
    ASHELL_PROCESS_SETPGID, ASHELL_PROCESS_GETSID, ASHELL_PROCESS_SETSID,
    ASHELL_PROCESS_SIGNAL, ASHELL_PROCESS_UMASK, ASHELL_PROCESS_GETPRIORITY,
    ASHELL_PROCESS_SETPRIORITY, ASHELL_PROCESS_IGNORE_HUP,
    ASHELL_PROCESS_SPAWN_SIGNAL_STATE, // target selects one of eight 16-bit words
    ASHELL_PROCESS_SIGNAL_POLL, // target=0; value/result bits: SIGINT=1, SIGTERM=2
};
/* Successful getpriority results are biased so negative values remain errno. */
#define ASHELL_PRIORITY_BIAS 20
ASHELL_PROCESS_IMPORT("process_control")
int32_t ashell_process_control(int32_t operation, int32_t target, int32_t value);

/* Current host uid, euid, gid and egid in that order. Preserve all 32 bits;
 * a negative result is an errno, never an encoded identity. */
ASHELL_PROCESS_IMPORT("process_identity")
int32_t ashell_process_identity(uint32_t ids[4]);

/* Allocate read/write descriptors in the same table as the Preview 1 imports.
 * On error, leave that table and the output pair unchanged. */
ASHELL_PROCESS_IMPORT("process_pipe")
int32_t ashell_process_pipe(int32_t pair[2]);

/* Replace target with an alias of source without consuming source. */
ASHELL_PROCESS_IMPORT("process_dup")
int32_t ashell_process_dup(int32_t source, int32_t minimum);

ASHELL_PROCESS_IMPORT("process_dup2")
int32_t ashell_process_dup2(int32_t source, int32_t target);

/* Query (-1) or set (0 or 1) the guest slot's FD_CLOEXEC metadata. Host
 * transport flags and status flags belong to a different namespace. */
ASHELL_PROCESS_IMPORT("process_fd_flags")
int32_t ashell_process_fd_flags(int32_t fd, int32_t value);

/* For path arguments only. It is not a descriptor and cannot be closed or
 * duplicated. The runtime retains the directory on successful image switch. */
#define ASHELL_PROCESS_CWD INT32_MAX

/* Return 1 when the current image has a pinned cwd, 0 before it is set. */
ASHELL_PROCESS_IMPORT("process_has_cwd")
int32_t ashell_process_has_cwd(void);

ASHELL_PROCESS_IMPORT("process_chdir_at")
int32_t ashell_process_chdir_at(uint32_t directory, const char *path, uint32_t length);

/* On success this import replaces the current image without returning.
 * A negative errno leaves that image, cwd, and descriptor table intact. */
ASHELL_PROCESS_IMPORT("process_exec_at")
int32_t ashell_process_exec_at(uint32_t directory, const char *path, uint32_t length,
    const ashell_process_slice *argv, uint32_t argc,
    const ashell_process_slice *envp, uint32_t envc);

/* Asyncify continuation boundary. Data contains the 8-byte Binaryen cursor
 * and limit followed by the capture area. Returns 0 to the child prelude,
 * the admitted worker PID to the parent, or a negative errno to the parent. */
ASHELL_PROCESS_IMPORT("process_fork")
int32_t ashell_process_fork(void *data, uint32_t length);

#undef ASHELL_PROCESS_IMPORT

#ifdef __cplusplus
}
#endif

#endif
