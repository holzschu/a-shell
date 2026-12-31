#import <Foundation/Foundation.h>
#include <stdatomic.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <poll.h>
#include <signal.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/event.h>
#include <sys/stat.h>
#include <sys/ioctl.h>
#include <termios.h>
#include <util.h>
#include <unistd.h>
#include <wchar.h>
#include <xlocale.h>
#import "ios_system/ios_system.h"
#include "NativePane.h"
#include "ProcessGrant.h"
#include "WorkerLog.h"

#include "TerminalAttributes.h"

static int terminal_attributes(int fd, int operation, int value, void *attributes, uint64_t *device, int drained) {
    if (operation < AShellTTYGetAttributes || operation > AShellTTYSetGroup) return -EINVAL;
    struct stat info;
    if (fstat(fd, &info) != 0) return -errno;
    if (!S_ISCHR(info.st_mode)) return -ENOTTY;
    struct termios native;
    if (tcgetattr(fd, &native) != 0) {
        // Character drivers such as /dev/null can use a different ioctl errno.
        int error = errno;
        return error == EINTR || error == EBADF ? -error : -ENOTTY;
    }
    if (operation >= AShellTTYGetGroup) {
        if (!device) return -EFAULT;
        *device = (uint32_t)info.st_rdev;
        return 0;
    }
    if (!attributes) return -EFAULT;
    if (operation == AShellTTYGetAttributes) {
        ashell_termios_encode(&native, attributes);
        return 0;
    }
    if (value != TCSANOW && value != TCSADRAIN && value != TCSAFLUSH) return -EINVAL;
    TerminalAttributes input;
    memcpy(&input, attributes, sizeof(input));
    // Darwin does not know the broker's logical groups.
    if ((native.c_lflag ^ input.lflag) & (ISIG | TOSTOP)) return -ENOTSUP;
    int error = ashell_termios_decode(attributes, &native);
    if (error) return error;
    if (drained) {
        if (value == TCSAFLUSH && tcflush(fd, TCIFLUSH) != 0) return -errno;
        value = TCSANOW;
    }
    return tcsetattr(fd, value, &native) == 0 ? 0 : -errno;
}

__attribute__((used, visibility("default")))
int ashell_terminal_attributes(int fd, int operation, int value, void *attributes, uint64_t *device) {
    return terminal_attributes(fd, operation, value, attributes, device, 0);
}

int ashell_terminal_set_drained(int fd, int action, void *attributes) {
    return terminal_attributes(fd, AShellTTYSetAttributes, action, attributes, NULL, 1);
}

// Each extension process owns one active native pane.
static _Atomic int pane_in_flight;
// Stock explicit-PID setter avoids the libc setenv fallback for the parent PID.
extern int ios_setenv_pid(const char *, const char *, int, int);

typedef enum { PANE_IMMEDIATE, PANE_PARKED, PANE_COMMITTED, PANE_ABORTED } pane_admission;

typedef struct {
    pthread_mutex_t mutex;
    pthread_cond_t ready;
    unsigned refs;
    pane_admission admission;
    int initialized, startup_error, done, status, completion_error;
    struct rusage usage;
    int usage_available;
    int completion_writer;
    int peer_control, input_closed, is_pty, logical_terminal, registered_terminal;
    int command_pid;
    unsigned char eof_key;
    FILE *streams[3];
    // Without a tty the session streams differ from the command streams, so stock isatty reports false.
    FILE *session_in, *session_out, *session_err;
    FILE *secret_input, *exec_tty;
    void (*set_secret_input)(FILE *);
    void *registration;
    char key[64];
    char *command, *cwd, *previous_cwd;
#ifdef ASHELL_HOST_PANE
    __unsafe_unretained AShellHostCompilerLease *compiler_lease;
#endif
    char **env;
    char **registered_argv;
    int (*start_registered)(const char *, char *const []);
    ashell_owned_process_grant indexed_grant;
    void *indexed_state;
    void (*release_indexed)(void *);
    ashell_indexed_run run_indexed;
    bool indexed_wasi;
    // The guest thread exchanges these bits under mutex; the XPC callback only queues.
    unsigned signal_interest, signal_pending;
    unsigned cols, rows;
    struct pane_input_relay *input_relay;
} pane_job;

// One pane owns this process. Dash's optional evaluation hook borrows a fresh
// stdin pipe, while the relay keeps the editor pipe and socket alive.
static _Atomic(pane_job *) foreground_pane;
// Dash publishes the synthetic child PID before dispatch and restores its
// parent's PID after waiting. lastThreadId instead names the first descendant,
// which can be a shell blocked in ios_waitpid rather than the running command.
static _Atomic int foreground_command_pid;

#ifndef ASHELL_HOST_PANE
#include "IndexedPreopens.h"

int ashell_worker_native_root(void) {
    pane_job *job = atomic_load(&foreground_pane);
    if (!job || !job->indexed_state || job->indexed_wasi || ios_getContext() != job->key) return -1;
    const ashell_owned_process_grant *grant = &job->indexed_grant;
    return grant->count == 4 ? grant->slots[3].descriptor.fd : grant->cwd;
}

// WasmKit probes this existing ABI in each executable. It only calls it for
// ordinary POSIX guests without an explicit process grant.
__attribute__((used, visibility("default"))) int ashell_scene_open_indexed_preopens(int *cwd, int *root) {
    if (!cwd || !root || cwd == root) return EINVAL;
    // A native recipe may cd before starting another WASI command. The pane
    // owns its original directory until all command threads have finished.
    int directory, absolute;
    int error = ashell_open_indexed_preopens(ashell_worker_native_root(), &directory, &absolute);
    if (error) return error;
    // A native command may have changed cwd. Check the descriptor we opened
    // so the guest can never get the host root through a concurrent chdir.
    error = ashell_check_indexed_directory(directory, absolute);
    if (error) {
        close(absolute);
        close(directory);
        return error;
    }
    *cwd = directory;
    *root = absolute;
    return 0;
}

static pane_job *registered_indexed_pane(void) {
    bool (*is_registered_root)(void) = dlsym(RTLD_DEFAULT, "ios_is_registered_worker_root");
    // The typed root's runner owns the pane reference until ios_waitpid.
    if (!is_registered_root || !is_registered_root()) return NULL;
    pane_job *job = atomic_load(&foreground_pane);
    return job && job->indexed_state && ios_getContext() == job->key ? job : NULL;
}

void *ashell_worker_borrow_indexed(ashell_owned_process_grant **grant, ashell_indexed_run *run) {
    if (!grant || !run) return NULL;
    *grant = NULL;
    *run = NULL;
    pane_job *job = registered_indexed_pane();
    if (!job) return NULL;
    *grant = &job->indexed_grant;
    *run = job->run_indexed;
    return job->indexed_state;
}

// Only the registered root that borrowed this grant can finish the handoff.
// Older runtimes keep borrowing until exit, when the normal cleanup runs.
__attribute__((used, visibility("default")))
void ashell_worker_finish_indexed_grant(void *state) {
    pane_job *job = registered_indexed_pane();
    if (!job || !job->indexed_wasi || job->indexed_state != state) return;
    ashell_close_process_grant(&job->indexed_grant);
}

int ashell_worker_poll_guest_signals(int target, int interest) {
    if (target || interest < 0 || interest > 3) return -EINVAL;
    pane_job *job = registered_indexed_pane();
    if (!job || !job->indexed_wasi) return -ENOTSUP;
    pthread_mutex_lock(&job->mutex);
    int pending = (int)job->signal_pending;
    job->signal_pending = 0;
    job->signal_interest = (unsigned)interest;
    pthread_mutex_unlock(&job->mutex);
    return pending;
}

bool ashell_worker_queue_guest_signal(void *handle, int signal) {
    pane_job *job = handle;
    if (!job || !job->indexed_wasi) return false;
    unsigned bit = signal == SIGINT ? 1 : signal == SIGTERM ? 2 : 0;
    pthread_mutex_lock(&job->mutex);
    bool queued = atomic_load(&foreground_pane) == job && (job->signal_interest & bit);
    if (queued) job->signal_pending |= bit;
    pthread_mutex_unlock(&job->mutex);
    return queued;
}
#endif

// A worker can use the enclosing app's path without loading it as a
// second bundle. Its absolute bin/ls path must survive a guest fork.
static NSString *stock_app_path(void) {
    NSBundle *bundle = NSBundle.mainBundle;
    if (![bundle.bundleURL.pathExtension isEqualToString:@"appex"]) return bundle.resourcePath;
    NSURL *app = bundle.bundleURL.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent;
    return [app.pathExtension isEqualToString:@"app"] ? app.path : nil;
}

static NSString *stock_wasm3_image(NSString *name);

#include "ScriptInterpreter.h"

static NSString *script_home(void) {
#ifdef ASHELL_HOST_PANE
    return NSHomeDirectory();
#else
    // Worker.m constructs this from the Documents bookmark, stripping guest HOME.
    pane_job *job = registered_indexed_pane();
    for (char **entry = job ? job->env : NULL; entry && *entry; entry++)
        if (!strncmp(*entry, "HOME=", 5)) return @(*entry + 5);
    return nil;
#endif
}

static NSString *wasm_image(NSString *bin, NSArray<NSString *> *candidates) {
    for (NSString *entry in candidates) {
        NSString *image = [bin stringByAppendingPathComponent:entry];
        struct stat info;
        if (lstat(image.fileSystemRepresentation, &info) || !S_ISREG(info.st_mode) || info.st_size < 8) continue;
        int fd = open(image.fileSystemRepresentation, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
        if (fd < 0) continue;
        unsigned char header[8];
        ssize_t count = read(fd, header, sizeof header);
        close(fd);
        if (count == sizeof header && !memcmp(header, "\0asm\1\0\0\0", sizeof header)) return image;
    }
    return nil;
}

static NSString *stock_interpreter(NSString *file, BOOL installed, BOOL wrapperOnly, NSArray<NSString *> **prefix) {
    const char *option;
    NSString *name = script_interpreter(file, installed, wrapperOnly, -1, &option);
    if (!name) return nil;
    static NSDictionary *catalog;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        catalog = [NSDictionary dictionaryWithContentsOfFile:
            [NSBundle.mainBundle pathForResource:@"commandDictionary" ofType:@"plist"]];
    });
    if (catalog[name]) {
        if (option) *prefix = @[@(option)];
        return name;
    }
    if (!installed || option) return nil;
    // Full registers optional tools (e.g. texlua) on the host. Pass the
    // interpreter as data to Dash's normal lookup, never as shell source.
    if (catalog[@"dash"] && ![name isEqualToString:file.lastPathComponent]) {
        for (NSString *plist in @[@"texCommandsDictionary.plist", @"luatexCommandsDictionary.plist", @"llvmDictionary.plist"]) {
            NSString *path = [stock_app_path() stringByAppendingPathComponent:plist];
            if ([NSDictionary dictionaryWithContentsOfFile:path][name]) {
                *prefix = @[@"-c", @"exec \"$@\"", @"sh", name];
                return @"dash";
            }
        }
    }
    // Launch a pkg interpreter directly without recursing into its wrapper.
    NSString *bin = [script_home() stringByAppendingPathComponent:@"Documents/bin"];
    if (!bin || !catalog[@"wasmkit"]) return nil;
    NSString *module = wasm_image(bin, @[[name stringByAppendingPathExtension:@"wasm3"],
                                         [name stringByAppendingPathExtension:@"wasm"]]);
    if (!module) return nil;
    *prefix = @[module];
    return @"wasmkit";
}

