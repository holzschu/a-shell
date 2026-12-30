#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#if defined(ASHELL_WASI_IMAGE_EXEC) || defined(ASHELL_WASI_IMAGE_SPAWN)
#include <wasi/libc-find-relpath.h>
#endif

#include "process-signals.h"

_Static_assert(sizeof(uintptr_t) == 4, "The process ABI requires wasm32");
_Static_assert(sizeof(ashell_process_slice) == 8, "Invalid process slice layout");
_Static_assert(sizeof(ashell_process_action) == 12, "Invalid process action layout");
_Static_assert(sizeof(ashell_process_open_action) == 16, "Invalid process open action layout");

static int pack_vector(char *const vector[], ashell_process_slice **slices, uint32_t *length) {
    *slices = NULL;
    *length = 0;
    if (!vector) return 0;
    uint32_t count = 0;
    while (vector[count]) {
        if (count == ASHELL_PROCESS_MAX_VECTOR) return E2BIG;
        count++;
    }
    if (count == 0) return 0;
    ashell_process_slice *packed = malloc(count * sizeof(*packed));
    if (!packed) return ENOMEM;
    for (uint32_t i = 0; i < count; i++) {
        packed[i] = (ashell_process_slice){(uintptr_t)vector[i], strlen(vector[i])};
    }
    *slices = packed;
    *length = count;
    return 0;
}

#if defined(ASHELL_WASI_IMAGE_EXEC) || defined(ASHELL_WASI_IMAGE_SPAWN)
static int resolve_image(const char *path, const char **relative, int *directory) {
    if (!*path) return ENOENT;
    *directory = ASHELL_PROCESS_CWD;
    *relative = path;
    if (*path == '/') {
        const char *prefix;
        *directory = __wasilibc_find_abspath(path, &prefix, relative);
        if (*directory < 0) return errno;
    }
    return 0;
}

static int search_image(const char *file, int (*run)(const char *, const void *), const void *request) {
    const char *path = getenv("PATH");
    if (!path) path = "/bin:/usr/bin";
    size_t length = strlen(file), pathLength = strlen(path);
    if (SIZE_MAX - pathLength < length || SIZE_MAX - pathLength - length < 2) return ENAMETOOLONG;
    char *candidate = malloc(pathLength + 1 + length + 1);
    if (!candidate) return ENOMEM;
    int denied = 0, error;
    for (;;) {
        size_t prefix = strcspn(path, ":");
        if (prefix) {
            memcpy(candidate, path, prefix);
            candidate[prefix] = '/';
        }
        memcpy(candidate + prefix + (prefix != 0), file, length + 1);
        error = run(candidate, request);
        if (error == EACCES) denied = 1;
        else if (error != ENOENT && error != ENOTDIR) break;
        if (!path[prefix]) {
            error = denied ? EACCES : ENOENT;
            break;
        }
        path += prefix + 1;
    }
    free(candidate);
    return error;
}
#endif

#define SPAWN_SETUP_FLAGS (POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)

#ifdef ASHELL_WASI_IMAGE_SPAWN
int ashell_signal_hangup_ignored(int value);
int ashell_spawn_signal_state(int word);

static int encode_spawn_setup(posix_spawn_file_actions_t *encoded,
                              const posix_spawn_file_actions_t *actions,
                              const posix_spawnattr_t *attributes, short flags) {
    sigset_t mask = 0, ignored = 0;
    int changed = ashell_spawn_signals && ashell_spawn_signals(&mask, &ignored);
    // Without a trailer, admission copies the original signal state to the child.
    if (!flags && !changed) return 0;
    if (!ashell_spawn_signals) {
        ashell_read_spawn_signals(ashell_spawn_signal_state, &mask, &ignored);
        if (ashell_signal_hangup_ignored(-1) == 1) ignored |= 1;
    }
    size_t count = actions ? actions->count : 0;
    if (count > ASHELL_PROCESS_MAX_VECTOR) return E2BIG;
    ashell_process_action *copy = malloc((count + 3) * sizeof(*copy));
    if (!copy) return ENOMEM;
    if (count) memcpy(copy, actions->actions, count * sizeof(*copy));
    if (flags & POSIX_SPAWN_SETSIGMASK) mask = attributes->sigmask;
    if (flags & POSIX_SPAWN_SETSIGDEF) ignored &= ~attributes->sigdefault;
    int group = flags & POSIX_SPAWN_SETSID ? 2 : flags & POSIX_SPAWN_SETPGROUP ? 1 : 0;
    copy[count++] = (ashell_process_action){ASHELL_PROCESS_SPAWN_GROUP, group, group == 1 ? attributes->pgroup : 0};
    copy[count++] = (ashell_process_action){ASHELL_PROCESS_SPAWN_MASK, (uint32_t)mask, (uint32_t)(mask >> 32)};
    copy[count++] = (ashell_process_action){ASHELL_PROCESS_SPAWN_IGNORE, (uint32_t)ignored, (uint32_t)(ignored >> 32)};
    *encoded = (posix_spawn_file_actions_t){copy, count};
    return 0;
}

