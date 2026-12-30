#import "PaneWire.h"
#import "ios_system/ios_system.h"
#include "NativePane.h"
#include "TerminalAttributes.h"
#include "ProcessGrantWire.h"
#include "WorkerLog.h"
#include <unistd.h>
#include <stdlib.h>
#include <stdatomic.h>
#include <dirent.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <termios.h>
#include <locale.h>
#include <pthread.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <string.h>
#undef kill
#include <poll.h>
#include <sys/resource.h>
#include <sys/sysctl.h>

typedef struct {
    int (*prepare)(int, int, void **);
    void (*release)(void *);
    ashell_indexed_run resume;
} IndexedEngine;

static pthread_mutex_t guestJobLock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t guestJobResume = PTHREAD_COND_INITIALIZER;
static BOOL guestPauseRequested, guestParked;

__attribute__((used, visibility("default"))) void herdr_worker_guest_checkpoint(void) {
    int cancellation;
    pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, &cancellation);
    pthread_mutex_lock(&guestJobLock);
    while (guestPauseRequested) {
        guestParked = YES;
        pthread_cond_wait(&guestJobResume, &guestJobLock);
    }
    guestParked = NO;
    pthread_mutex_unlock(&guestJobLock);
    pthread_setcancelstate(cancellation, NULL);
}

__attribute__((used, visibility("default"))) void herdr_worker_guest_wait_readable(int fd) {
    int flags = fcntl(fd, F_GETFL);
    struct stat info;
    if (flags < 0 || (flags & O_NONBLOCK) || fstat(fd, &info) ||
        !(S_ISFIFO(info.st_mode) || S_ISSOCK(info.st_mode))) return;
    struct pollfd input = {.fd = fd, .events = POLLIN};
    do { herdr_worker_guest_checkpoint(); } while (poll(&input, 1, 50) == 0);
    herdr_worker_guest_checkpoint();
}

static BOOL resumeGuest(void) {
    pthread_mutex_lock(&guestJobLock);
    BOOL wasParked = guestParked;
    guestPauseRequested = guestParked = NO;
    pthread_cond_broadcast(&guestJobResume);
    pthread_mutex_unlock(&guestJobLock);
    return wasParked;
}

int ashell_worker_promote_command_input(FILE *input);

static void close_wasmkit_image(void *image) { dlclose(image); }

__attribute__((used, visibility("default"))) int ashell_run_foreground_wasmkit(int argc, char **argv) {
    void *image = dlopen("@rpath/WasmKitCommand.framework/WasmKitCommand", RTLD_NOW | RTLD_LOCAL | RTLD_FIRST);
    if (!image) return 126;
    int status = 126;
    pthread_cleanup_push(close_wasmkit_image, image);
    int (*run)(int, char **) = dlsym(image, "wasmkit");
    if (run) {
        // Promotion is optional. Before the swap the pipe remains in use;
        // after the swap the relay keeps serving the socket.
        (void)ashell_worker_promote_command_input(thread_stdin);
        status = run(argc, argv);
    }
    pthread_cleanup_pop(1);
    return status;
}

// ios_system dispatches the existing internal pane command. The parked pane
// associates the preflight state with the matching resume function.
__attribute__((used, visibility("default"))) int ashell_run_indexed_wasmkit(int argc, char **argv) {
    ashell_owned_process_grant *grant = NULL;
    ashell_indexed_run resume = NULL;
    void *state = ashell_worker_borrow_indexed(&grant, &resume);
    if (!state || !resume) return 126;
    ashell_process_descriptor records[ASHELL_PROCESS_DESCRIPTOR_LIMIT];
    const char *labels[ASHELL_PROCESS_DESCRIPTOR_LIMIT];
    for (size_t i = 0; i < grant->count; i++) {
        records[i] = grant->slots[i].descriptor;
        labels[i] = grant->slots[i].label;
    }
    int status = resume(argc, argv, state, records, labels, grant->count, grant->cwd);
    // A native exec already duplicated its streams. Keeping the fork snapshot
    // through the replacement command can keep its own pipe reader alive.
    ashell_close_process_grant(grant);
    return status;
}

static void register_indexed_root(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        replaceCommand(@"wasmkit-indexed-root", @"ashell_run_indexed_wasmkit", false);
    });
}

@interface NativeSpawnImage : NSObject
@property(nonatomic, copy) NSString *command;
@property(nonatomic, copy) NSArray<NSString *> *environment;
@end

@implementation NativeSpawnImage
@end

static void release_native_spawn(void *state) {
    CFRelease(state);
}

static int run_native_spawn(int argc, char **argv, void *state, const ashell_process_descriptor *records,
                            const char *const *labels, size_t count, int cwd) {
    NativeSpawnImage *image = (__bridge NativeSpawnImage *)state;
    NSArray<NSString *> *environment = image.environment;
    const char **envp = calloc(environment.count + 1, sizeof(*envp));
    int error = envp ? ashell_decode_native_spawn_environment(environment, envp) : ENOMEM;
    if (!error) {
        const int streams[] = {records[0].fd, records[1].fd, records[2].fd};
        // ios_system switches to the held directory and replaces the registered
        // root's argv, environment and streams after this entry returns.
        error = ashell_worker_stage_native_exec(image.command.UTF8String, argv, (char *const *)envp, streams, cwd);
    }
    free(envp);
    if (error) {
        os_log_error(ashell_worker_log(), "Native spawn exec failed: %{public}@ errno=%d", image.command, error);
        return 126;
    }
    return 0;
}

static IndexedEngine load_indexed_engine(void *framework, const char *prepare, const char *release, const char *resume) {
    IndexedEngine engine = {dlsym(framework, prepare), dlsym(framework, release), dlsym(framework, resume)};
    return engine.prepare && engine.release && engine.resume ? engine : (IndexedEngine){0};
}

static int bind_indexed_engine(BOOL directSpawn, int continuation, IndexedEngine *engine, BOOL *checkpointGuest) {
    BOOL isAOT = NO;
    if (!directSpawn) {
        struct stat info;
        if (fstat(continuation, &info) < 0) return errno;
        if (!S_ISREG(info.st_mode)) return ENOEXEC;
        char magic[4];
        ssize_t size;
        do { size = pread(continuation, magic, sizeof(magic), 0); } while (size < 0 && errno == EINTR);
        if (size < 0) return errno;
        if (size != (ssize_t)sizeof(magic)) return ENOEXEC;
        // The held file selects only a fork engine. Preflight still verifies
        // the full envelope, image digest, and rewind state before admission.
        isAOT = memcmp(magic, "ASA1", sizeof(magic)) == 0;
    }
    static dispatch_once_t once;
    static IndexedEngine wasmkit, aot, spawn;
    dispatch_once(&once, ^{
        void *framework = dlopen("@rpath/WasmKitCommand.framework/WasmKitCommand", RTLD_NOW | RTLD_LOCAL | RTLD_FIRST);
        if (!framework) return;
        wasmkit = load_indexed_engine(framework, "ashell_wasmkit_prepare_indexed_fork",
            "ashell_wasmkit_release_indexed_fork", "wasmkit_with_indexed_process_grant");
        aot = load_indexed_engine(framework, "ashell_wasm_aot_prepare_indexed_fork",
            "ashell_wasm_aot_release_indexed_fork", "wasm_aot_with_indexed_process_grant");
        spawn = load_indexed_engine(framework, "ashell_wasmkit_prepare_indexed_spawn",
            "ashell_wasmkit_release_indexed_spawn", "wasmkit_with_spawn_process_grant");
        if (!wasmkit.resume && !aot.resume && !spawn.resume) { dlclose(framework); return; }
    });
    *checkpointGuest = !isAOT;
    *engine = directSpawn ? spawn : (isAOT ? aot : wasmkit);
    return engine->resume ? 0 : ENOTSUP;
}

typedef int (^IndexedPanePreparation)(const char *, const char *const *, ashell_pane_options *, int *, void **, BOOL *);

static atomic_bool interactive_input;
__attribute__((used, visibility("default"))) void startInteractive(void) { atomic_store(&interactive_input, true); }
__attribute__((used, visibility("default"))) void stopInteractive(void) { atomic_store(&interactive_input, false); }
__attribute__((used, visibility("default"))) int storeInteractive(void) { return atomic_load(&interactive_input); }