static NSString *stock_command(const char *path, NSString **script, NSArray<NSString *> **prefix) {
    if (!path || !*path) return nil;
    NSString *input = [NSString stringWithUTF8String:path];
    NSString *name = input.lastPathComponent;
    if (!name.length || [name isEqualToString:@"."] || [name isEqualToString:@".."]) return nil;
    NSBundle *bundle = NSBundle.mainBundle;
    NSString *app = stock_app_path();
    NSString *relative = [@"bin" stringByAppendingPathComponent:name];
    NSString *placeholder = [bundle.resourcePath stringByAppendingPathComponent:relative];
    NSString *bin = [app stringByAppendingPathComponent:relative];
    NSString *library = [app stringByAppendingPathComponent:[@"Library" stringByAppendingPathComponent:relative]];
    BOOL search = [input isEqualToString:name] ||
        ([input isEqualToString:placeholder] && ![placeholder isEqualToString:bin]);
    BOOL libraryBin = [input isEqualToString:library];
    if (!search && !libraryBin && ![input isEqualToString:bin]) {
        // PATH search has already selected this exact executable. Never
        // promote arbitrary paths, bare names, or a guest-supplied HOME.
        if (!script || ![input hasPrefix:@"/"]) return nil;
        NSString *home = script_home();
        if (!home) return nil;
#ifdef ASHELL_HOST_PANE
        NSString *dir = installed_script_bin(home);
#else
        // The host checked the parents. A file bookmark need not grant stat
        // on its parent directory.
        NSString *dir = [home stringByAppendingPathComponent:@"Library/bin"];
#endif
        if (![input isEqualToString:[dir stringByAppendingPathComponent:name]]) return nil;
        NSString *interpreter = stock_interpreter(input, YES, NO, prefix);
        if (interpreter) *script = input;
        return interpreter;
    }
    if (script && !name.pathExtension.length) {
        // Workers advertise both directories in their own bin. Only the
        // enclosing app supplies the script, independent of APPDIR and argv[0].
        NSString *file = libraryBin ? library : bin;
        // A signed Wasm command wins unless the file is a legacy sh wrapper.
        // Select the command before committing any interpreter arguments.
        BOOL hasImage = !libraryBin && stock_wasm3_image(name) != nil;
        NSString *interpreter = stock_interpreter(file, NO, hasImage, prefix);
        if (!interpreter && hasImage) return name;
        if (!interpreter && search) {
            file = library;
            interpreter = stock_interpreter(file, NO, NO, prefix);
        }
        if (interpreter) {
            *script = file;
            return interpreter;
        }
    }
    if (libraryBin) return nil;
    // The host ships the actual module (for example bin/cowsay), not
    // the empty placeholder generated for the extension.
    if (![bundle.bundleURL.pathExtension isEqualToString:@"appex"] &&
        (!name.pathExtension.length || [name.pathExtension isEqualToString:@"wasm3"]) &&
        stock_wasm3_image(name)) return name;
    // Both spellings share the extension's short placeholder. Validate the
    // requested path above before looking up that placeholder.
    if ([name.pathExtension isEqualToString:@"wasm3"])
        placeholder = placeholder.stringByDeletingPathExtension;
    struct stat info;
    if (lstat(placeholder.fileSystemRepresentation, &info) || !S_ISREG(info.st_mode) || info.st_size) return nil;
    return name;
}

// Match spawn resolution before the runtime applies any file actions.
NSString *ashell_stock_spawn_name(const char *path) {
    NSString *script = nil;
    return stock_command(path, &script);
}

NSString *ashell_stock_command_name(const char *path) {
    return stock_command(path, NULL, NULL);
}

static NSString *stock_wasm3_image(NSString *name) {
    if (!name.length) return nil;
    NSString *bin = [stock_app_path() stringByAppendingPathComponent:@"bin"];
    if (!bin) return nil;
    // Keep the existing short name first. Only inspect the exact signed
    // file for extensionless Wasm commands and explicit .wasm3 requests.
    NSArray *candidates = [name.pathExtension isEqualToString:@"wasm3"]
        ? @[name] : @[[name stringByAppendingPathExtension:@"wasm3"], name];
    return wasm_image(bin, candidates);
}

static void close_stock_wasm3(void *handle) { dlclose(handle); }
static NSSet<NSString *> *stock_wasm3_commands;

__attribute__((used, visibility("default")))
int ashell_run_stock_wasm3(int argc, char **argv) {
    if (argc < 1 || argc == INT_MAX) return 126;
    NSString *image __attribute__((objc_precise_lifetime)) = stock_wasm3_image(ashell_stock_command_name(argv[0]));
    if (!image) return 126;
    void *handle = dlopen("@rpath/shell.framework/shell", RTLD_NOW | RTLD_LOCAL | RTLD_FIRST);
    if (!handle) return 126;
    int status = 126;
    pthread_cleanup_push(close_stock_wasm3, handle);
    int (*run)(int, char **) = dlsym(handle, "wasm3");
    if (run) {
        char **arguments = calloc((size_t)argc + 2, sizeof(*arguments));
        if (arguments) {
            arguments[0] = "wasm3";
            arguments[1] = (char *)image.fileSystemRepresentation;
            memcpy(arguments + 2, argv + 1, (argc - 1) * sizeof(*argv));
            pthread_cleanup_push(free, arguments);
            status = run(argc + 1, arguments);
            pthread_cleanup_pop(1);
        }
    }
    pthread_cleanup_pop(1);
    return status;
}

void ashell_register_stock_wasm3(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *bin = [stock_app_path() stringByAppendingPathComponent:@"bin"];
        if (!bin) return;
        NSMutableSet<NSString *> *registered = [NSMutableSet new];
        for (NSString *entry in [NSFileManager.defaultManager contentsOfDirectoryAtPath:bin error:NULL]) {
            NSArray *names;
            if ([entry.pathExtension isEqualToString:@"wasm3"])
                names = @[entry.stringByDeletingPathExtension, entry];
            else if (!entry.pathExtension.length)
                names = @[entry];
            else
                continue;
            for (NSString *name in names) {
                if (!ios_executable(name.UTF8String) && ashell_stock_command_name(name.UTF8String) && stock_wasm3_image(name)) {
                    replaceCommand(name, @"ashell_run_stock_wasm3", false);
                    [registered addObject:name];
                }
            }
        }
        stock_wasm3_commands = [registered copy];
    });
}

// Both exec and spawn must resolve the same signed file. The caller retains
// the script until the broker has copied its argument vector.
int ashell_stock_arguments(const char *path, const char *const *argv, NSString **command,
                           NSString **script, NSMutableData **storage) {
    *script = nil;
    *storage = nil;
    NSArray<NSString *> *prefix = nil;
    *command = stock_command(path, script, &prefix);
    if (!*command) return ENOENT;
    if (!argv || !argv[0]) return EINVAL;
    if (!*script && ![stock_wasm3_commands containsObject:*command]) return 0;

    // Only the spawn wire limits vectors to 256 entries. Direct exec may
    // receive longer vectors and ordinary native commands keep argv intact.
    size_t count = 1;
    while (argv[count]) {
        if (count == INT_MAX - 1) return E2BIG;
        count++;
    }
    size_t offset = *script ? 1 + prefix.count : 0;
    size_t vectorBytes = (count + offset + 1) * sizeof(char *);
    // Keep synthesized arguments alive across the return to exec or spawn.
    size_t length = vectorBytes;
    for (NSString *word in prefix) length += strlen(word.UTF8String) + 1;
    *storage = [NSMutableData dataWithLength:length];
    if (!*storage) return ENOMEM;
    char **args = (*storage).mutableBytes;
    args[0] = [*command isEqualToString:@"dash"] ? "sh" : (char *)(*command).UTF8String;
    char *next = (char *)args + vectorBytes;
    size_t index = 1;
    for (NSString *word in prefix) {
        size_t bytes = strlen(word.UTF8String) + 1;
        args[index++] = memcpy(next, word.UTF8String, bytes);
        next += bytes;
    }
    if (*script) args[index++] = (char *)(*script).fileSystemRepresentation;
    memcpy(args + index, argv + 1, count * sizeof(*args));
    return 0;
}

// Both a scene command and an indexed child can replace the guest with a
// bundled command. Never trust arbitrary paths or the guest's APPDIR.
__attribute__((used, visibility("default")))
int ashell_worker_stage_native_exec(const char *path, char *const argv[], char *const envp[],
                                    const int streams[3], int directory) {
    NSString *name = nil;
    NSString *script __attribute__((objc_precise_lifetime)) = nil;
    NSMutableData *storage __attribute__((objc_precise_lifetime)) = nil;
    int error = ashell_stock_arguments(path, (const char *const *)argv, &name, &script, &storage);
    if (error) return error;
#ifdef ASHELL_HOST_PANE
    if (!ios_getContext()) return ESRCH;
    const char *symbol = "ios_stage_command_exec";
#else
    pane_job *job = registered_indexed_pane();
    if (!job) return ESRCH;
    const char *symbol = "ios_stage_registered_worker_exec";
#endif
    int (*stage)(const char *, char *const [], char *const [], const int *, int) =
        dlsym(RTLD_DEFAULT, symbol);
    if (!stage) return ENOTSUP;
#ifndef ASHELL_HOST_PANE
    // A resumed shell can restore the app's TMPDIR over the Worker environment.
    // The Documents grant excludes the app's tmp directory. Keep explicit overrides.
    char **localEnv = NULL;
    const char *home = NULL;
    char *temporary = NULL;
    for (char **entry = job->env; entry && *entry; entry++) {
        if (!strncmp(*entry, "HOME=", 5)) home = *entry + 5;
        if (!strncmp(*entry, "TMPDIR=", 7)) temporary = *entry;
    }
    if (home && temporary && envp) {
        NSString *hostTmp = [@(home) stringByAppendingPathComponent:@"tmp"].stringByStandardizingPath;
        for (size_t i = 0; envp[i]; i++) {
            if (strncmp(envp[i], "TMPDIR=", 7) || envp[i][7] != '/') continue;
            NSString *path = [NSString stringWithUTF8String:envp[i] + 7];
            if (![path.stringByStandardizingPath isEqualToString:hostTmp]) continue;
            if (!localEnv) {
                size_t count = i;
                while (envp[count]) count++;
                localEnv = calloc(count + 1, sizeof(*localEnv));
                if (!localEnv) return ENOMEM;
                memcpy(localEnv, envp, count * sizeof(*envp));
            }
            localEnv[i] = temporary;
        }
        if (localEnv) envp = localEnv;
    }
#endif
    int result = stage(name.UTF8String, storage ? storage.mutableBytes : argv, envp, streams, directory);
#ifndef ASHELL_HOST_PANE
    free(localEnv);
#endif
#ifndef ASHELL_HOST_PANE
    // ios_system duplicates all three streams when it installs the image.
    // The session's original fd numbers no longer identify the terminal.
    // Let ios_isatty query the broker for each replacement stream instead.
    if (!result) {
        ios_useNativeTTY(true);
        // less also opens the controlling terminal for input. Its original
        // session stream is the worker relay, not the guest's keyboard.
        // In a pipeline the child replaces stdin after fork. Keep the
        // inherited terminal for /dev/tty without changing the data pipe.
        int input = streams[0];
        if (!ios_isatty(input) && job->indexed_grant.count) {
            ashell_process_descriptor original = job->indexed_grant.slots[0].descriptor;
            int mode = fcntl(original.fd, F_GETFL);
            int access = ASHELL_GRANT_READ;
            if ((mode & O_ACCMODE) == O_RDWR) access |= ASHELL_GRANT_WRITE;
            if (original.slot == 0 && !(original.flags & (FD_CLOEXEC | ASHELL_GRANT_DIRECTORY)) &&
                mode >= 0 && (mode & O_ACCMODE) != O_WRONLY &&
                (!(original.flags & ASHELL_GRANT_ACCESS_EXPLICIT) || (original.flags & access) == access))
                input = original.fd;
        }
        int fd = fcntl(input, F_DUPFD_CLOEXEC, 3);
        if (fd >= 0) {
            if (ios_isatty(fd)) job->exec_tty = fdopen(fd, "r");
            if (job->exec_tty) ios_settty(job->exec_tty);
            else close(fd);
        }
    }
    if (!result && job->indexed_wasi) {
        pthread_mutex_lock(&job->mutex);
        job->signal_pending = job->signal_interest = 0;
        pthread_mutex_unlock(&job->mutex);
    }
#endif
    return result;
}

// ios_system owns the Dash entry point and calls this pane-local mirror.
__attribute__((used, visibility("default"))) int herdr_pane_exchange_foreground_pid(int pid) {
    pane_job *job = atomic_load(&foreground_pane);
    if (!job || ios_getContext() != job->key) return 0;
    return atomic_exchange(&foreground_command_pid, pid);
}

typedef struct {
    unsigned char bytes[262144];
    size_t length;
} input_queue;