struct spawn_image_request {
    const ashell_process_slice *args, *env;
    uint32_t argc, envc;
    const posix_spawn_file_actions_t *actions, *native_actions;
    int32_t *child;
    int allow_native;
};

static int spawn_image(const char *path, const void *value) {
    const struct spawn_image_request *request = value;
    int directory;
    const char *relative;
    int error = resolve_image(path, &relative, &directory);
    const posix_spawn_file_actions_t *actions = request->actions;
    if (!error) error = -ashell_process_spawn_at(directory, relative, strlen(relative), request->args, request->argc,
                                                 request->env, request->envc, actions ? actions->actions : NULL,
                                                 ASHELL_PROCESS_SPAWN_TAG_ERRORS | (actions ? actions->count : 0),
                                                 request->child);
    // A packaged command can be a zero-byte PATH placeholder with no x bit.
    // Only the host can recognize the exact bundle path as a native command.
    if (request->allow_native && *path == '/' && (error == ENOENT || error == EACCES || error == ENOEXEC)) {
        actions = request->native_actions;
        int native = -ashell_process_spawn(path, strlen(path), request->args, request->argc,
                                           request->env, request->envc, actions ? actions->actions : NULL,
                                           ASHELL_PROCESS_SPAWN_TAG_ERRORS | (actions ? actions->count : 0),
                                           0, request->child);
        if (native != ENOENT && native != ENOTSUP) error = native;
    }
    return error;
}
#endif

static int spawn_child(pid_t *child, const char *path, const posix_spawn_file_actions_t *actions,
                       const posix_spawnattr_t *attributes, char *const argv[],
                       char *const envp[], uint32_t flags, int image_spawn) {
    if (!path || !argv || !argv[0]) return EINVAL;
    // USEVFORK is a hint. Broker admission never duplicates the guest.
    short setup = attributes ? attributes->flags & SPAWN_SETUP_FLAGS : 0;
    if (attributes && (attributes->flags & ~(SPAWN_SETUP_FLAGS | POSIX_SPAWN_USEVFORK))) return ENOTSUP;
    if ((setup & (POSIX_SPAWN_SETSID | POSIX_SPAWN_SETPGROUP)) == (POSIX_SPAWN_SETSID | POSIX_SPAWN_SETPGROUP)) return EINVAL;
#ifdef ASHELL_WASI_IMAGE_SPAWN
    posix_spawn_file_actions_t encoded = {0};
    if (setup && !image_spawn) return ENOTSUP;
    if (image_spawn) {
        int error = encode_spawn_setup(&encoded, actions, attributes, setup);
        if (error) return error;
    }
#else
    if (setup) return ENOTSUP;
#endif
    ashell_process_slice *args = NULL, *env = NULL;
    uint32_t argc, envc;
    int error = pack_vector(argv, &args, &argc);
    if (!error) error = pack_vector(envp, &env, &envc);
    if (!error) {
        int32_t pid;
        uint32_t count = actions ? actions->count : 0;
        if (image_spawn) count |= ASHELL_PROCESS_SPAWN_TAG_ERRORS;
#ifdef ASHELL_WASI_IMAGE_SPAWN
        if (image_spawn) {
            const struct spawn_image_request request = {
                args, env, argc, envc, encoded.actions ? &encoded : actions, actions, &pid, !encoded.actions
            };
            int search = *path && (flags & ASHELL_SPAWN_SEARCH_PATH) && !strchr(path, '/');
            error = search ? search_image(path, spawn_image, &request) : spawn_image(path, &request);
            // Tagged image failures stop lookup before any retry.
            int shell_missing = error == ENOENT && strcmp(path, "/bin/sh") == 0;
            // Native admission cannot apply a guest signal override. Reject the
            // shell before opening files, and preserve PATH misses for other names.
            if (shell_missing && encoded.actions) {
                error = ENOTSUP;
            } else if (!encoded.actions && (shell_missing || (search && (error == ENOENT || error == EACCES)))) {
                int result = -ashell_process_spawn(path, strlen(path), args, argc, env, envc,
                                                   actions ? actions->actions : NULL, count,
                                                   flags, &pid);
                // A post-registration ENOENT is tagged, so only a stock
                // lookup miss preserves the preceding PATH error.
                if (result != ENOENT) error = result;
            }
        } else
#endif
        {
            error = -ashell_process_spawn(path, strlen(path), args, argc, env, envc,
                                          actions ? actions->actions : NULL, count,
                                          flags, &pid);
        }
        if (error > ASHELL_PROCESS_SPAWN_ACTION_ERRNO_BASE) error -= ASHELL_PROCESS_SPAWN_ACTION_ERRNO_BASE;
        if (!error && child) *child = pid;
    }
    free(env);
    free(args);
#ifdef ASHELL_WASI_IMAGE_SPAWN
    free(encoded.actions);
#endif
    return error;
}