// The stock host clear command calls its UIKit delegate. Workers clear through
// the terminal stream, just like an external terminal command.
__attribute__((used, visibility("default"))) int clear(int argc, char **argv) {
    if (!thread_stdout) return 1;
    return fputs("\033[H\033[2J", thread_stdout) == EOF || fflush(thread_stdout) == EOF ? 1 : 0;
}

static NSString *app_group_identifier(void) {
    NSBundle *app = [NSBundle bundleWithURL:NSBundle.mainBundle.bundleURL.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent];
    return [app objectForInfoDictionaryKey:@"AppGroupIdentifier"];
}

// Query the extension's real entitlement through Foundation. The containing
// app's existing metadata names the shared container; no path is manufactured.
__attribute__((used, visibility("default"))) int ashell_worker_has_shared_container(void) {
    NSString *group = app_group_identifier();
    return group.length && [[NSFileManager defaultManager] containerURLForSecurityApplicationGroupIdentifier:group] != nil;
}

static NSString *const workerBookmarkKey = @"ashellWorkerBookmarkNames";

// List the pane's startup snapshot. Only the app resolves and refreshes
// security-scoped bookmarks; listing a name does not grant access to its path.
__attribute__((used, visibility("default"))) int showmarks(int argc, char **argv) {
    NSDictionary<NSString *, NSString *> *names = [NSUserDefaults.standardUserDefaults dictionaryForKey:workerBookmarkKey];
    if (argc <= 1) {
        for (NSString *name in [names.allKeys sortedArrayUsingSelector:@selector(compare:)])
            fprintf(thread_stdout, "~%s: %s\n", name.UTF8String, names[name].UTF8String);
    } else {
        for (int i = 1; i < argc; i++) {
            if (!argv[i]) return 0;
            NSString *name = [NSString stringWithUTF8String:argv[i]];
            NSString *path = name ? names[name] : nil;
            if (path) {
                fprintf(thread_stdout, "~%s: %s\n", argv[i], path.UTF8String);
            } else {
                fprintf(thread_stderr, "%s: not found", argv[i]);
                if (i == 1) fprintf(thread_stderr, "Usage: %s (show all bookmarks) \n%s shortName (show bookmark for shortName)\n", argv[0], argv[0]);
            }
        }
    }
    return 0;
}

static int check_directory(NSURL *url) {
    DIR *directory = opendir(url.fileSystemRepresentation);
    if (!directory) return errno;
    return closedir(directory) == 0 ? 0 : errno;
}