// VEOF is a record boundary, not a byte to reinterpret after a termios change.
// Only an empty record needs a placeholder to wake poll on the input socket.
typedef struct input_boundary {
    uint64_t end;
    bool empty;
    struct input_boundary *next;
} input_boundary;

typedef struct command_input {
    FILE *reader;
    uint64_t sent;
    input_boundary *first, *last;
    pane_job *job;
    int writer;
    bool keeps_input_open, pending_veof;
    void *registration;
    struct pane_input_relay *relay;
} command_input;

typedef struct pane_input_relay {
    pthread_mutex_t mutex;
    pthread_cond_t changed;
    pthread_t thread;
    int socket, editor_reader, editor_writer, wake[2], editor_events;
    int running, stop, error, input_eof, command_eof;
    int request, request_done, request_error;
    int *promotion_endpoints;
    command_input *command, *requested_command;
    input_queue editor_queue, command_queue;
    int (*interactive)(void);
    // A tty pane has no kernel line discipline in front of a cooked command.
    // The relay echoes, edits and turns Ctrl-C into an interrupt, like the
    // main terminal does for non-interactive commands.
    pane_job *job;
    int cooked, interrupt, hidden_line;
    uint64_t interrupt_deadline;
    // The line is edited at the cursor; pending holds an escape sequence or a
    // UTF-8 character until it is complete. History lasts for one lease.
    unsigned char line[4096], pending[16], draft[4096];
    size_t line_length, cursor, pending_length, draft_length;
    unsigned char *history[100];
    size_t history_length[100], history_count, history_index;
} pane_input_relay;

enum { INPUT_BEGIN = 1, INPUT_END, INPUT_RETIRE, INPUT_PROMOTE };

static int append_input(input_queue *queue, const void *bytes, size_t length) {
    if (length > sizeof(queue->bytes) - queue->length) return EOVERFLOW;
    memcpy(queue->bytes + queue->length, bytes, length);
    queue->length += length;
    return 0;
}

static int drain_input(int fd, input_queue *queue) {
    unsigned char bytes[4096];
    struct pollfd available = {.fd = fd, .events = POLLIN};
    for (;;) {
        int count = poll(&available, 1, 0);
        if (count < 0) { if (errno == EINTR) continue; return errno; }
        if (!count) return 0;
        ssize_t length = read(fd, bytes, sizeof(bytes));
        if (length < 0) { if (errno == EINTR) continue; return errno; }
        if (!length) return 0;
        int error = append_input(queue, bytes, (size_t)length);
        if (error) return error;
    }
}

static void close_input_writer(int *writer) {
    if (*writer >= 0) close(*writer);
    *writer = -1;
}

static int flush_input(int fd, input_queue *queue) {
    ssize_t count = write(fd, queue->bytes, queue->length);
    if (count < 0) return errno == EINTR || errno == EAGAIN ? 0 : errno;
    if (count) {
        queue->length -= (size_t)count;
        memmove(queue->bytes, queue->bytes + count, queue->length);
    }
    return 0;
}

// Echo is best effort: a closed pane also ends the relay through its read side,
// and a pane that stops reading must not stall the relay, so excess echo is dropped.
static void echo_input(pane_input_relay *relay, const void *bytes, size_t length) {
    if (relay->hidden_line) return;
    const char *next = bytes;
    while (length) {
        ssize_t count = send(relay->socket, next, length, MSG_DONTWAIT);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return;
        next += count;
        length -= (size_t)count;
    }
}

static void clear_line(pane_input_relay *relay) {
    relay->line_length = relay->cursor = relay->pending_length = 0;
    relay->hidden_line = 0;
    relay->history_index = relay->history_count;
}

// Bytes held for an unfinished sequence travel behind the line, so a reader
// that takes over raw input still receives the whole sequence.
static int submit_line(pane_input_relay *relay) {
    int error = append_input(&relay->command_queue, relay->line, relay->line_length);
    if (!error) error = append_input(&relay->command_queue, relay->pending, relay->pending_length);
    if (!error) clear_line(relay);
    return error;
}

static void forget_history(pane_input_relay *relay) {
    while (relay->history_count) free(relay->history[--relay->history_count]);
    relay->history_index = 0;
}

static size_t next_char(pane_input_relay *relay, size_t position) {
    if (position < relay->line_length) position++;
    while (position < relay->line_length && (relay->line[position] & 0xC0) == 0x80) position++;
    return position;
}

static size_t previous_char(pane_input_relay *relay, size_t position) {
    if (position) position--;
    while (position && (relay->line[position] & 0xC0) == 0x80) position--;
    return position;
}

// Columns of the line between two character boundaries, as echoed: a control
// byte shows as ^X. Tabs count as one column.
static size_t line_width(pane_input_relay *relay, size_t from, size_t to) {
    static locale_t utf8;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ utf8 = newlocale(LC_CTYPE_MASK, "UTF-8", NULL); });
    size_t width = 0;
    for (size_t next; from < to; from = next) {
        next = next_char(relay, from);
        unsigned char byte = relay->line[from];
        wchar_t character;
        mbstate_t state = {0};
        int columns;
        if (byte < 32 && byte != '\t') columns = 2;
        else if (byte < 128 || !utf8) columns = 1;
        else if (mbrtowc_l(&character, (const char *)relay->line + from, next - from, &state, utf8) > 4)
            columns = 1;
        else columns = wcwidth_l(character, utf8);
        width += columns < 0 ? 1 : (size_t)columns;
    }
    return width;
}

static void echo_line(pane_input_relay *relay, size_t from, size_t to) {
    size_t start = from;
    for (; from < to; from++) {
        unsigned char byte = relay->line[from];
        if (byte >= 32 || byte == '\t') continue;
        echo_input(relay, relay->line + start, from - start);
        unsigned char caret[2] = {'^', byte + 64};
        echo_input(relay, caret, 2);
        start = from + 1;
    }
    echo_input(relay, relay->line + start, to - start);
}

static void cursor_left(pane_input_relay *relay, size_t columns) {
    char sequence[32];
    if (columns) echo_input(relay, sequence, (size_t)snprintf(sequence, sizeof(sequence), "\033[%zuD", columns));
}

// Redraw from the cursor to the end of the line and clear what an edit left
// behind, then return the cursor. This assumes the line fits on one row.
static void redraw_tail(pane_input_relay *relay) {
    if (relay->cursor < relay->line_length) {
        echo_input(relay, "\0337", 2);
        echo_line(relay, relay->cursor, relay->line_length);
        echo_input(relay, "\033[K\0338", 5);
    } else echo_input(relay, "\033[K", 3);
}

static void delete_range(pane_input_relay *relay, size_t from, size_t to) {
    memmove(relay->line + from, relay->line + to, relay->line_length - to);
    relay->line_length -= to - from;
    relay->cursor = from;
}

static int insert_text(pane_input_relay *relay, const unsigned char *bytes, size_t length) {
    // Keep one byte for the newline; an overlong line goes to the reader in parts.
    // In mid-line a split would reorder the text, so a key that would fill the
    // line rings the bell instead.
    size_t limit = sizeof(relay->line) - 1;
    if (relay->cursor < relay->line_length && relay->line_length + length >= limit) {
        echo_input(relay, "\a", 1);
        return 0;
    }
    if (relay->line_length + length > limit) {
        int hidden = relay->hidden_line;
        int error = submit_line(relay);
        if (error) return error;
        relay->hidden_line = hidden;
    }
    memmove(relay->line + relay->cursor + length, relay->line + relay->cursor,
        relay->line_length - relay->cursor);
    memcpy(relay->line + relay->cursor, bytes, length);
    relay->line_length += length;
    echo_line(relay, relay->cursor, relay->cursor + length);
    relay->cursor += length;
    if (relay->cursor < relay->line_length) redraw_tail(relay);
    return relay->line_length < limit ? 0 : submit_line(relay);
}

static void replace_line(pane_input_relay *relay, const unsigned char *bytes, size_t length) {
    cursor_left(relay, line_width(relay, 0, relay->cursor));
    memcpy(relay->line, bytes, length);
    relay->line_length = relay->cursor = length;
    echo_line(relay, 0, length);
    echo_input(relay, "\033[K", 3);
}

static void remember_line(pane_input_relay *relay) {
    size_t count = relay->history_count;
    if (relay->hidden_line || !relay->line_length || (count && relay->history_length[count - 1] == relay->line_length &&
        !memcmp(relay->history[count - 1], relay->line, relay->line_length))) return;
    unsigned char *entry = malloc(relay->line_length);
    if (!entry) return;
    memcpy(entry, relay->line, relay->line_length);
    if (count == sizeof(relay->history) / sizeof(relay->history[0])) {
        free(relay->history[0]);
        memmove(relay->history, relay->history + 1, --count * sizeof(relay->history[0]));
        memmove(relay->history_length, relay->history_length + 1, count * sizeof(relay->history_length[0]));
    }
    relay->history[count] = entry;
    relay->history_length[count] = relay->line_length;
    relay->history_count = count + 1;
}

static void recall_line(pane_input_relay *relay, int older) {
    if (relay->hidden_line) return;
    size_t index = relay->history_index;
    if (older ? !index : index == relay->history_count) return;
    if (index == relay->history_count) {
        memcpy(relay->draft, relay->line, relay->line_length);
        relay->draft_length = relay->line_length;
    }
    if (older) index--;
    else index++;
    relay->history_index = index;
    if (index == relay->history_count) replace_line(relay, relay->draft, relay->draft_length);
    else replace_line(relay, relay->history[index], relay->history_length[index]);
}

// Arrow, Home, End and Delete keys in normal or application cursor mode, as
// the main terminal handles them for a command that is not interactive.
// Other sequences, such as modified arrows and function keys, are dropped.
static void edit_escape(pane_input_relay *relay, unsigned char final) {
    const unsigned char *parameters = relay->pending + 2;
    size_t count = relay->pending_length - 2;
    if (final == '~' && relay->pending[1] == '[' && count == 1) {
        if (*parameters == '1' || *parameters == '7') final = 'H';
        else if (*parameters == '4' || *parameters == '8') final = 'F';
        else if (*parameters == '3') final = 'X';
    } else if (count) return;
    size_t position;
    switch (final) {
    case 'A': recall_line(relay, 1); break;
    case 'B': recall_line(relay, 0); break;
    case 'C':
        position = next_char(relay, relay->cursor);
        echo_line(relay, relay->cursor, position);
        relay->cursor = position;
        break;
    case 'D':
        position = previous_char(relay, relay->cursor);
        cursor_left(relay, line_width(relay, position, relay->cursor));
        relay->cursor = position;
        break;
    case 'H':
        cursor_left(relay, line_width(relay, 0, relay->cursor));
        relay->cursor = 0;
        break;
    case 'F':
        echo_line(relay, relay->cursor, relay->line_length);
        relay->cursor = relay->line_length;
        break;
    case 'X':
        if (relay->cursor == relay->line_length) break;
        delete_range(relay, relay->cursor, next_char(relay, relay->cursor));
        redraw_tail(relay);
        break;
    }
}

static int edit_line(pane_input_relay *relay, unsigned char byte) {
    if (relay->pending_length && relay->pending[0] == 033) {
        if (relay->pending_length == 1 && (byte == '[' || byte == 'O')) {
            relay->pending[relay->pending_length++] = byte;
            return 0;
        }
        if (relay->pending_length > 1 && byte >= 0x20 && byte <= 0x3F) {
            // An overlong sequence keeps its first bytes and is dropped at its final byte.
            if (relay->pending_length < sizeof(relay->pending)) relay->pending[relay->pending_length++] = byte;
            return 0;
        }
        int final = relay->pending_length > 1 && byte >= 0x40 && byte <= 0x7E;
        if (final) edit_escape(relay, byte);
        relay->pending_length = 0;
        if (final) return 0;
        // A lone Escape, or a sequence cut short, is dropped before this byte.
    } else if (relay->pending_length) {
        size_t expected = relay->pending[0] >= 0xF0 ? 4 : relay->pending[0] >= 0xE0 ? 3 : 2;
        if ((byte & 0xC0) == 0x80) {
            relay->pending[relay->pending_length++] = byte;
            if (relay->pending_length < expected) return 0;
            relay->pending_length = 0;
            return insert_text(relay, relay->pending, expected);
        }
        size_t length = relay->pending_length;
        relay->pending_length = 0;
        int error = insert_text(relay, relay->pending, length);
        if (error) return error;
    }
    if (byte == 033 || byte >= 0xC0) {
        relay->pending[0] = byte;
        relay->pending_length = 1;
        return 0;
    }
    if (byte == '\r' || byte == '\n') {
        echo_input(relay, "\r\n", 2);
        remember_line(relay);
        relay->line[relay->line_length++] = '\n';
        return submit_line(relay);
    }
    if (byte == 127 || byte == 8) {
        if (!relay->cursor) return 0;
        size_t start = previous_char(relay, relay->cursor);
        cursor_left(relay, line_width(relay, start, relay->cursor));
        delete_range(relay, start, relay->cursor);
        redraw_tail(relay);
        return 0;
    }
    if (byte == 21) {
        cursor_left(relay, line_width(relay, 0, relay->cursor));
        delete_range(relay, 0, relay->cursor);
        redraw_tail(relay);
        return 0;
    }
    return insert_text(relay, &byte, 1);
}