int posix_spawn(pid_t *child, const char *path, const posix_spawn_file_actions_t *actions,
                const posix_spawnattr_t *attributes, char *const argv[], char *const envp[]) {
    return spawn_child(child, path, actions, attributes, argv, envp, 0, 1);
}

int posix_spawnp(pid_t *child, const char *file, const posix_spawn_file_actions_t *actions,
                 const posix_spawnattr_t *attributes, char *const argv[], char *const envp[]) {
    return spawn_child(child, file, actions, attributes, argv, envp, ASHELL_SPAWN_SEARCH_PATH, 1);
}

int posix_spawnattr_init(posix_spawnattr_t *attributes) {
    *attributes = (posix_spawnattr_t){0};
    return 0;
}

int posix_spawnattr_destroy(posix_spawnattr_t *attributes) {
    *attributes = (posix_spawnattr_t){0};
    return 0;
}

int posix_spawnattr_getflags(const posix_spawnattr_t *attributes, short *flags) {
    *flags = attributes->flags;
    return 0;
}

int posix_spawnattr_setflags(posix_spawnattr_t *attributes, short flags) {
    if (flags & ~(SPAWN_SETUP_FLAGS | POSIX_SPAWN_USEVFORK)) return EINVAL;
    attributes->flags = flags;
    return 0;
}

int posix_spawnattr_getpgroup(const posix_spawnattr_t *attributes, pid_t *group) {
    *group = attributes->pgroup;
    return 0;
}

int posix_spawnattr_setpgroup(posix_spawnattr_t *attributes, pid_t group) {
    if (group < 0) return EINVAL;
    attributes->pgroup = group;
    return 0;
}

int posix_spawnattr_getsigmask(const posix_spawnattr_t *attributes, sigset_t *mask) {
    *mask = attributes->sigmask;
    return 0;
}

int posix_spawnattr_setsigmask(posix_spawnattr_t *attributes, const sigset_t *mask) {
    attributes->sigmask = *mask;
    return 0;
}

int posix_spawnattr_getsigdefault(const posix_spawnattr_t *attributes, sigset_t *signals) {
    *signals = attributes->sigdefault;
    return 0;
}

int posix_spawnattr_setsigdefault(posix_spawnattr_t *attributes, const sigset_t *signals) {
    attributes->sigdefault = *signals;
    return 0;
}

int posix_spawn_file_actions_init(posix_spawn_file_actions_t *actions) {
    *actions = (posix_spawn_file_actions_t){0};
    return 0;
}

int posix_spawn_file_actions_destroy(posix_spawn_file_actions_t *actions) {
    for (size_t i = 0; i < actions->count; i++) {
        if (actions->actions[i].op == ASHELL_PROCESS_OPEN) {
            free((void *)(uintptr_t)(uint32_t)actions->actions[i].source);
        }
    }
    free(actions->actions);
    *actions = (posix_spawn_file_actions_t){0};
    return 0;
}