static int check_documents_write(NSURL *documents, NSString *probe) {
    NSString *parent = probe.stringByDeletingLastPathComponent.stringByResolvingSymlinksInPath;
    if (![parent isEqualToString:documents.path.stringByResolvingSymlinksInPath] ||
        ![probe.lastPathComponent hasPrefix:@".ashell-pane-access."]) return EINVAL;
    int directory = open(probe.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (directory < 0) return errno;
    int fd = openat(directory, "capability", O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0) { int code = errno; close(directory); return code; }
    const char expected = 'H';
    char observed = 0;
    int code = 0;
    if (write(fd, &expected, 1) != 1) code = errno ? errno : EIO;
    else if (lseek(fd, 0, SEEK_SET) < 0) code = errno;
    else if (read(fd, &observed, 1) != 1) code = errno ? errno : EIO;
    else if (observed != expected) code = EIO;
    if (close(fd) && !code) code = errno;
    if (unlinkat(directory, "capability", 0) && !code) code = errno;
    if (close(directory) && !code) code = errno;
    return code;
}

static id<AShellSpawnBrokerWire> spawnBroker;

static int forward_host_compiler(id<AShellSpawnBrokerWire> broker, NSString *command,
                                 int argc, char **argv, int *status) {
    if (!broker) return ENOTSUP;
    if (argc <= 0 || !argv) return EINVAL;
    if (argc > 256) return E2BIG;

    NSMutableArray<NSString *> *arguments = [NSMutableArray arrayWithCapacity:(NSUInteger)argc];
    const size_t vectorLimit = 128 * 1024;
    size_t remaining = vectorLimit;
    for (int i = 0; i < argc; i++) {
        if (!argv[i]) return EINVAL;
        size_t length = strnlen(argv[i], remaining);
        if (length == remaining) return E2BIG;
        NSString *argument = ashell_process_string(argv[i], length);
        if (!argument) return EILSEQ;
        [arguments addObject:argument];
        remaining -= length + 1;
    }
    NSArray<NSString *> *env = @[];
    const char *profile = ios_getenv("ASHELL_POSIX_PROFILE");
    if (profile) {
        const size_t limit = vectorLimit - strlen("ASHELL_POSIX_PROFILE=");
        size_t length = strnlen(profile, limit);
        if (length == limit) return E2BIG;
        NSString *value = ashell_process_string(profile, length);
        if (!value) return EILSEQ;
        env = @[[@"ASHELL_POSIX_PROFILE=" stringByAppendingString:value]];
    }

    FILE *streams[] = {thread_stdin, thread_stdout, thread_stderr};
    ashell_process_grant_slot slots[] = {
        {{-1, 0, ASHELL_GRANT_ACCESS_EXPLICIT | ASHELL_GRANT_READ}, NULL},
        {{-1, 1, ASHELL_GRANT_ACCESS_EXPLICIT | ASHELL_GRANT_WRITE}, NULL},
        {{-1, 2, ASHELL_GRANT_ACCESS_EXPLICIT | ASHELL_GRANT_WRITE}, NULL},
    };
    for (int i = 0; i < 3; i++) {
        int fd = streams[i] ? fileno(streams[i]) : -1;
        if (fd < 0 || fcntl(fd, F_GETFD) < 0) return EBADF;
        slots[i].descriptor.fd = fd;
    }
    int cwd = open(".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (cwd < 0) return errno;
    NSData *descriptors = nil;
    NSArray<NSFileHandle *> *handles = nil;
    int error = ashell_encode_exact_process_grant(slots, 3, cwd, &descriptors, &handles);
    close(cwd);
    if (error) return error;

    __block int result = EPIPE, exitStatus = 0;
    @try {
        [broker runHostCompilerV1:command arguments:arguments descriptors:descriptors handles:handles env:env
                            reply:^(int code, int value) { result = code; exitStatus = value; }];
    } @finally {
        for (NSFileHandle *handle in handles) [handle closeAndReturnError:NULL];
    }
    *status = exitStatus;
    return result;
}

static int run_host_compiler(NSString *command, int argc, char **argv) {
    @autoreleasepool {
        int status = 0;
        int error = forward_host_compiler(spawnBroker, command, argc, argv, &status);
        if (!error) return status;
        if (thread_stderr) fprintf(thread_stderr, "%s: host compiler: %s\n", command.UTF8String, strerror(error));
        return 125;
    }
}

__attribute__((used, visibility("default"))) int ashell_worker_cc(int argc, char **argv) {
    return run_host_compiler(@"cc", argc, argv);
}

__attribute__((used, visibility("default"))) int ashell_worker_clang(int argc, char **argv) {
    return run_host_compiler(@"clang", argc, argv);
}

__attribute__((used, visibility("default")))
int ashell_worker_view(int argc, char **argv) {
    if (argc != 2) { fprintf(thread_stderr, "usage: view file\n"); return 1; }
    int fd = open(argv[1], O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) { fprintf(thread_stderr, "view: %s\n", strerror(errno)); return 1; }
    NSFileHandle *file = [[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:YES];
    __block int error = EPIPE;
    [spawnBroker previewFileV1:file reply:^(int status) { error = status; }];
    [file closeAndReturnError:NULL];
    if (error) fprintf(thread_stderr, "view: %s\n", strerror(error));
    return error ? 1 : 0;
}

__attribute__((used, visibility("default")))
int ashell_worker_native_terminal_control(int fd, int operation, int value, struct termios *attributes) {
    id<AShellSpawnBrokerWire> broker = spawnBroker;
    if (!broker) return -ENOTTY;
    struct stat info;
    if (fstat(fd, &info)) return -errno;
    if (!S_ISFIFO(info.st_mode) && !S_ISSOCK(info.st_mode)) return -ENOTTY;
    if ((operation == AShellTTYGetAttributes || operation == AShellTTYSetAttributes) && !attributes) return -EFAULT;
    int duplicate = fcntl(fd, F_DUPFD_CLOEXEC, 0);
    if (duplicate < 0) return -errno;
    NSFileHandle *descriptor = [[NSFileHandle alloc] initWithFileDescriptor:duplicate closeOnDealloc:YES];
    NSData *input = operation == AShellTTYSetAttributes ? [NSData dataWithBytes:attributes length:sizeof(*attributes)] : [NSData data];
    __block int result = -EPIPE;
    [broker streamTerminalV1:descriptor operation:operation value:value attributes:input reply:^(int status, NSData *output) {
        result = status;
        if (!status && operation == AShellTTYGetAttributes) {
            if (output.length != sizeof(*attributes)) result = -EPROTO;
            else [output getBytes:attributes length:sizeof(*attributes)];
        }
    }];
    [descriptor closeAndReturnError:NULL];
    return result;
}

__attribute__((used, visibility("default")))
int ashell_worker_command_terminal_control(int operation, int value, struct termios *attributes) {
    // Command input can be a relay, pipe, or file. Send only a live terminal
    // output to the existing broker check; never grant authority to input.
    FILE *outputs[] = {thread_stdout, thread_stderr};
    for (size_t i = 0; i < sizeof(outputs) / sizeof(*outputs); i++) {
        if (!outputs[i]) continue;
        int fd = fileno(outputs[i]);
        if (fd < 0) continue;
        int result = ashell_worker_native_terminal_control(fd, operation, value, attributes);
        if (result != -ENOTTY) return result;
    }
    return -ENOTTY;
}

__attribute__((used, visibility("default")))
int herdr_worker_open_null_device(int access, int *opened) {
    if (!opened) return EINVAL;
    *opened = -1;
    @autoreleasepool {
        id<AShellSpawnBrokerWire> broker = spawnBroker;
        if (!broker) return ENOTSUP;
        __block int error = EPIPE;
        __block int fd = -1;
        [broker openNullDeviceV1:access reply:^(int status, NSFileHandle *file) {
            error = status;
            if (status) return;
            if (!file) { error = EPROTO; return; }
            fd = fcntl(file.fileDescriptor, F_DUPFD_CLOEXEC, 0);
            if (fd < 0) error = errno;
        }];
        *opened = fd;
        return error;
    }
}

__attribute__((used, visibility("default"))) int ashell_worker_process_control(int operation, int target, int value) {
    if (operation == AShellProcessSignalPoll) return ashell_worker_poll_guest_signals(target, value);
    @autoreleasepool {
        id<AShellSpawnBrokerWire> broker = spawnBroker;
        if (!broker) return -ENOTSUP;
        __block int result = -EPIPE;
        [broker processControlV1:operation target:target value:value reply:^(int status) { result = status; }];
        return result;
    }
}

__attribute__((used, visibility("default"))) int ashell_worker_foreground_group(int operation, uint64_t device, int group) {
    @autoreleasepool {
        id<AShellSpawnBrokerWire> broker = spawnBroker;
        if (!broker) return -ENOTSUP;
        __block int result = -EPIPE;
        [broker foregroundGroupV1:operation device:device group:group reply:^(int status) { result = status; }];
        return result;
    }
}

// The guest uses a fixed wire layout, while the broker transports Darwin termios.
__attribute__((used, visibility("default")))
int ashell_process_tty_v1(int fd, int operation, int value, void *wire) {
    if (operation < AShellTTYGetAttributes || operation > AShellTTYSetGroup) return -EINVAL;
    uint64_t device = 0;
    int status = ashell_terminal_attributes(fd, operation, value, wire, &device);
    if (status != -ENOTTY) {
        if (status || operation < AShellTTYGetGroup) return status;
        return ashell_worker_foreground_group(operation, device, value);
    }
    if (operation < AShellTTYGetGroup && !wire) return -EFAULT;
    struct termios attrs = {0};
    if (operation == AShellTTYSetAttributes) {
        status = ashell_termios_decode(wire, &attrs);
        if (status) return status;
    }
    status = ashell_worker_native_terminal_control(fd, operation, value, &attrs);
    if (!status && operation == AShellTTYGetAttributes) ashell_termios_encode(&attrs, wire);
    return status;
}

// The host owns bookmark names; return a copy for the prompt renderer to free.
__attribute__((used, visibility("default"))) char *ashell_bookmarked_directory(const char *path) {
    if (!spawnBroker || !path) return NULL;
    __block NSString *display = nil;
    [spawnBroker bookmarkedDirectory:@(path) reply:^(NSString *value) { display = value; }];
    return display ? strdup(display.UTF8String) : NULL;
}
#include "IndexedForkSender.h"

__attribute__((used, visibility("default"))) int ashell_worker_submit_indexed_fork(
        const char *const *argv, const char *cwd, const char *const *envp,
        const ashell_process_grant_slot *slots, size_t count, int directory,
        int image, int continuation, void **job, int *pid) {
    return submit_indexed_child(spawnBroker, NO, nil, argv, cwd, envp, slots, count, directory, image, continuation, NULL, job, pid);
}

__attribute__((used, visibility("default"))) int ashell_worker_submit_indexed_spawn(
        const char *const *argv, const char *cwd, const char *const *envp,
        const ashell_process_grant_slot *slots, size_t count, int directory,
        int image, void **job, int *pid) {
    return submit_indexed_child(spawnBroker, YES, nil, argv, cwd, envp, slots, count, directory, image, -1, NULL, job, pid);
}

__attribute__((used, visibility("default"))) int ashell_worker_submit_indexed_spawn_with_setup(
        const char *const *argv, const char *cwd, const char *const *envp,
        const ashell_process_grant_slot *slots, size_t count, int directory,
        int image, const uint32_t setup[6], void **job, int *pid) {
    if (!setup) {
        if (job) *job = NULL;
        if (pid) *pid = 0;
        return EINVAL;
    }
    return submit_indexed_child(spawnBroker, YES, nil, argv, cwd, envp, slots, count, directory, image, -1, setup, job, pid);
}

__attribute__((used, visibility("default"))) int ashell_wasi_spawn_stock(
        const char *path, int cwd, const char *const *argv, const char *const *envp,
        const int streams[3], void **job, int *pid) {
    return submit_native_stock(spawnBroker, path, cwd, ashell_worker_native_root(), argv, envp, streams, job, pid);
}

__attribute__((used, visibility("default"))) int ashell_worker_poll_indexed_fork(void *job, int *status) {
    return poll_indexed_fork(job, status);
}

__attribute__((used, visibility("default"))) int ashell_worker_reap_indexed_fork(void *job, int *status) {
    return reap_indexed_fork(job, status);
}

__attribute__((used, visibility("default"))) void ashell_worker_release_indexed_fork(void *job) {
    release_indexed_fork(job);
}

static int broker_spawn(BOOL host, const char *command, const char *cwd, unsigned cols, unsigned rows, const char *const *envp, ashell_pane_options *options, int *fd_out, void **job_out) {
    if (fd_out) *fd_out = -1;
    if (job_out) *job_out = NULL;
    if (!options || options->size < offsetof(ashell_pane_options, secret_input_fd)) return EINVAL;
    options->stderr_fd = -1;
    if (!command || !*command || !cwd || cwd[0] != '/' || !cols || cols > 9999 || !rows || rows > 9999 || !fd_out || !job_out) return EINVAL;
    if (!spawnBroker) return ENOTSUP;
    NSMutableArray *env = [NSMutableArray new];
    for (size_t i = 0; envp && envp[i]; i++) [env addObject:@(envp[i])];
    BrokerRemoteChild *child = [BrokerRemoteChild new];
    child.broker = spawnBroker;
    __block int error = EPIPE;
    void (^reply)(int, NSString *, NSFileHandle *, NSFileHandle *) = ^(int code, NSString *token, NSFileHandle *output, NSFileHandle *errors) {
        error = code;
        if (error) return;
        child.token = token;
        child.output = output;
        child.errors = errors;
        if (!token || !output || (options->separate_stderr && !errors)) { error = EPROTO; return; }
        *fd_out = dup(output.fileDescriptor);
        if (*fd_out < 0) { error = errno; return; }
        if (fcntl(*fd_out, F_SETFD, FD_CLOEXEC)) { error = errno; close(*fd_out); *fd_out = -1; return; }
        if (errors) {
            options->stderr_fd = dup(errors.fileDescriptor);
            if (options->stderr_fd < 0) error = errno;
            else if (fcntl(options->stderr_fd, F_SETFD, FD_CLOEXEC)) {
                error = errno;
                close(options->stderr_fd);
                options->stderr_fd = -1;
            }
            if (error) { close(*fd_out); *fd_out = -1; }
        }
    };
    if (host) [child.broker spawnHostChild:@(command) cwd:@(cwd) env:env cols:cols rows:rows tty:options->tty != 0 separateStderr:options->separate_stderr != 0 reply:reply];
    else {
        int secretFd = ashell_pane_secret_input_fd(options);
        NSFileHandle *secretInput = secretFd < 0 ? nil : [[NSFileHandle alloc] initWithFileDescriptor:secretFd closeOnDealloc:NO];
        [child.broker spawnChild:@(command) cwd:@(cwd) env:env cols:cols rows:rows tty:options->tty != 0 separateStderr:options->separate_stderr != 0 secretInput:secretInput reply:reply];
    }
    if (error) return error;
    *job_out = (__bridge_retained void *)child;
    return 0;
}
__attribute__((used, visibility("default"))) int ashell_worker_spawn_ex(const char *command, const char *cwd, unsigned cols, unsigned rows, const char *const *envp, ashell_pane_options *options, int *fd_out, void **job_out) {
    return broker_spawn(NO, command, cwd, cols, rows, envp, options, fd_out, job_out);
}
__attribute__((used, visibility("default"))) int ashell_worker_host_spawn_ex(const char *command, const char *cwd, unsigned cols, unsigned rows, const char *const *envp, ashell_pane_options *options, int *fd_out, void **job_out) {
    return broker_spawn(YES, command, cwd, cols, rows, envp, options, fd_out, job_out);
}
__attribute__((used, visibility("default"))) int ashell_worker_poll_usage(void *handle, int *status, struct rusage *usage_out, int *usage_available) {
    if (usage_available) *usage_available = 0;
    if (!handle || !status) return -EINVAL;
    BrokerRemoteChild *child = (__bridge BrokerRemoteChild *)handle;
    struct pollfd fd = { child.output.fileDescriptor, POLLIN, 0 };
    if (poll(&fd, 1, 0) < 0) return errno == EINTR ? 0 : -errno;
    if (fd.revents & POLLNVAL) return -EBADF;
    if (!(fd.revents & (POLLHUP | POLLERR))) return 0;
    __block int result = -EPIPE;
    [child.broker pollChildUsage:child.token reply:^(int value, int code, NSData *usage) {
        result = value;
        if (value == 1) *status = code;
        if (value == 1 && usage.length == sizeof(struct rusage)) {
            if (usage_out) memcpy(usage_out, usage.bytes, sizeof(struct rusage));
            if (usage_available) *usage_available = 1;
        }
    }];
    return result;
}
__attribute__((used, visibility("default"))) int ashell_worker_poll(void *handle, int *status) {
    return ashell_worker_poll_usage(handle, status, NULL, NULL);
}
__attribute__((used, visibility("default"))) int ashell_worker_close_stdin(void *handle) {
    if (!handle) return EINVAL;
    BrokerRemoteChild *child = (__bridge BrokerRemoteChild *)handle;
    __block int result = EPIPE;
    [child.broker closeChildInput:child.token reply:^(int code) { result = code; }];
    return result;
}
__attribute__((used, visibility("default"))) int ashell_worker_cancel(void *handle) {
    if (!handle) return EINVAL;
    BrokerRemoteChild *child = (__bridge BrokerRemoteChild *)handle;
    __block int result = EPIPE;
    [child.broker cancelChild:child.token reply:^(int code) { result = code; }];
    return result;
}
__attribute__((used, visibility("default"))) void ashell_worker_release(void *handle) {
    BrokerRemoteChild *child = (__bridge_transfer BrokerRemoteChild *)handle;
    (void)child;
}

// Host children use the same broker tokens and stream ownership as extension children.
__attribute__((used, visibility("default"))) int ashell_worker_host_poll(void *job, int *status) { return ashell_worker_poll(job, status); }
__attribute__((used, visibility("default"))) int ashell_worker_host_poll_usage(void *job, int *status, struct rusage *usage, int *available) { return ashell_worker_poll_usage(job, status, usage, available); }
__attribute__((used, visibility("default"))) int ashell_worker_host_close_stdin(void *job) { return ashell_worker_close_stdin(job); }
__attribute__((used, visibility("default"))) int ashell_worker_host_cancel(void *job) { return ashell_worker_cancel(job); }
__attribute__((used, visibility("default"))) void ashell_worker_host_release(void *job) { ashell_worker_release(job); }
__attribute__((used, visibility("default"))) int ashell_worker_host_resize(void *job, unsigned cols, unsigned rows) {
    if (!job) return EINVAL;
    BrokerRemoteChild *child = (__bridge BrokerRemoteChild *)job;
    __block int result = EPIPE;
    [child.broker resizeChild:child.token cols:cols rows:rows reply:^(int code) { result = code; }];
    return result;
}
__attribute__((used, visibility("default"))) int ashell_worker_host_interrupt(void *job) {
    if (!job) return EINVAL;
    BrokerRemoteChild *child = (__bridge BrokerRemoteChild *)job;
    __block int result = EPIPE;
    [child.broker interruptChild:child.token reply:^(int code) { result = code; }];
    return result;
}

__attribute__((used, visibility("default"))) int ashell_worker_resize(void *job, unsigned cols, unsigned rows) { return ashell_worker_host_resize(job, cols, rows); }
__attribute__((used, visibility("default"))) int ashell_worker_interrupt(void *job) { return ashell_worker_host_interrupt(job); }

// Foundation and ios_system may spell the same host path with or without /private.
static NSString *worker_container_path(NSString *path) {
    return [path hasPrefix:@"/private/var/"] ? [path substringFromIndex:8] : path;
}

static void worker_storage_environment(NSMutableArray<NSString *> *environment, NSURL *documentsURL) {
    // The worker has a write grant for Documents, not the host's Library.
    // Replace only the built-in defaults; keep distinct inherited overrides.
    NSString *library = [documentsURL.URLByDeletingLastPathComponent.path stringByAppendingPathComponent:@"Library"];
    NSArray<NSArray<NSString *> *> *paths = @[
        @[@"XDG_CONFIG_HOME", @"Preferences", @".config"],
        @[@"XDG_DATA_HOME", @"", @".local/share"],
        @[@"XDG_STATE_HOME", @"", @".local/state"],
        @[@"XDG_CACHE_HOME", @"Caches", @".cache"],
        @[@"PYTHONPYCACHEPREFIX", @"__pycache__", @".cache/python"],
    ];
    for (NSArray<NSString *> *path in paths) {
        NSString *prefix = [path[0] stringByAppendingString:@"="];
        NSString *stock = worker_container_path(path[1].length ? [library stringByAppendingPathComponent:path[1]] : library);
        NSString *directory = [documentsURL.path stringByAppendingPathComponent:path[2]];
        NSString *replacement = [prefix stringByAppendingString:directory];
        BOOL inherited = NO;
        for (NSUInteger i = 0; i < environment.count; i++) {
            NSString *entry = environment[i];
            if (![entry hasPrefix:prefix]) continue;
            inherited = YES;
            NSString *value = worker_container_path([entry substringFromIndex:prefix.length]);
            if ([value isEqualToString:stock]) environment[i] = replacement;
        }
        if (!inherited) [environment addObject:replacement];
        // nnn opens the config directory before creating its own subdirectory.
        // Leave custom paths and commands that can run without it alone.
        if ([path[0] isEqualToString:@"XDG_CONFIG_HOME"] && [environment containsObject:replacement] &&
            mkdir(directory.fileSystemRepresentation, 0700) != 0 && errno != EEXIST)
            os_log_debug(ashell_worker_log(), "Cannot create worker config directory: %d", errno);
    }
    // Neovim runs inside the app and exports its default log path under Library;
    // drop that value so a worker's Neovim logs under the remapped XDG_STATE_HOME.
    NSString *log = worker_container_path([library stringByAppendingPathComponent:@"nvim/nvim.log"]);
    for (NSUInteger i = environment.count; i > 0; i--) {
        NSString *entry = environment[i - 1];
        if ([entry hasPrefix:@"NVIM_LOG_FILE="] && [worker_container_path([entry substringFromIndex:14]) isEqualToString:log])
            [environment removeObjectAtIndex:i - 1];
    }
}

@interface PaneService : NSObject <AShellPaneWire>
@end

static BOOL paneCommandRunning(void *pane) {
    int status;
    return ashell_pane_poll(pane, &status) == 0;
}

// ASHELL_WORKER_WAIT_DEBUGGER=1 holds every new worker before its pane setup,
// any other value only a worker whose command is that name, so a debugger
// can attach by the logged PID before spawn: sets the pane up and run_pane
// runs. The host waits for the spawn reply without a deadline; the cap keeps
// a forgotten variable from hanging the pane.
static const int debuggerWaitSeconds = 120;

static BOOL being_debugged(void) {
    struct kinfo_proc info;
    size_t size = sizeof(info);
    int name[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    return sysctl(name, 4, &info, &size, NULL, 0) == 0 && (info.kp_proc.p_flag & P_TRACED);
}

static void wait_for_debugger(NSString *command, NSArray<NSString *> *env) {
    NSString *const prefix = @"ASHELL_WORKER_WAIT_DEBUGGER=";
    const char *wanted = NULL;
    for (NSString *value in env)
        if ([value hasPrefix:prefix]) wanted = [value substringFromIndex:prefix.length].UTF8String;
    if (!wanted || !*wanted) return;
    int length;
    const char *name = ashell_worker_command_name(command.UTF8String, &length);
    if (strcmp(wanted, "1") && (strlen(wanted) != (size_t)length || strncmp(wanted, name, length))) return;
    os_log_error(ashell_worker_log(), "Shell worker waiting for debugger: identity=%{public}@ pid=%d command=%{public}.*s timeout_s=%d",
        NSBundle.mainBundle.bundleIdentifier, getpid(), length, name, debuggerWaitSeconds);
    for (int tick = 0; tick < debuggerWaitSeconds * 10; tick++) {
        if (being_debugged()) {
            os_log_info(ashell_worker_log(), "Shell worker debugger attached: pid=%d", getpid());
            return;
        }
        usleep(100000);
    }
    os_log_error(ashell_worker_log(), "Shell worker debugger wait timed out: pid=%d timeout_s=%d", getpid(), debuggerWaitSeconds);
}

@implementation PaneService {
    void *_pane;
    NSUUID *_request;
    __weak NSXPCConnection *_requestConnection;
    BOOL _indexedGuest, _guestCommitted, _interactivePrepared, _logicalTerminal;
    NSMutableArray<NSURL *> *_directories;
}
- (void)spawn:(NSString *)command cwd:(NSData *)cwd home:(NSData *)home documents:(NSData *)documents bookmarks:(NSArray<NSData *> *)bookmarks probe:(NSString *)probe env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separateStderr secretInput:(NSFileHandle *)secretInput stockSSH:(BOOL)stockSSH reply:(void (^)(int, NSFileHandle *, NSFileHandle *, int))reply {
    [self startPane:nil command:command cwd:cwd home:home documents:documents bookmarks:bookmarks probe:probe env:env cols:cols rows:rows tty:tty separateStderr:separateStderr secretInput:secretInput stockSSH:stockSSH indexed:nil reply:reply];
}
- (void)preparePaneV1:(NSUUID *)request command:(NSString *)command cwd:(NSData *)cwd home:(NSData *)home documents:(NSData *)documents bookmarks:(NSArray<NSData *> *)bookmarks probe:(NSString *)probe env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separateStderr stockSSH:(BOOL)stockSSH reply:(void (^)(int, NSFileHandle *, NSFileHandle *, int))reply {
    if (!request) { reply(EINVAL, nil, nil, getpid()); return; }
    [self startPane:request command:command cwd:cwd home:home documents:documents bookmarks:bookmarks probe:probe env:env cols:cols rows:rows tty:tty separateStderr:separateStderr secretInput:nil stockSSH:stockSSH indexed:nil reply:reply];
}
- (void)prepareIndexedWasmKitV1:(NSUUID *)request arguments:(NSArray<NSString *> *)arguments descriptors:(NSData *)descriptors handles:(NSArray<NSFileHandle *> *)handles image:(NSFileHandle *)image continuation:(NSFileHandle *)continuation cwd:(NSData *)cwd home:(NSData *)home documents:(NSData *)documents bookmarks:(NSArray<NSData *> *)bookmarks probe:(NSString *)probe env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separateStderr reply:(void (^)(int, NSFileHandle *, NSFileHandle *, int))reply {
    [self prepareIndexedPane:request arguments:arguments descriptors:descriptors handles:handles image:image continuation:continuation spawn:NO cwd:cwd home:home documents:documents bookmarks:bookmarks probe:probe env:env cols:cols rows:rows tty:tty separateStderr:separateStderr reply:reply];
}
- (void)prepareIndexedSpawnPaneV1:(NSUUID *)request arguments:(NSArray<NSString *> *)arguments descriptors:(NSData *)descriptors handles:(NSArray<NSFileHandle *> *)handles image:(NSFileHandle *)image cwd:(NSData *)cwd home:(NSData *)home documents:(NSData *)documents bookmarks:(NSArray<NSData *> *)bookmarks probe:(NSString *)probe env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separateStderr reply:(void (^)(int, NSFileHandle *, NSFileHandle *, int))reply {
    [self prepareIndexedPane:request arguments:arguments descriptors:descriptors handles:handles image:image continuation:nil spawn:YES cwd:cwd home:home documents:documents bookmarks:bookmarks probe:probe env:env cols:cols rows:rows tty:tty separateStderr:separateStderr reply:reply];
}
- (void)prepareNativeSpawnPaneV1:(NSUUID *)request command:(NSString *)command arguments:(NSArray<NSString *> *)arguments descriptors:(NSData *)descriptors handles:(NSArray<NSFileHandle *> *)handles cwd:(NSData *)cwd home:(NSData *)home documents:(NSData *)documents bookmarks:(NSArray<NSData *> *)bookmarks probe:(NSString *)probe env:(NSArray<NSString *> *)env reply:(void (^)(int, NSFileHandle *, NSFileHandle *, int))reply {
    if (!request || !arguments.count) { reply(EINVAL, nil, nil, getpid()); return; }
    NSString *name = ashell_stock_command_name(command.UTF8String);
    if (!name || ![name isEqualToString:command]) { reply(ENOENT, nil, nil, getpid()); return; }
    if (env.count > ASHELL_NATIVE_SPAWN_ENV_ENTRY_LIMIT) { reply(E2BIG, nil, nil, getpid()); return; }
    const char **guestEnv = calloc(env.count + 1, sizeof(*guestEnv));
    if (!guestEnv) { reply(ENOMEM, nil, nil, getpid()); return; }
    int validation = ashell_decode_native_spawn_environment(env, guestEnv);
    AShellProcessWindow window = ashell_process_window(validation ? NULL : guestEnv);
    free(guestEnv);
    if (validation) { reply(validation, nil, nil, getpid()); return; }
    [self startPane:request command:command cwd:cwd home:home documents:documents bookmarks:bookmarks probe:probe env:@[] cols:window.columns rows:window.rows tty:NO separateStderr:NO secretInput:nil stockSSH:NO indexed:^int(const char *path, const char *const *environment, ashell_pane_options *options, int *fd, void **pane, BOOL *checkpointGuest) {
        *checkpointGuest = NO;
        ashell_process_grant_slot slots[ASHELL_PROCESS_DESCRIPTOR_LIMIT];
        size_t count;
        int workingDirectory;
        int error = ashell_decode_native_spawn_grant(descriptors, handles, slots, &count, &workingDirectory);
        if (error) return error;
        struct stat held, resolved;
        if (fstat(workingDirectory, &held) || stat(path, &resolved)) return errno;
        if (!S_ISDIR(held.st_mode)) return ENOTDIR;
        if (held.st_dev != resolved.st_dev || held.st_ino != resolved.st_ino) return ESTALE;
        int (*check)(const char *) = dlsym(RTLD_DEFAULT, "ios_check_registered_worker_image");
        if (!check || !dlsym(RTLD_DEFAULT, "ios_stage_registered_worker_exec")) return ENOTSUP;
        error = check(name.UTF8String);
        // The check resolves MAIN and SELF. Framework-backed images are
        // validated by ios_system against the packaged catalog during exec.
        if (error && error != ENOTSUP) return error;
        const char *nativeArgv[257];
        error = decode_process_vector(arguments, NO, nativeArgv);
        if (error) return error;
        NativeSpawnImage *image = [NativeSpawnImage new];
        image.command = name;
        image.environment = env;
        void *state = (__bridge_retained void *)image;
        register_indexed_root();
        error = ashell_worker_pane_prepare_indexed(nativeArgv, path, window.columns, window.rows, environment, slots, count,
            workingDirectory, state, release_native_spawn, run_native_spawn, false, options, fd, pane);
        if (error) release_native_spawn(state);
        return error;
    } reply:reply];
}

- (void)prepareIndexedPane:(NSUUID *)request arguments:(NSArray<NSString *> *)arguments descriptors:(NSData *)descriptors handles:(NSArray<NSFileHandle *> *)handles image:(NSFileHandle *)image continuation:(NSFileHandle *)continuation spawn:(BOOL)spawn cwd:(NSData *)cwd home:(NSData *)home documents:(NSData *)documents bookmarks:(NSArray<NSData *> *)bookmarks probe:(NSString *)probe env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separateStderr reply:(void (^)(int, NSFileHandle *, NSFileHandle *, int))reply {
    if (!request || !image || (!spawn && !continuation) || arguments.count < 2) { reply(EINVAL, nil, nil, getpid()); return; }
    if (arguments.count > 256) { reply(E2BIG, nil, nil, getpid()); return; }
    [self startPane:request command:@"wasmkit-indexed-root" cwd:cwd home:home documents:documents bookmarks:bookmarks probe:probe env:env cols:cols rows:rows tty:tty separateStderr:separateStderr secretInput:nil stockSSH:NO indexed:^int(const char *path, const char *const *environment, ashell_pane_options *options, int *fd, void **pane, BOOL *checkpointGuest) {
        ashell_process_grant_slot slots[ASHELL_PROCESS_DESCRIPTOR_LIMIT];
        size_t count = 0;
        int workingDirectory = -1;
        int error = ashell_decode_exact_process_grant(descriptors, handles, slots, &count, &workingDirectory);
        if (error) return error;
        const char *argv[257] = {0};
        error = decode_process_vector(arguments, NO, argv);
        if (error) return error;
        IndexedEngine engine;
        int checkpoint = spawn ? -1 : continuation.fileDescriptor;
        error = bind_indexed_engine(spawn, checkpoint, &engine, checkpointGuest);
        if (error) return error;
        void *state = NULL;
        error = engine.prepare(image.fileDescriptor, checkpoint, &state);
        if (error) return error;
        if (!state) return EIO;
        register_indexed_root();
        error = ashell_worker_pane_prepare_indexed(argv, path, cols, rows, environment, slots, count,
            workingDirectory, state, engine.release, engine.resume, true, options, fd, pane);
        if (error) engine.release(state);
        return error;
    } reply:reply];
}
- (void)startPane:(NSUUID *)request command:(NSString *)command cwd:(NSData *)cwd home:(NSData *)home documents:(NSData *)documents bookmarks:(NSArray<NSData *> *)bookmarks probe:(NSString *)probe env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separateStderr secretInput:(NSFileHandle *)secretInput stockSSH:(BOOL)stockSSH indexed:(IndexedPanePreparation)indexed reply:(void (^)(int, NSFileHandle *, NSFileHandle *, int))reply {
    if (_pane) { reply(EBUSY, nil, nil, getpid()); return; }
    wait_for_debugger(command, env);
    NSXPCConnection *connection = NSXPCConnection.currentConnection;
    connection.remoteObjectInterface = ashell_spawn_broker_wire_interface();
    spawnBroker = [connection synchronousRemoteObjectProxyWithErrorHandler:^(NSError *failure) {
        os_log_error(ashell_worker_log(), "Shell worker spawn broker disconnected: %{public}@", failure);
    }];
    if (!cwd || !home || !documents || !probe) { reply(EINVAL, nil, nil, getpid()); return; }
    // The app may download iCloud files on read, but this extension starts with
    // that policy off: reading a file not downloaded yet failed with EDEADLK, and
    // Neovim's editor server showed it as an empty buffer.
    if (setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS, IOPOL_MATERIALIZE_DATALESS_FILES_ON))
        os_log_error(ashell_worker_log(), "Shell worker cannot download iCloud files on read: errno=%d", errno);
    // Resolve the host's ephemeral grants explicitly and retain them for this
    // pane, including HOME for shared command configuration and authentication.
    _directories = [NSMutableArray array];
    // After cd ~name, the cwd check may need the bookmarked parent grant.
    for (id bookmark in bookmarks) {
        if (![bookmark isKindOfClass:NSData.class]) continue;
        NSError *failure = nil;
        BOOL stale = NO;
        NSURL *url = [NSURL URLByResolvingBookmarkData:bookmark
            options:NSURLBookmarkResolutionWithoutUI | NSURLBookmarkResolutionWithoutImplicitStartAccessing
            relativeToURL:nil bookmarkDataIsStale:&stale error:&failure];
        BOOL scoped = [url startAccessingSecurityScopedResource];
        if (scoped) [_directories addObject:url];
        os_log_debug(ashell_worker_log(), "Shell worker bookmarked folder: url=%{public}@ stale=%d scoped=%d error=%{public}@", url.path, stale, scoped, failure);
    }
    NSURL *directory = nil;
    NSURL *documentsURL = nil;
    unsigned index = 0;
    os_log_debug(ashell_worker_log(), "Shell worker sandbox: real_pid=%d own_home=%{public}@", getpid(), NSHomeDirectory());
    BOOL atHome = [cwd isEqualToData:home];
    NSArray *grants = atHome ? @[documents, home] : @[documents, home, cwd];
    for (NSData *bookmark in grants) {
        NSError *failure = nil;
        BOOL stale = NO;
        NSURL *url = [NSURL URLByResolvingBookmarkData:bookmark
            options:NSURLBookmarkResolutionWithoutUI | NSURLBookmarkResolutionWithoutImplicitStartAccessing
            relativeToURL:(index == 1 ? documentsURL : nil) bookmarkDataIsStale:&stale error:&failure];
        if (!url) {
            os_log_error(ashell_worker_log(), "Shell worker directory bookmark failed: %{public}@", failure);
            [self releasePane];
            reply([failure.domain isEqualToString:NSPOSIXErrorDomain] ? (int)failure.code : EIO, nil, nil, getpid());
            return;
        }
        BOOL scoped = [url startAccessingSecurityScopedResource];
        if (scoped) [_directories addObject:url];
        os_log_debug(ashell_worker_log(), "Shell worker directory: index=%u url=%{public}@ stale=%d scoped=%d", index, url.path, stale, scoped);
        if (index == 0) documentsURL = url;
        index++;
        directory = url;
    }
    // A device may grant Documents without letting the worker list its
    // parent. Rejecting that parent also blocked tmux -V and every client.
    NSURL *homeURL = documentsURL.URLByDeletingLastPathComponent;
    if (atHome) directory = homeURL;
    int readError = 0;
    for (NSURL *url in @[documentsURL, directory]) {
        // Launch needs search permission on HOME. Let ls report a denied
        // listing itself instead of rejecting every command before startup.
        int code = 0;
        if (atHome && url == directory) {
            if (access(url.fileSystemRepresentation, X_OK)) code = errno;
        } else {
            code = check_directory(url);
        }
        os_log_debug(ashell_worker_log(), "Shell worker directory capability: url=%{public}@ read_error=%d", url.path, code);
        if (code && !readError) readError = code;
    }
    if (readError) { [self releasePane]; reply(readError, nil, nil, getpid()); return; }
    int capabilityError = check_documents_write(documentsURL, probe);
    os_log_debug(ashell_worker_log(), "Shell worker Documents capability: real_pid=%d read_write_error=%d", getpid(), capabilityError);
    if (capabilityError) { [self releasePane]; reply(capabilityError, nil, nil, getpid()); return; }
    // ios_system globals are private to this extension. The adapter keeps its
    // original dedicated pthread and stream ownership/cleanup barrier.
    NSString *temporaryDirectory = NSTemporaryDirectory();
    if (!temporaryDirectory.length) { [self releasePane]; reply(EIO, nil, nil, getpid()); return; }
    // The host's directory bookmark does not grant its tmp directory. Keep the
    // extension's stock Foundation/libc temp domain in both environment views.
    NSMutableArray<NSString *> *environment = [NSMutableArray arrayWithCapacity:env.count + 6];
    for (NSString *value in env) {
        // ios_system synthesizes these from the new pane's session. A
        // forwarded copy would duplicate the keys in environmentAsArray().
        if (indexed && ([value hasPrefix:@"ROWS="] || [value hasPrefix:@"PWD="])) continue;
        if (![value hasPrefix:@"ASHELL_REQUIRED_APP_GROUP="] && ![value hasPrefix:@"TMPDIR="] && ![value hasPrefix:@"HOME="] &&
            ![value hasPrefix:@"ASHELL_WORKER_PID="] && ![value hasPrefix:@"ASHELL_WORKER_ROOT_PID="] &&
            ![value hasPrefix:@"ASHELL_IOS_PTY="] && ![value hasPrefix:@"LC_CTYPE="] &&
            ![value hasPrefix:@"ASHELL_IOS_SOCKET_INPUT="]) [environment addObject:value];
    }
    worker_storage_environment(environment, documentsURL);
    [environment addObject:[@"TMPDIR=" stringByAppendingString:temporaryDirectory]];
    [environment addObject:[@"HOME=" stringByAppendingString:homeURL.path]];
    // Dash imports libc environ when it initializes its own variable table.
    [environment addObject:[NSString stringWithFormat:@"ASHELL_WORKER_PID=%d", getpid()]];
    // Use socket input on both SDKs; device workers cannot own a kernel PTY.
    [environment addObject:@"ASHELL_IOS_PTY=0"];
    [environment addObject:@"LC_CTYPE=UTF-8"];
    [environment addObject:@"ASHELL_IOS_SOCKET_INPUT=1"];
    env = environment;
    initializeEnvironment();
    ashell_register_stock_wasm3();
    // The app embeds Python and pythonA only. Reuse those slots instead of
    // resolving missing pythonB and pythonC on later invocations in this pane.
    numPythonInterpreters = 2;
    replaceCommand(@"clear", @"clear", true);
    replaceCommand(@"view", @"ashell_worker_view", false);
    replaceCommand(@"wasmkit", @"ashell_run_foreground_wasmkit", true);
    NSString *group = app_group_identifier();
    if (group.length && [[NSFileManager defaultManager] containerURLForSecurityApplicationGroupIdentifier:group]) {
        NSUserDefaults *sharedDefaults = [[NSUserDefaults alloc] initWithSuiteName:group];
        NSMutableDictionary<NSString *, NSString *> *names = [NSMutableDictionary dictionary];
        [[sharedDefaults dictionaryForKey:@"bookmarkNames"] enumerateKeysAndObjectsUsingBlock:^(id name, id path, BOOL *stop) {
            if ([name isKindOfClass:NSString.class] && [path isKindOfClass:NSString.class]) names[name] = path;
        }];
        // ios_system expects string paths in standard defaults. Register only
        // the validated names, in memory under a worker-specific key.
        [NSUserDefaults.standardUserDefaults registerDefaults:@{workerBookmarkKey: names}];
        ios_setBookmarkDictionaryName(workerBookmarkKey);
        replaceCommand(@"showmarks", @"showmarks", true);
    }
    // This process owns exactly one shell. Native Rust clients enumerate libc's
    // environment as well as ios_system's forked command environment.
    for (NSString *value in env) {
        NSRange separator = [value rangeOfString:@"="];
        if (separator.location == NSNotFound || separator.location == 0) { [self releasePane]; reply(EINVAL, nil, nil, getpid()); return; }
        if (setenv([value substringToIndex:separator.location].UTF8String,
                   [value substringFromIndex:separator.location + 1].UTF8String, 1)) { int error = errno; [self releasePane]; reply(error, nil, nil, getpid()); return; }
    }
    if (stockSSH && !NSProcessInfo.processInfo.iOSAppOnMac) {
        NSString *stockCommands = [NSBundle.mainBundle pathForResource:@"sshStockCommands" ofType:@"plist"];
        if (!stockCommands || addCommandList(stockCommands)) { [self releasePane]; reply(ENOENT, nil, nil, getpid()); return; }
    }
    // Match stock SceneDelegate before libedit decodes Unicode or measures it.
    const char *locale = setlocale(LC_CTYPE, "UTF-8");
    if (!locale) { [self releasePane]; reply(EINVAL, nil, nil, getpid()); return; }
    os_log_debug(ashell_worker_log(), "Shell worker locale: real_pid=%d ctype=%{public}s", getpid(), locale);
    const char **values = calloc(env.count + 1, sizeof(char *));
    if (!values) { [self releasePane]; reply(ENOMEM, nil, nil, getpid()); return; }
    for (NSUInteger i = 0; i < env.count; i++) values[i] = env[i].UTF8String;
    int fd = -1;
    int secretFd = secretInput ? secretInput.fileDescriptor : -1;
    ashell_pane_options options = {.size = sizeof(options), .tty = tty, .separate_stderr = separateStderr,
        .secret_input_fd = secretInput ? &secretFd : NULL};
    BOOL checkpointGuest = NO;
    int error = indexed ? indexed(directory.fileSystemRepresentation, values, &options, &fd, &_pane, &checkpointGuest) : request
        ? ashell_worker_pane_prepare(command.UTF8String, directory.path.UTF8String, cols, rows, values, &options, &fd, &_pane)
        : ashell_pane_spawn_ex(command.UTF8String, directory.path.UTF8String, cols, rows, values, &options, &fd, &_pane);
    free(values);
    if (error) [self releasePane];
    else if (request) @synchronized (self) {
        _request = request;
        _requestConnection = NSXPCConnection.currentConnection;
        _indexedGuest = checkpointGuest;
    }
    NSFileHandle *handle = error ? nil : [[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:YES];
    NSFileHandle *errorHandle = !error && options.stderr_fd >= 0 ? [[NSFileHandle alloc] initWithFileDescriptor:options.stderr_fd closeOnDealloc:YES] : nil;
    reply(error, handle, errorHandle, getpid());
}
- (void)prepareInteractivePaneV1:(NSUUID *)request command:(NSString *)command cwd:(NSData *)cwd home:(NSData *)home documents:(NSData *)documents bookmarks:(NSArray<NSData *> *)bookmarks probe:(NSString *)probe env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows stockSSH:(BOOL)stockSSH reply:(void (^)(int, NSFileHandle *, NSFileHandle *, int))reply {
    if (!request) { reply(EINVAL, nil, nil, getpid()); return; }
    [self startPane:request command:command cwd:cwd home:home documents:documents bookmarks:bookmarks probe:probe env:env cols:cols rows:rows tty:YES separateStderr:NO secretInput:nil stockSSH:stockSSH indexed:nil reply:^(int status, NSFileHandle *output, NSFileHandle *errors, int pid) {
        if (!status) @synchronized (self) { _interactivePrepared = YES; }
        reply(status, output, errors, pid);
    }];
}
- (void)commitInteractivePaneV1:(NSUUID *)request reply:(void (^)(int))reply {
    int error = ESRCH;
    NSXPCConnection *connection = NSXPCConnection.currentConnection;
    @synchronized (self) {
        if (connection && connection == _requestConnection && [_request isEqual:request] && _interactivePrepared) {
            error = ashell_worker_pane_commit(_pane);
            if (!error) _interactivePrepared = NO;
        }
    }
    reply(error);
}
- (void)commitTrackedPaneV1:(NSUUID *)request completion:(NSFileHandle *)writer reply:(void (^)(int))reply {
    BOOL prepared;
    @synchronized (self) { prepared = _pane && [_request isEqual:request]; }
    NSXPCConnection *connection = NSXPCConnection.currentConnection;
    if (!prepared || !connection) { reply(ESRCH); return; }
    if (!writer) { reply(EPROTO); return; }
    int fd = fcntl(writer.fileDescriptor, F_DUPFD_CLOEXEC, 0);
    if (fd < 0) { reply(errno); return; }
    int kind, noSignal = 1;
    socklen_t length = sizeof(kind);
    struct sockaddr_storage peer;
    socklen_t peerLength = sizeof(peer);
    if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &kind, &length) || kind != SOCK_DGRAM ||
        getpeername(fd, (struct sockaddr *)&peer, &peerLength) || peer.ss_family != AF_UNIX ||
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, sizeof(noSignal))) {
        close(fd);
        reply(EPROTO);
        return;
    }
    // Let the host record the claim before switching the runner out of its parked state.
    id<AShellSpawnBrokerWire> broker = [connection remoteObjectProxyWithErrorHandler:^(NSError *failure) { close(fd); reply(EPIPE); }];
    [broker claimPaneCommitV1:request reply:^(int error) {
        if (error) { close(fd); reply(error); return; }
        @synchronized (self) {
            error = ashell_worker_pane_commit_reporting([_request isEqual:request] ? _pane : NULL, fd);
            if (!error) _guestCommitted = YES;
        }
        reply(error);
    }];
}
- (void)poll:(void (^)(int, int))reply {
    [self pollUsage:^(int result, int status, NSData *usage) { reply(result, status); }];
}
- (void)pollUsage:(void (^)(int, int, NSData *))reply {
    int status = 0;
    int available = 0;
    struct rusage usage;
    int result = _pane ? ashell_pane_poll_usage(_pane, &status, &usage, &available) : -ESRCH;
    reply(result, status, result == 1 && available ? [NSData dataWithBytes:&usage length:sizeof(usage)] : nil);
}
- (void)resize:(unsigned)cols rows:(unsigned)rows reply:(void (^)(int))reply {
    reply(_pane ? ashell_pane_resize(_pane, cols, rows) : ESRCH);
}
- (void)closeInput:(void (^)(int))reply { reply(_pane ? ashell_pane_close_stdin(_pane) : ESRCH); }
- (void)controlSFTPEscape:(BOOL)interrupt reply:(void (^)(BOOL))reply {
    bool (*accept)(bool) = dlsym(RTLD_DEFAULT, "ios_accept_sftp_escape_control");
    reply(_pane && accept && accept(interrupt));
}
- (void)interrupt:(void (^)(int))reply {
    // Stream-backed TUIs have no kernel termios state. ENOTSUP sends the ETX
    // byte through the existing host input path instead of cancelling a thread.
    if (atomic_load(&interactive_input)) { reply(ENOTSUP); return; }
    reply(_pane ? ashell_pane_interrupt(_pane) : ESRCH);
}
- (void)copyLogicalTerminalV1:(NSUUID *)request reply:(void (^)(int, NSFileHandle *, NSFileHandle *))reply {
    NSXPCConnection *connection = NSXPCConnection.currentConnection;
    int input = -1, output = -1;
    int error;
    @synchronized (self) {
        error = connection && connection == _requestConnection && [_request isEqual:request]
            ? ashell_worker_pane_copy_logical_terminal(_pane, &input, &output) : ESRCH;
        if (!error) _logicalTerminal = YES;
    }
    reply(error, input < 0 ? nil : [[NSFileHandle alloc] initWithFileDescriptor:input closeOnDealloc:YES],
        output < 0 ? nil : [[NSFileHandle alloc] initWithFileDescriptor:output closeOnDealloc:YES]);
}
- (void)guestJobControlV1:(NSUUID *)request signal:(int)signal reply:(void (^)(int, BOOL))reply {
    NSXPCConnection *connection = NSXPCConnection.currentConnection;
    BOOL parked = NO;
    int error = 0;
    @synchronized (self) {
        if (!_pane || !connection || connection != _requestConnection || ![_request isEqual:request]) error = ESRCH;
        else if (!_guestCommitted) error = EAGAIN;
        else if (!_indexedGuest) error = ENOTSUP;
        else if (signal != 0 && signal != SIGSTOP && signal != SIGTSTP && signal != SIGCONT) error = EINVAL;
        else if (signal == SIGCONT) parked = resumeGuest();
        else {
            pthread_mutex_lock(&guestJobLock);
            if (signal == SIGSTOP || signal == SIGTSTP) guestPauseRequested = YES;
            parked = guestParked;
            pthread_mutex_unlock(&guestJobLock);
        }
    }
    reply(error, parked);
}
- (void)releasePane {
    @synchronized (self) {
        if (_indexedGuest) resumeGuest();
        if (_pane) ashell_pane_release(_pane);
        _pane = NULL;
        _request = nil;
        _requestConnection = nil;
        _indexedGuest = _guestCommitted = _interactivePrepared = _logicalTerminal = NO;
    }
    for (NSURL *directory in _directories) [directory stopAccessingSecurityScopedResource];
    _directories = nil;
}
- (void)signalPaneV1:(NSUUID *)request signal:(int)signal reply:(void (^)(int))reply {
    if (signal != 0 && signal != SIGINT && signal != SIGTERM && signal != SIGHUP) { reply(ENOTSUP); return; }
    NSXPCConnection *connection = NSXPCConnection.currentConnection;
    @synchronized (self) {
        if (!_pane || ![_request isEqual:request]) { reply(ESRCH); return; }
        if (signal && ashell_worker_queue_guest_signal(_pane, signal)) {
            reply(AShellPaneSignalQueued);
            return;
        }
        // Before the first poll, the app cannot distinguish a default INT from
        // a masked, ignored, or caught INT, including a disposition restored by fork.
        if (signal == SIGINT) { reply(ENOTSUP); return; }
        if (signal == SIGTERM && !connection) { reply(EPIPE); return; }
        if (signal == SIGHUP) {
            // Only the owner that received this pane's logical terminal can close it.
            if (!connection || connection != _requestConnection) { reply(ESRCH); return; }
            if (!_logicalTerminal) { reply(ENOTTY); return; }
            // Once the command is gone, SIGHUP would only end the worker itself.
            if (!paneCommandRunning(_pane)) { reply(ESRCH); return; }
        }
        // Queue the reply before the signal can stop this executor.
        reply(0);
        if (signal) [connection scheduleSendBarrierBlock:^{
            @synchronized (self) {
                if (self->_pane && [self->_request isEqual:request] && (signal != SIGHUP || paneCommandRunning(self->_pane))) {
                    if (signal == SIGHUP) ashell_pane_hangup(self->_pane);
                    else {
                        if (self->_indexedGuest) resumeGuest();
                        kill(getpid(), signal);
                    }
                }
            }
        }];
    }
}
- (void)terminate:(void (^)(void))reply {
    // AppExtensionProcess.invalidate releases the host's assertion but permits
    // process reuse. End this dedicated worker even if its command ignores EOF.
    // ios_system interposes exit/_exit; SIGKILL reaches the OS process directly.
    // Do not acknowledge before death: the host's synchronous XPC call returns
    // through its error handler only after the old worker can no longer run.
    kill(getpid(), SIGKILL);
}
- (void)dealloc { [self releasePane]; }
@end

NSObject<AShellPaneWire> *ashell_worker_service(void) { return [PaneService new]; }