static int command_attributes(pane_job *job, struct termios *attributes) {
    if (!job->streams[1]) return -ENOTTY;
    int (*control)(int, int, int, struct termios *) = dlsym(RTLD_DEFAULT, "ashell_worker_native_terminal_control");
    if (!control) return -ENOTTY;
    return control(fileno(job->streams[1]), AShellTTYGetAttributes, 0, attributes);
}

static void discard_boundaries(command_input *command, uint64_t consumed) {
    while (command->first && command->first->end <= consumed) {
        input_boundary *old = command->first;
        command->first = old->next;
        free(old);
    }
    if (!command->first) command->last = NULL;
}

static int queue_boundary(command_input *command, input_queue *queue, bool empty, unsigned char eof) {
    // A noncanonical reader can drain earlier records without calling the hook.
    if (command->first && command->first->end <= command->sent) {
        int available;
        if (ioctl(fileno(command->reader), FIONREAD, &available)) return errno;
        discard_boundaries(command, command->sent - (size_t)available);
    }
    input_boundary *boundary = malloc(sizeof(*boundary));
    if (!boundary) return ENOMEM;
    if (empty) {
        int error = append_input(queue, &eof, 1);
        if (error) { free(boundary); return error; }
    }
    *boundary = (input_boundary){.end = command->sent + queue->length, .empty = empty};
    if (command->last) command->last->next = boundary;
    else command->first = boundary;
    command->last = boundary;
    return 0;
}

static int route_input(pane_input_relay *relay, const unsigned char *bytes, size_t length) {
    bool promoted = relay->command && relay->command->keeps_input_open;
    // Sample once per read. Keep a partially hidden line out of redraw and history.
    bool checkEcho = relay->cooked && relay->command && relay->job->registered_terminal;
    struct termios attrs;
    bool haveAttrs = length && (promoted || checkEcho) && !command_attributes(relay->job, &attrs);
    bool hide = checkEcho && (!haveAttrs || !(attrs.c_lflag & ECHO));
    unsigned char eof = haveAttrs ? attrs.c_cc[VEOF] : 4;
    for (size_t i = 0; i < length; i++) {
        unsigned char byte = bytes[i];
        int foreground = relay->command && !relay->command_eof;
        int raw = foreground && ((haveAttrs && !(attrs.c_lflag & ICANON)) ||
            ((!promoted || !haveAttrs) && relay->interactive && relay->interactive()));
        if (hide && foreground && !raw) relay->hidden_line = 1;
        if (foreground && !raw && eof != _POSIX_VDISABLE && byte == eof) {
            bool empty = !relay->line_length && !relay->pending_length;
            int error = submit_line(relay);
            if (!error && promoted) error = queue_boundary(relay->command, &relay->command_queue, empty, byte);
            if (!error && !promoted && empty) {
                relay->command_eof = 1;
                relay->command->pending_veof = true;
            }
            if (error) return error;
            continue;
        }
        if (relay->cooked && relay->command && !raw && byte == 3) {
            echo_input(relay, "^C\r\n", 4);
            clear_line(relay);
            relay->interrupt = 1;
            continue;
        }
        if ((relay->line_length || relay->pending_length) && (!foreground || raw)) {
            int error = submit_line(relay);
            if (error) return error;
        }
        if (relay->cooked && foreground && !raw) {
            int error = edit_line(relay, byte);
            if (error) return error;
            continue;
        }
        if (foreground && !raw && byte == '\r') byte = '\n';
        int error = append_input(foreground ? &relay->command_queue :
            &relay->editor_queue, &byte, 1);
        if (error) return error;
    }
    return 0;
}

static int change_input(pane_input_relay *relay) {
    command_input *command = relay->requested_command;
    if (relay->request == INPUT_BEGIN) {
        if (relay->command) return EBUSY;
        // Bytes already forwarded to libedit belong to the next foreground
        // reader once its command line has been consumed. Preserve their order.
        input_queue *typeahead = calloc(1, sizeof(*typeahead));
        if (!typeahead) return ENOMEM;
        int error = drain_input(relay->editor_reader, typeahead);
        if (!error) error = append_input(typeahead,
            relay->editor_queue.bytes, relay->editor_queue.length);
        if (!error) {
            relay->editor_queue.length = 0;
            relay->command = command;
            relay->command_eof = 0;
            error = route_input(relay, typeahead->bytes, typeahead->length);
        }
        free(typeahead);
        if (error) return error;
    } else if (relay->request == INPUT_PROMOTE) {
        if (relay->command != command || command->keeps_input_open ||
            (relay->command_eof && !command->pending_veof)) return EINVAL;
        int *endpoints = relay->promotion_endpoints;
        int fd = fileno(command->reader), available = 0;
        if (ioctl(fd, FIONREAD, &available)) return errno;
        size_t queued = relay->command_queue.length + relay->editor_queue.length + command->pending_veof;
        if (available < 0 || queued + (size_t)available > sizeof(relay->command_queue.bytes)) return EOVERFLOW;
        input_queue *pending = calloc(1, sizeof(*pending));
        if (!pending) return ENOMEM;
        int pipeReader = fcntl(fd, F_DUPFD_CLOEXEC, 0);
        int error = pipeReader < 0 ? errno : 0;
        if (!error && dup2(endpoints[0], fd) < 0) error = errno;
        if (!error && fcntl(fd, F_SETFD, FD_CLOEXEC)) {
            error = errno;
            if (dup2(pipeReader, fd) >= 0) (void)fcntl(fd, F_SETFD, FD_CLOEXEC);
        }
        if (!error) {
            // No guest is reading yet and this relay holds the only writer.
            // The capacity check and descriptor swap precede any pipe read.
            close_input_writer(&command->writer);
            error = drain_input(pipeReader, pending);
            // Capacity for the existing queues was checked before the swap.
            // If draining failed, still deliver the bytes already collected.
            (void)append_input(pending, relay->command_queue.bytes, relay->command_queue.length);
            if (command->pending_veof) {
                int queued_eof = queue_boundary(command, pending, true, 4);
                if (!error) error = queued_eof;
            }
            command->writer = endpoints[1];
            endpoints[1] = -1;
            command->keeps_input_open = true;
            command->pending_veof = false;
            relay->command_eof = 0;
            relay->command_queue = *pending;
            // Bytes typed after pipe EOF have not passed through the line editor.
            size_t length = relay->editor_queue.length;
            relay->editor_queue.length = 0;
            int replay = route_input(relay, relay->editor_queue.bytes, length);
            if (!error) error = replay;
        }
        if (pipeReader >= 0) close(pipeReader);
        free(pending);
        if (error) return error;
    } else if (relay->request == INPUT_END) {
        if (relay->command != command) return EINVAL;
        close_input_writer(&command->writer);
        relay->command_eof = 1;
        relay->interrupt = 0;
    } else if (relay->request == INPUT_RETIRE) {
        if (relay->command != command) return EINVAL;
        input_queue *remaining = calloc(1, sizeof(*remaining));
        if (!remaining) return ENOMEM;
        // No borrower remains at this point. Unconsumed typeahead goes back to
        // the editor before bytes typed after Ctrl-D; it must not be discarded.
        int error = drain_input(fileno(command->reader), remaining);
        if (!error) error = append_input(remaining,
            relay->command_queue.bytes, relay->command_queue.length);
        if (!error) error = append_input(remaining, relay->line, relay->line_length);
        if (!error) error = append_input(remaining, relay->pending, relay->pending_length);
        if (!error) error = append_input(remaining,
            relay->editor_queue.bytes, relay->editor_queue.length);
        if (!error) relay->editor_queue = *remaining;
        free(remaining);
        if (error) return error;
        relay->command_queue.length = 0;
        clear_line(relay);
        forget_history(relay);
        relay->command = NULL;
    }
    return 0;
}

static int foreground_thread(pane_job *job, pthread_t *thread);

static void *relay_input(void *cookie) {
    pane_input_relay *relay = cookie;
    pthread_mutex_lock(&relay->mutex);
    while (!relay->stop && !relay->error) {
        if (relay->request) {
            bool promote = relay->request == INPUT_PROMOTE;
            relay->request_error = change_input(relay);
            relay->request = 0;
            relay->request_done = 1;
            pthread_cond_broadcast(&relay->changed);
            if (relay->request_error && !promote) relay->error = relay->request_error;
            if (relay->error) break;
        }
        // Ctrl-C typed ahead of a command arrives with its lease, before the
        // command has a thread to cancel: retry for a second. It never outlives
        // the lease, and a command that has meanwhile switched to raw input
        // keeps running.
        int retry_interrupt = 0;
        if (relay->interrupt && relay->command &&
            !(relay->interactive && relay->interactive())) {
            uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
            if (!relay->interrupt_deadline) relay->interrupt_deadline = now + NSEC_PER_SEC;
            pthread_t foreground;
            // A lease ending meanwhile is harmless: the lookup refuses the shell itself.
            pthread_mutex_unlock(&relay->mutex);
            int error = foreground_thread(relay->job, &foreground);
            if (!error && !pthread_equal(foreground, pthread_self()))
                pthread_cancel(foreground);
            pthread_mutex_lock(&relay->mutex);
            retry_interrupt = error && now < relay->interrupt_deadline;
        }
        if (!retry_interrupt) relay->interrupt = relay->interrupt_deadline = 0;
        // Without this, a half-closed pane ended the reader before the line typed
        // ahead of EOF, which then went back to the shell instead.
        if (!relay->error && relay->input_eof && relay->command &&
            (relay->line_length || relay->pending_length))
            relay->error = submit_line(relay);
        if (relay->command && (relay->command_eof || relay->input_eof) &&
            !relay->command_queue.length)
            close_input_writer(&relay->command->writer);
        // A command lease can return typeahead, including bytes already in the
        // editor pipe. Deliver EOF only after both places have drained.
        int drain_editor = 0;
        if (relay->input_eof && !relay->command && !relay->editor_queue.length &&
            relay->editor_writer >= 0) {
            struct pollfd pending = {.fd = relay->editor_reader, .events = POLLIN};
            int available = poll(&pending, 1, 0);
            if (available < 0 && errno != EINTR) { relay->error = errno; break; }
            if (pending.revents & (POLLERR | POLLNVAL)) { relay->error = EIO; break; }
            if (!available) close_input_writer(&relay->editor_writer);
            else drain_editor = 1;
        }
        // Backpressure bounds queued input. Each pipe also has its kernel
        // buffer; transition queues have room to drain that existing typeahead.
        int can_read = !relay->input_eof && relay->editor_queue.length < 61440 &&
            relay->command_queue.length < 61440;
        struct pollfd fds[4] = {
            {.fd = can_read ? relay->socket : -1, .events = POLLIN},
            {.fd = relay->wake[0], .events = POLLIN},
            {.fd = !relay->command && relay->editor_queue.length ? relay->editor_writer : -1, .events = POLLOUT},
            {.fd = relay->command && relay->command_queue.length ? relay->command->writer : -1,
             .events = POLLOUT}
        };
        pthread_mutex_unlock(&relay->mutex);
        // Pipe readers do not wake this relay when they drain its final bytes.
        int result = poll(fds, 4, retry_interrupt ? 20 : drain_editor ? 100 : -1);
        int poll_error = errno;
        pthread_mutex_lock(&relay->mutex);
        if (result < 0) {
            if (poll_error == EINTR) continue;
            relay->error = poll_error;
            break;
        }
        if (fds[1].revents) {
            unsigned char wake;
            (void)read(relay->wake[0], &wake, 1);
            continue; // Apply the requested boundary before consuming more input.
        }
        if (fds[2].revents && relay->editor_queue.length)
            relay->error = flush_input(relay->editor_writer, &relay->editor_queue);
        if (!relay->error && fds[3].revents && relay->command_queue.length) {
            size_t before = relay->command_queue.length;
            relay->error = flush_input(relay->command->writer, &relay->command_queue);
            if (relay->command->keeps_input_open)
                relay->command->sent += before - relay->command_queue.length;
        }
        if (!relay->error && fds[0].revents) {
            unsigned char bytes[4096];
            ssize_t length = read(relay->socket, bytes, sizeof(bytes));
            if (length < 0) {
                if (errno != EINTR && errno != EAGAIN) relay->error = errno;
            } else if (!length) {
                relay->input_eof = 1;
            } else {
                relay->error = route_input(relay, bytes, (size_t)length);
            }
        }
    }
    close_input_writer(&relay->editor_writer);
    if (relay->command) close_input_writer(&relay->command->writer);
    relay->running = 0;
    pthread_cond_broadcast(&relay->changed);
    pthread_mutex_unlock(&relay->mutex);
    return NULL;
}