static int push_action(posix_spawn_file_actions_t *actions, ashell_process_action action) {
    if (actions->count == ASHELL_PROCESS_MAX_VECTOR) return E2BIG;
    size_t next_count = actions->count + 1;
    ashell_process_action *next = realloc(actions->actions, next_count * sizeof(*next));
    if (!next) return ENOMEM;
    next[actions->count] = action;
    actions->actions = next;
    actions->count = next_count;
    return 0;
}

int posix_spawn_file_actions_adddup2(posix_spawn_file_actions_t *actions, int source, int target) {
    if (source < 0 || target < 0) return EBADF;
    return push_action(actions, (ashell_process_action){ASHELL_PROCESS_DUP2, source, target});
}

int posix_spawn_file_actions_addclose(posix_spawn_file_actions_t *actions, int fd) {
    if (fd < 0) return EBADF;
    return push_action(actions, (ashell_process_action){ASHELL_PROCESS_CLOSE, fd, 0});
}

int posix_spawn_file_actions_addopen(posix_spawn_file_actions_t *actions, int fd,
                                    const char *path, int flags, mode_t mode) {
    if (fd < 0 || fd >= ASHELL_PROCESS_CWD) return EBADF;
    if (!path) return EINVAL;
    if (actions->count == ASHELL_PROCESS_MAX_VECTOR) return E2BIG;
    size_t length = strlen(path);
    if (length >= PATH_MAX) return ENAMETOOLONG;
    ashell_process_open_action *open_action = malloc(sizeof(*open_action) + length + 1);
    if (!open_action) return ENOMEM;
    char *copy = (char *)(open_action + 1);
    memcpy(copy, path, length + 1);
    *open_action = (ashell_process_open_action){
        {(uintptr_t)copy, length}, (uint32_t)flags, (uint32_t)mode
    };
    int error = push_action(actions, (ashell_process_action){ASHELL_PROCESS_OPEN, (uintptr_t)open_action, fd});
    if (error) free(open_action);
    return error;
}

// WABT 1.0.42 supplies the address of the import-instance field when
// calling a table entry for an imported function. Use a guest-defined
// table entry for the SIGCHLD readiness callback instead.
static int32_t wait_for_readiness(int32_t child, uint32_t flags, int32_t *status) {
    return ashell_process_wait(child, flags, status);
}

void ashell_signal_watch_fork(void) {
    // A parent can suspend for SIGCHLD before its first call to waitpid.
    if (ashell_signal_watch_child) ashell_signal_watch_child(-1, 0, wait_for_readiness);
}

pid_t waitpid(pid_t child, int *status, int options) {
    if (options & ~(WNOHANG | WUNTRACED | WCONTINUED)) {
        errno = EINVAL;
        return -1;
    }
    int32_t encoded;
    uint32_t flags = (options & WNOHANG ? ASHELL_WAIT_NOHANG : 0) |
                     (options & WUNTRACED ? ASHELL_WAIT_STOPPED : 0) |
                     (options & WCONTINUED ? ASHELL_WAIT_CONTINUED : 0);
    int32_t result = ashell_process_wait(child, flags, &encoded);
    if (ashell_signal_watch_child) ashell_signal_watch_child(child, result, wait_for_readiness);
    if (result < 0) {
        errno = -result;
        return -1;
    }
    if (result > 0 && status) {
        // The wait import returns the Darwin broker's packed status.
        if ((options & (WUNTRACED | WCONTINUED)) && WIFSTOPPED(encoded)) {
            int signal = WSTOPSIG(encoded);
            if (signal == 19) encoded = 0xffff; // Darwin SIGCONT.
            else if (signal == 17) encoded = (19 << 8) | 0x7f; // WASI SIGSTOP.
            else if (signal == 18) encoded = (20 << 8) | 0x7f; // WASI SIGTSTP.
        }
        *status = encoded;
    }
    return result;
}

pid_t wait(int *status) {
    return waitpid(-1, status, 0);
}

pid_t wait3(int *status, int options, struct rusage *usage) {
    // The broker supplies status, not per-child resource counters.
    if (usage) {
        errno = ENOTSUP;
        return -1;
    }
    return waitpid(-1, status, options);
}

