#ifndef ASHELL_NATIVE_PANE_H
#define ASHELL_NATIVE_PANE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/resource.h>
#include "ProcessDescriptors.h"

#ifdef __cplusplus
extern "C" {
#endif

// Keep the public C ABI discoverable in Release builds with hidden visibility.
#pragma GCC visibility push(default)

#define ASHELL_TERMIOS_SIZE 44
enum { AShellTTYGetAttributes, AShellTTYSetAttributes, AShellTTYGetGroup, AShellTTYSetGroup };
// Takes a resolved native descriptor. Group operations return a device identity,
// not a Darwin process group. Errors are negative Darwin errno values.
int ashell_terminal_attributes(int fd, int operation, int value, void *attributes, uint64_t *device);
int ashell_worker_pane_copy_logical_terminal(void *handle, int *input, int *output);
// Set attributes without waiting for output. The caller must have completed
// tcdrain for a delayed action and checked that its guest is still current.
int ashell_terminal_set_drained(int fd, int action, void *attributes);

// Host only: how many panes can run at once, so ashell_pane_spawn returns ENOSPC for the next one.
// The "worker_limit" setting (0 = automatic) or else the device's physical core count,
// limited to the bundled worker extensions. Read on every spawn, so a change applies at once.
int ashell_pane_capacity(void);

// command/cwd must be nonempty UTF-8; cwd must be an absolute accessible directory.
// envp is NULL or a NULL-terminated list of UTF-8 key=value overrides, copied before return.
// Dimensions are 1..9999. Returns 0 or positive errno; failure sets outputs to -1/NULL.
// Success transfers the full-duplex fd to the caller; stderr shares stdout.
// Host handles use independent extension processes and socket streams. Each worker
// accepts one native pane. Stock ios_system globals stay private to that process.
// The caller may set O_NONBLOCK on its returned descriptor.
int ashell_pane_spawn(const char *command, const char *cwd, unsigned cols,
                     unsigned rows, const char *const *envp, int *fd_out, void **job_out);

// Options for ashell_pane_spawn_ex. The caller sets size to sizeof(ashell_pane_options).
typedef struct ashell_pane_options {
    size_t size;
    // Nonzero: the command sees a terminal on stdin, stdout and stderr (isatty is true).
    // Zero: it sees plain streams, as when the caller redirects them to a file or a pipe.
    int tty;
    // Nonzero: stderr is a separate stream; its read side is written to stderr_fd.
    int separate_stderr;
    // Output, -1 unless separate_stderr succeeded. The caller owns and closes it. Drain it
    // as well as the main fd; a full unread stderr blocks the command like a full stdout.
    int stderr_fd;
    // Optional borrowed virtual terminal input, distinct from protocol stdin.
    // The spawn call duplicates or transfers it before returning.
    const int *secret_input_fd;
} ashell_pane_options;

static inline int ashell_pane_secret_input_fd(const ashell_pane_options *options) {
    return options->size >= sizeof(*options) && options->secret_input_fd
        ? *options->secret_input_fd : -1;
}

// ashell_pane_spawn with options. ashell_pane_spawn is this call with tty = 1 and
// separate_stderr = 0, so its behaviour is unchanged. Returns 0 or positive errno.
int ashell_pane_spawn_ex(const char *command, const char *cwd, unsigned cols, unsigned rows,
                         const char *const *envp, ashell_pane_options *options,
                         int *fd_out, void **job_out);

// Worker-local: prepare without reserving a PID or running the command.
// The stream and job have the same ownership rules as ashell_pane_spawn_ex.
int ashell_worker_pane_prepare(const char *command, const char *cwd, unsigned cols,
                               unsigned rows, const char *const *envp, ashell_pane_options *options,
                               int *fd_out, void **job_out);
// Indexed admission adopts the decoded state only on success. The worker
// borrows the state until exit. A guest that installs its own descriptor
// copies can release the original grant before executing guest code.
typedef struct ashell_process_grant_slot ashell_process_grant_slot;
typedef struct ashell_owned_process_grant ashell_owned_process_grant;
typedef int (*ashell_indexed_run)(int, char **, void *, const ashell_process_descriptor *,
                                  const char *const *, size_t, int);
int ashell_worker_pane_prepare_indexed(const char *const *argv, const char *cwd, unsigned cols,
    unsigned rows, const char *const *envp, const ashell_process_grant_slot *slots, size_t count,
    int working_directory, void *state, void (*release_state)(void *), ashell_indexed_run run,
    bool wasi, ashell_pane_options *options, int *fd_out, void **job_out);
int ashell_worker_poll_guest_signals(int target, int interest);
bool ashell_worker_queue_guest_signal(void *job, int signal);
// Borrowed for the lifetime of the calling native recipe. Returns -1 outside one.
int ashell_worker_native_root(void);
void *ashell_worker_borrow_indexed(const ashell_owned_process_grant **grant, ashell_indexed_run *run);
int ashell_worker_stage_native_exec(const char *path, char *const argv[], char *const envp[],
                                    const int streams[3], int directory);


// Commit is idempotent for a prepared job, including after it exits.
int ashell_worker_pane_commit(void *job);
// A commit may transfer a Unix datagram sender. The runner consumes it on every path.
typedef struct ashell_pane_completion {
    int result, status, usage_available;
    struct rusage usage;
} ashell_pane_completion;
int ashell_worker_pane_commit_reporting(void *job, int writer);

// Returns 0 running, 1 exited (writes final command status), or -errno.
// Repeated polling after exit preserves status. Drain the returned fd to EOF independently.
// A cleanup/restore error returns -errno after completion instead of hiding the failure.
// Lost XPC returns -EPIPE without inventing an exit status. Explicit cancellation
// returns 137; that status does not identify the cause of an unexpected process loss.
int ashell_pane_poll(void *job, int *status_out);
// Reports the worker process's RUSAGE_SELF snapshot at exit (process lifetime,
// not per-command CPU accounting); usage_available is zero for lost workers
// or when no sample exists.
int ashell_pane_poll_usage(void *job, int *status_out, struct rusage *usage_out, int *usage_available);

// These operations return 0 or POSITIVE errno, unlike poll.
// Resize updates the worker command dimensions through ios_setWindowSize.
int ashell_pane_resize(void *job, unsigned cols, unsigned rows);
// Half-close socket stdin while keeping output open. Repeated calls are harmless.
int ashell_pane_close_stdin(void *job);
// Host cancellation terminates the entire worker process. The worker-local
// adapter aborts a prepared pane and returns ENOTSUP while running;
// interrupt targets only its foreground command.
int ashell_pane_cancel(void *job);
// Interrupt a cooked foreground command; ENOTSUP means forward ETX to the TUI/editor.
int ashell_pane_interrupt(void *job);
// Send SIGHUP to the logical terminal's foreground command, or its root command.
int ashell_pane_hangup(void *job);

// Release the host connection and worker process, then drop the caller reference.
// The worker-local adapter retains live runners and their streams through cleanup.
// Caller must invalidate its pointer and release exactly once. No concurrent release
// with another call: serialize calls on each handle.
// Close the returned fd separately.
// The handle is opaque and is NOT an OS pid: never pass it to kill/waitpid/process APIs.
void ashell_pane_release(void *job);

#pragma GCC visibility pop

#ifdef __cplusplus
}
#endif
#endif