static int request_input(pane_input_relay *relay, int request, command_input *command, int *endpoints) {
    pthread_mutex_lock(&relay->mutex);
    int error = relay->running ? 0 : relay->error ? relay->error : EPIPE;
    if (!error) {
        relay->request = request;
        relay->requested_command = command;
        relay->promotion_endpoints = endpoints;
        relay->request_done = 0;
        unsigned char wake = 1;
        ssize_t count;
        do { count = write(relay->wake[1], &wake, 1); } while (count < 0 && errno == EINTR);
        if (count != 1) error = errno ? errno : EIO;
        while (!error && !relay->request_done && relay->running)
            pthread_cond_wait(&relay->changed, &relay->mutex);
        if (!error) error = relay->request_done ? relay->request_error : relay->error ? relay->error : EPIPE;
        relay->request = 0;
        relay->promotion_endpoints = NULL;
    }
    pthread_mutex_unlock(&relay->mutex);
    return error;
}

static void baseline_streams(pane_job *job, FILE *input) {
    ios_setStreams(job->session_in ? job->session_in : input,
                   job->session_out ? job->session_out : job->streams[1],
                   job->session_err ? job->session_err : job->streams[2]);
}

static int stop_input_relay(pane_job *job) {
    pane_input_relay *relay = job->input_relay;
    if (!relay) return 0;
    pthread_mutex_lock(&relay->mutex);
    relay->stop = 1;
    unsigned char wake = 1;
    (void)write(relay->wake[1], &wake, 1);
    pthread_mutex_unlock(&relay->mutex);
    pthread_join(relay->thread, NULL);
    int error = relay->error;
    // pthread_cancel can bypass Dash's shell-exception handler. The outer
    // runner has already waited for the root tree; retire any abandoned lease
    // only after every registered stdin borrower has completed cleanup.
    if (relay->command) {
        command_input *command = relay->command;
        ashell_wait_owned_streams(command->registration);
        baseline_streams(job, job->streams[0]);
        ios_settty(job->streams[0]);
        ashell_unregister_owned_streams(&command->registration);
        if (fclose(command->reader) && !error) error = errno;
        discard_boundaries(command, UINT64_MAX);
        free(command);
        relay->command = NULL;
    }
    close(relay->socket);
    close(relay->editor_reader);
    close(relay->wake[0]);
    close(relay->wake[1]);
    close(relay->editor_events);
    forget_history(relay);
    pthread_cond_destroy(&relay->changed);
    pthread_mutex_destroy(&relay->mutex);
    free(relay);
    job->input_relay = NULL;
    return error;
}

static int prepare_input_relay(pane_job *job) {
    int input[2], wake[2];
    if (pipe(input)) return errno;
    if (pipe(wake)) { int error = errno; close(input[0]); close(input[1]); return error; }
    FILE *reader = fdopen(input[0], "r");
    if (!reader) { int error = errno; close(input[0]); close(input[1]); close(wake[0]); close(wake[1]); return error; }
    pane_input_relay *relay = calloc(1, sizeof(*relay));
    if (!relay) { fclose(reader); close(input[1]); close(wake[0]); close(wake[1]); return ENOMEM; }
    relay->socket = dup(fileno(job->streams[0]));
    relay->editor_reader = dup(input[0]);
    relay->editor_writer = input[1];
    relay->wake[0] = wake[0]; relay->wake[1] = wake[1];
    relay->editor_events = kqueue();
    relay->interactive = dlsym(RTLD_DEFAULT, "storeInteractive");
    relay->job = job;
    // Echo and line editing belong to a terminal on output; with redirected output they would corrupt it.
    relay->cooked = !job->session_out;
    int error = relay->socket < 0 || relay->editor_reader < 0 || relay->editor_events < 0 ? errno : 0;
    if (!error && setvbuf(reader, NULL, _IONBF, 0)) error = EIO;
    int descriptors[] = {relay->socket, input[0], input[1], relay->editor_reader, wake[0], wake[1], relay->editor_events};
    for (unsigned i = 0; !error && i < sizeof(descriptors) / sizeof(descriptors[0]); i++)
        if (fcntl(descriptors[i], F_SETFD, FD_CLOEXEC)) error = errno;
    if (!error && (fcntl(input[1], F_SETFL, O_NONBLOCK) ||
        fcntl(input[1], F_SETNOSIGPIPE, 1))) error = errno;
    if (!error) {
        struct kevent events[2];
        EV_SET(&events[0], input[0], EVFILT_READ, EV_ADD, 0, 0, NULL);
        EV_SET(&events[1], 1, EVFILT_USER, EV_ADD | EV_CLEAR, 0, 0, NULL);
        if (kevent(relay->editor_events, events, 2, NULL, 0, NULL)) error = errno;
    }
    int mutex_ready = 0, condition_ready = 0;
    if (!error) { error = pthread_mutex_init(&relay->mutex, NULL); mutex_ready = !error; }
    if (!error) { error = pthread_cond_init(&relay->changed, NULL); condition_ready = !error; }
    if (!error) {
        relay->running = 1;
        error = pthread_create(&relay->thread, NULL, relay_input, relay);
    }
    if (error) {
        if (condition_ready) pthread_cond_destroy(&relay->changed);
        if (mutex_ready) pthread_mutex_destroy(&relay->mutex);
        if (relay->socket >= 0) close(relay->socket);
        if (relay->editor_reader >= 0) close(relay->editor_reader);
        if (relay->editor_events >= 0) close(relay->editor_events);
        fclose(reader); close(input[1]); close(wake[0]); close(wake[1]); free(relay);
        return error;
    }
    fclose(job->streams[0]);
    job->streams[0] = reader;
    job->input_relay = relay;
    return 0;
}

// Wait on the editor's real input and resize event without changing process
// signal handlers or inserting synthetic keys into the command stream.
// Return 0 for an unrelated reader, 1 for input, 2 for resize, or -errno.
__attribute__((used, visibility("default"))) int ashell_pane_wait_editor_input(FILE *input) {
    pane_job *job = atomic_load(&foreground_pane);
    if (!job || !job->input_relay || input != job->streams[0]) return 0;
    struct kevent event;
    int count;
    do {
        count = kevent(job->input_relay->editor_events, NULL, 0, &event, 1, NULL);
    } while (count < 0 && errno == EINTR);
    if (count < 0) return -errno;
    if (event.flags & EV_ERROR) return -(int)event.data;
    return event.filter == EVFILT_USER ? 2 : 1;
}

__attribute__((used, visibility("default"))) int ashell_pane_begin_foreground_input(FILE **input, void **token) {
    if (!input || !token || *token) return EINVAL;
    pane_job *job = atomic_load(&foreground_pane);
    if (!job || !job->input_relay || *input != job->streams[0]) return 0;
    // Neither a condition wait nor cancellation during allocation may strand
    // the relay mutex or an unregistered endpoint. The relay owns the lease before
    // cancellation is restored, so outer cleanup can recover it.
    int cancellation;
    int error = pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, &cancellation);
    if (error) return error;
    int descriptors[2];
    if (pipe(descriptors)) {
        error = errno;
        pthread_setcancelstate(cancellation, NULL);
        return error;
    }
    command_input *command = calloc(1, sizeof(*command));
    if (!command) {
        close(descriptors[0]); close(descriptors[1]);
        pthread_setcancelstate(cancellation, NULL);
        return ENOMEM;
    }
    command->writer = descriptors[1];
    command->reader = fdopen(descriptors[0], "r");
    command->job = job;
    command->relay = job->input_relay;
    error = command->reader ? 0 : errno;
    if (!error && (fcntl(descriptors[0], F_SETFD, FD_CLOEXEC) ||
        fcntl(descriptors[1], F_SETFD, FD_CLOEXEC) ||
        fcntl(descriptors[1], F_SETFL, O_NONBLOCK) ||
        fcntl(descriptors[1], F_SETNOSIGPIPE, 1))) error = errno;
    if (!error && setvbuf(command->reader, NULL, _IONBF, 0)) error = EIO;
    if (!error) error = ashell_register_command_input(command->reader, &command->registration);
    if (!error) error = request_input(command->relay, INPUT_BEGIN, command, NULL);
    if (error) {
        pthread_mutex_lock(&command->relay->mutex);
        if (!command->relay->running && command->relay->command == command)
            command->relay->command = NULL;
        pthread_mutex_unlock(&command->relay->mutex);
        ashell_unregister_owned_streams(&command->registration);
        if (command->reader) fclose(command->reader); else close(descriptors[0]);
        close(command->writer); free(command);
        pthread_setcancelstate(cancellation, NULL);
        return error;
    }
    *input = command->reader;
    *token = command;
    // Stock tty detection compares command streams against the session streams.
    // Keep baseline outputs so explicit redirects remain non-terminal streams.
    baseline_streams(job, command->reader);
    // Stock ios_opentty borrowers must receive this command's input as well.
    ios_settty(command->reader);
    pthread_setcancelstate(cancellation, NULL);
    return 0;
}

#ifndef ASHELL_HOST_PANE
// Upgrade the stock Dash lease before the engine duplicates stdin. The exact
// FILE comparison excludes redirects and later stages of a pipeline.
__attribute__((used, visibility("default"))) int ashell_worker_promote_command_input(FILE *input) {
    pane_job *job = atomic_load(&foreground_pane);
    if (!input || !job || ios_getContext() != job->key || !job->input_relay) return 0;
    pane_input_relay *relay = job->input_relay;
    pthread_mutex_lock(&relay->mutex);
    command_input *command = relay->command;
    bool matches = command && command->reader == input && !command->keeps_input_open;
    pthread_mutex_unlock(&relay->mutex);
    if (!matches) return 0;

    int cancellation;
    int error = pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, &cancellation);
    if (error) return error;
    int endpoints[2] = {-1, -1};
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, endpoints) ||
        fcntl(endpoints[0], F_SETFD, FD_CLOEXEC) || fcntl(endpoints[1], F_SETFD, FD_CLOEXEC) ||
        fcntl(endpoints[1], F_SETFL, O_NONBLOCK) || fcntl(endpoints[1], F_SETNOSIGPIPE, 1)) error = errno;
    if (!error) {
        // The relay validates the lease and takes the writer under its mutex.
        error = request_input(relay, INPUT_PROMOTE, command, endpoints);
    }
    if (endpoints[0] >= 0) close(endpoints[0]);
    if (endpoints[1] >= 0) close(endpoints[1]);
    pthread_setcancelstate(cancellation, NULL);
    return error;
}

static bool matches_command_input(pane_job *job, const struct stat *candidate) {
    pane_input_relay *relay = job->input_relay;
    if (!relay) return false;
    pthread_mutex_lock(&relay->mutex);
    command_input *command = relay->command;
    struct stat live;
    bool matches = command && command->keeps_input_open &&
        fstat(fileno(command->reader), &live) == 0 && S_ISSOCK(live.st_mode) &&
        live.st_dev == candidate->st_dev && live.st_ino == candidate->st_ino;
    pthread_mutex_unlock(&relay->mutex);
    return matches;
}