// Optional handoff for the emulated signal library. Caught handlers stay
// local; only SIG_IGN for SIGHUP needs to survive an image switch.
int ashell_signal_hangup_ignored(int value) {
    return ashell_process_control(ASHELL_PROCESS_IGNORE_HUP, 0, value);
}

int ashell_spawn_signal_state(int word) {
    return ashell_process_control(ASHELL_PROCESS_SPAWN_SIGNAL_STATE, word, 0);
}

int kill(pid_t child, int signal) {
    // Guest handlers are instance-local. Keep probes, default actions and
    // signals for other PIDs on the worker broker.
    if (child > 0 && signal > 0 && ashell_signal_raise_if_handled &&
        child == ashell_process_control(ASHELL_PROCESS_GETPID, 0, 0) &&
        ashell_signal_raise_if_handled(signal)) return 0;
    int32_t result = ashell_process_kill(child, signal);
    if (result < 0) {
        errno = -result;
        return -1;
    }
    return 0;
}

int killpg(pid_t group, int signal) {
    if (group < 0 || group == 1) {
        errno = EINVAL;
        return -1;
    }
    return kill(-group, signal);
}

extern char **environ;

static int wait_for_child(pid_t child) {
    int status;
    while (waitpid(child, &status, 0) < 0) {
        if (errno != EINTR) return -1;
    }
    return status;
}

int system(const char *command) {
    // a-Shell ships Dash. Interpret a shell command only at this libc boundary.
    if (!command) return 1;
    char *argv[] = {"dash", "-c", (char *)command, NULL};
    pid_t child;
    int error = posix_spawnp(&child, argv[0], NULL, NULL, argv, environ);
    if (error == ENOENT || error == ENOEXEC || error == EACCES) return 127 << 8;
    if (error != 0) {
        errno = error;
        return -1;
    }
    return wait_for_child(child);
}

#ifdef ASHELL_WASI_IMAGE_EXEC
struct exec_image_request {
    const ashell_process_slice *args, *env;
    uint32_t argc, envc;
};

static int exec_image(const char *path, const void *value) {
    const struct exec_image_request *request = value;
    int directory;
    const char *relative;
    int error = resolve_image(path, &relative, &directory);
    if (!error) {
        int result = ashell_process_exec_at(directory, relative, strlen(relative),
                                           request->args, request->argc, request->env, request->envc);
        error = result < 0 ? -result : EIO; // Success must not return.
    }
    if (*path == '/' && (error == ENOENT || error == EACCES || error == ENOEXEC)) {
        int32_t unused;
        int native = -ashell_process_spawn(path, strlen(path), request->args, request->argc,
                                           request->env, request->envc, NULL, 0, ASHELL_SPAWN_FORK_EXEC, &unused);
        if (native != ENOENT && native != ENOTSUP) error = native ? native : EIO;
    }
    return error;
}

static int exec_worker(const char *path, char *const argv[], char *const envp[], uint32_t flags) {
    ashell_process_slice *args = NULL, *env = NULL;
    uint32_t argc, envc;
    int error = pack_vector(argv, &args, &argc);
    if (!error && !argc) error = EINVAL;
    if (!error) error = pack_vector(envp, &env, &envc);
    if (!error) {
        const struct exec_image_request request = {args, env, argc, envc};
        int search = *path && (flags & ASHELL_SPAWN_SEARCH_PATH) && !strchr(path, '/');
        error = search ? search_image(path, exec_image, &request) : exec_image(path, &request);
        if (search && (error == ENOENT || error == EACCES)) {
            int32_t unused;
            uint32_t native_flags = ASHELL_SPAWN_FORK_EXEC | ASHELL_SPAWN_SEARCH_PATH;
            int native = -ashell_process_spawn(path, strlen(path), args, argc, env, envc,
                NULL, 0, native_flags, &unused);
            if (native != ENOENT && native != ENOTSUP) error = native ? native : EIO;
        }
    }
    free(env);
    free(args);
    errno = error;
    return -1;
}
#else
__attribute__((weak)) uint32_t ashell_fork_exec_flags(void);