// A descriptor from the engine can be a duplicate of the live input, not its
// fd number. Only the thread in the owning pane can use the live lease.
__attribute__((used, visibility("default"))) ssize_t ashell_command_terminal_read(int fd,
        void *buffer, size_t count) {
    pane_job *job = atomic_load(&foreground_pane);
    struct stat candidate;
    if (!job || ios_getContext() != job->key || fstat(fd, &candidate) ||
        !S_ISSOCK(candidate.st_mode) || !candidate.st_ino) return -2;
    // Local input confers no terminal-control authority. Use the pane's
    // registered output to query its terminal.
    if (!matches_command_input(job, &candidate)) return -2;
    struct termios attributes;
    int result = command_attributes(job, &attributes);
    if (result == -ENOTTY) return -2;
    if (result) { errno = -result; return -1; }
    bool canonical = attributes.c_lflag & ICANON;
    if (!count) return 0;
    pane_input_relay *relay = job->input_relay;
    for (;;) {
        // Wait without holding the writer's lock. Another reader may win the race.
        unsigned char byte;
        ssize_t ready = recv(fd, &byte, 1, MSG_PEEK);
        if (ready <= 0) return ready;
        int cancellation;
        int error = pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, &cancellation);
        if (error) { errno = error; return -1; }
        pthread_mutex_lock(&relay->mutex);
        command_input *command = relay->command;
        int available = 0;
        ssize_t received = 0;
        if (!command) error = EBADF;
        else if (ioctl(fd, FIONREAD, &available)) error = errno;
        else if (available > 0) {
            // Raw reads can bypass this hook, so derive the cursor from the socket.
            uint64_t consumed = command->sent - (size_t)available;
            discard_boundaries(command, consumed);
            input_boundary *boundary = command->first;
            size_t limit = MIN(count, (size_t)available);
            if (boundary) limit = MIN(limit, boundary->end - consumed - boundary->empty);
            if (!limit) {
                if (recv(fd, &byte, 1, MSG_DONTWAIT) < 0) error = errno;
                else if (!canonical) available = 0; // Skip the old wakeup, not a literal raw byte.
            } else if (!canonical) {
                received = recv(fd, buffer, limit, MSG_DONTWAIT);
                if (received < 0) error = errno;
            } else {
                while ((size_t)received < limit) {
                    ssize_t n = recv(fd, &byte, 1, MSG_DONTWAIT);
                    if (n < 0 && !received) error = errno;
                    if (n <= 0) break;
                    ((unsigned char *)buffer)[received++] = byte;
                    if (byte == '\n') break;
                }
            }
        }
        pthread_mutex_unlock(&relay->mutex);
        pthread_setcancelstate(cancellation, NULL);
        if (error) { errno = error; return -1; }
        if (available) return received;
    }
}
#endif

__attribute__((used, visibility("default"))) int ashell_pane_end_foreground_input(void *token) {
    command_input *command = token;
    if (!command) return EINVAL;
    int cancellation;
    int error = pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, &cancellation);
    if (error) return error;
    error = request_input(command->relay, INPUT_END, command, NULL);
    // Closing this command's writer unblocks cooked readers without touching
    // Dash. Borrow counts include asynchronous children through their cleanup.
    ashell_wait_owned_streams(command->registration);
    pane_job *job = command->job;
    baseline_streams(job, job->streams[0]);
    ios_settty(job->streams[0]);
    int retired = request_input(command->relay, INPUT_RETIRE, command, NULL);
    if (!error) error = retired;
    pthread_mutex_lock(&command->relay->mutex);
    if (!command->relay->running && command->relay->command == command)
        command->relay->command = NULL;
    pthread_mutex_unlock(&command->relay->mutex);
    ashell_unregister_owned_streams(&command->registration);
    if (fclose(command->reader) && !error) error = errno;
    discard_boundaries(command, UINT64_MAX);
    free(command);
    pthread_setcancelstate(cancellation, NULL);
    return error;
}

static void drop_reference(pane_job *job) {
    pthread_mutex_lock(&job->mutex);
    int destroy = --job->refs == 0;
    pthread_mutex_unlock(&job->mutex);
    if (!destroy) return;
    if (job->peer_control >= 0) close(job->peer_control);
    if (job->completion_writer >= 0) close(job->completion_writer);
    if (job->env) {
        for (size_t i = 0; job->env[i]; i++) free(job->env[i]);
        free(job->env);
    }
    if (job->registered_argv) {
        for (size_t i = 0; job->registered_argv[i]; i++) free(job->registered_argv[i]);
        free(job->registered_argv);
    }
    if (job->indexed_state) job->release_indexed(job->indexed_state);
    ashell_close_process_grant(&job->indexed_grant);
    free(job->command);
    free(job->cwd);
    free(job->previous_cwd);
    pthread_cond_destroy(&job->ready);
    pthread_mutex_destroy(&job->mutex);
    free(job);
}

// Call after admission. The pane owns one reference until the caller starts its runner.
static int create_pane_job(pane_job **result) {
    pane_job *job = calloc(1, sizeof(*job));
    if (!job) return ENOMEM;
    job->peer_control = -1;
    job->completion_writer = -1;
    job->indexed_grant.cwd = -1;
    int error = pthread_mutex_init(&job->mutex, NULL);
    if (error) { free(job); return error; }
    error = pthread_cond_init(&job->ready, NULL);
    if (error) {
        pthread_mutex_destroy(&job->mutex);
        free(job);
        return error;
    }
    job->refs = 1;
    snprintf(job->key, sizeof(job->key), "ashell-pane-%s", NSUUID.UUID.UUIDString.UTF8String);
    *result = job;
    return 0;
}

static int close_streams(pane_job *job) {
    int error = stop_input_relay(job);
#ifdef ASHELL_HOST_PANE
    AShellHostCompilerLease *lease = job->compiler_lease;
    if (lease) @synchronized (lease) {
        // Detach before unregister can wait or free the registration. A late
        // cancellation can no longer reach these streams or a future job.
        lease->_registration = NULL;
        if (lease->_cancelled && !error) error = ECANCELED;
    }
#endif
    ashell_unregister_owned_streams(&job->registration);
    for (int i = 0; i < 3; i++) {
        if (job->streams[i] && fclose(job->streams[i]) && !error) error = errno;
        job->streams[i] = NULL;
    }
    FILE **session[3] = {&job->session_in, &job->session_out, &job->session_err};
    for (int i = 0; i < 3; i++) {
        if (*session[i] && fclose(*session[i]) && !error) error = errno;
        *session[i] = NULL;
    }
    if (job->exec_tty && fclose(job->exec_tty) && !error) error = errno;
    job->exec_tty = NULL;
    if (job->secret_input && fclose(job->secret_input) && !error) error = errno;
    job->secret_input = NULL;
    return error;
}

static int socket_options(int fd) {
    int one = 1;
    if (setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one))) return errno;
    if (fcntl(fd, F_SETFD, FD_CLOEXEC)) return errno;
    return 0;
}

#ifdef ASHELL_HOST_PANE
// ios_system exports this in ios_error.h. It also checks the session's
// directory policy and updates its cwd without reopening a path by name.
extern int ios_fchdir(int fd);
#endif

static void *run_pane(void *cookie) {
    pane_job *job = cookie;
    @autoreleasepool {
        int nameLength;
        const char *name = ashell_worker_command_name(job->command, &nameLength);
        os_log_info(ashell_worker_log(), "Shell pane lifecycle: start key=%{public}s command=%{public}.*s cols=%u rows=%u",
            job->key, nameLength, name, job->cols, job->rows);
        // This runner is new: no parent session or TLS streams are switched or overwritten.
        ios_switchSession(job->key);
        ios_setContext(job->key);
        baseline_streams(job, job->streams[0]);
        ios_settty(job->streams[0]);
        // The relay owns reads from the socket; command input comes from its pipe.
        void (*setSplitCommandTTY)(FILE *, FILE *) = job->logical_terminal ? dlsym(RTLD_DEFAULT, "ios_setSplitCommandTTY") : NULL;
        if (setSplitCommandTTY) setSplitCommandTTY(job->streams[0], job->streams[1]);
        if (job->set_secret_input) job->set_secret_input(job->secret_input);
        thread_stdin = job->streams[0];
        thread_stdout = job->streams[1];
        thread_stderr = job->streams[2];
        thread_context = job->key;
        char observed[PATH_MAX];
        int error = 0;
        if (job->logical_terminal) {
            // The interactive command must not inherit ExtensionKit's blocked SIGHUP.
            sigset_t hangup;
            sigemptyset(&hangup);
            sigaddset(&hangup, SIGHUP);
            error = pthread_sigmask(SIG_UNBLOCK, &hangup, NULL);
        }
#ifdef ASHELL_HOST_PANE
        int compiler_previous_cwd = -1;
        struct stat compiler_directory;
        bool compiler_entered_cwd = false;
        if (job->start_registered) {
            ios_useNativeTTY(true);
            // The borrowed endpoints can be pipes. Keep a reader's exit from
            // delivering SIGPIPE to the app without changing shared fd flags.
            sigset_t broken_pipe;
            sigemptyset(&broken_pipe);
            sigaddset(&broken_pipe, SIGPIPE);
            error = pthread_sigmask(SIG_BLOCK, &broken_pipe, NULL);
            if (!error && fstat(job->indexed_grant.cwd, &compiler_directory)) error = errno;
            if (!error) {
                compiler_previous_cwd = open(".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
                if (compiler_previous_cwd < 0) error = errno;
                else if (ios_fchdir(job->indexed_grant.cwd)) error = errno;
                else compiler_entered_cwd = true;
            }
        } else
#endif
        if (!error) {
            struct stat wanted, actual;
            ios_setDirectoryURL([NSURL fileURLWithPath:@(job->cwd) isDirectory:YES]);
            // The stock setter has no error return; confirm its actual process directory.
            if (!getcwd(observed, sizeof(observed))) error = errno;
            else if (stat(job->cwd, &wanted) || stat(observed, &actual)) error = errno;
            else if (wanted.st_dev != actual.st_dev || wanted.st_ino != actual.st_ino) error = EACCES;
        }
        if (!error) {
            ios_setWindowSize((int)job->cols, (int)job->rows, job->key);
            pthread_mutex_lock(&job->mutex);
            if (job->admission == PANE_PARKED) {
                // ios_fork holds the PID mutex until command registration.
                job->initialized = 1;
                pthread_cond_broadcast(&job->ready);
                while (job->admission == PANE_PARKED) pthread_cond_wait(&job->ready, &job->mutex);
                if (job->admission == PANE_ABORTED) error = ECANCELED;
            }
            pthread_mutex_unlock(&job->mutex);
        }
        if (!error) {
            pid_t pid = ios_fork();
            // ios_fork allocates a private environment and holds stock pid_mtx until
            // command registration. Do not abort between allocation and ios_system.
            for (size_t i = 0; job->env && job->env[i]; i++) {
                char *equals = strchr(job->env[i], '=');
                *equals = 0;
                if (ios_setenv_pid(job->env[i], equals + 1, 1, pid)) error = EINVAL;
                *equals = '=';
            }
#ifndef ASHELL_HOST_PANE
            // Identify this worker's root by its reserved command PID. Setup
            // calls cannot consume it, and nested children have different PIDs.
            char root_pid[32];
            snprintf(root_pid, sizeof(root_pid), "%d", pid);
            if (ios_setenv_pid("ASHELL_WORKER_ROOT_PID", root_pid, 1, pid)) error = EINVAL;
            if (setenv("ASHELL_WORKER_ROOT_PID", root_pid, 1)) error = errno;
#endif
            pthread_mutex_lock(&job->mutex);
            job->initialized = 1;
            job->command_pid = pid;
            pthread_cond_signal(&job->ready);
            pthread_mutex_unlock(&job->mutex);
            os_log_info(ashell_worker_log(), "Shell pane lifecycle: ready key=%{public}s pid=%d pty=%d", job->key, pid, job->is_pty);
            atomic_store(&foreground_pane, job);
            if (job->start_registered) {
                atomic_store(&foreground_command_pid, pid);
                if (error) ios_system(NULL); // Settle the PID reservation without dispatch.
                else error = job->start_registered(job->command, job->registered_argv);
            } else {
                ios_system(job->command);
            }
            // ios_system may return before detached children finish when the app sets
            // joinMainThread=false. Stock wait understands allocated-but-not-started IDs.
            ios_waitpid(pid);
            ashell_wait_owned_streams(job->registration);
            atomic_store(&foreground_pane, NULL);
            if (job->start_registered) atomic_store(&foreground_command_pid, 0);
            job->status = ios_getCommandStatus();
            ios_releaseThreadId(pid);
        }
        pthread_mutex_lock(&job->mutex);
        if (setSplitCommandTTY) setSplitCommandTTY(NULL, NULL);
        // A parent can read to EOF before waitpid releases the receipt.
        // The command has stopped borrowing these descriptors.
        ashell_close_process_grant(&job->indexed_grant);
        int stream_error = close_streams(job);
        if (!error) error = stream_error;
        // Restore the process cwd before publishing completion.
#ifdef ASHELL_HOST_PANE
        if (job->start_registered) {
            if (compiler_previous_cwd >= 0) {
                struct stat current;
                // Other app sessions can change the process cwd while the compiler
                // runs. Preserve an observed change and reject the compiler result.
                // This check and fchdir are not atomic with external cwd changes.
                int restore_error = 0;
                if (compiler_entered_cwd && stat(".", &current)) restore_error = errno;
                else if (compiler_entered_cwd && (current.st_dev != compiler_directory.st_dev ||
                                                 current.st_ino != compiler_directory.st_ino)) restore_error = EBUSY;
                else if (compiler_entered_cwd && fchdir(compiler_previous_cwd)) restore_error = errno;
                if (!error) error = restore_error;
                close(compiler_previous_cwd);
            }
        } else
#endif
        {
            ios_setDirectoryURL([NSURL fileURLWithPath:@(job->previous_cwd) isDirectory:YES]);
            struct stat before, restored;
            if (!getcwd(observed, sizeof(observed))) {
                if (!error) error = errno;
            } else if (stat(job->previous_cwd, &before) || stat(observed, &restored)) {
                if (!error) error = errno;
            } else if (before.st_dev != restored.st_dev || before.st_ino != restored.st_ino) {
                if (!error) error = EIO;
            }
        }
        // Stock ios_closeSession removes its dictionary entry, but does not free stock
        // session allocations. Do not invent a private layout/free across the framework ABI.
        ios_closeSession(job->key);
        job->startup_error = job->initialized ? 0 : error;
        job->completion_error = error;
        job->initialized = 1;
        job->usage_available = getrusage(RUSAGE_SELF, &job->usage) == 0;
        if (job->completion_writer >= 0) {
            ashell_pane_completion record = {0};
            record.result = error ? -error : 1;
            record.status = job->status;
            record.usage_available = job->usage_available;
            if (record.usage_available) record.usage = job->usage;
            // A terminal report cannot be held up by an unread output stream.
            ssize_t sent;
            do { sent = send(job->completion_writer, &record, sizeof(record), MSG_DONTWAIT); }
            while (sent < 0 && errno == EINTR);
            close(job->completion_writer);
            job->completion_writer = -1;
        }
        job->done = 1;
        os_log_info(ashell_worker_log(), "Shell pane lifecycle: exit key=%{public}s status=%d error=%d", job->key, job->status, error);
        // Close the retained peer before announcing exit so output EOF is observable.
        if (job->peer_control >= 0) close(job->peer_control);
        job->peer_control = -1;
        atomic_store(&pane_in_flight, 0);
        pthread_cond_signal(&job->ready);
        pthread_mutex_unlock(&job->mutex);
    }
    drop_reference(job);
    return NULL;
}

int ashell_pane_spawn(const char *command, const char *cwd, unsigned cols,
                     unsigned rows, const char *const *envp, int *fd_out, void **job_out) {
    ashell_pane_options options = {.size = sizeof(options), .tty = 1};
    return ashell_pane_spawn_ex(command, cwd, cols, rows, envp, &options, fd_out, job_out);
}

typedef struct {
    const char *const *argv;
    const ashell_process_grant_slot *slots;
    size_t count;
    int cwd;
} indexed_preparation;

static int spawn_pane(const char *command, const char *cwd, unsigned cols, unsigned rows,
                      const char *const *envp, ashell_pane_options *options,
                      int *fd_out, void **job_out, pane_admission admission, const indexed_preparation *indexed) {
    if (fd_out) *fd_out = -1;
    if (job_out) *job_out = NULL;
    if (!options || options->size < offsetof(ashell_pane_options, secret_input_fd)) return EINVAL;
    options->stderr_fd = -1;
    int peer_err = -1;
    if (!fd_out || !job_out || !command || !*command || !cwd || cwd[0] != '/' ||
        !cols || cols > 9999 || !rows || rows > 9999) return EINVAL;
    @autoreleasepool {
        if (![@(command) length] || ![@(cwd) length]) return EILSEQ;
        if (strlen(cwd) >= PATH_MAX) return ENAMETOOLONG;
        struct stat directory;
        if (stat(cwd, &directory)) return errno;
        if (!S_ISDIR(directory.st_mode)) return ENOTDIR;
        // A Worker can enter the app home without being allowed to list it.
        // Leave directory reads to the command, just as chdir does.
        if (access(cwd, X_OK)) return errno;
        size_t env_count = 0;
        if (envp) for (; envp[env_count]; env_count++) {
            const char *equals = strchr(envp[env_count], '=');
            if (!equals || equals == envp[env_count]) return EINVAL;
            if (![@(envp[env_count]) length]) return EILSEQ;
        }
        int (*start_registered)(const char *, char *const []) = NULL;
        bool (*is_registered_root)(void) = NULL;
        size_t argc = 0;
        if (indexed) {
            if (!indexed->argv || !indexed->argv[0]) return EINVAL;
            for (; indexed->argv[argc]; argc++) {
                if (argc == 256) return E2BIG;
                if (![NSString stringWithUTF8String:indexed->argv[argc]]) return EILSEQ;
            }
            int (*check)(const char *) = dlsym(RTLD_DEFAULT, "ios_check_registered_worker_image");
            start_registered = dlsym(RTLD_DEFAULT, "ios_start_registered_worker_root");
            is_registered_root = dlsym(RTLD_DEFAULT, "ios_is_registered_worker_root");
            if (!check || !start_registered || !is_registered_root) return ENOTSUP;
            int error = check(command);
            if (error) return error;
        }
        int expected = 0;
        if (!atomic_compare_exchange_strong(&pane_in_flight, &expected, 1)) return EBUSY;
        int peer = -1, child = -1, err_child = -1;
        pane_job *job;
        int error = create_pane_job(&job);
        if (error) { atomic_store(&pane_in_flight, 0); return error; }
        job->admission = admission;
        job->cols = cols;
        job->rows = rows;
        job->command = strdup(command);
        job->cwd = strdup(cwd);
        job->previous_cwd = getcwd(NULL, 0);
        job->env = calloc(env_count + 1, sizeof(char *));
        error = ENOMEM;
        if (!job->command || !job->cwd || !job->env) goto failed;
        if (!job->previous_cwd) { error = errno; goto failed; }
        for (size_t i = 0; i < env_count; i++) {
            job->env[i] = strdup(envp[i]);
            if (!job->env[i]) goto failed;
        }
        if (indexed) {
            job->start_registered = start_registered;
            job->registered_argv = calloc(argc + 1, sizeof(*job->registered_argv));
            if (!job->registered_argv) goto failed;
            for (size_t i = 0; i < argc; i++) {
                job->registered_argv[i] = strdup(indexed->argv[i]);
                if (!job->registered_argv[i]) goto failed;
            }
            error = ashell_copy_exact_process_grant(indexed->slots, indexed->count, indexed->cwd, &job->indexed_grant);
            if (error) goto failed;
        }
        int fds[2];
        int wants_pty = 0;
        for (size_t i = 0; i < env_count; i++)
            if (!strcmp(envp[i], "ASHELL_IOS_PTY=1")) wants_pty = 1;
        if (wants_pty) {
            struct winsize size = {.ws_col = (unsigned short)cols, .ws_row = (unsigned short)rows};
            if (openpty(&fds[0], &fds[1], NULL, NULL, &size)) {
                error = errno;
                os_log_error(ashell_worker_log(), "Shell pane: openpty failed errno=%d (%{public}s)", error, strerror(error));
                if (error != EPERM) goto failed;
                // Sandboxed devices may deny PTYs. Keep the existing socket transport
                // explicit and let Dash print its non-TTY prompt; never claim PTY semantics.
                wants_pty = 0;
                for (size_t i = 0; i < env_count; i++)
                    if (!strcmp(job->env[i], "ASHELL_IOS_PTY=1"))
                        memcpy(job->env[i], "ASHELL_IOS_PTY=0", sizeof("ASHELL_IOS_PTY=0"));
                os_log_debug(ashell_worker_log(), "Shell pane: using socket transport; kernel PTY signals and ioctls unavailable");
            } else job->is_pty = 1;
        }
        if (!wants_pty && socketpair(AF_UNIX, SOCK_STREAM, 0, fds)) { error = errno; goto failed; }
        peer = fds[0];
        child = fds[1];
        if (job->is_pty) {
            struct termios settings;
            if (tcgetattr(child, &settings)) { error = errno; goto failed; }
            if (settings.c_cc[VEOF] == _POSIX_VDISABLE) { error = ENOTSUP; goto failed; }
            job->eof_key = settings.c_cc[VEOF];
            // Commands share an application process: never enable kernel process-group signals.
            settings.c_lflag &= ~ISIG;
            settings.c_iflag |= ICRNL;
            settings.c_oflag |= OPOST | ONLCR;
            error = tcsetattr(child, TCSANOW, &settings) ? errno : 0;
        } else {
            error = socket_options(peer);
            if (!error) error = socket_options(child);
        }
        if (error) goto failed;
        job->peer_control = dup(peer);
        if (job->peer_control < 0) { error = errno; goto failed; }
        error = job->is_pty ? (fcntl(job->peer_control, F_SETFD, FD_CLOEXEC) ? errno : 0) : socket_options(job->peer_control);
        if (!error && job->is_pty && fcntl(peer, F_SETFD, FD_CLOEXEC)) error = errno;
        if (error) goto failed;
        if (options->separate_stderr) {
            int pair[2];
            if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair)) { error = errno; goto failed; }
            peer_err = pair[0];
            err_child = pair[1];
            error = socket_options(peer_err);
            if (!error) error = socket_options(err_child);
            if (error) goto failed;
        }
        for (int i = 0; i < 3; i++) {
            int fd = i == 0 ? child : i == 2 && err_child >= 0 ? err_child : dup(fileno(job->streams[0]));
            if (fd < 0) { error = errno; goto failed; }
            if (i == 0) child = -1;
            if (i == 2) err_child = -1;
            job->streams[i] = fdopen(fd, i == 0 ? "r" : "w");
            if (!job->streams[i]) { error = errno; close(fd); goto failed; }
            if (fcntl(fd, F_SETFD, FD_CLOEXEC)) { error = errno; goto failed; }
            /* Match terminal stdout: libedit flushes each completed redraw. */
            int buffering = !job->is_pty && i == 1 ? _IOLBF : _IONBF;
            if (setvbuf(job->streams[i], NULL, buffering, 0)) { error = EIO; goto failed; }
        }
        int secretFd = ashell_pane_secret_input_fd(options);
        if (secretFd >= 0) {
            job->set_secret_input = dlsym(RTLD_DEFAULT, "ios_setSecretInput");
            if (!job->set_secret_input) { error = ENOTSUP; goto failed; }
            int ownedFd = fcntl(secretFd, F_DUPFD_CLOEXEC, 0);
            if (ownedFd < 0) { error = errno; goto failed; }
            job->secret_input = fdopen(ownedFd, "r");
            if (!job->secret_input) { error = errno; close(ownedFd); goto failed; }
            if (setvbuf(job->secret_input, NULL, _IONBF, 0)) { error = EIO; goto failed; }
        }
        if (!options->tty) {
            // ios_system sets ASHELL_IOS_STDIN_TTY=1 when only the output is redirected ("glow file | less"):
            // stdin stays the terminal. With /dev/null as stdin, that pipeline did not return after q.
            int stdin_tty = 0;
            for (size_t i = 0; i < env_count; i++)
                if (!strcmp(envp[i], "ASHELL_IOS_STDIN_TTY=1")) stdin_tty = 1;
            job->session_in = stdin_tty ? NULL : fopen("/dev/null", "r");
            job->session_out = fopen("/dev/null", "w");
            job->session_err = fopen("/dev/null", "w");
            if ((!job->session_in && !stdin_tty) || !job->session_out || !job->session_err) { error = errno; goto failed; }
        }
        job->logical_terminal = !indexed && admission == PANE_PARKED && options->tty && !options->separate_stderr && !job->is_pty;
        if (!job->is_pty) error = prepare_input_relay(job);
        if (!error) error = ashell_register_owned_streams(job->streams[0], job->streams[1], job->streams[2], &job->registration);
        if (error) goto failed;
        pthread_attr_t attributes;
        error = pthread_attr_init(&attributes);
        if (error) goto failed;
        error = pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED);
        pthread_t thread;
        job->refs = 2;
        if (!error) error = pthread_create(&thread, &attributes, run_pane, job);
        pthread_attr_destroy(&attributes);
        if (error) { job->refs = 1; goto failed; }
        pthread_mutex_lock(&job->mutex);
        while (!job->initialized) pthread_cond_wait(&job->ready, &job->mutex);
        error = job->startup_error;
        pthread_mutex_unlock(&job->mutex);
        if (error) { close(peer); if (peer_err >= 0) close(peer_err); drop_reference(job); return error; }
        *fd_out = peer;
        options->stderr_fd = peer_err;
        *job_out = job;
        return 0;