static int exec_worker(const char *path, char *const argv[], char *const envp[], uint32_t flags) {
    if (ashell_fork_exec_flags) flags |= ashell_fork_exec_flags();
    pid_t child;
    int error = spawn_child(&child, path, NULL, NULL, argv, envp, flags, 0);
    if (error != 0) {
        errno = error;
        return -1;
    }
    // Admission succeeded: do not return to the replaced command or run its
    // exit handlers. This is a status proxy, not native PID replacement.
    int status = wait_for_child(child);
    if (status < 0) _Exit(125);
    if (WIFEXITED(status)) _Exit(WEXITSTATUS(status));
    if (WIFSIGNALED(status)) _Exit(128 + WTERMSIG(status));
    _Exit(125);
}
#endif

int execve(const char *path, char *const argv[], char *const envp[]) {
    return exec_worker(path, argv, envp, 0);
}

int execv(const char *path, char *const argv[]) {
    return execve(path, argv, environ);
}

int execvp(const char *path, char *const argv[]) {
    return exec_worker(path, argv, environ, ASHELL_SPAWN_SEARCH_PATH);
}

int pipe(int fds[2]) {
    int32_t pair[2];
    int32_t result = ashell_process_pipe(pair);
    if (result < 0) {
        errno = -result;
        return -1;
    }
    fds[0] = pair[0];
    fds[1] = pair[1];
    return 0;
}

int pipe2(int fds[2], int flags) {
    // WASI SDK 34 encodes O_CLOEXEC as zero; workers inherit explicit stdio only.
    if (flags & ~O_CLOEXEC) {
        errno = flags & ~((int)O_CLOEXEC | O_NONBLOCK) ? EINVAL : ENOTSUP;
        return -1;
    }
    return pipe(fds);
}

// Provide both dup symbols so SDK 34's shared stub archive member is not
// extracted when an image uses dup and dup2.
int dup(int source) {
    int32_t result = ashell_process_dup(source, 0);
    if (result < 0) {
        errno = -result;
        return -1;
    }
    return result;
}

int dup2(int source, int target) {
    int32_t result = ashell_process_dup2(source, target);
    if (result < 0) {
        errno = -result;
        return -1;
    }
    return target;
}

struct popen_child {
    FILE *stream;
    pid_t pid;
    struct popen_child *next;
};

static struct popen_child *popen_children;

FILE *popen(const char *command, const char *mode) {
    if (!command || !mode || (strcmp(mode, "r") && strcmp(mode, "w"))) {
        errno = EINVAL;
        return NULL;
    }
    struct popen_child *child = malloc(sizeof(*child));
    if (!child) return NULL;
    int fds[2];
    if (pipe(fds) < 0) {
        free(child);
        return NULL;
    }
    int writing = mode[0] == 'w';
    int parent_fd = fds[writing];
    int child_fd = fds[!writing];
    int target = writing ? STDIN_FILENO : STDOUT_FILENO;
    FILE *stream = fdopen(parent_fd, mode);
    if (!stream) {
        int error = errno;
        close(parent_fd);
        close(child_fd);
        free(child);
        errno = error;
        return NULL;
    }
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    int error = posix_spawn_file_actions_addclose(&actions, parent_fd);
    if (!error && child_fd != target) error = posix_spawn_file_actions_adddup2(&actions, child_fd, target);
    if (!error && child_fd != target) error = posix_spawn_file_actions_addclose(&actions, child_fd);
    char *argv[] = {"dash", "-c", (char *)command, NULL};
    if (!error) error = posix_spawnp(&child->pid, argv[0], &actions, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    close(child_fd);
    if (error) {
        fclose(stream);
        free(child);
        errno = error;
        return NULL;
    }
    child->stream = stream;
    child->next = popen_children;
    popen_children = child;
    return stream;
}

int pclose(FILE *stream) {
    struct popen_child **slot = &popen_children;
    while (*slot && (*slot)->stream != stream) slot = &(*slot)->next;
    if (!*slot) {
        errno = ECHILD;
        return -1;
    }
    struct popen_child *child = *slot;
    *slot = child->next;
    pid_t pid = child->pid;
    free(child);
    int error = fclose(stream) == EOF ? errno : 0;
    int status = wait_for_child(pid);
    if (error) {
        errno = error;
        return -1;
    }
    return status;
}