failed:
        if (child >= 0) close(child);
        if (err_child >= 0) close(err_child);
        close_streams(job);
        if (peer >= 0) close(peer);
        if (peer_err >= 0) close(peer_err);
        drop_reference(job);
        atomic_store(&pane_in_flight, 0);
        return error;
    }
}

int ashell_pane_spawn_ex(const char *command, const char *cwd, unsigned cols, unsigned rows,
                         const char *const *envp, ashell_pane_options *options,
                         int *fd_out, void **job_out) {
    return spawn_pane(command, cwd, cols, rows, envp, options, fd_out, job_out, PANE_IMMEDIATE, NULL);
}

#ifndef ASHELL_HOST_PANE
int ashell_worker_pane_prepare(const char *command, const char *cwd, unsigned cols,
                               unsigned rows, const char *const *envp, ashell_pane_options *options,
                               int *fd_out, void **job_out) {
    return spawn_pane(command, cwd, cols, rows, envp, options, fd_out, job_out, PANE_PARKED, NULL);
}

int ashell_worker_pane_prepare_indexed(const char *const *argv, const char *cwd, unsigned cols,
    unsigned rows, const char *const *envp, const ashell_process_grant_slot *slots, size_t count,
    int working_directory, void *state, void (*release_state)(void *), ashell_indexed_run run,
    bool wasi, ashell_pane_options *options, int *fd_out, void **job_out) {
    if (fd_out) *fd_out = -1;
    if (job_out) *job_out = NULL;
    if (!state || !release_state || !run) return EINVAL;
    indexed_preparation indexed = {argv, slots, count, working_directory};
    int error = spawn_pane("wasmkit-indexed-root", cwd, cols, rows, envp, options, fd_out, job_out, PANE_PARKED, &indexed);
    if (error) return error;
    // The parked runner cannot observe engine state before commit. The caller
    // has not received a pane handle yet, so it cannot commit or release it.
    pane_job *job = *job_out;
    pthread_mutex_lock(&job->mutex);
    job->indexed_state = state;
    job->release_indexed = release_state;
    job->run_indexed = run;
    job->indexed_wasi = wasi;
    pthread_mutex_unlock(&job->mutex);
    return 0;
}

int ashell_worker_pane_commit(void *handle) {
    return ashell_worker_pane_commit_reporting(handle, -1);
}

int ashell_worker_pane_commit_reporting(void *handle, int writer) {
    if (!handle) { if (writer >= 0) close(writer); return EINVAL; }
    pane_job *job = handle;
    pthread_mutex_lock(&job->mutex);
    int error = 0;
    switch (job->admission) {
        case PANE_PARKED:
            // Interactive roots commit after terminal registration. Tracked
            // children have a completion writer and keep their local relay.
            job->registered_terminal = job->logical_terminal && writer < 0;
            job->completion_writer = writer;
            writer = -1;
            job->admission = PANE_COMMITTED;
            pthread_cond_broadcast(&job->ready);
            break;
        case PANE_COMMITTED: break;
        case PANE_ABORTED: error = ECANCELED; break;
        case PANE_IMMEDIATE: error = EINVAL; break;
    }
    pthread_mutex_unlock(&job->mutex);
    if (writer >= 0) close(writer);
    return error;
}
#endif

int ashell_pane_poll(void *handle, int *status_out) {
    return ashell_pane_poll_usage(handle, status_out, NULL, NULL);
}

int ashell_pane_poll_usage(void *handle, int *status_out, struct rusage *usage_out, int *usage_available) {
    if (usage_available) *usage_available = 0;
    if (!handle || !status_out) return -EINVAL;
    pane_job *job = handle;
    pthread_mutex_lock(&job->mutex);
    int result = job->completion_error ? -job->completion_error : job->done;
    if (job->done) {
        *status_out = job->status;
        if (usage_out && job->usage_available) *usage_out = job->usage;
        if (usage_available) *usage_available = job->usage_available;
    }
    pthread_mutex_unlock(&job->mutex);
    return result;
}

#ifndef ASHELL_HOST_PANE
int ashell_worker_pane_copy_logical_terminal(void *handle, int *input, int *output) {
    *input = *output = -1;
    if (!handle) return ESRCH;
    pane_job *job = handle;
    pthread_mutex_lock(&job->mutex);
    int error = job->admission == PANE_PARKED && !job->done ? 0 : ESRCH;
    if (!error && !job->logical_terminal) error = ENOTTY;
    if (!error) {
        *input = fcntl(fileno(job->streams[0]), F_DUPFD_CLOEXEC, 0);
        if (*input < 0) error = errno;
        else {
            *output = fcntl(fileno(job->streams[1]), F_DUPFD_CLOEXEC, 0);
            if (*output < 0) {
                error = errno;
                close(*input);
                *input = -1;
            }
        }
    }
    pthread_mutex_unlock(&job->mutex);
    return error;
}
#endif

int ashell_pane_resize(void *handle, unsigned cols, unsigned rows) {
    if (!handle || !cols || cols > 9999 || !rows || rows > 9999) return EINVAL;
    pane_job *job = handle;
    pthread_mutex_lock(&job->mutex);
    int error = job->done ? ESRCH : 0;
    os_log_debug(ashell_worker_log(), "Shell pane lifecycle: resize key=%{public}s cols=%u rows=%u error=%d", job->key, cols, rows, error);
    if (!error && job->is_pty) {
        struct winsize size = {.ws_col = (unsigned short)cols, .ws_row = (unsigned short)rows};
        if (ioctl(job->peer_control, TIOCSWINSZ, &size)) error = errno;
    }
    if (!error) {
        job->cols = cols;
        job->rows = rows;
        ios_setWindowSize((int)cols, (int)rows, job->key);
        if (job->input_relay) {
            struct kevent event;
            EV_SET(&event, 1, EVFILT_USER, 0, NOTE_TRIGGER, 0, NULL);
            if (kevent(job->input_relay->editor_events, &event, 1, NULL, 0, NULL)) error = errno;
        }
    }
    pthread_mutex_unlock(&job->mutex);
    return error;
}

int ashell_pane_close_stdin(void *handle) {
    if (!handle) return EINVAL;
    pane_job *job = handle;
    pthread_mutex_lock(&job->mutex);
    int error = 0;
    if (!job->done && !job->input_closed) {
        if (job->is_pty) {
            // PTYs have no half-close. Request EOF through the terminal's configured key;
            // canonical readers and libedit handle it, arbitrary raw readers may not.
            // libedit temporarily disables VEOF in raw mode; retain the initial key
            // that its line editor binds, rather than injecting _POSIX_VDISABLE.
            unsigned char eof[2] = {job->eof_key, job->eof_key};
            size_t sent = 0;
            while (sent < sizeof(eof)) {
                ssize_t n = write(job->peer_control, eof + sent, sizeof(eof) - sent);
                if (n < 0 && errno == EINTR) continue;
                if (n <= 0) { error = n < 0 ? errno : EIO; break; }
                sent += (size_t)n;
            }
        } else if (shutdown(job->peer_control, SHUT_WR)) error = errno;
        if (!error) job->input_closed = 1;
    }
    pthread_mutex_unlock(&job->mutex);
    return error;
}

// The input relay calls this without job->mutex: run_pane holds that mutex
// while it joins the relay.
static int foreground_thread(pane_job *job, pthread_t *thread) {
    ios_switchSession(job->key);
    const char *name = ios_progname();
    if (!name || !strcmp(name, "dash") || !strcmp(name, "sh")) return ENOTSUP;
    int pid = atomic_load(&foreground_command_pid);
    *thread = pid > 0 ? ios_getThreadId(pid) : NULL;
    return !*thread || *thread == (pthread_t)-1 ? ESRCH : 0;
}

int ashell_pane_interrupt(void *handle) {
    if (!handle) return EINVAL;
    pane_job *job = handle;
    pthread_mutex_lock(&job->mutex);
    int error = job->done ? ESRCH : 0;
    pthread_t foreground = 0;
    struct termios settings;
    if (!error && job->is_pty) {
        if (tcgetattr(job->peer_control, &settings)) error = errno;
        // Raw readers (libedit, Codex, Helix) own their Ctrl-C binding.
        else if (!(settings.c_lflag & ICANON)) error = ENOTSUP;
    }
    if (!error) error = foreground_thread(job, &foreground);
    pthread_mutex_unlock(&job->mutex);
    if (error) return error;
    // Never cancel a shell waiter: cancellation of pthread_cond_wait can leave
    // the stock completion mutex locked. Raw TUIs already use the ETX path.
    return pthread_equal(foreground, pthread_self()) ? ESRCH : pthread_cancel(foreground);
}

int ashell_pane_hangup(void *handle) {
    if (!handle) return EINVAL;
    pane_job *job = handle;
    pthread_mutex_lock(&job->mutex);
    int error = job->done ? ESRCH : !job->logical_terminal ? ENOTTY : 0;
    pthread_t command = NULL;
    if (!error) {
        // Dash publishes the command it is waiting for; otherwise the root command reads the terminal.
        int pid = atomic_load(&foreground_command_pid);
        if (pid <= 0) pid = job->command_pid;
        command = pid > 0 ? ios_getThreadId(pid) : NULL;
        if (!command || command == (pthread_t)-1) error = ESRCH;
    }
    // Thread-directed, so a terminal read in the command returns EINTR. A process-directed
    // kill() may run the handler on another thread and leave the read blocked.
    if (!error) error = pthread_kill(command, SIGHUP);
    pthread_mutex_unlock(&job->mutex);
    return error;
}

int ashell_pane_cancel(void *handle) {
    if (!handle) return EINVAL;
    pane_job *job = handle;
    pthread_mutex_lock(&job->mutex);
    int error = 0;
    if (job->admission == PANE_PARKED) {
        job->admission = PANE_ABORTED;
        pthread_cond_broadcast(&job->ready);
    } else if (job->admission != PANE_ABORTED) error = job->done ? ESRCH : ENOTSUP;
    pthread_mutex_unlock(&job->mutex);
    return error;
}

void ashell_pane_release(void *handle) {
    if (!handle) return;
    if (ashell_pane_cancel(handle)) ashell_pane_close_stdin(handle);
    pane_job *job = handle;
    pthread_mutex_lock(&job->mutex);
    os_log_info(ashell_worker_log(), "Shell pane lifecycle: release key=%{public}s done=%d", job->key, job->done);
    // Do not keep a hidden reader alive after the consumer closes its own fd:
    // abandoned output must reach EPIPE, rather than filling an unread socket forever.
    if (job->peer_control >= 0) close(job->peer_control);
    job->peer_control = -1;
    pthread_mutex_unlock(&job->mutex);
    drop_reference(handle);
}
